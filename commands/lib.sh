# Shared helpers for commands. Source it, don't run it — from commands/<group>/<command>:
#   source "$(dirname "$(readlink -f "$0")")/../lib.sh"

root="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)"
repos_dir="$root/repos"
worktrees_dir="$root/worktrees"

# the command as it is typed, "worktrees add" — it opens every message
cmd_name="$(readlink -f "$0")"
cmd_name="${cmd_name#"$root"/commands/}"
cmd_name="${cmd_name/\// }"

die() { echo "$cmd_name: $*" >&2; exit 1; }

# an unexpected failure still names what broke. errtrace carries the trap into functions, where a
# failure would otherwise exit silently. Subshells stay quiet: a command substitution's failure is
# often handled by its caller, and an unhandled one still fails its statement at the top level.
set -o errtrace
trap 'rc=$?; (( BASH_SUBSHELL )) || echo "$cmd_name: failed (exit $rc): $BASH_COMMAND" >&2' ERR

# What to do about a failed connection to origin, read from git's own output.
origin_hint() {
  case "$1" in
    *"Host key verification failed"*)
      echo "the host key of ${PROJECT_REPO_SSH_HOST:-the alias} is not trusted yet — a person accepts it once in a terminal: ssh -T ${PROJECT_REPO_SSH_HOST:-<alias>}" ;;
    *"Permission denied (publickey)"*)
      echo "the key is not in the ssh-agent or the repository does not accept it — a person runs ./project.sh keys activate and checks the deploy key" ;;
    *) echo "is the key loaded? ./project.sh keys activate" ;;
  esac
}

# Sets $repo: the bare clone of PROJECT_REPO_URL in repos/.
repo_select() {
  [[ -n ${PROJECT_REPO_URL:-} ]] || die "PROJECT_REPO_URL is not set — it lives in .env, run the command through ./project.sh"
  local name="${PROJECT_REPO_URL##*/}"
  repo="$repos_dir/${name%.git}.git"
  [[ -d $repo ]] || die "no repository $repo — set it up: ./project.sh repos init"
}

# Holds a lock on $repo until repo_unlock or the command exits: parallel agents must not change it at once.
repo_lock() {
  exec 9>"$repo/project.sh.lock"
  flock 9
}
repo_unlock() { exec 9>&-; }

# Folder name of a branch's worktree: '/' becomes '-' (feat/login → feat-login).
worktree_dir_name() { echo "${1//\//-}"; }

# Names of the worktrees: worktrees/<name>/ holding a worktree .git file.
worktree_names() {
  local d
  for d in "$worktrees_dir"/*/; do
    [[ -f $d.git ]] && basename "$d"
  done
  return 0
}

# Sets $worktree (path) and $worktree_name: PROJECT_WORKTREE (./project.sh -w <worktree>) first,
# else the worktree the current directory is in.
worktree_select() {
  local name="${PROJECT_WORKTREE:-}" here known
  if [[ -z $name ]]; then
    here="$(pwd -P)/"
    case "$here" in
      "$worktrees_dir"/*/) name="${here#"$worktrees_dir"/}"; name="${name%%/*}" ;;
    esac
  fi
  known="$(worktree_names | paste -sd ' ')"
  [[ -n $name ]] || die "no worktree selected — run inside worktrees/<name>/ or pass -w <name>; worktrees: ${known:-none}"
  [[ -f $worktrees_dir/$name/.git ]] || die "no worktree '$name' — worktrees: ${known:-none}"
  worktree="$worktrees_dir/$name"
  worktree_name="$name"
}

