#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
STORE="${RBOX_STORE:-${SKILL_DIR}/containers.local.json}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: rbox.sh <command> [args...]

Commands:
  list                                     List registered direct-SSH containers
  check [alias]                            Verify container isolation (/.dockerenv), env, docker, disk
  exec [alias] -- <cmd...>                 Run command in container (auto-cd to remote_root)
  sync [alias] [--dry-run] [--full]        Sync local changes (or full tree) into container via rsync
  run-bg [alias] <job-name> -- <cmd...>    Start detached nohup job in container (.agent_runs/<job>.*)
  status [alias] <job-name>                Check PID status of a background job
  logs [alias] <job-name> [lines]          Tail log output of a background job (default 80 lines)
  pull [alias] <remote-rel> [local-dest]   Pull a file or directory from container remote_root to local

When [alias] is omitted, rbox.sh matches the current working directory against local_root.
EOF
}

require_store() {
  [[ -f "${STORE}" ]] || die "Container store not found: ${STORE}"
}

# Resolve target entry as tab-separated fields:
# alias, ssh_alias, port, key_path, local_root, remote_root, container_name
resolve_target() {
  local req_alias="${1:-}"
  require_store
  python3 - "${STORE}" "${req_alias}" "${PWD}" <<'PY'
import json, os, sys

store_path, req_alias, cwd = sys.argv[1], sys.argv[2], os.path.realpath(sys.argv[3])
data = json.load(open(store_path, encoding="utf-8"))
entries = data.get("containers", [])

def emit(e):
    fields = [
        e.get("alias", ""),
        e.get("ssh_alias") or e.get("alias", ""),
        str(e.get("port", "")),
        os.path.expanduser(e.get("key_path", "")),
        e.get("local_root", ""),
        e.get("remote_root", ""),
        e.get("container_name", ""),
    ]
    print("\t".join(fields))

if req_alias:
    for e in entries:
        if e.get("alias") == req_alias or e.get("ssh_alias") == req_alias:
            emit(e)
            sys.exit(0)
    sys.exit(2)

# Auto-match longest local_root prefix of cwd
matches = []
for e in entries:
    lr = e.get("local_root", "")
    if not lr:
        continue
    lr_real = os.path.realpath(os.path.expanduser(lr))
    if cwd == lr_real or cwd.startswith(lr_real + os.sep):
        matches.append((len(lr_real), e))

if matches:
    matches.sort(key=lambda x: x[0], reverse=True)
    emit(matches[0][1])
    sys.exit(0)

sys.exit(3)
PY
}

alias_exists() {
  local candidate="${1:-}"
  [[ -n "${candidate}" ]] || return 1
  resolve_target "${candidate}" >/dev/null 2>&1
}

load_target() {
  local req_alias="${1:-}"
  local line
  if ! line="$(resolve_target "${req_alias}")"; then
    if [[ -n "${req_alias}" ]]; then
      die "Unknown container alias '${req_alias}'. Run 'rbox.sh list' to see available targets."
    else
      die "Could not auto-match current directory (${PWD}) to a container in ${STORE}. Specify an alias explicitly."
    fi
  fi
  IFS=$'\t' read -r TARGET_ALIAS TARGET_SSH TARGET_PORT TARGET_KEY TARGET_LOCAL_ROOT TARGET_REMOTE_ROOT TARGET_CONTAINER <<< "${line}"

  # Hard guardrails against ever hitting a bare host
  [[ -n "${TARGET_PORT}" && "${TARGET_PORT}" != "22" ]] || die "Refused: container target '${TARGET_ALIAS}' must use a non-22 mapped port (got '${TARGET_PORT}')."
  [[ -n "${TARGET_KEY}" && -f "${TARGET_KEY}" ]] || die "Refused: dedicated container key missing for '${TARGET_ALIAS}': '${TARGET_KEY}'."
}

ssh_base_opts() {
  local escaped_key
  printf -v escaped_key '%q' "${TARGET_KEY}"
  printf '%s' "-i ${escaped_key} -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15"
}

ssh_cmd() {
  ssh -i "${TARGET_KEY}" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 "${TARGET_SSH}" "$@"
}

assert_in_container() {
  ssh_cmd '[[ -f /.dockerenv ]] || { echo "FATAL: /.dockerenv missing — refused to operate on bare host!" >&2; exit 99; }'
}

