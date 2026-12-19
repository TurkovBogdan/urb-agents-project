# Tests of the environment commands: bash commands/test.sh
# Not a command: the file is not executable, so project.sh does not list it. Every case gets its
# own throwaway sandbox — a copy of project.sh and commands/, a fake ssh and docker, origins as
# local bare repositories, git reading only the sandbox's config — so nothing touches the network,
# ~/.ssh, the ssh-agent, Docker or this environment's repos/ and worktrees/.
set -uo pipefail

src="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
origin="owner/repo.git"
nl=$'\n'
passed=0 failed=0 rc=0 out="" err=""
os="$(uname -s)"

# What Linux and macOS spell differently, for the tests themselves — the commands have their own in lib.sh.
# sedi <script> <file>: sed in place; GNU and BSD sed disagree on -i.
sedi() { sed "$1" "$2" >"$2.sedi" && mv "$2.sedi" "$2"; }
# The permission bits of a file, octal.
mode_of() {
  if [[ $os == Darwin ]]; then /usr/bin/stat -f %Lp "$1"; else stat -c %a "$1"; fi
}
# The TCP ports somebody on this machine listens on, one per line.
listened_ports() {
  if [[ $os == Darwin ]]; then
    {
      /usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -Fn 2>/dev/null | sed -n 's/^n.*:\([0-9][0-9]*\)$/\1/p'
      /usr/sbin/netstat -an -p tcp 2>/dev/null | awk '$6 == "LISTEN" { n = split($4, a, "."); print a[n] }'
    } | sort -u
  else
    ss -Hltn | awk '{ n = split($4, a, ":"); print a[n] }'
  fi
}
listening() { [[ $'\n'"$(listened_ports)"$'\n' == *$'\n'"$1"$'\n'* ]]; }
# lock_free <file>: nobody holds a lock on the file. macOS has no flock(1), perl asks the same.
lock_free() {
  if command -v flock >/dev/null; then
    flock -n "$1" true
  else
    perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$1"
  fi
}

# git as the sandbox sees it: its own config only
g() { GIT_CONFIG_GLOBAL="$sb/gitconfig" GIT_CONFIG_NOSYSTEM=1 git "$@"; }

identity() { printf '[init]\n\tdefaultBranch = main\n[user]\n\tname = Test\n\temail = test@example.com\n' >"$sb/gitconfig"; }
no_identity() { printf '[init]\n\tdefaultBranch = main\n[user]\n\tuseConfigOnly = true\n' >"$sb/gitconfig"; }

# The fakes of the sandbox: ssh, ssh-add, ssh-keygen and docker in $sb/bin, state in $sb/ssh and
# $sb/docker-state. Every sandbox has the fake docker: a command under test never reaches the real
# one.
fakes() {
  cat >"$sb/bin/ssh" <<'EOF'
#!/usr/bin/env bash
# -G prints the config of the aliases in $FAKE_SSH_DIR/aliases ("alias hostname keyfile|-"); a
# connection runs the git service on the origin under $FAKE_SSH_DIR/origins; flag files fail it
dir="$FAKE_SSH_DIR" print=0 config="" args=()
while (( $# )); do
  case "$1" in
    -G) print=1; shift ;;
    -F) config="$2"; shift 2 ;;
    -o | -p | -i | -l | -E) shift 2 ;;
    -*) shift ;;
    *) args+=("$1"); shift ;;
  esac
done
host="${args[0]#*@}"
defaults() { printf 'identityfile ~/.ssh/id_%s\n' rsa ecdsa ed25519; }
if (( print )); then
  line=""
  [[ $config == /dev/null ]] || line="$(grep -E "^$host " "$dir/aliases" || true)"
  if [[ -z $line ]]; then
    echo "hostname $host"
    defaults
  else
    read -r _ real key <<<"$line"
    echo "hostname $real"
    if [[ $key == - ]]; then defaults; else echo "identityfile $key"; fi
  fi
  exit 0
fi
[[ -e $dir/fail_hostkey ]] && { echo "Host key verification failed." >&2; exit 255; }
[[ -e $dir/fail_auth ]] && { echo "git@github.test: Permission denied (publickey)." >&2; exit 255; }
read -r service path <<<"${args[1]}"
path="${path//\'/}"
if [[ $service == git-receive-pack && -e $dir/fail_push ]]; then
  echo "ERROR: Permission to $path denied to deploy key" >&2
  exit 1
fi
exec git "${service#git-}" "$dir/origins/$path"
EOF
  cat >"$sb/bin/ssh-add" <<'EOF'
#!/usr/bin/env bash
# the agent is the file $FAKE_SSH_DIR/agent, one fingerprint line per key
agent="$FAKE_SSH_DIR/agent"
if [[ ${1:-} == -l ]]; then
  [[ -s $agent ]] || { echo "The agent has no identities."; exit 1; }
  cat "$agent"
  exit 0
fi
echo "256 SHA256:${*: -1} test (ED25519)" >>"$agent"
EOF
  cat >"$sb/bin/ssh-keygen" <<'EOF'
#!/usr/bin/env bash
# -lf <file>: a fingerprint made of the key's path
[[ ${1:-} == -lf ]] || exit 1
echo "256 SHA256:${2%.pub} test (ED25519)"
EOF
  cat >"$sb/bin/docker" <<'EOF'
#!/usr/bin/env bash
# every call is a line in $FAKE_DOCKER_DIR/calls. Flag files there: daemon_down — every call fails
# as when the daemon does not answer; fail_up — compose up fails on a taken port; recreate — compose
# up reports a recreated container. The file running — the services run: compose up creates it,
# compose down removes it; while it is there, compose ps prints a container id and compose port
# <service> <port> prints the file port.<service>.<port>, which a test writes.
dir="$FAKE_DOCKER_DIR"
mkdir -p "$dir"
echo "$*" >>"$dir/calls"
if [[ -e $dir/daemon_down ]]; then
  echo "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?" >&2
  exit 1
fi
[[ ${1:-} == compose ]] || exit 0
shift
# the options before the subcommand: -f <file>, -p <name>
while [[ ${1:-} == -* ]]; do shift 2; done
case "${1:-}" in
  ps) [[ ! -e $dir/running ]] || echo 0123456789ab ;;
  port) [[ ! -e $dir/running ]] || cat "$dir/port.${2:-}.${3:-}" 2>/dev/null || true ;;
  up)
    if [[ -e $dir/fail_up ]]; then
      echo "Error response from daemon: failed to bind host port: address already in use" >&2
      exit 1
    fi
    [[ ! -e $dir/recreate ]] || echo " Container fake-1 Recreated" >&2
    touch "$dir/running" ;;
  down) rm -f "$dir/running" ;;
