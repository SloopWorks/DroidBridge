#define _POSIX_C_SOURCE 200809L
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/stat.h>
#include <sys/file.h>
#include <unistd.h>
#include <signal.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <util.h>
#include <fcntl.h>
#include <termios.h>
#include <libproc.h>
#include <sys/proc_info.h>

/* Independent lifetime owner. A crashed GUI cannot run its own cleanup handler.
 * No shell is used, every child lives in its own process group, and cleanup
 * targets only the exact endpoint supplied by the owning session. */
static volatile sig_atomic_t stopping = 0;
static volatile sig_atomic_t stop_signal = 0;
static volatile sig_atomic_t latch_failure = 0;
static void request_stop(int signo) { stop_signal = signo; stopping = 1; }
static void request_failure(int signo) { latch_failure = 1; request_stop(signo); }
static void pause_tick(void) { struct timespec delay = {0, 50000000}; nanosleep(&delay, NULL); }
static double monotonic_seconds(void) {
    struct timespec now; clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1000000000.0;
}
static pid_t launch_output(char *const args[], int output) {
    pid_t pid = fork();
    if (pid == 0) {
        if (setpgid(0, 0) != 0) _exit(71);
        signal(SIGTERM, SIG_DFL); signal(SIGINT, SIG_DFL); signal(SIGHUP, SIG_DFL); signal(SIGPIPE, SIG_DFL);
        if (output >= 0) {
            if (dup2(output, STDOUT_FILENO) < 0 || dup2(output, STDERR_FILENO) < 0) _exit(71);
            if (output > STDERR_FILENO) close(output);
        }
        execv(args[0], args);
        perror("DroidAlly supervisor exec"); _exit(127);
    }
    if (pid > 0) setpgid(pid, pid);
    return pid;
}
static int reap(pid_t child, int *status, double seconds) {
    double deadline = monotonic_seconds() + seconds;
    do {
        pid_t result = waitpid(child, status, WNOHANG);
        if (result == child || (result < 0 && errno == ECHILD)) return 1;
        if (result < 0 && errno != EINTR) return 1;
        pause_tick();
    } while (monotonic_seconds() < deadline);
    return 0;
}
/* Inspect the direct child without consuming its exit status. Its PID pins
 * the matching process-group ID even when the leader is already a zombie. */
static int child_exit_state(pid_t child) {
    siginfo_t info;
    int result;
    do {
        memset(&info, 0, sizeof(info));
        result = waitid(P_PID, (id_t)child, &info, WEXITED | WNOHANG | WNOWAIT);
    } while (result < 0 && errno == EINTR);
    return result < 0 ? -1 : info.si_pid == child;
}
static int group_has_drained(pid_t child) {
    pid_t members[2];
    errno = 0;
    int count = proc_listpgrppids(child, members, sizeof(members));
    /* A second group member, one other than the leader, or an unreadable
     * group does not establish teardown. The direct child is still waitable. */
    return errno == 0 && (count == 0 || (count == 1 && members[0] == child));
}
static int wait_for_group(pid_t child, double seconds) {
    double deadline = monotonic_seconds() + seconds;
    do {
        int exited = child_exit_state(child);
        if (exited < 0) return -1;
        if (exited && group_has_drained(child)) return 1;
        if (monotonic_seconds() >= deadline) break;
        pause_tick();
    } while (1);
    return 0;
}
static void terminate_child(pid_t child, int *status) {
    if (child_exit_state(child) < 0) return;
    kill(-child, SIGTERM);
    int drained = wait_for_group(child, 2.0);
    if (drained == 0) {
        kill(-child, SIGKILL);
        drained = wait_for_group(child, 0.5);
    }
    if (drained == 0) fprintf(stderr, "{\"event\":\"supervisor_group_drain_timed_out\"}\n");
    if (drained >= 0) {
        while (waitpid(child, status, WNOHANG) < 0 && errno == EINTR) {}
    }
}
static void cleanup_command(char *const args[]) {
    /* The GUI and this crash-independent owner may finish the same cleanup.
     * Stage diagnostics so an already-absent exact listener is a successful
     * idempotent outcome, rather than an alarming (and misleading) ADB error.
     * Every other diagnostic remains visible. */
    FILE *capture = tmpfile();
    pid_t child = launch_output(args, capture ? fileno(capture) : -1); int status = -1;
    if (child > 0 && !reap(child, &status, 5.0)) terminate_child(child, &status);
    char output[16385] = {0}; size_t length = 0;
    if (capture) {
        rewind(capture); length = fread(output, 1, sizeof(output)-1, capture);
        fclose(capture);
    }
    int failed = child < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0;
    int absent = 0;
    if (failed && child > 0 && WIFEXITED(status) && !strcmp(args[3], "forward") && args[4] && !strcmp(args[4], "--remove") && args[5]) {
        char expected[512];
        snprintf(expected, sizeof(expected), "adb: error: listener '%s' not found", args[5]);
        while (length && (output[length-1] == '\n' || output[length-1] == '\r')) output[--length] = '\0';
        absent = !strcmp(output, expected);
    }
    if (absent) {
        fprintf(stderr, "{\"event\":\"supervisor_cleanup_already_complete\",\"operation\":\"forward\"}\n");
        return;
    }
    if (length) fprintf(stderr, "%s%s", output, output[length-1] == '\n' ? "" : "\n");
    if (failed)
        fprintf(stderr, "{\"event\":\"supervisor_cleanup_failed\",\"operation\":\"%s\"}\n", args[3]);
}
/* A leased local TCP port is not authority to remove a foreign replacement.
 * ADB has no compare-and-delete primitive; compare the exact serial/local/remote
 * identity immediately before the scoped remove, refusing uncertainty. */