# Processes whose cwd is inside the folder $1, one "pid comm" per line — except the calling
# command's own shell and its ancestors, which do not count (a terminal or an agent cd'd into the
# folder is not a reason to refuse or to stop anything). Run in a subshell so the cd below does not
# change the caller's own directory. Used by worktrees rename (refuses while one is found) and
# worktrees rm (stops each with stop_group before removing the folder).
worktree_processes() {
  local path
  path="$(cd "$1" && pwd -P)" || return 1
  (
    cd "$root" || exit 1
    local -A own=()
    local pid="$$" dir cwd
    while [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)); do
      own[$pid]=1
      pid="$(awk '$1 == "PPid:" {print $2}' "/proc/$pid/status" 2>/dev/null || true)"
    done
    for dir in /proc/[0-9]*; do
      pid="${dir#/proc/}"
      [[ -z ${own[$pid]:-} ]] || continue
      cwd="$(readlink "$dir/cwd" 2>/dev/null)" || continue
      [[ $cwd == "$path" || $cwd == "$path"/* ]] || continue
      echo "$pid $(cat "$dir/comm" 2>/dev/null || echo '?')"
    done
  )
}

# The value of a key in an env file. The file is read, not run: a value may hold spaces, '#' or
# quotes. Empty when the file or the key is missing.
env_value() {
  local value
  [[ -f $1 ]] || return 0
  value="$(sed -n "s/^$2=//p" "$1" | tail -n 1)"
  value="${value%$'\r'}"
  case "$value" in
    \"*\") value="${value#\"}"; value="${value%\"}" ;;
    \'*\') value="${value#\'}"; value="${value%\'}" ;;
  esac
  printf '%s\n' "$value"
}

# Sets a key in an env file: its line in place, or appended when absent. A new file is readable by
# its owner only — env files hold secrets.
env_set() {
  local file="$1" tmp
  [[ -f $file ]] || (umask 077 && : >"$file")
  tmp="$(mktemp "$file.XXXXXX")"
  KEY="$2" VALUE="$3" awk '
    index($0, ENVIRON["KEY"] "=") == 1 { print ENVIRON["KEY"] "=" ENVIRON["VALUE"]; found = 1; next }
    { print }
    END { if (!found) print ENVIRON["KEY"] "=" ENVIRON["VALUE"] }
  ' "$file" >"$tmp"
  chmod --reference="$file" "$tmp"
  mv "$tmp" "$file"
}

# Gives the selected worktree a port for each key of its env file ($1, a path inside the worktree)
# from PROJECT_PORTS — the environment's slot, <from>-<to>. A port of its own stays while it is in
# the range and no other worktree's env file holds it; otherwise the lowest port that no worktree
# holds and nobody listens on is written in. Prints a line per key.
ports_assign() {
  local file="$1" first last key own port p name
  local -A holder=() busy=() given=()
  shift
  [[ ${PROJECT_PORTS:-} =~ ^([0-9]+)-([0-9]+)$ ]] \
    || die "PROJECT_PORTS is not a range <from>-<to> — set the environment's ports in .env"
  first=$((10#${BASH_REMATCH[1]})) last=$((10#${BASH_REMATCH[2]}))
  ((first <= last && last <= 65535)) || die "PROJECT_PORTS $PROJECT_PORTS is not a range of ports"
  # one writer at a time: two setups side by side would read the same ports as free
  exec 7>"$worktrees_dir/.ports.lock"
  flock 7
  for name in $(worktree_names); do
    [[ $name != "$worktree_name" ]] || continue
    for key in "$@"; do
      p="$(env_value "$worktrees_dir/$name/$file" "$key")"
      [[ ! $p =~ ^[0-9]+$ ]] || holder[$((10#$p))]="$name"
    done
  done
  if command -v ss >/dev/null; then
    while read -r p; do busy[${p##*:}]=1; done < <(ss -Hltn | awk '{print $4}')
  fi
  for key in "$@"; do
    own="$(env_value "$worktree/$file" "$key")"
    port=""
    # a listener on its own port is its own stand at work, so only other worktrees can take it away
    if [[ $own =~ ^[0-9]+$ ]]; then
      own=$((10#$own))
      if ((own >= first && own <= last)) && [[ -z ${holder[$own]:-} && -z ${given[$own]:-} ]]; then
        port="$own"
      fi
    fi
    if [[ -n $port ]]; then
      echo "$key=$port (kept)"
    else
      for ((p = first; p <= last; p++)); do
        if [[ -z ${holder[$p]:-} && -z ${busy[$p]:-} && -z ${given[$p]:-} ]]; then
          port="$p"
          break
        fi
      done
      if [[ -z $port ]]; then
        name="$(printf '%s\n' "${holder[@]}" | sort -u | paste -sd ' ')"
        die "no free port for $key in PROJECT_PORTS $PROJECT_PORTS — worktrees holding ports: ${name:-none}, the rest are listened on; remove a worktree or widen the range"
      fi
      env_set "$worktree/$file" "$key" "$port"
      echo "$key=$port (assigned)"
    fi
    given[$port]=1
  done
  exec 7>&-
}

# The development stand of the selected worktree: the processes a person or an agent works
# against — a backend, a frontend's dev server — that ./project.sh dev up starts and dev down stops.
# Each part runs in a process group of its own, with a pid file and a log in $stand_dir. Sets
# $stand_dir — $1, a folder inside the worktree that its .gitignore ignores, so the stand shows in no
# git status — and forgets the parts started so far. Call worktree_select first.
stand_select() {
  [[ -n ${1:-} ]] || die "stand_select needs the stand's folder inside the worktree"
  stand_dir="$worktree/$1"
  stand_started=()
}

# Holds the stand's lock until the command exits: two runs side by side would start every part
# twice. The lock is fd 6; stand_start keeps it from the parts.
stand_lock() {
  mkdir -p "$stand_dir"
  exec 6>"$stand_dir/.lock"
  flock 6
}

# Whether the process $1 lives and is not a zombie.
pid_alive() {
  local state
  state="$(sed -n 's/^.*) \(.\) .*$/\1/p' "/proc/$1/stat" 2>/dev/null || true)"
  [[ -n $state && $state != Z ]]
}

# The process-group id of the live process $1, read past its comm field in /proc/<pid>/stat (comm
# itself may hold spaces or parentheses, so the match anchors on the last ") ").
pgid_of() {
  local rest
  rest="$(sed -n 's/^[0-9]* (.*) //p' "/proc/$1/stat" 2>/dev/null)" || return 1
  [[ -n $rest ]] || return 1
  awk '{print $3}' <<<"$rest"
}

# Whether the live process $1 leads its own process group (pid == pgid) — the shape setsid
# (stand_start) and an interactive shell's job control give a backend or a foreground job, and the
# one case stop_group is safe on: killing the group reaches children that left the cwd too.
# Anything else shares a group with something outside what is being stopped — a non-interactive
# script's own backgrounded job, say — and is stopped alone with stop_pid instead.
leads_own_group() {
  local pgid
  pgid="$(pgid_of "$1")" || return 1
  [[ $pgid == "$1" ]]
}

# The pid of a stand part ($1) when its process is alive and still the one the stand started: its
# working directory is the worktree and its command line holds $2. A pid file left by a crash or a
# reboot, or a pid reused since, reads as not running. Prints nothing otherwise.
stand_pid() {
  local file="$stand_dir/$1.pid" pid cwd
  [[ -f $file ]] || return 0
  pid="$(<"$file")"
  [[ $pid =~ ^[0-9]+$ ]] && pid_alive "$pid" || return 0
  cwd="$(readlink "/proc/$pid/cwd" 2>/dev/null || true)"
  [[ $cwd == "$(cd "$worktree" && pwd -P)" ]] || return 0
  tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null | grep -qF -- "$2" || return 0
  echo "$pid"
}

# Starts the part $1 — the command $3… run in the worktree — in the background: a process group of
# its own (setsid), so that stopping it reaches every child and it outlives the command; output
# appends to $stand_dir/$1.log, the pid goes to $stand_dir/$1.pid. The part does not inherit the
# stand's lock (6>&-), or the lock would stay held for as long as the stand runs. Returns once
# stand_pid knows the part by its marker $2, or once it is gone — stand_wait then shows its log.
stand_start() {
  local part="$1" marker="$2" pid i
  shift 2
  (cd "$worktree" && exec setsid nohup "$@" </dev/null >>"$stand_dir/$part.log" 2>&1 6>&-) &
  pid=$!
  echo "$pid" >"$stand_dir/$part.pid"
  stand_started+=("$part")
  # until the exec chain ends, the part still has this command's working directory and command line
  for i in $(seq 50); do
    [[ -z $(stand_pid "$part" "$marker") ]] || return 0
    pid_alive "$pid" || return 0
    sleep 0.1
  done
  stand_abort "$part runs, but its command line does not hold \"$marker\" — the marker in the command is wrong; see $stand_dir/$part.log"
}

# Waits until the part $1 is ready: the project's own check, the command $4…, succeeds — a health
# address that says the app works, not any answer. The part is known by its marker $2 and gets $3
# seconds. A part that exits first, or is not ready in time, takes down what this run started.
stand_wait() {
  local part="$1" marker="$2" seconds="$3" ticks=0
  shift 3
  until "$@" >/dev/null 2>&1; do
    [[ -n $(stand_pid "$part" "$marker") ]] || stand_abort "$part exited before it was ready — the end of $stand_dir/$part.log:
$(tail -n 15 "$stand_dir/$part.log" 2>/dev/null)"
    ((ticks < seconds * 2)) || stand_abort "$part is not ready after ${seconds}s — see $stand_dir/$part.log"
    sleep 0.5
    ticks=$((ticks + 1))
  done
}

# Stops the parts this run started and fails with $1: a stand that cannot come up is not left
# half-started.
stand_abort() {
  local part pid
  for part in "${stand_started[@]}"; do
    pid="$(<"$stand_dir/$part.pid")"
    stop_group "$pid" 10
    rm -f "$stand_dir/$part.pid"
  done
  stand_started=()
  die "$1"
}

# Stops the part $1, known by its marker $2, when it runs: TERM to its whole group, KILL once $3
# seconds are spent. Prints "<part>: stopped" or "<part>: not running" and drops its pid file.
stand_stop() {
  local pid
  pid="$(stand_pid "$1" "$2")"
  if [[ -n $pid ]]; then
    stop_group "$pid" "$3"
    echo "$1: stopped"
  else
    echo "$1: not running"
  fi
  rm -f "$stand_dir/$1.pid"
}

# Stops a process group led by $1: TERM, then KILL after $2 seconds. Returns once the group is gone.
stop_group() {
  local pgid="$1" grace="$2" waited=0
  kill -TERM -- "-$pgid" 2>/dev/null || return 0
  while kill -0 -- "-$pgid" 2>/dev/null; do
    if ((waited >= grace * 10)); then
      kill -KILL -- "-$pgid" 2>/dev/null || true
      sleep 0.2
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
}

# Stops the plain process $1 (not its process group — it may not be its own): TERM, then KILL after
# $2 seconds. Returns once it is gone, or was already.
stop_pid() {
  local pid="$1" grace="$2" waited=0
  kill -TERM -- "$pid" 2>/dev/null || return 0
  while kill -0 -- "$pid" 2>/dev/null; do
    if ((waited >= grace * 10)); then
      kill -KILL -- "$pid" 2>/dev/null || true
      sleep 0.2
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
}

# Whether a process on this machine listens on the TCP port $1.
port_taken() { [[ -n $(ss -Hltn "sport = :$1") ]]; }