esac
exit 0
EOF
  chmod +x "$sb/bin/ssh" "$sb/bin/ssh-add" "$sb/bin/ssh-keygen" "$sb/bin/docker"
}

# A fresh environment in $sb: the alias "testalias", base branch dev, an empty origin.
sandbox() {
  sb="$(mktemp -d "$work/sb.XXXX")"
  cp -a "$src/project.sh" "$src/commands" "$src/COMMANDS.md" "$sb/"
  mkdir -p "$sb/repos" "$sb/worktrees" "$sb/home" "$sb/bin" "$sb/ssh/origins/owner" "$sb/keys"
  cat >"$sb/.env" <<'EOF'
PROJECT_REPO_SSH_HOST=testalias
PROJECT_REPO_URL=git@${PROJECT_REPO_SSH_HOST}:owner/repo.git
PROJECT_REPO_BASE_BRANCH=dev
EOF
  identity
  echo "testalias github.test -" >"$sb/ssh/aliases"
  fakes
  g init --quiet --bare "$sb/ssh/origins/$origin"
}

# One commit on main in the origin.
seed_main() {
  local tmp="$sb/seed"
  g init --quiet "$tmp"
  echo seed >"$tmp/README.md"
  g -C "$tmp" add README.md
  g -C "$tmp" commit --quiet -m seed
  g -C "$tmp" push --quiet "$sb/ssh/origins/$origin" main
}

# ./project.sh in the sandbox with a clean environment and no terminal; output in <prefix>.out/.err.
run_in() {
  local prefix="$1"
  shift
  (cd "$sb" && env -i HOME="$sb/home" PATH="$sb/bin:/usr/bin:/bin" LANG=C.UTF-8 \
    GIT_CONFIG_GLOBAL="$sb/gitconfig" GIT_CONFIG_NOSYSTEM=1 FAKE_SSH_DIR="$sb/ssh" \
    FAKE_DOCKER_DIR="$sb/docker-state" ./project.sh "$@") </dev/null >"$prefix.out" 2>"$prefix.err"
}
run() {
  run_in "$work/last" "$@"
  rc=$?
  out="$(<"$work/last.out")" err="$(<"$work/last.err")"
}

# check <what> <test>: counts the case; a failure shows what the last run said.
check() {
  if eval "$2"; then
    passed=$((passed + 1))
    echo "ok    $1"
  else
    failed=$((failed + 1))
    echo "FAIL  $1 (exit $rc)"
    [[ -z $out ]] || sed 's/^/        out: /' <<<"$out"
    [[ -z $err ]] || sed 's/^/        err: /' <<<"$err"
  fi
}
origin_has() { g --git-dir="$sb/ssh/origins/$origin" show-ref --verify --quiet "refs/heads/$1"; }
worktree_on() { [[ -f $sb/worktrees/$1/.git && $(g -C "$sb/worktrees/$1" branch --show-current) == "$2" ]]; }
upstream_of() { g --git-dir="$sb/repos/repo.git" rev-parse --abbrev-ref "$1@{upstream}" 2>/dev/null; }

echo "lib.sh"
sandbox
mkdir -p "$sb/commands/probe"
cat >"$sb/commands/probe/function" <<'EOF'
#!/usr/bin/env bash
# Probe: a failure inside a function.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/../lib.sh"
broken() { false; echo "not reached"; }
broken
EOF
cat >"$sb/commands/probe/handled" <<'EOF'
#!/usr/bin/env bash
# Probe: a command substitution whose failure its caller handles.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/../lib.sh"
out="$(sh -c 'echo partial; exit 1')" || [[ $? -eq 1 ]]
echo "handled: $out"
EOF
chmod +x "$sb/commands/probe/function" "$sb/commands/probe/handled"
run probe function
check "a failure inside a function names the command" \
  '[[ $rc -ne 0 && $err == "probe function: failed (exit 1): false" ]]'
run probe handled
check "a handled failure of a command substitution stays silent" \
  '[[ $rc -eq 0 && $out == "handled: partial" && -z $err ]]'

echo "repos init"
sandbox
run repos init
check "an empty origin gets main with a README and the base branch" \
  'origin_has main && origin_has dev && worktree_on main main && worktree_on dev dev && [[ -f $sb/worktrees/main/README.md ]]'
check "both branches track origin" '[[ $(upstream_of main) == origin/main && $(upstream_of dev) == origin/dev ]]'
check "a clean run writes nothing to stderr" '[[ $rc -eq 0 && -z $err ]]'
run repos init
check "running it again changes nothing" '[[ $rc -eq 0 && $out != *cloned* && $out != *created* && -z $err ]]'

sandbox
no_identity
run repos init
check "without a git identity the first commit fails with a hint" \
  '[[ $rc -ne 0 && $err == *"set git user.name and user.email"* ]]'
identity
run repos init
check "once the identity is set the next run finishes the empty origin" '[[ $rc -eq 0 ]] && origin_has main && origin_has dev'

sandbox
touch "$sb/ssh/fail_push"
run repos init
check "a refused push of main stops the run" '[[ $rc -ne 0 && $err == *"push of main failed"* ]]'
rm "$sb/ssh/fail_push"
run repos init
check "the next run pushes main and goes on" '[[ $rc -eq 0 ]] && origin_has main && origin_has dev'

sandbox
seed_main
touch "$sb/ssh/fail_push"
run repos init
check "a refused push of a new base branch stops the run" '[[ $rc -ne 0 && $err == *"push of dev failed"* ]]'
rm "$sb/ssh/fail_push"
run repos init
check "the next run pushes the base branch it left local" \
  '[[ $rc -eq 0 ]] && origin_has dev && [[ $(upstream_of dev) == origin/dev ]]'

sandbox
touch "$sb/ssh/fail_hostkey"
run repos init
check "an untrusted host key says how to accept it" '[[ $rc -ne 0 && $err == *"ssh -T testalias"* ]]'
rm "$sb/ssh/fail_hostkey"
touch "$sb/ssh/fail_auth"
run repos init
check "a refused key points at keys activate and the deploy key" \
  '[[ $rc -ne 0 && $err == *"./project.sh keys activate and checks the deploy key"* ]]'

sandbox
mkdir -p "$sb/worktrees/main"
run repos init
check "a stray folder in place of the first worktree is named" '[[ $rc -ne 0 && $err == *"worktrees/main is not a worktree"* ]]'

