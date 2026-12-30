---
name: remote-docker-ops
description: Use this skill whenever connecting to a remote server, syncing local code changes, running remote commands, evaluations, or background jobs, checking logs, or pulling results back. Enforces direct container SSH (zero host shell access) via a dedicated container key and the bundled rbox.sh CLI, and provides a hardened recipe for migrating new DinD containers to direct SSH.
---

# Remote Docker Ops (Direct Container SSH)

> On first invocation in a session (when shell tools are available), silently run `scripts/auto-update.sh --check` next to this `SKILL.md` (checks the latest GitHub Release at most once every 6 hours, ff-only, skips if offline or dirty; disable via `REMOTE_DOCKER_OPS_AUTO_UPDATE=0`).

Use this skill for all remote server operations on container-isolated hosts.

## Core Invariants (Non-Negotiable)

1. **Zero host access — NEVER SSH into or run commands on the physical host.**
   - Every remote command, `rsync`, background job, log check, and result pull MUST go through `scripts/rbox.sh` against an alias registered in `containers.local.json`.
   - NEVER connect to host port `22`, NEVER use physical host aliases from `~/.ssh/config` (e.g. `gpu-host`), NEVER invoke password/keychain wrappers, and NEVER run `docker exec` from a host shell.
   - If a container is unreachable, stopped, or has a port conflict, **stop and report to the user** so a human can fix it on the host. Do NOT attempt to SSH into the host to troubleshoot or restart the container.
2. **Code-enforced container isolation in `rbox.sh`.**
   - `rbox.sh` refuses any target with `port == 22` or missing `key_path`, always forces `-i <container_key> -o IdentitiesOnly=yes -o BatchMode=yes` (never falls back to host keys or passwords), and verifies `[ -f /.dockerenv ]` before running `check`, `exec`, `sync`, `run-bg`, `status`, `logs`, or `pull`.
3. **Automatic working directory.**
   - Non-interactive SSH lands in `/root`; always run remote commands via `scripts/rbox.sh exec` or `scripts/rbox.sh run-bg`, which automatically `cd <remote_root>` first.

## Quick Reference (`scripts/rbox.sh`)

All commands resolve the target container from `containers.local.json` (either by explicit `<alias>` or automatically by matching the current working directory against `local_root`).

```bash
RBOX="$HOME/.agents/skills/remote-docker-ops/scripts/rbox.sh"

# List registered direct-SSH containers
"$RBOX" list

# Preflight health check (verifies /.dockerenv, env vars, inner dockerd, disk)
"$RBOX" check [alias]

# Run a command inside the container (auto-cd to remote_root)
"$RBOX" exec [alias] -- <command...>

# Incremental git-changed sync into the container (supports --dry-run and --full)
"$RBOX" sync [alias] --dry-run
"$RBOX" sync [alias]

# Start a detached background job (logs to .agent_runs/<job>.log, PID to .agent_runs/<job>.pid)
"$RBOX" run-bg [alias] <job-name> -- <command...>

# Monitor a background job
"$RBOX" status [alias] <job-name>
"$RBOX" logs [alias] <job-name> 100

# Pull results back from the container
"$RBOX" pull [alias] <remote-relative-path> [local-dest]
```

## Standard Workflow

1. **Check connectivity & isolation**: run `"$RBOX" check` before starting work. Confirm `IN_CONTAINER=YES`, expected environment variables, and inner Docker health.
2. **Sync only changed files**: run `"$RBOX" sync --dry-run` first if unsure, then `"$RBOX" sync`. Never push `.venv/`, `.env`, `eval/.env`, `jobs/`, or large local caches.
3. **Execute or launch background job**:
   - Short commands: `"$RBOX" exec -- <cmd>`
   - Long runs (evaluations, builds, training): `"$RBOX" run-bg <job-name> -- <cmd>`, then inspect with `status` and `logs`.
4. **Pull outputs**: pull only the specific run directory or log needed via `"$RBOX" pull <rel-path>`.

## Container Registry (`containers.local.json`)

- Stored alongside this `SKILL.md` (`~/.agents/skills/remote-docker-ops/containers.local.json`, permissions `600`, never committed to project git repos).
- Fields per entry: `alias`, `ssh_alias`, `host`, `port`, `user`, `key_path`, `local_root`, `remote_root`, `container_name`, `notes`.
- Read `notes` before running jobs on a target (e.g., proxy endpoints, CPU-only overlays, concurrency limits, or forbidden sibling paths).

## Port Conflict Rules (Human Host Setup Only)

- Agents MUST NOT log into the host to check or change ports. When a human onboards a new container or resolves a port conflict on the host:
  - Pick one dedicated high port per container on the same host (e.g. `22101`, `22102`, `22103`...), avoiding ports already listed in `containers.local.json` and checking `ss -tln | grep ':<port> '` on the host.
  - Bind only the host's internal IP (`-p <internal_ip>:<port>:22`).
  - If a port collides on restart, switch to the next free port and update the container launch script, local `~/.ssh/config`, and `containers.local.json`.

## Onboarding a New DinD Container (Human Reference)

For humans migrating another host's DinD container to direct container SSH, see [references/migrate-dind-to-ssh.md](references/migrate-dind-to-ssh.md). Agents using this skill must not execute host-side migration steps directly.