cmd_list() {
  require_store
  python3 - "${STORE}" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
rows = data.get("containers", [])
if not rows:
    print("(no containers registered)")
    sys.exit(0)
print(f"{'ALIAS':<20} {'TARGET':<24} {'CONTAINER':<16} {'LOCAL_ROOT'} -> {'REMOTE_ROOT'}")
for e in rows:
    target = f"{e.get('user','root')}@{e.get('host','')}:{e.get('port','')}"
    print(f"{e.get('alias',''):<20} {target:<24} {e.get('container_name',''):<16} {e.get('local_root','')} -> {e.get('remote_root','')}")
PY
}

cmd_check() {
  local req_alias="${1:-}"
  load_target "${req_alias}"
  echo "Target: ${TARGET_ALIAS} (ssh=${TARGET_SSH}, container=${TARGET_CONTAINER})"
  ssh_cmd "bash -s" <<EOF
set -euo pipefail
if [[ ! -f /.dockerenv ]]; then
  echo "FATAL: /.dockerenv missing — SSH landed on a bare host, not a container!" >&2
  exit 99
fi
echo "IN_CONTAINER=YES"
echo "HOSTNAME=\$(hostname) USER=\$(whoami)"
echo "REMOTE_ROOT=${TARGET_REMOTE_ROOT} (\$(test -d '${TARGET_REMOTE_ROOT}' && echo OK || echo MISSING))"
echo "PATH=\${PATH}"
echo "CUDA_VISIBLE_DEVICES=\${CUDA_VISIBLE_DEVICES-<unset>}"
echo "PLATFORM=\${PLATFORM:-<unset>}"
if [[ -n "\${VIRTUAL_ENV:-}" ]]; then echo "VIRTUAL_ENV=\${VIRTUAL_ENV}"; fi
if [[ -n "\${CONDA_PREFIX:-}" ]]; then echo "CONDA_PREFIX=\${CONDA_PREFIX}"; fi
if [[ -n "\${DOCKER_HOST:-}" ]]; then echo "DOCKER_HOST=\${DOCKER_HOST}"; fi
if command -v docker >/dev/null 2>&1; then
  docker info --format 'INNER_DOCKER={{.ServerVersion}} ROOT={{.DockerRootDir}} CPUS={{.NCPU}}'
  running=\$(docker ps -q | wc -l | tr -d ' ')
  echo "INNER_RUNNING_CONTAINERS=\${running}"
fi
df -h '${TARGET_REMOTE_ROOT}' 2>/dev/null | tail -n 1 | awk '{print "DISK_FREE=" \$4 " (USED=" \$5 ")"}'
EOF
}