for attempt in 1 2 3; do
  sandbox
  (run_in "$work/a" repos init; echo $? >"$work/a.rc") &
  (run_in "$work/b" repos init; echo $? >"$work/b.rc") &
  wait
  rc="$(<"$work/a.rc")/$(<"$work/b.rc")"
  out="$(cat "$work/a.out" "$work/b.out")" err="$(cat "$work/a.err" "$work/b.err")"
  check "two runs at once both finish (attempt $attempt)" \
    '[[ $rc == 0/0 ]] && origin_has main && origin_has dev && worktree_on main main && worktree_on dev dev'
done

echo "keys activate"
sandbox
run keys activate
check "an alias without its own IdentityFile is refused" '[[ $rc -ne 0 && $err == *"has no IdentityFile"* ]]'
touch "$sb/keys/deploy" "$sb/keys/deploy.pub"
echo "testalias github.test $sb/keys/deploy" >"$sb/ssh/aliases"
echo "256 SHA256:$sb/keys/deploy test (ED25519)" >"$sb/ssh/agent"
run keys activate
check "the alias's key already in the agent is left as is" '[[ $rc -eq 0 && $out == "already loaded: $sb/keys/deploy" ]]'
: >"$sb/ssh/agent"
run keys activate
check "a key to load without a terminal is left to a person" '[[ $rc -ne 0 && $err == *"a person runs it in a terminal"* ]]'

echo "worktrees"
sandbox
g init --quiet --bare "$sb/repos/repo.git"
g --git-dir="$sb/repos/repo.git" worktree add --quiet --orphan -b main "$sb/worktrees/main"
run worktrees list
check "a worktree without commits is listed without git errors" \
  '[[ $rc -eq 0 && $out == *"main@(no commits)"* && -z $err ]]'

sandbox
seed_main
run repos init
run worktrees add feat/x --code-only
run worktrees add feat-x --code-only
check "a folder that holds another branch says which" '[[ $rc -ne 0 && $err == *"holds branch feat/x"* ]]'
run worktrees add feat/y --code-only
check "a new branch starts from origin/<base>" '[[ $rc -eq 0 ]] && worktree_on feat-y feat/y'
check "add --code-only prints the path and the branch and runs no setup" \
  '[[ $out == "worktree: $(cd "$sb" && pwd -P)/worktrees/feat-y${nl}branch: feat/y, new from origin/dev" && -z $err && ! -e $sb/worktrees/feat-y/.env ]]'
echo change >"$sb/worktrees/feat-y/change.txt"
run worktrees rm feat-y
check "a worktree with changes is not removed" '[[ $rc -ne 0 && $err == *"uncommitted changes"* && -d $sb/worktrees/feat-y ]]'
rm "$sb/worktrees/feat-y/change.txt"
run worktrees rm feat-y
check "a clean worktree is removed and its branch stays" \
  '[[ $rc -eq 0 && ! -e $sb/worktrees/feat-y ]] && g --git-dir="$sb/repos/repo.git" show-ref --verify --quiet refs/heads/feat/y'

run worktrees add feat/g --code-only
(cd "$sb/worktrees/feat-g" && exec sleep 60) &
sleeper=$!
run worktrees rm feat-g
check "a live process inside a clean worktree is stopped, not refused" \
  '[[ $rc -eq 0 && ! -e $sb/worktrees/feat-g ]] && ! kill -0 "$sleeper" 2>/dev/null'
check "rm names the process it stopped" '[[ $out == *"stopped: $sleeper (sleep)"* ]]'

run worktrees add feat/h --code-only
cat >"$sb/deaf-sleep.sh" <<'EOF'
#!/usr/bin/env bash
# Test probe: a process that ignores TERM.
trap '' TERM
while true; do sleep 1; done
EOF
chmod +x "$sb/deaf-sleep.sh"
(cd "$sb/worktrees/feat-h" && exec "$sb/deaf-sleep.sh") &
deaf=$!
started=$SECONDS
run worktrees rm feat-h
took=$((SECONDS - started))
check "a process that ignores TERM inside the worktree is force-killed, not left behind" \
  '[[ $rc -eq 0 && ! -e $sb/worktrees/feat-h ]] && ! kill -0 "$deaf" 2>/dev/null'
check "the kill happens within a short grace budget" '((took < 20))'

mkdir -p "$sb/worktrees/junk"
run worktrees add junk
check "a folder that is not a worktree is not offered to work in" '[[ $rc -ne 0 && $err == *"exists but is not a worktree"* ]]'
run worktrees setup --help
check "setup prints its call form" '[[ $rc -eq 0 && $out == "usage: ./project.sh worktrees setup [<worktree>]"* ]]'
run worktrees setup nosuch
check "setup refuses a worktree that does not exist" '[[ $rc -ne 0 && $err == *"no worktree"*nosuch* ]]'
run repos fetch
check "fetch compares the local branches with origin" '[[ $rc -eq 0 && $out == *"main: behind origin by 0, ahead by 0"* ]]'
touch "$sb/ssh/fail_hostkey"
run repos fetch
check "a failed fetch says how to accept the host key" '[[ $rc -ne 0 && $err == *"ssh -T testalias"* ]]'

echo "worktrees add → setup"
# The section's setup is a probe of its own, not the project's: a line per run in runs, PROBE in
# .env, a refusal while the environment holds the flag file setup.fail, and whether the repository's
# lock is free while it runs.
sandbox
seed_main
run repos init
cat >"$sb/commands/worktrees/setup" <<'EOF'
#!/usr/bin/env bash
# Probe: a project's setup.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/../lib.sh"
PROJECT_WORKTREE="$1"
worktree_select
repo_select
[[ ! -e $root/setup.fail ]] || die "the probe refuses; worktrees/$worktree_name is unchanged"
if command -v flock >/dev/null; then
  flock -n "$repo/project.sh.lock" true
else
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$repo/project.sh.lock"
fi && free=1 || free=""
if [[ -n $free ]]; then echo "lock: free"; else echo "lock: held"; fi
echo run >>"$worktree/runs"
env_set "$worktree/.env" PROBE yes
echo "env: written"
EOF
touch "$sb/setup.fail"
run worktrees add feat/s
check "add runs setup at the end; a refusal leaves the worktree with its code" \
  '[[ $rc -eq 1 && $out == "worktree: $(cd "$sb" && pwd -P)/worktrees/feat-s${nl}branch: feat/s, new from origin/dev" ]] && worktree_on feat-s feat/s'
