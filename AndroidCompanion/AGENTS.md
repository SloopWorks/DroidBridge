# Android companion build and distribution

Repository-wide instructions in `../AGENTS.md` and the as-built boundary in
`../ARCHITECTURE.md` apply. `development` is a separate `.dev` package; it must
not replace the installed release package or start its loopback service beside
another companion service on the same Android user.

Shipyard Deploy configuration uses the DroidAlly project and development app
ID. On 2026-11-30, the development server refused project creation because the
saved publisher token lacks admin access. See
`../docs/companion/SLOOPWORKS_INTEGRATION.md` for the verified APK and server
results. Keep the main-channel ceiling at NOTIFY.

<!-- shipyard-deploy:begin -->
## Shipyard Deploy

Configured target for `com.sloopworks.droidally.dev` (Gradle variant `development`) in project `droidally`.
Read `.shipyard-deploy.yaml` for routing. These files do not confirm registration,
publication, device enrollment or installation. Confirm the matching project,
package and channel in a verified registration receipt before publishing.

Which channel a build goes to is decided by the current git branch
(`{branch_slug}` is the branch lowercased, non-alphanumerics collapsed to
`-`, truncated to 40 characters — so two similar branch names can land on
one channel and overwrite each other):

- branch `main` → `main`
- any other branch → `dev-{branch_slug}`

### The commands an agent may run

```sh
shipyard-deploy doctor --json                 # is the environment usable at all
shipyard-deploy status --json                 # what is published, where, from which branch
shipyard-deploy channels list --json          # where this branch would publish
shipyard-deploy publish <apk> --dry-run       # resolve the plan without uploading
shipyard-deploy publish <apk>                 # only with explicit approval for this publish
```

That is the whole list. `login`, `logout`, `rollback`, `enroll-code`,
`devices`, `channels create` and `resume` belong to a human.

Build the APK first with `./gradlew :app:assembleDevelopment`.
Use `--json` and read the result. A successful plan does not upload a build.

### Do not

- Do not publish a build you did not just build from the current working tree.
- Do not pass `--project` or `--channel` to work around a failure; they
  override this file, and the failure is usually the honest answer.
- Do not choose a control plane. This file's `server:` is a hint, not a
  decision: the CLI takes the server from `--server`, then
  `SHIPYARD_DEPLOY_SERVER`, then one you have logged in to. If it refuses
  with `server_untrusted` (exit 21), stop and report both hostnames rather
  than passing `--trust-config-server`.
- Do not publish from a dirty working tree without saying so in the release notes;
  provenance records `dirty: true` and reviewers will see it.
- Do not touch the release variant. Shipyard refuses it by design: it distributes
  development builds only.
- Do not add or edit credentials. `shipyard-deploy doctor` says whether the
  environment is usable; if it is not, stop and report that.
<!-- shipyard-deploy:end -->