static void cleanup_forward(char *adb,char *serial,char *local,char *remote) {
    if (remote) {
        FILE *capture=tmpfile();
        if (!capture) return;
        char *query[]={adb,"-s",serial,"forward","--list",NULL};
        int status=-1; pid_t child=launch_output(query,fileno(capture));
        if (child>0 && !reap(child,&status,5.0)) terminate_child(child,&status);
        rewind(capture); char text[65537]={0}; size_t length=fread(text,1,sizeof(text)-1,capture);
        int overflow=fgetc(capture)!=EOF; fclose(capture);
        if (child<0 || !WIFEXITED(status) || WEXITSTATUS(status)!=0 || overflow) {
            fprintf(stderr,"{\"event\":\"supervisor_cleanup_failed\",\"operation\":\"forward_identity\"}\n"); return;
        }
        int matches=0,foreign=0;
        char *save=NULL;
        for (char *line=strtok_r(text,"\n",&save);line;line=strtok_r(NULL,"\n",&save)) {
            char found_serial[257],found_local[128],found_remote[128],extra[2];
            if (sscanf(line,"%256s %127s %127s %1s",found_serial,found_local,found_remote,extra)!=3) continue;
            if (!strcmp(found_serial,serial) && !strcmp(found_local,local)) {
                if (!strcmp(found_remote,remote)) ++matches; else foreign=1;
            }
        }
        (void)length;
        if (foreign || matches>1) {fprintf(stderr,"{\"event\":\"supervisor_cleanup_identity_changed\",\"operation\":\"forward\"}\n");return;}
        if (!matches) {fprintf(stderr,"{\"event\":\"supervisor_cleanup_already_complete\",\"operation\":\"forward\"}\n");return;}
    }
    char *args[]={adb,"-s",serial,"forward","--remove",local,NULL};
    cleanup_command(args);
}
/* A PTY makes the unmodified client's stdout line buffered. Relay only
 * bounded diagnostic bytes; it is not an interactive shell/controlling TTY. */