check "the refusal is named, with the command to run once its cause is fixed" \
  '[[ $err == *"worktrees setup: the probe refuses"*"./project.sh worktrees setup feat-s" ]]'
rm "$sb/setup.fail"
run worktrees add feat/s
check "add of a branch its worktree already holds keeps it and runs setup again" \
  '[[ $rc -eq 0 && $out == *"branch: feat/s, kept"*"env: written" ]] && grep -qx PROBE=yes "$sb/worktrees/feat-s/.env"'
run worktrees add feat/t
check "add ends with the output of the project's setup, the repository's lock released" \
  '[[ $rc -eq 0 && $out == "worktree: $(cd "$sb" && pwd -P)/worktrees/feat-t${nl}branch: feat/t, new from origin/dev${nl}lock: free${nl}env: written" ]]'
run worktrees add feat/t
check "every add of the branch runs setup again" '[[ $rc -eq 0 && $(wc -l <"$sb/worktrees/feat-t/runs") -eq 2 ]]'
run worktrees add feat/u --code-only
check "add --code-only runs no setup" '[[ $rc -eq 0 && ! -e $sb/worktrees/feat-u/runs ]] && worktree_on feat-u feat/u'

echo "worktrees rename"
# Commits reach the sandbox's origin by its path, and repos fetch brings them into repos/.
to_origin() { g -C "$sb/worktrees/$1" push --quiet "$sb/ssh/origins/$origin" "$2"; }
has_branch() { g --git-dir="$sb/repos/repo.git" show-ref --verify --quiet "refs/heads/$1"; }
sandbox
seed_main
run repos init
run worktrees add feat/a --code-only
echo draft >"$sb/worktrees/feat-a/draft.txt"
run worktrees rename feat-a feat/b
check "rename moves the worktree after its new branch, uncommitted changes with it" \
  '[[ $rc -eq 0 && ! -e $sb/worktrees/feat-a && -f $sb/worktrees/feat-b/draft.txt ]] && worktree_on feat-b feat/b && ! has_branch feat/a'
check "rename prints the path, the branches and the setup to run again" \
  '[[ $out == "worktree: $(cd "$sb" && pwd -P)/worktrees/feat-b${nl}branch: feat/b, was feat/a${nl}next: ./project.sh worktrees setup feat-b" ]]'
g --git-dir="$sb/repos/repo.git" worktree prune
check "the moved worktree sits at its absolute path and survives git worktree prune" \
  '[[ -f $sb/worktrees/feat-b/draft.txt ]] && g --git-dir="$sb/repos/repo.git" worktree list --porcelain | grep -qx "worktree $(cd "$sb" && pwd -P)/worktrees/feat-b"'
rm "$sb/worktrees/feat-b/draft.txt"
to_origin feat-b feat/b
run repos fetch
g -C "$sb/worktrees/feat-b" branch --quiet --set-upstream-to=origin/feat/b
run worktrees rename feat-b feat/c
check "a branch that tracked origin under its old name loses that upstream" \
  '[[ $rc -eq 0 && $out == *"upstream: origin/feat/b unset"* ]] && worktree_on feat-c feat/c && ! g -C "$sb/worktrees/feat-c" rev-parse --abbrev-ref "@{upstream}" >/dev/null 2>&1'
run worktrees add feat/d --code-only
run worktrees rename feat-c feat/d
check "a name another branch holds is refused and nothing changes" \
  '[[ $rc -ne 0 && $err == *"branch feat/d already exists"* ]] && worktree_on feat-c feat/c'
mkdir -p "$sb/worktrees/feat-e"
run worktrees rename feat-c feat/e
check "a folder in the way is refused and nothing changes" \
  '[[ $rc -ne 0 && $err == *"worktrees/feat-e already exists"* ]] && worktree_on feat-c feat/c && ! has_branch feat/e'
(cd "$sb/worktrees/feat-c" && exec sleep 60) &
sleeper=$!
run worktrees rename feat-c feat/f
kill "$sleeper"
check "a process working inside the worktree stops the rename" \
  '[[ $rc -ne 0 && $err == *"processes work inside worktrees/feat-c: $sleeper (sleep)"* ]] && worktree_on feat-c feat/c'
run worktrees rename feat-c feat-c
check "a name of the same folder renames only the branch" '[[ $rc -eq 0 ]] && worktree_on feat-c feat-c && ! has_branch feat/c'

echo "worktrees update"
# A sandbox whose origin's dev holds a.txt (lines 1–8) and b.txt, with worktrees main and dev, and a
# clone of origin in $sb/other: upstream "<message>" <command>… makes a commit on origin's dev there
# and fetches it into repos/.
update_sandbox() {
  local seed
  sandbox
  seed="$sb/seed"
  g init --quiet "$seed"
  printf '%s\n' 1 2 3 4 5 6 7 8 >"$seed/a.txt"
  echo b >"$seed/b.txt"
  g -C "$seed" add a.txt b.txt
  g -C "$seed" commit --quiet -m seed
  g -C "$seed" push --quiet "$sb/ssh/origins/$origin" main
  run repos init
  g clone --quiet --branch dev "$sb/ssh/origins/$origin" "$sb/other"
}
upstream() {
  local message="$1"
  shift
  (cd "$sb/other" && "$@")
  g -C "$sb/other" add -A
  g -C "$sb/other" commit --quiet -m "$message"
  g -C "$sb/other" push --quiet origin dev
  run repos fetch
}
# A worktree as it stands: HEAD, the index and the text of every file — equal means unchanged.
state_of() {
  (cd "$sb/worktrees/$1" && g rev-parse HEAD && g ls-files -s \
    && find . -path ./.git -prune -o -type f -print0 | sort -z | while IFS= read -r -d '' f; do echo "$(git hash-object --no-filters -- "$f") $f"; done)
}
head_of() { g -C "$sb/worktrees/$1" rev-parse HEAD; }
line() { sed -n "$2p" "$sb/worktrees/$1"; }
worktree_count() { g --git-dir="$sb/repos/repo.git" worktree list --porcelain | grep -c '^worktree '; }

update_sandbox
upstream one sedi '1s/.*/one/' a.txt
run worktrees update dev
check "update fast-forwards a worktree without edits to its upstream" \
  '[[ $rc -eq 0 && $out == *"updated: dev "*", fast-forward to origin/dev" && $(head_of dev) == $(g -C "$sb/other" rev-parse HEAD) && $(line dev/a.txt 1) == one ]]'
