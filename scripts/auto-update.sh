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
if [ -n "$(git -C "$REPO" status --porcelain -uno 2>/dev/null)" ]; then
  [ "$CHECK" -eq 1 ] || printf 'skip: uncommitted local changes\n'
  exit 0
fi

# Resolve GitHub owner/repo from origin remote (or REMOTE_DOCKER_OPS_REPO override)
GH_REPO="${REMOTE_DOCKER_OPS_REPO:-}"
if [ -z "$GH_REPO" ]; then
  origin_url=$(git -C "$REPO" remote get-url origin 2>/dev/null || true)
  GH_REPO=$(printf '%s\n' "$origin_url" | sed -nE 's#.*github\.com[:/]([^/]+/[^/.]+)(\.git)?$#\1#p')
fi
[ -n "$GH_REPO" ] || exit 0

command -v curl >/dev/null 2>&1 || exit 0
API_URL="https://api.github.com/repos/${GH_REPO}/releases/latest"
MAX_TIME=10
[ "$CHECK" -eq 1 ] && MAX_TIME=5

release_json=$(curl -fsSL --connect-timeout 4 --max-time "$MAX_TIME" \
  -H "Accept: application/vnd.github+json" "$API_URL" 2>/dev/null) || {
  [ "$CHECK" -eq 1 ] || printf 'skip: unable to query latest release from %s\n' "$GH_REPO" >&2
  exit 0
}

latest_tag=$(printf '%s\n' "$release_json" | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)
[ -n "$latest_tag" ] || exit 0

current_tag=$(git -C "$REPO" describe --tags --exact-match HEAD 2>/dev/null || true)
if [ "$current_tag" = "$latest_tag" ]; then
  if [ "$CHECK" -eq 0 ]; then
    printf 'Already up to date (%s).\n' "$latest_tag"
    mkdir -p "$(dirname -- "$STAMP")" 2>/dev/null || true
    date +%s > "$STAMP" 2>/dev/null || true
  fi
  exit 0
fi

export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -o BatchMode=yes -o ConnectTimeout=4}"
if ! git -C "$REPO" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime="$MAX_TIME" \
  fetch --quiet origin "refs/tags/${latest_tag}:refs/tags/${latest_tag}" >/dev/null 2>&1; then
  [ "$CHECK" -eq 1 ] || printf 'skip: failed to fetch tag %s\n' "$latest_tag" >&2
  exit 0
fi

# If HEAD is already at or ahead of the latest release commit (e.g. local dev), never downgrade
if git -C "$REPO" merge-base --is-ancestor "${latest_tag}^{commit}" HEAD 2>/dev/null; then
  if [ "$CHECK" -eq 0 ]; then
    printf 'Already at or ahead of latest release (%s).\n' "$latest_tag"
    mkdir -p "$(dirname -- "$STAMP")" 2>/dev/null || true
    date +%s > "$STAMP" 2>/dev/null || true
  fi
  exit 0
fi

branch=$(git -C "$REPO" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
if [ -n "$branch" ]; then
  # Fast-forward current branch to the release commit only if ancestor
  if git -C "$REPO" merge-base --is-ancestor HEAD "${latest_tag}^{commit}" 2>/dev/null; then
    git -C "$REPO" merge --ff-only --quiet "${latest_tag}^{commit}" >/dev/null 2>&1 || exit 0
  else
    [ "$CHECK" -eq 1 ] || printf 'skip: branch %s diverged from %s\n' "$branch" "$latest_tag"
    exit 0
  fi
else
  git -C "$REPO" checkout --quiet "${latest_tag}" >/dev/null 2>&1 || exit 0
fi

if [ "$CHECK" -eq 0 ]; then
  printf 'Updated to release %s.\n' "$latest_tag"
  mkdir -p "$(dirname -- "$STAMP")" 2>/dev/null || true
  date +%s > "$STAMP" 2>/dev/null || true
fi
