#!/usr/bin/env bash
# Single entry point for this environment's commands: ./project.sh <group> <command> [args...]
set -euo pipefail

root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
commands_dir="$root/commands"
name_re='^[a-z0-9][a-z0-9-]*$'

usage() {
  # colors only for a person at a terminal: agents and pipes get plain text
  local b="" d="" c="" y="" r=""
  if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
    b=$'\e[1m' d=$'\e[2m' c=$'\e[36m' y=$'\e[33m' r=$'\e[0m'
  fi
  echo "${b}usage:${r} ./project.sh [-w <worktree>] <group> <command> [args...]"
  echo
  echo "  ${y}-w <worktree>${r}  worktrees/<worktree>/ for commands that work on one; default — the worktree"
  echo "                 the current directory is in; PROJECT_WORKTREE=<worktree> does the same"
  echo
  echo "${b}commands${r} ${d}(call form: add --help; when to use which: COMMANDS.md)${r}"
  local file rel name pad
  for file in "$commands_dir"/* "$commands_dir"/*/*; do
    [[ -f $file && -x $file ]] || continue
    rel="${file#"$commands_dir"/}"
    if [[ $rel == */* ]]; then
      name="${c}${rel%%/*}${r} ${b}${c}${rel#*/}${r}"
    else
      name="${b}${c}${rel}${r}"
    fi
    pad=$(( 18 - ${#rel} )); (( pad > 0 )) || pad=0
    printf '  %s%*s %s\n' "$name" "$pad" "" "$(sed -n '2s/^# \{0,1\}//p' "$file")"
  done
}

fail() {
  echo "$1" >&2
  usage >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -w) [[ $# -ge 2 ]] || fail "-w needs a worktree name"; export PROJECT_WORKTREE="$2"; shift 2 ;;
    *) break ;;
  esac
done

case "${1:-}" in
  "" | -h | --help | help) usage; exit 0 ;;
esac

group="$1"
[[ $group =~ $name_re ]] || fail "unknown command: $group"

if [[ -d $commands_dir/$group ]]; then
  action="${2:-}"
  [[ $action =~ $name_re && -f $commands_dir/$group/$action && -x $commands_dir/$group/$action ]] \
    || fail "unknown command: $group${action:+ $action}"
  target="$commands_dir/$group/$action"
  shift 2
elif [[ -f $commands_dir/$group && -x $commands_dir/$group ]]; then
  target="$commands_dir/$group"
  shift
else
  fail "unknown command: $group"
fi

export PROJECT_ROOT="$root"
if [[ -f $root/.env ]]; then
  set -a
  source "$root/.env"
  set +a
fi
exec "$target" "$@"