sedi '8s/.*/eight/' "$sb/worktrees/dev/a.txt"
echo note >"$sb/worktrees/dev/note.txt"
upstream two sedi '2s/.*/two/' a.txt
run -w dev worktrees update
check "an edited file the new commits change elsewhere gets both, the edit stays uncommitted" \
  '[[ $rc -eq 0 && $(line dev/a.txt 2) == two && $(line dev/a.txt 8) == eight && $(g -C "$sb/worktrees/dev" diff --name-only) == a.txt && -z $(g -C "$sb/worktrees/dev" diff --cached --name-only) && -f $sb/worktrees/dev/note.txt ]]'
check "update says how many edits it kept and merged" '[[ $out == *"edits: 2 kept uncommitted, 1 merged with the new commits" ]]'
run worktrees update dev
check "an updated worktree is left as it is" '[[ $rc -eq 0 && $out == "up to date: dev already holds origin/dev" ]]'

sedi '3s/.*/three here/' "$sb/worktrees/dev/a.txt"
state="$(state_of dev)"
upstream three sedi '3s/.*/three there/' a.txt
run worktrees update dev
check "edits that overlap the new commits are refused, and nothing changes" \
  '[[ $rc -ne 0 && $err == *"a.txt: the edits and the new commits change the same lines"*"worktrees/dev is unchanged" && $(state_of dev) == "$state" ]]'

update_sandbox
echo "b here" >"$sb/worktrees/dev/b.txt"
state="$(state_of dev)"
upstream "drop b" g rm --quiet b.txt
run worktrees update dev
check "a file edited here and deleted by the new commits is refused" \
  '[[ $rc -ne 0 && $err == *"b.txt: changed here, deleted by the new commits"* && $(state_of dev) == "$state" ]]'
rm "$sb/worktrees/dev/b.txt"
run worktrees update dev
check "a file deleted on both sides needs nothing" \
  '[[ $rc -eq 0 && $(head_of dev) == $(g -C "$sb/other" rev-parse HEAD) && -z $(g -C "$sb/worktrees/dev" status --porcelain) ]]'

update_sandbox
echo same >"$sb/worktrees/dev/c.txt"
upstream "add c" sh -c 'echo same >c.txt'
run worktrees update dev
check "an untracked file the new commits add with the same text becomes theirs" \
  '[[ $rc -eq 0 && -z $(g -C "$sb/worktrees/dev" status --porcelain) ]]'
echo mine >"$sb/worktrees/dev/d.txt"
state="$(state_of dev)"
upstream "add d" sh -c 'echo theirs >d.txt'
run worktrees update dev
check "an untracked file the new commits add with other text is refused" \
  '[[ $rc -ne 0 && $err == *"d.txt: the edits and the new commits change the same lines"* && $(state_of dev) == "$state" ]]'
rm "$sb/worktrees/dev/d.txt"
run worktrees update dev
sedi '8s/.*/eight/' "$sb/worktrees/dev/a.txt"
g -C "$sb/worktrees/dev" add a.txt
state="$(state_of dev)"
upstream one sedi '1s/.*/one/' a.txt
run worktrees update dev
check "a staged change in a file the new commits change is refused" \
  '[[ $rc -ne 0 && $err == *"a.txt: a staged change"* && $(state_of dev) == "$state" ]]'

update_sandbox
upstream ignore sh -c 'echo "*.log" >.gitignore'
run worktrees update dev
echo local >"$sb/worktrees/dev/x.log"
state="$(state_of dev)"
echo shared >"$sb/other/x.log"
g -C "$sb/other" add -f x.log
upstream "add x.log" true
run worktrees update dev
check "an ignored file the new commits add is refused, not overwritten" \
  '[[ $rc -ne 0 && $err == *"x.log: an ignored file here, added by the new commits"* && $(state_of dev) == "$state" ]]'

# git itself refuses the move — the untracked file e stands where the new commits put a folder —
# once a.txt already holds the merge: the edits go back as they were
update_sandbox
sedi '8s/.*/eight/' "$sb/worktrees/dev/a.txt"
echo e >"$sb/worktrees/dev/e"
state="$(state_of dev)"
upstream "e and one" sh -c 'mkdir e && echo f >e/f.txt && sed "1s/.*/one/" a.txt >a.new && mv a.new a.txt'
run worktrees update dev
check "a move git refuses puts the edits and the index back as they were" \
  '[[ $rc -ne 0 && $err == *"the edits are back as they were"* && $(state_of dev) == "$state" ]]'

update_sandbox
g -C "$sb/worktrees/dev" commit --quiet --allow-empty -m mine
upstream one sedi '1s/.*/one/' a.txt
run worktrees update dev
check "a branch with commits of its own is not fast-forwarded; the refusal names --merge" \
  '[[ $rc -ne 0 && $err == *"have parted: 1 commits here, 1 there"*"--merge origin/dev"* ]]'

update_sandbox
run worktrees add feat/x --code-only
echo "b mine" >"$sb/worktrees/feat-x/b.txt"
g -C "$sb/worktrees/feat-x" commit --quiet -am "b mine"
sedi '8s/.*/eight/' "$sb/worktrees/feat-x/a.txt"
upstream "one and d" sh -c 'sed "1s/.*/one/" a.txt >a.new && mv a.new a.txt && echo d >d.txt'
before="$(head_of feat-x)" count="$(worktree_count)"
run worktrees update feat-x --merge origin/dev
check "--merge makes the merge commit apart and keeps the edits" \
  '[[ $rc -eq 0 && $out == *"merged origin/dev"* && $(g -C "$sb/worktrees/feat-x" rev-list --parents -n 1 HEAD | wc -w) -eq 3 && $(line feat-x/a.txt 1) == one && $(line feat-x/a.txt 8) == eight && -f $sb/worktrees/feat-x/d.txt && $(g -C "$sb/worktrees/feat-x" diff --name-only) == a.txt ]]'
check "the merge commit is named as git names one, and no temporary worktree is left" \
  '[[ $(g -C "$sb/worktrees/feat-x" log -1 --format=%s) == "Merge remote-tracking branch '"'"'origin/dev'"'"' into feat/x" && $(worktree_count) -eq $count ]]'
run worktrees update feat-x --merge origin/dev
check "--merge of what the branch already holds changes nothing" '[[ $rc -eq 0 && $out == "up to date: feat/x already holds origin/dev" ]]'