static void relay_output(int fd) {
    if (fd < 0) return;
    char bytes[4096];
    for (int batch = 0; batch < 16; ++batch) {
        ssize_t count = read(fd, bytes, sizeof(bytes));
        if (count <= 0) return;
        ssize_t sent = 0;
        while (sent < count) {
            ssize_t written = write(STDOUT_FILENO, bytes + sent, (size_t)(count - sent));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) return;
            sent += written;
        }
    }
}
static int uuid_token(const char *value) {
    if (!value || strlen(value)!=36) return 0;
    for (int i=0; i<36; ++i) {
        if (i==8 || i==13 || i==18 || i==23) {if(value[i]!='-') return 0;}
        else if(!((value[i]>='0' && value[i]<='9') || (value[i]>='a' && value[i]<='f') || (value[i]>='A' && value[i]<='F'))) return 0;
    }
    return 1;
}
static int hex_tag(const char *value) {
    if (!value || strlen(value) != 64) return 0;
    for (int i=0; i<64; ++i) if (!((value[i]>='0' && value[i]<='9') || (value[i]>='a' && value[i]<='f'))) return 0;
    return 1;
}
static int failure_matches(const char *path,const char *tag) {
    int fd=open(path,O_RDONLY|O_CLOEXEC|O_NOFOLLOW);
    if (fd<0) return 0;
    struct stat metadata; char bytes[160]={0};
    int valid=fstat(fd,&metadata)==0 && S_ISREG(metadata.st_mode) && metadata.st_uid==getuid() && metadata.st_size<160;
    ssize_t count=valid ? read(fd,bytes,sizeof(bytes)-1) : -1; close(fd);
    char expected[96]; snprintf(expected,sizeof(expected),"\"tag\":\"%s\"",tag);
    return count>0 && strstr(bytes,expected)!=NULL;
}
static void failure_receipt(const char *path,const char *tag) {
    char temporary[4096];
    if (snprintf(temporary,sizeof(temporary),"%s.XXXXXX",path) >= (int)sizeof(temporary)) return;
    int fd=mkstemp(temporary);
    if (fd<0) return;
    fchmod(fd,0600);
    dprintf(fd,"{\"tag\":\"%s\"}\n",tag);
    fsync(fd); close(fd);
    if (rename(temporary,path)!=0) unlink(temporary);
}
/* Mirrors Core's admission under one policy gate. Shared owners on the same
 * alias coexist; a different alias cannot pass until every cleanup owner exits.
 * The descriptor remains here, never in the Android client or its child group. */
static int alias_file(const char *path) {
    if (!path || path[0] != '/') return -1;
    int fd=open(path,O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW,0600);
    struct stat metadata;
    if (fd<0) return -1;
    if (fstat(fd,&metadata)!=0 || !S_ISREG(metadata.st_mode) || metadata.st_uid!=getuid() || (metadata.st_mode&0777)!=0600) {close(fd);return -1;}
    return fd;
}
static int acquire_alias(const char *gate_path,const char *lock_path,const char *serial,pid_t parent) {
    if (!serial || !serial[0] || strlen(serial)>255) return -1;
    for (const unsigned char *p=(const unsigned char *)serial;*p;++p)
        if (!( (*p>='a'&&*p<='z') || (*p>='A'&&*p<='Z') || (*p>='0'&&*p<='9') || strchr("._:-%[]",*p))) return -1;
    int gate=alias_file(gate_path); if (gate<0) return -1;
    double deadline = monotonic_seconds() + 1.0;
    for (;;) {
        if (stopping || getppid() != parent || monotonic_seconds() >= deadline) { close(gate); return -1; }
        if (flock(gate, LOCK_EX | LOCK_NB) == 0) break;
        if (errno != EWOULDBLOCK && errno != EAGAIN && errno != EINTR) {
            close(gate);
            return -1;
        }
        pause_tick();
    }
    int fd=alias_file(lock_path);
    if (fd<0) {close(gate);return -1;}
    int accepted=0;
    if (flock(fd,LOCK_EX|LOCK_NB)==0) {
        size_t size=strlen(serial);
        accepted=ftruncate(fd,0)==0 && pwrite(fd,serial,size,0)==(ssize_t)size && flock(fd,LOCK_SH|LOCK_NB)==0;
    } else if ((errno==EWOULDBLOCK || errno==EAGAIN) && flock(fd,LOCK_SH|LOCK_NB)==0) {
        char bytes[256]; ssize_t count=pread(fd,bytes,sizeof(bytes),0);
        accepted=count==(ssize_t)strlen(serial) && !memcmp(bytes,serial,(size_t)count);
    }
    flock(gate,LOCK_UN);close(gate);
    if (!accepted) {close(fd);return -1;}
    return fd;
}
struct session_options {
    pid_t parent;
    char **command;
    char *adb, *serial, *forward, *forward_remote, *remote;
    char *failure_file, *failure_tag;
    int output_master, output_slave;
};

static void cleanup_session(const struct session_options *options) {
    if (options->forward) cleanup_forward(options->adb, options->serial, options->forward, options->forward_remote);
    if (options->remote) {
        char *args[] = {options->adb, "-s", options->serial, "shell", "rm", "-f", options->remote, NULL};
        cleanup_command(args);
    }
}

enum session_end { SESSION_CONTINUES, CHILD_EXIT, STOP_SIGNAL, PARENT_EXIT, WAIT_ERROR, SUPERVISOR_EXIT };

