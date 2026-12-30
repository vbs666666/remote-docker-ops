#!/bin/sh
set -eu

CHECK=0
case "${1:-}" in
  --check) CHECK=1 ;;
  '') ;;
  *) printf 'Usage: %s [--check]\n' "$0" >&2; exit 2 ;;
esac

SCRIPT="$0"
while [ -L "$SCRIPT" ]; do
  dir=$(CDPATH= cd -- "$(dirname -- "$SCRIPT")" && pwd)
  target=$(readlink "$SCRIPT")
  case "$target" in /*) SCRIPT="$target" ;; *) SCRIPT="$dir/$target" ;; esac
done
SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$SCRIPT")" && pwd -P)
STAMP="${XDG_CACHE_HOME:-$HOME/.cache}/remote-docker-ops.check"
INTERVAL=21600

if [ "$CHECK" -eq 1 ]; then
  case "${REMOTE_DOCKER_OPS_AUTO_UPDATE:-}" in
    0|false|off|FALSE|OFF) exit 0 ;;
  esac
  mkdir -p "$(dirname -- "$STAMP")" 2>/dev/null || exit 0
  now=$(date +%s)
  last=$(cat "$STAMP" 2>/dev/null || echo 0)
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $((now - last)) -ge "$INTERVAL" ] || exit 0
  printf '%s\n' "$now" > "$STAMP" 2>/dev/null || exit 0
fi

REPO=$(git -C "$SELF_DIR" rev-parse --show-toplevel 2>/dev/null) || exit 0
branch=$(git -C "$REPO" symbolic-ref --quiet --short HEAD 2>/dev/null) || exit 0
if [ -n "$(git -C "$REPO" status --porcelain -uno 2>/dev/null)" ]; then
  [ "$CHECK" -eq 1 ] || printf 'skip: uncommitted local changes\n'
  exit 0
fi

export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=4}"
if [ "$CHECK" -eq 1 ]; then
  git -C "$REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=4 pull --no-rebase --ff-only --quiet origin "$branch" >/dev/null 2>&1 || true
else
  git -C "$REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 pull --no-rebase --ff-only origin "$branch"
  mkdir -p "$(dirname -- "$STAMP")" 2>/dev/null || true
  date +%s > "$STAMP" 2>/dev/null || true
fi