echo "a mine" >"$sb/worktrees/feat-x/a.txt"
g -C "$sb/worktrees/feat-x" commit --quiet -am "a mine"
upstream "a theirs" sh -c 'echo "a theirs" >a.txt'
state="$(state_of feat-x)" count="$(worktree_count)"
run worktrees update feat-x --merge origin/dev
check "a merge with conflicts is left to a person, and nothing changes" \
  '[[ $rc -ne 0 && $err == *"conflicts in: a.txt"*"--to <that commit>"* && $(state_of feat-x) == "$state" && $(worktree_count) -eq $count ]]'

update_sandbox
upstream "odd names" sh -c 'printf "%s\n" 1 2 3 4 5 >"s [p].txt"; printf "%s\n" 1 2 3 4 5 >":(top)y"; printf "%s\n" y1 y2 y3 y4 y5 >y'
run worktrees update dev
sedi '5s/.*/five/' "$sb/worktrees/dev/s [p].txt"
sedi '5s/.*/five/' "$sb/worktrees/dev/:(top)y"
upstream "odd ones" sh -c 'for f in "s [p].txt" ":(top)y"; do sed "1s/.*/one/" "$f" >"$f.new" && mv "$f.new" "$f"; done'
run worktrees update dev
check "a file with spaces and brackets in its name is merged like any other" \
  '[[ $rc -eq 0 && $(line "dev/s [p].txt" 1) == one && $(line "dev/s [p].txt" 5) == five ]]'
check "a file named like a pathspec is merged as itself, not as the file it names" \
  '[[ $rc -eq 0 && $(line "dev/:(top)y" 1) == one && $(line "dev/:(top)y" 5) == five && $(line dev/y 1) == y1 && -z $(g -C "$sb/worktrees/dev" diff --cached --name-only) ]]'

update_sandbox
upstream one sedi '1s/.*/one/' a.txt
first="$(g -C "$sb/other" rev-parse HEAD)"
upstream two sedi '2s/.*/two/' a.txt
run worktrees update dev --to "$first"
check "--to moves the branch to a later commit" '[[ $rc -eq 0 && $(head_of dev) == "$first" && $(line dev/a.txt 1) == one && $(line dev/a.txt 2) == 2 ]]'
run worktrees update dev --to main
check "--to a commit that does not hold the branch is refused" \
  '[[ $rc -ne 0 && $err == *"main does not hold the last commit of dev"* && $(head_of dev) == "$first" ]]'

echo "repos rm-branch"
sandbox
seed_main
run repos init
run worktrees add feat/x --code-only
echo x >"$sb/worktrees/feat-x/x.txt"
g -C "$sb/worktrees/feat-x" add x.txt
g -C "$sb/worktrees/feat-x" commit --quiet -m x
run repos rm-branch feat/x
check "a branch a worktree holds is refused" \
  '[[ $rc -ne 0 && $err == *"worktrees/feat-x holds feat/x"*"./project.sh worktrees rm feat-x"* ]] && has_branch feat/x'
run worktrees rm feat-x
run repos rm-branch feat/x
check "a branch origin does not hold is refused as unmerged" '[[ $rc -ne 0 && $err == *"not merged"* ]] && has_branch feat/x'
g -C "$sb/worktrees/dev" merge --quiet --ff-only feat/x
to_origin dev dev
run repos fetch
check "git branch -d in the bare repository refuses a branch merged only into the base" \
  '! g --git-dir="$sb/repos/repo.git" branch -d feat/x >/dev/null 2>&1 && has_branch feat/x'
run repos rm-branch feat/x
check "rm-branch deletes a branch merged into the base, although the default branch lacks it" \
  '[[ $rc -eq 0 && $out == "deleted: feat/x at "*", merged into origin/dev${nl}restore: git --git-dir="* ]] && ! has_branch feat/x'
restore="${out##*restore: git }"
g $restore
check "the printed command brings the branch back" 'has_branch feat/x'
to_origin dev feat/x
run repos fetch
run repos rm-branch feat/x
check "the branch in origin stays and is named" '[[ $rc -eq 0 && $out == *"origin: origin/feat/x stays"* ]] && ! has_branch feat/x'
run repos rm-branch dev
check "the base branch is not deleted" '[[ $rc -ne 0 && $err == *"default or base branch"* ]] && has_branch dev'
run repos rm-branch nosuch
check "an unknown branch is named, nothing is deleted" '[[ $rc -ne 0 && $err == *"no branch '"'"'nosuch'"'"'"* ]]'

echo "env"
sandbox
for action in up down; do
  run env "$action" --help
  check "env $action prints its call form" '[[ $rc -eq 0 && $out == "usage: ./project.sh env $action"* ]]'
  run env "$action"
  check "env $action refuses until the project describes its services, and calls no docker" \
    '[[ $rc -ne 0 && $err == *"not described yet"*"commands/env/$action"*"the environment is unchanged" && ! -e $sb/docker-state/calls ]]'
done

echo "fake docker"
# The fake docker itself, for the env tests a project writes: a probe runs one compose call per
# argument and says which failed.
sandbox
mkdir -p "$sb/commands/probe"
cat >"$sb/commands/probe/docker" <<'EOF'
#!/usr/bin/env bash
# Probe: compose calls through the fake docker.
for call in "$@"; do
  docker compose -f docker/compose.yml $call || echo "failed: $call"
done
EOF
chmod +x "$sb/commands/probe/docker"
mkdir -p "$sb/docker-state"
echo "127.0.0.1:21180" >"$sb/docker-state/port.mailpit.8025"
run probe docker "ps --quiet" "up --detach --wait" "ps --quiet" "port mailpit 8025" "down" "ps --quiet"
check "the fake docker keeps the services running from compose up to compose down" \
  '[[ $rc -eq 0 && $out == "0123456789ab${nl}127.0.0.1:21180" && $(wc -l <"$sb/docker-state/calls") -eq 6 ]]'
touch "$sb/docker-state/recreate"
run probe docker "up --detach"
check "the fake docker reports a recreated container on request" '[[ $err == *"Recreated"* ]]'
touch "$sb/docker-state/daemon_down"
run probe docker "ps"
check "the fake docker fails every call while the daemon is down" \
  '[[ $out == "failed: ps" && $err == *"Cannot connect to the Docker daemon"* ]]'

echo "dev"
sandbox
mkdir -p "$sb/worktrees/one"
echo "gitdir: elsewhere" >"$sb/worktrees/one/.git"
for action in up down; do
  run dev "$action" --help
  check "dev $action prints its call form" '[[ $rc -eq 0 && $out == "usage: ./project.sh dev $action [<worktree>]"* ]]'
  run dev "$action" one
  check "dev $action refuses until the project writes its stand" \
    '[[ $rc -ne 0 && $err == *"not written yet"*"commands/dev/$action"*"worktrees/one is unchanged" ]]'