static const char *end_name(enum session_end reason) {
    switch (reason) {
    case STOP_SIGNAL: return "stop_signal";
    case PARENT_EXIT: return "parent_exit";
    case WAIT_ERROR: return "wait_error";
    case SUPERVISOR_EXIT: return "supervisor_exit";
    default: return "child_exit";
    }
}

static void report_stopped(const char *reason, int status) {
    char exit_value[16] = "null", signal_value[16] = "null", request_value[16] = "null";
    if (WIFEXITED(status)) snprintf(exit_value, sizeof(exit_value), "%d", WEXITSTATUS(status));
    if (WIFSIGNALED(status)) snprintf(signal_value, sizeof(signal_value), "%d", WTERMSIG(status));
    if (stop_signal) snprintf(request_value, sizeof(request_value), "%d", (int)stop_signal);
    fprintf(stderr, "{\"event\":\"supervisor_stopped\",\"reason\":\"%s\",\"exit_status\":%s,\"signal\":%s,\"requested_signal\":%s}\n",
            reason, exit_value, signal_value, request_value);
}

static int child_result(int status) {
    return WIFEXITED(status) ? WEXITSTATUS(status) : (WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 1);
}

/* A private one-byte channel carries the requested signal from the public
 * supervisor. Zero means its original GUI exited. EOF means the supervisor
 * itself exited. This receiver owns the real child and is always its reaper. */
static enum session_end requested_end(pid_t parent, int control) {
    if (control >= 0) {
        unsigned char command;
        ssize_t count = read(control, &command, 1);
        if (count == 1) {
            if (command == 0) return PARENT_EXIT;
            if (command == SIGUSR1) latch_failure = 1;
            stop_signal = command;
            return STOP_SIGNAL;
        }
        if (count == 0 || getppid() != parent) return SUPERVISOR_EXIT;
        if (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK) return WAIT_ERROR;
    }
    if (stopping) return STOP_SIGNAL;
    if (getppid() != parent) return PARENT_EXIT;
    return SESSION_CONTINUES;
}

static int run_session(const struct session_options *options, pid_t parent, int control) {
    enum session_end reason = requested_end(parent, control);
    if (reason != SESSION_CONTINUES) {
        cleanup_session(options);
        report_stopped("parent_missing_before_launch", -1);
        return 75;
    }
    pid_t child = launch_output(options->command, options->output_slave);
    if (options->output_slave >= 0) close(options->output_slave);
    if (child < 0) {
        perror("DroidAlly supervisor fork");
        cleanup_session(options);
        return 71;
    }
    if (control >= 0) {
        fprintf(stderr, "{\"event\":\"supervisor_started\",\"parent\":%d,\"child\":%d,\"guard\":%d}\n",
                options->parent, child, getpid());
    } else {
        fprintf(stderr, "{\"event\":\"supervisor_started\",\"parent\":%d,\"child\":%d}\n", options->parent, child);
    }
    int status = -1;
    for (;;) {
        relay_output(options->output_master);
        reason = requested_end(parent, control);
        if (reason == SESSION_CONTINUES) {
            int exited = child_exit_state(child);
            if (exited > 0) reason = CHILD_EXIT;
            if (exited < 0) reason = WAIT_ERROR;
        }
        if (reason != SESSION_CONTINUES) break;
        pause_tick();
    }
    if (reason == SUPERVISOR_EXIT) {
        fprintf(stderr, "{\"event\":\"supervisor_crash_guard_cleanup\",\"child\":%d}\n", child);
    }
    terminate_child(child, &status);
    relay_output(options->output_master);
    if (options->output_master >= 0) close(options->output_master);
    if (control >= 0) close(control);
    cleanup_session(options);
    if (options->failure_file && (reason == CHILD_EXIT || reason == SUPERVISOR_EXIT || latch_failure)) {
        failure_receipt(options->failure_file, options->failure_tag);
    }
    report_stopped(end_name(reason), status);
    return child_result(status);
}

/* The persistent guard is the client's parent from launch onward. It retains
 * the inherited leases through cleanup and pins the group leader until the
 * last signal, including after the public supervisor disappears. */
