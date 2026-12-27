#!/usr/bin/env python3
"""SloopWorks offline installation check. Python 3.11+, standard library only.

The reviewed lock is the baseline. This checks content integrity, not signer
identity or the success of any build, review, client launch or deployment.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import sys
import tomllib

START = "<!-- sloopworks:factory-roles:start -->"
END = "<!-- sloopworks:factory-roles:end -->"
LOCK = ".agents/pack.lock.json"
PROFILE = ".agents/profile.yml"
NAME = r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*"
ROLE_ROOTS = ((".agents/roles", ".md"), (".claude/agents", ".md"),
              (".codex/agents", ".toml"), (".grok/agents", ".md"))
PATHS = re.compile(
    rf"(?:\.agents/(?:roles/{NAME}\.md|skills/{NAME}/(?:SKILL\.md|agents/openai\.yaml)|PACK_VERSION|check_pack\.py)"
    rf"|\.claude/(?:agents/{NAME}\.md|skills/{NAME})|\.codex/agents/{NAME}\.toml)"
)


def require(ok, message):
    if not ok:
        raise ValueError(message)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def canonical(data):
    return json.dumps(data, ensure_ascii=False, sort_keys=True, indent=2) + "\n"


def safe(root, rel):
    """No traversal or symlink ancestors. Only the expected skill alias may be a link."""
    parts = PurePosixPath(rel).parts
    require(bool(parts) and not rel.startswith("/") and ".." not in parts
            and str(PurePosixPath(rel)) == rel, f"unsafe path {rel}")
    path = root
    for part in parts[:-1]:
        path = path / part
        require(not path.is_symlink(), f"unsafe ancestor of {rel}")
    path = path / parts[-1]
    if path.is_symlink():
        require(re.fullmatch(rf"\.claude/skills/{NAME}", rel)
                and os.readlink(path) == "../../.agents/skills/" + path.name,
                f"unexpected symlink {rel}")
    return path


def fingerprint(path):
    if path.is_symlink():
        return sha(b"link\0" + os.fsencode(os.readlink(path)))
    return sha(path.read_bytes()) if path.is_file() else None


def section(text):
    if START not in text and END not in text:
        return ""
    require(text.count(START) == text.count(END) == 1 and text.index(END) > text.index(START),
            "invalid routing markers in AGENTS.md")
    return text[text.index(START):text.index(END) + len(END)]


def file_set(roles, skills):
    files = {".agents/PACK_VERSION", ".agents/check_pack.py"}
    for role, supported in roles.items():
        require(re.fullmatch(NAME, role) and isinstance(supported, list) and supported
                and set(supported) <= {"claude", "codex", "grok"}, "invalid role selection")
        files.add(f".agents/roles/{role}.md")
        if "codex" in supported:
            files.add(f".codex/agents/{role}.toml")
        if set(supported) & {"claude", "grok"}:
            files.add(f".claude/agents/{role}.md")
    for skill in skills:
        require(re.fullmatch(NAME, skill), "invalid skill")
        files.update([f".agents/skills/{skill}/SKILL.md",
                      f".agents/skills/{skill}/agents/openai.yaml", f".claude/skills/{skill}"])
    return files


def read_lock(root):
    f = safe(root, LOCK)
    require(f.is_file(), f"missing {LOCK}")
    data = json.loads(f.read_text())
    require(data["schema"] == 1 and f.read_text() == canonical(data), "invalid lock encoding")
    require(data["digest"] == sha(canonical({k: v for k, v in data.items()
                                            if k != "digest"}).encode()), "lock digest mismatch")
    expected = file_set(data["roles"], data["skills"])
    require(set(data["files"]) == expected and all(PATHS.fullmatch(k) for k in expected),
            "inconsistent file set")
    return data


def validate(root):
    lock = read_lock(root)
    for name, digest in lock["files"].items():
        path = safe(root, name)
        actual = fingerprint(path)
        require(actual and "sha256:" + actual == digest, f"missing or modified {name}")
        if name.endswith(".toml"):
            require(tomllib.loads(path.read_text())["name"] == path.stem.replace("-", "_"),
                    f"wrong Codex alias in {name}")
    block = section(safe(root, "AGENTS.md").read_text())
    require(block and sha(block.encode()) == lock["routing"], "AGENTS.md routing drift")
    require(fingerprint(safe(root, PROFILE)) == lock["profile"], "profile changed, recheck from the hub")
    reviewed = set(lock["roles"])
    for name in lock["required"]:
        require(name in reviewed, f"missing gate owner {name}")
    for folder, ext in ROLE_ROOTS:
        directory = safe(root, folder)
        for path in directory.glob("*" + ext):
            if path.relative_to(root).as_posix() in lock["files"]:
                continue
            text = safe(root, path.relative_to(root).as_posix()).read_text()
            require("generated from factory/agents/roles/" not in text
                    and folder != ".agents/roles", f"orphaned role {path.name}")
            if ext == ".toml":
                alias = tomllib.loads(text)["name"]
            else:
                match = re.search(r"^name:\s*['\"]?([\w-]+)", text, re.M)
                alias = match.group(1) if match else path.stem
            require(all(k.lower().replace("_", "-") not in reviewed for k in [alias, path.stem]),
                    f"local alias collision {path.name}")
    return lock


if __name__ == "__main__":
    try:
        lock = validate(Path(__file__).resolve().parents[1])
        print(f"Pack {lock['version']} checked. {len(lock['roles'])} roles, "
              f"{len(lock['skills'])} skills. {lock['digest'][:12]}")
    except (ValueError, TypeError, KeyError, OSError) as err:
        print(f"Pack check failed. {err}", file=sys.stderr)
        raise SystemExit(1)