done
run dev up nosuch
check "dev up refuses a worktree that does not exist" '[[ $rc -ne 0 && $err == *"no worktree"*nosuch* ]]'

echo "worktrees setup"
sandbox
mkdir -p "$sb/worktrees/one"
echo "gitdir: elsewhere" >"$sb/worktrees/one/.git"
run worktrees setup one
check "setup refuses until the project writes its steps" \
  '[[ $rc -ne 0 && $err == *"not written yet"*"commands/worktrees/setup"*"worktrees/one is unchanged" ]]'

echo "ports"
# The first ten ports in a row from 39000 that nobody on this machine listens on.
free_window() {
  local start p listened
  listened=" $(listened_ports | tr '\n' ' ') "
  for ((start = 39000; start < 39900; start += 10)); do
    for ((p = start; p < start + 10; p++)); do
      [[ $listened != *" $p "* ]] || continue 2
    done
    echo "$start"
    return
  done
}
# A sandbox with PROJECT_PORTS=$1, fake worktrees (a .git file is all the commands look for) and a
# probe command over ports_assign with the keys PORT_A and PORT_B.
ports_sandbox() {
  local name
  sandbox
  [[ -z $1 ]] || echo "PROJECT_PORTS=$1" >>"$sb/.env"
  mkdir -p "$sb/commands/probe"
  cat >"$sb/commands/probe/ports" <<'EOF'
#!/usr/bin/env bash
# Probe: ports for a worktree.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/../lib.sh"
PROJECT_WORKTREE="$1"
worktree_select
ports_assign .env PORT_A PORT_B
EOF
  chmod +x "$sb/commands/probe/ports"
  for name in one two three four; do
    mkdir -p "$sb/worktrees/$name"
    echo "gitdir: elsewhere" >"$sb/worktrees/$name/.git"
  done
}
value() { sed -n "s/^$2=//p" "$sb/worktrees/$1/.env" 2>/dev/null; }
# listen <port>: a process listens on the port until stop_listening. SO_REUSEADDR: a port a test
# server just closed connections on sits in TIME_WAIT, and a plain bind would fail on it.
listen() {
  local i
  python3 -c 'import socket, sys, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", int(sys.argv[1]))); s.listen(); time.sleep(60)' "$1" &
  listener=$!
  for i in $(seq 50); do
    ! listening "$1" || return 0
    sleep 0.1
  done
}
stop_listening() { kill "$listener" 2>/dev/null; wait "$listener" 2>/dev/null; }

base="$(free_window)"
ports_sandbox "$base-$((base + 9))"
run probe ports one
check "the first worktree gets the lowest ports of the range" \
  '[[ $rc -eq 0 && $(value one PORT_A) == "$base" && $(value one PORT_B) == "$((base + 1))" ]]'
check "a new env file is readable by its owner only" '[[ $(mode_of "$sb/worktrees/one/.env") == 600 ]]'
run probe ports two
check "the next worktree gets the next free ports" \
  '[[ $rc -eq 0 && $(value two PORT_A) == "$((base + 2))" && $(value two PORT_B) == "$((base + 3))" ]]'
run probe ports one
check "running it again keeps the ports" '[[ $rc -eq 0 && $out == *"PORT_A=$base (kept)"* && $(value one PORT_A) == "$base" ]]'
printf 'OTHER=keep\nPORT_A=%s\nPORT_B=%s\n' "$base" "$((base + 1))" >"$sb/worktrees/three/.env"
run probe ports three
check "ports copied from another worktree are replaced" \
  '[[ $rc -eq 0 && $(value three PORT_A) == "$((base + 4))" && $(value three PORT_B) == "$((base + 5))" ]]'
check "the rest of the env file stays as it was" \
  '[[ $(value three OTHER) == keep && $(grep -c "^PORT_A=" "$sb/worktrees/three/.env") == 1 ]]'
listen "$((base + 6))"
run probe ports four
stop_listening
check "a port someone listens on is skipped" \
  '[[ $rc -eq 0 && $(value four PORT_A) == "$((base + 7))" && $(value four PORT_B) == "$((base + 8))" ]]'
listen "$base"
run probe ports one
stop_listening
check "a worktree keeps its own port while its stand listens on it" '[[ $rc -eq 0 && $out == *"PORT_A=$base (kept)"* ]]'

ports_sandbox "$base-$((base + 9))"
(run_in "$work/p1" probe ports one) &
(run_in "$work/p2" probe ports two) &
wait
check "two worktrees set up at once get different ports" \
  '[[ $( (value one PORT_A; value one PORT_B; value two PORT_A; value two PORT_B) | sort -u | wc -l) -eq 4 ]]'

ports_sandbox "$base-$((base + 1))"
run probe ports one
run probe ports two
check "a full range is refused, naming the worktrees that hold it" \
  '[[ $rc -ne 0 && $err == *"no free port for PORT_A"*"worktrees holding ports: one"* ]]'

ports_sandbox ""
run probe ports one
check "without PROJECT_PORTS the command says where to set it" '[[ $rc -ne 0 && $err == *"set the environment'"'"'s ports in .env"* ]]'
ports_sandbox "39009-39001"
run probe ports one
check "a reversed range is refused" '[[ $rc -ne 0 && $err == *"is not a range of ports"* ]]'