static int run_guarded_session(const struct session_options *options) {
    int pipes[2];
    if (pipe(pipes) != 0) goto guard_failed;
    pid_t supervisor = getpid();
    pid_t guard = -1;
    if (fcntl(pipes[0], F_SETFD, FD_CLOEXEC) == 0 && fcntl(pipes[1], F_SETFD, FD_CLOEXEC) == 0 &&
        fcntl(pipes[0], F_SETFL, O_NONBLOCK) == 0) guard = fork();
    if (guard == 0) {
        close(pipes[1]);
        if (setpgid(0, 0) != 0) {
            cleanup_session(options);
            _exit(71);
        }
        _exit(run_session(options, supervisor, pipes[0]));
    }
    close(pipes[0]);
    if (guard < 0) { close(pipes[1]); goto guard_failed; }
    if (options->output_master >= 0) close(options->output_master);
    if (options->output_slave >= 0) close(options->output_slave);
    int sent = 0, status = -1;
    for (;;) {
        pid_t result = waitpid(guard, &status, WNOHANG);
        if (result == guard) break;
        if (result < 0 && errno != EINTR) break;
        if (!sent && (stopping || getppid() != options->parent)) {
            unsigned char command = stopping ? (unsigned char)stop_signal : 0;
            ssize_t written;
            do { written = write(pipes[1], &command, 1); } while (written < 0 && errno == EINTR);
            sent = 1;
        }
        pause_tick();
    }
    close(pipes[1]);
    if (WIFSIGNALED(status)) {
        fprintf(stderr, "{\"event\":\"supervisor_guard_exited\",\"signal\":%d}\n", WTERMSIG(status));
        cleanup_session(options);
        if (options->failure_file) failure_receipt(options->failure_file, options->failure_tag);
    }
    return child_result(status);

guard_failed:
    fprintf(stderr, "{\"event\":\"supervisor_crash_guard_failed\"}\n");
    cleanup_session(options);
    return 71;
}
int main(int argc, char **argv) {
    pid_t parent = 0; char *adb = NULL, *serial = NULL, *forward = NULL, *remote = NULL, *forward_remote = NULL;
    char *owner_lock = NULL, *owner_token = NULL, *failure_file = NULL, *failure_tag = NULL;
    int owner_fd = -1, alias_fd = -1;
    char *alias_lock = NULL, *alias_gate = NULL, *alias_serial = NULL;
    int command = 0, terminal_output = 0;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--")) { command = i + 1; break; }
        if (i + 1 >= argc) return 64;
        char *option = argv[i], *value = argv[++i];
        if (!strcmp(option, "--parent")) {
            char *end; long parsed = strtol(value, &end, 10);
            if (*end || parsed <= 1 || parsed > 2147483647) return 64;
            parent = (pid_t)parsed;
        } else if (!strcmp(option, "--terminal-output")) {
            if (strcmp(value, "1")) return 64;
            terminal_output = 1;
        } else if (!strcmp(option, "--owner-lock")) owner_lock = value;
        else if (!strcmp(option, "--alias-lock")) alias_lock = value;
        else if (!strcmp(option, "--alias-gate")) alias_gate = value;
        else if (!strcmp(option, "--alias-serial")) alias_serial = value;
        else if (!strcmp(option, "--owner-token")) owner_token = value;
        else if (!strcmp(option, "--failure-file")) failure_file = value;
        else if (!strcmp(option, "--failure-tag")) failure_tag = value;
        else if (!strcmp(option, "--adb")) adb = value;
        else if (!strcmp(option, "--serial")) serial = value;
        else if (!strcmp(option, "--forward")) forward = value;
        else if (!strcmp(option, "--remote")) remote = value;
        else if (!strcmp(option, "--forward-remote")) forward_remote = value;
        else return 64;
    }
    if (!parent || !command || command >= argc || argv[command][0] != '/') return 64;
    if ((alias_lock || alias_gate || alias_serial) && (!alias_lock || !alias_gate || !alias_serial)) return 64;
    if (owner_token && (!owner_lock || !uuid_token(owner_token))) return 64;
    if ((failure_file || failure_tag) && (!owner_lock || !failure_file || failure_file[0] != '/' || !hex_tag(failure_tag))) return 64;
    if ((forward || remote) && (!adb || !serial || adb[0] != '/')) return 64;
    if (forward_remote && (!forward || strncmp(forward_remote,"localabstract:scrcpy_",21) || strlen(forward_remote)!=29)) return 64;
    if (forward_remote) {
        for (int i=21;i<29;++i) if (!((forward_remote[i]>='0' && forward_remote[i]<='9') || (forward_remote[i]>='a' && forward_remote[i]<='f'))) return 64;
        if (forward_remote[21]>'7') return 64;
    }
    struct sigaction action; memset(&action, 0, sizeof(action));
    action.sa_handler = request_stop; sigemptyset(&action.sa_mask);
    signal(SIGPIPE,SIG_IGN);
    sigaction(SIGTERM, &action, NULL); sigaction(SIGINT, &action, NULL); sigaction(SIGHUP, &action, NULL);
    if (failure_file) {struct sigaction failure_action=action;failure_action.sa_handler=request_failure;sigaction(SIGUSR1,&failure_action,NULL);}
    struct session_options options = {
        .parent = parent, .command = &argv[command], .adb = adb, .serial = serial,
        .forward = forward, .forward_remote = forward_remote, .remote = remote,
        .failure_file = failure_file, .failure_tag = failure_tag, .output_master = -1, .output_slave = -1,
    };
    /* Refuse to launch after the original GUI has already exited. */
    if (getppid() != parent) {
        cleanup_session(&options);
        report_stopped("parent_missing_before_launch", -1);
        return 75;
    }
    if (alias_lock) {
        alias_fd=acquire_alias(alias_gate,alias_lock,alias_serial,parent);
        if (alias_fd<0) {
            if (stopping || getppid() != parent) {
                cleanup_session(&options);
                report_stopped("parent_missing_before_launch", -1);
                return 75;
            }
            fprintf(stderr,"{\"event\":\"supervisor_alias_busy\"}\n");
            return 78;
        }
        fprintf(stderr,"{\"event\":\"supervisor_alias_acquired\"}\n");
    }
    /* This descriptor belongs to the supervisor, not the GUI or client. It
     * stays locked until process-group teardown AND exact tunnel cleanup finish.
     * Stable inode: never unlink or atomically replace the lock file. */
    if (owner_lock) {
        if (owner_lock[0] != '/') return 64;
        owner_fd = open(owner_lock, O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW, 0600);
        struct stat metadata;
        if (owner_fd < 0 || fstat(owner_fd,&metadata) != 0
                || !S_ISREG(metadata.st_mode) || metadata.st_uid != getuid()
                || (metadata.st_mode & 0777) != 0600) {
            fprintf(stderr, "{\"event\":\"supervisor_owner_invalid\"}\n");
            if (owner_fd >= 0) close(owner_fd);
            return 73;
        }
        if (flock(owner_fd,LOCK_EX|LOCK_NB) != 0) {
            int busy = errno == EWOULDBLOCK || errno == EAGAIN;
            close(owner_fd);
            fprintf(stderr, "{\"event\":\"supervisor_owner_%s\"}\n",busy ? "busy" : "error");
            return busy ? 76 : 73;
        }
        if (stopping || getppid() != parent) { close(owner_fd); return 75; }
        if (failure_file && failure_matches(failure_file,failure_tag)) {
            fprintf(stderr,"{\"event\":\"supervisor_failure_latched\"}\n");
            close(owner_fd); return 77;
        }
        if (owner_token && (ftruncate(owner_fd,0)!=0 || pwrite(owner_fd,owner_token,strlen(owner_token),0)!=(ssize_t)strlen(owner_token))) {close(owner_fd);return 73;}
        fprintf(stderr, "{\"event\":\"supervisor_owner_acquired\"}\n");
    }
    if (terminal_output) {
        if (openpty(&options.output_master, &options.output_slave, NULL, NULL, NULL) < 0) { perror("DroidAlly output terminal"); return 71; }
        struct termios settings;
        if (tcgetattr(options.output_slave, &settings) < 0) return 71;
        cfmakeraw(&settings);
        if (tcsetattr(options.output_slave, TCSANOW, &settings) < 0
                || fcntl(options.output_master, F_SETFD, FD_CLOEXEC) < 0
                || fcntl(options.output_slave, F_SETFD, FD_CLOEXEC) < 0
                || fcntl(options.output_master, F_SETFL, O_NONBLOCK) < 0) return 71;
    }
    int result;
    if (alias_fd >= 0 && !stopping && getppid() == parent) result = run_guarded_session(&options);
    else result = run_session(&options, parent, -1);
    if (owner_fd >= 0) close(owner_fd);
    if (alias_fd >= 0) close(alias_fd);
    return result;
}