cmd_exec() {
  local req_alias=""
  if [[ $# -gt 0 && "$1" != "--" ]]; then
    if alias_exists "$1"; then
      req_alias="$1"
      shift
    fi
  fi
  if [[ $# -gt 0 && "$1" == "--" ]]; then
    shift
  fi
  [[ $# -gt 0 ]] || die "Usage: rbox.sh exec [alias] -- <command...>"
  load_target "${req_alias}"

  local remote_cmd=""
  if [[ $# -eq 1 ]]; then
    remote_cmd="$1"
  else
    printf -v remote_cmd '%q ' "$@"
  fi
  ssh_cmd "[[ -f /.dockerenv ]] || { echo 'FATAL: refused to run on bare host!' >&2; exit 99; }; cd $(printf '%q' "${TARGET_REMOTE_ROOT}") && ${remote_cmd}"
}

cmd_sync() {
  local req_alias=""
  local dry_run=0
  local full=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) dry_run=1; shift ;;
      --full) full=1; shift ;;
      -*) die "Unknown sync flag: $1" ;;
      *)
        if [[ -z "${req_alias}" ]]; then
          req_alias="$1"
          shift
        else
          die "Unexpected argument: $1"
        fi
        ;;
    esac
  done
  load_target "${req_alias}"
  [[ -d "${TARGET_LOCAL_ROOT}" ]] || die "Local root not found: ${TARGET_LOCAL_ROOT}"
  assert_in_container

  local rsync_opts=(-rlptz -e "ssh $(ssh_base_opts)")
  if [[ "${dry_run}" -eq 1 ]]; then
    rsync_opts+=(--dry-run --itemize-changes)
  fi

  local common_excludes=(
    --include='.env.example'
    --include='eval/.env.example'
    --exclude='.git/'
    --exclude='.venv/'
    --exclude='.DS_Store'
    --exclude='__pycache__/'
    --exclude='*.pyc'
    --exclude='jobs/'
    --exclude='trials/'
    --exclude='.agent_runs/'
    --exclude='.env'
    --exclude='.env.*'
    --exclude='eval/.env'
    --exclude='eval/.env.*'
  )

  if [[ "${full}" -eq 1 ]] || ! git -C "${TARGET_LOCAL_ROOT}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ssh_cmd "mkdir -p $(printf '%q' "${TARGET_REMOTE_ROOT}")"
    rsync "${rsync_opts[@]}" "${common_excludes[@]}" \
      "${TARGET_LOCAL_ROOT}/" "${TARGET_SSH}:${TARGET_REMOTE_ROOT}/"
    echo "Full sync complete (${TARGET_LOCAL_ROOT} -> ${TARGET_SSH}:${TARGET_REMOTE_ROOT})."
    return 0
  fi

  local tmp_list
  tmp_list="$(mktemp)"
  trap 'rm -f "${tmp_list}"' RETURN

  python3 - "${TARGET_LOCAL_ROOT}" "${tmp_list}" <<'PY'
import os, subprocess, sys

repo, out_path = sys.argv[1], sys.argv[2]
raw = subprocess.check_output(
    ["git", "-C", repo, "status", "--porcelain", "-z", "--untracked-files=all"],
)
skip_prefixes = (".venv/", "jobs/", "trials/", ".agent_runs/", ".git/")
skip_names = {".DS_Store", ".env"}

files = []
items = raw.split(b"\0")
i = 0
while i < len(items):
    entry = items[i]
    i += 1
    if not entry:
        continue
    status = entry[:2].decode("utf-8", "replace")
    path = entry[3:].decode("utf-8", "replace")
    if status[0] in ("R", "C"):
        # porcelain -z outputs new path then old path
        i += 1
    if "D" in status:
        continue
    if any(path.startswith(p) for p in skip_prefixes):
        continue
    base = os.path.basename(path)
    if base in skip_names or (base.startswith(".env.") and base != ".env.example"):
        continue
    if "__pycache__" in path.split("/") or path.endswith(".pyc"):
        continue
    full_path = os.path.join(repo, path)
    if os.path.isfile(full_path) or os.path.islink(full_path):
        files.append(path)

with open(out_path, "w", encoding="utf-8") as fh:
    for f in sorted(set(files)):
        fh.write(f + "\n")
print(f"Changed files to sync: {len(set(files))}")
PY

  if [[ ! -s "${tmp_list}" ]]; then
    echo "No local changed files to sync."
    return 0
  fi

  ssh_cmd "[[ -f /.dockerenv ]] || { echo 'FATAL: refused to run on bare host!' >&2; exit 99; }; mkdir -p $(printf '%q' "${TARGET_REMOTE_ROOT}")"
  rsync "${rsync_opts[@]}" --files-from="${tmp_list}" \
    "${TARGET_LOCAL_ROOT}/" "${TARGET_SSH}:${TARGET_REMOTE_ROOT}/"
  echo "Incremental sync complete (-> ${TARGET_SSH}:${TARGET_REMOTE_ROOT})."
}

cmd_run_bg() {
  local req_alias=""
  if [[ $# -gt 1 ]] && alias_exists "$1"; then
    req_alias="$1"
    shift
  fi
  [[ $# -ge 2 ]] || die "Usage: rbox.sh run-bg [alias] <job-name> -- <command...>"
  local job_name="$1"
  shift
  if [[ "$1" == "--" ]]; then
    shift
  fi
  [[ $# -gt 0 ]] || die "Usage: rbox.sh run-bg [alias] <job-name> -- <command...>"
  [[ "${job_name}" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Invalid job name: ${job_name}"
  load_target "${req_alias}"

  local remote_cmd=""
  if [[ $# -eq 1 ]]; then
    remote_cmd="$1"
  else
    printf -v remote_cmd '%q ' "$@"
  fi

  ssh_cmd "bash -s -- $(printf '%q' "${TARGET_REMOTE_ROOT}") $(printf '%q' "${job_name}") $(printf '%q' "${remote_cmd}")" <<'EOF'
set -euo pipefail
[[ -f /.dockerenv ]] || { echo "FATAL: refused to run on bare host!" >&2; exit 99; }
REMOTE_ROOT="$1"
JOB_NAME="$2"
REMOTE_CMD="$3"
cd "${REMOTE_ROOT}"
mkdir -p .agent_runs
LOG=".agent_runs/${JOB_NAME}.log"
PIDFILE=".agent_runs/${JOB_NAME}.pid"
: > "${LOG}"
nohup bash -lc 'cd "$1" && eval "$2"' _ "${REMOTE_ROOT}" "${REMOTE_CMD}" >"${LOG}" 2>&1 </dev/null &
PID=$!
echo "${PID}" > "${PIDFILE}"
echo "STARTED job=${JOB_NAME} pid=${PID} log=${REMOTE_ROOT}/${LOG}"
EOF
}

cmd_status() {
  local req_alias=""
  if [[ $# -eq 2 ]]; then
    req_alias="$1"
    shift
  fi
  [[ $# -eq 1 ]] || die "Usage: rbox.sh status [alias] <job-name>"
  local job_name="$1"
  load_target "${req_alias}"
  ssh_cmd "bash -s -- $(printf '%q' "${TARGET_REMOTE_ROOT}") $(printf '%q' "${job_name}")" <<'EOF'
set -euo pipefail
[[ -f /.dockerenv ]] || { echo "FATAL: refused to run on bare host!" >&2; exit 99; }
REMOTE_ROOT="$1"
JOB_NAME="$2"
cd "${REMOTE_ROOT}"
PIDFILE=".agent_runs/${JOB_NAME}.pid"
[[ -f "${PIDFILE}" ]] || { echo "No PID file for job ${JOB_NAME}"; exit 1; }
PID="$(cat "${PIDFILE}")"
if ps -fp "${PID}" >/dev/null 2>&1; then
  echo "STATE=RUNNING PID=${PID}"
  ps -fp "${PID}"
else
  echo "STATE=EXITED PID=${PID}"
fi
EOF
}

cmd_logs() {
  local req_alias=""
  if [[ $# -ge 2 ]] && alias_exists "$1"; then
    req_alias="$1"
    shift
  fi
  [[ $# -ge 1 ]] || die "Usage: rbox.sh logs [alias] <job-name> [lines]"
  local job_name="$1"
  local lines="${2:-80}"
  load_target "${req_alias}"
  ssh_cmd "[[ -f /.dockerenv ]] || { echo 'FATAL: refused to read logs on bare host!' >&2; exit 99; }; tail -n $(printf '%q' "${lines}") $(printf '%q' "${TARGET_REMOTE_ROOT}/.agent_runs/${job_name}.log")"
}

cmd_pull() {
  local req_alias=""
  if [[ $# -ge 2 ]] && alias_exists "$1"; then
    req_alias="$1"
    shift
  fi
  [[ $# -ge 1 ]] || die "Usage: rbox.sh pull [alias] <remote-rel-path> [local-dest]"
  local rel_path="$1"
  load_target "${req_alias}"
  assert_in_container
  local local_dest="${2:-${TARGET_LOCAL_ROOT}/${rel_path}}"
  mkdir -p "$(dirname "${local_dest}")"
  rsync -rlptz -e "ssh $(ssh_base_opts)" \
    "${TARGET_SSH}:${TARGET_REMOTE_ROOT}/${rel_path}" "${local_dest}"
  echo "Pulled ${TARGET_SSH}:${TARGET_REMOTE_ROOT}/${rel_path} -> ${local_dest}"
}

cmd="${1:-}"
[[ -n "${cmd}" ]] || { usage; exit 1; }
shift

case "${cmd}" in
  list) cmd_list "$@" ;;
  check) cmd_check "$@" ;;
  exec) cmd_exec "$@" ;;
  sync) cmd_sync "$@" ;;
  run-bg) cmd_run_bg "$@" ;;
  status) cmd_status "$@" ;;
  logs) cmd_logs "$@" ;;
  pull) cmd_pull "$@" ;;
  -h|--help|help) usage ;;
  *) die "Unknown command: ${cmd}. Run 'rbox.sh --help' for usage." ;;
esac
