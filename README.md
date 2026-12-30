# remote-docker-ops

An agent skill for operating remote development and evaluation environments via **direct container SSH**, with zero physical host shell access.

## Why

When an AI agent connects to a remote server by SSHing into the physical host and running `docker exec`, the agent retains full host shell access. `remote-docker-ops` enforces direct SSH into the container itself:

- Dedicated per-container SSH key (`-i <key_path> -o IdentitiesOnly=yes -o BatchMode=yes`)
- Hard local refusal of port `22` targets
- Remote `/.dockerenv` check before `check`, `exec`, `sync`, `run-bg`, `status`, `logs`, and `pull`
- Automatic `cd <remote_root>` for non-interactive commands and incremental `rsync` for git-changed files

## Structure

- `SKILL.md` — Agent instructions and non-negotiable isolation rules
- `scripts/rbox.sh` — CLI wrapper (`list`, `check`, `exec`, `sync`, `run-bg`, `status`, `logs`, `pull`)
- `scripts/auto-update.sh` — Checks the latest GitHub Release and fast-forwards to its tag (`--check` throttled to once every 6 hours; set `REMOTE_DOCKER_OPS_AUTO_UPDATE=0` to disable)
- `containers.example.json` — Example container registry template
- `references/migrate-dind-to-ssh.md` — Hardened guide for humans migrating an existing DinD container to direct SSH

## Quick Setup

1. Clone this repository into your global skills directory (for example `~/.agents/skills/remote-docker-ops`) and symlink it into your agent's skill directory if needed.
2. Copy `containers.example.json` to `containers.local.json` (`chmod 600`) and fill in your container's SSH alias, non-22 port, dedicated container key path, and local/remote paths.
3. Verify connectivity and isolation:

```bash
~/.agents/skills/remote-docker-ops/scripts/rbox.sh check
```

> `containers.local.json` is ignored by `.gitignore` and must never be committed.