echo "stand"
# A sandbox with one fake worktree "one" whose .env holds the ports PORT_A and PORT_B, and a probe
# command — a stand of two parts, a and b, over the stand helpers of lib.sh, as a project's dev up
# and dev down would use them. A part is fake-http: it answers 200 on its port until killed. Flag
# files in the worktree: dies.<key> — the part exits at once with a line in its log; hangs.<key> —
# it never answers; deaf.<key> — it and its children ignore TERM. WAIT and GRACE in the worktree's
# .env give the ready and the stop budgets in seconds.
stand_sandbox() {
  sandbox
  mkdir -p "$sb/worktrees/one" "$sb/commands/probe"
  echo "gitdir: elsewhere" >"$sb/worktrees/one/.git"
  printf 'PORT_A=%s\nPORT_B=%s\n' "$1" "$2" >"$sb/worktrees/one/.env"
  cat >"$sb/bin/fake-http" <<'EOF'
#!/usr/bin/env bash
# fake-http <key>: answers 200 on the port the .env of the current directory gives <key>
key="$1"
if [[ -e dies.$key ]]; then
  echo "refused: no config for $key"
  exit 1
fi
# an ignored signal is inherited: the server below ignores TERM too
[[ ! -e deaf.$key ]] || trap '' TERM
if [[ -e hangs.$key ]]; then
  sleep 300 &
else
  python3 -c 'import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.end_headers(); self.wfile.write(b"ok")
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()' "$(sed -n "s/^$key=//p" .env)" &
fi
# a child, not exec: the part keeps its command line, and the stand knows it by it
wait $!
EOF
  cat >"$sb/commands/probe/stand" <<'EOF'
#!/usr/bin/env bash
# Probe: the stand of a worktree, parts a and b — probe stand up|down <worktree>.
set -euo pipefail
source "$(dirname "$(readlink -f "$0")")/../lib.sh"
action="$1"
PROJECT_WORKTREE="$2"
worktree_select
stand_select run/stand
port_a="$(env_value "$worktree/.env" PORT_A)" port_b="$(env_value "$worktree/.env" PORT_B)"
wait_s="$(env_value "$worktree/.env" WAIT)" grace="$(env_value "$worktree/.env" GRACE)"
ready() { curl -fsS -o /dev/null --max-time 2 "http://127.0.0.1:$1/"; }
case "$action" in
  up)
    stand_lock
    pid_a="$(stand_pid a 'fake-http PORT_A')" pid_b="$(stand_pid b 'fake-http PORT_B')"
    [[ -n $pid_a ]] || ! port_taken "$port_a" || die "port $port_a (PORT_A) is taken by another process; nothing started"
    [[ -n $pid_b ]] || ! port_taken "$port_b" || die "port $port_b (PORT_B) is taken by another process; nothing started"
    [[ -n $pid_a ]] || stand_start a 'fake-http PORT_A' fake-http PORT_A
    [[ -n $pid_b ]] || stand_start b 'fake-http PORT_B' fake-http PORT_B
    stand_wait a 'fake-http PORT_A' "${wait_s:-10}" ready "$port_a"
    stand_wait b 'fake-http PORT_B' "${wait_s:-10}" ready "$port_b"
    for part in a b; do
      echo "$part: $(stand_state "$part") (pid $(<"$stand_dir/$part.pid"))"
    done ;;
  down)
    stand_lock
    stand_stop b 'fake-http PORT_B' 10
    stand_stop a 'fake-http PORT_A' "${grace:-10}" ;;
esac
EOF
  chmod +x "$sb/bin/fake-http" "$sb/commands/probe/stand"
}
stand_files() { ls "$sb/worktrees/one/run/stand/"*.pid 2>/dev/null; }

port_a="$((base + 5))" port_b="$((base + 6))"
stand_sandbox "$port_a" "$port_b"
run probe stand up one
check "up starts every part and waits until it is ready" \
  '[[ $rc -eq 0 && $out == "a: started (pid "*"b: started (pid "* ]] && listening "$port_a" && listening "$port_b"'
check "the parts keep their pid files and logs in the stand's folder of the worktree" \
  '[[ -f $sb/worktrees/one/run/stand/a.pid && -f $sb/worktrees/one/run/stand/b.log ]]'
check "the parts do not hold the stand's lock" 'lock_free "$sb/worktrees/one/run/stand/.lock"'
pids="$(cat "$sb/worktrees/one/run/stand/"*.pid)"
run probe stand up one
check "up again keeps the running parts" \
  '[[ $rc -eq 0 && $out == "a: already running"*"b: already running"* && $(cat "$sb/worktrees/one/run/stand/"*.pid) == "$pids" ]]'
run probe stand down one
check "down stops every part and frees its port" \
  '[[ $rc -eq 0 && $out == "b: stopped${nl}a: stopped" && -z $(stand_files) ]] && ! listening "$port_a" && ! listening "$port_b"'
run probe stand down one
check "down on a stopped stand is not an error" '[[ $rc -eq 0 && $out == "b: not running${nl}a: not running" ]]'

listen "$port_a"
run probe stand up one
stop_listening
check "a port taken by another process is refused before anything starts" \
  '[[ $rc -ne 0 && $err == *"port $port_a (PORT_A) is taken"*"nothing started"* && -z $(stand_files) ]] && ! listening "$port_b"'

touch "$sb/worktrees/one/dies.PORT_B"
run probe stand up one
rm "$sb/worktrees/one/dies.PORT_B"
check "a part that exits shows its log, and what the run started goes down" \
  '[[ $rc -ne 0 && $err == *"b exited before it was ready"*"refused: no config for PORT_B"* && -z $(stand_files) ]] && ! listening "$port_a"'

touch "$sb/worktrees/one/hangs.PORT_B"
echo "WAIT=1" >>"$sb/worktrees/one/.env"
run probe stand up one
rm "$sb/worktrees/one/hangs.PORT_B"
sedi '/^WAIT=/d' "$sb/worktrees/one/.env"
check "a part that is not ready in time takes the stand down" \
  '[[ $rc -ne 0 && $err == *"b is not ready after 1s"* && -z $(stand_files) ]] && ! listening "$port_a"'

# a live process of somebody else under the pid of a part: a pid file left by a crash, its pid
# reused
sleep 60 &
stranger=$!
mkdir -p "$sb/worktrees/one/run/stand"
echo "$stranger" >"$sb/worktrees/one/run/stand/a.pid"
run probe stand up one
check "a pid file of another process does not pass for a running part" \
  '[[ $rc -eq 0 && $out == "a: started"* && $(<"$sb/worktrees/one/run/stand/a.pid") != "$stranger" ]] && kill -0 "$stranger"'
kill "$stranger"
run probe stand down one

touch "$sb/worktrees/one/deaf.PORT_A"
echo "GRACE=1" >>"$sb/worktrees/one/.env"
run probe stand up one
started=$SECONDS
run probe stand down one
took=$((SECONDS - started))
rm "$sb/worktrees/one/deaf.PORT_A"
check "down kills a part that ignores TERM once its stop budget is spent" \
  '[[ $rc -eq 0 && $out == *"a: stopped" ]] && ! listening "$port_a" && ((took >= 1 && took < 5))'

echo "docs generate"
sandbox
run docs generate
check "the catalogue regenerates unchanged" '[[ $rc -eq 0 ]] && cmp -s "$src/COMMANDS.md" "$sb/COMMANDS.md"'

echo
echo "passed: $passed, failed: $failed"
((failed == 0))
