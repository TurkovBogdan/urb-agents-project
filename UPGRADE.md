# Upgrading an environment

What an environment set up from an earlier copy of this template changes to match it. Entries go by
the date of the template change, newest first: an environment copied from the template before a
date takes every entry from that date on. Each entry says what changes and how to move; the
template's own files are the reference. After the entries: `./project.sh docs generate`, then
`bash commands/test.sh` — it ends with `failed: 0`.

## 2026-12-14

### `worktrees add` runs `worktrees setup` at the end

**What changes.** `./project.sh worktrees add <branch>` prepares the worktree it makes: after the
`worktree:` and `branch:` lines it runs `commands/worktrees/setup <worktree>`, and setup's output
and exit code end the command; the `next:` line is gone. A setup that refuses or fails leaves the
worktree with its code, and add's last line names `./project.sh worktrees setup <worktree>` to run
once the cause is fixed. Until a project writes its setup, the stub refuses, so every add exits
non-zero with the worktree made.

- A worktree that already holds the branch is no longer a refusal: add keeps it — `branch: <branch>,
  kept` — and runs setup again, so a repeated add finishes what a failed setup left. A folder that
  holds another branch, or none, is still refused.
- The check of the folder moved under the repository's lock: a parallel add of the same branch finds
  the worktree made. The lock is released before setup runs — setup may take it itself.
- `--code-only` makes the worktree with its code alone, as add did before, without the `next:` line.
- `worktrees setup` stays a command of its own for a worktree add did not set up: one made by
  `repos init`, moved by `worktrees rename` or added with `--code-only`. Its `--help` says so.

**How to move.**

- Copy `commands/worktrees/add`. Copy `commands/worktrees/setup` if it is still the stub; a project
  that wrote its setup keeps its steps and takes the new lines of `--help`.
- A project whose worktrees need no preparation writes a setup that says so and exits 0: with the
  stub every add exits non-zero.
- In `commands/test.sh`: the adds of the sections `worktrees`, `worktrees rename`, `worktrees update`
  and `repos rm-branch` take `--code-only`; the check «add prints the path, the branch and the second
  command — and runs no setup» becomes «add --code-only prints the path and the branch and runs no
  setup», with no `next:` line and an empty stderr. Take the new section `worktrees add → setup`: it
  runs on a setup probe of its own, so it holds for any project. The new section `worktrees setup`
  checks the stub; a project that wrote its setup replaces it with checks of its own, as with `env`
  and `dev`. A project section that adds a worktree only to have one takes `--code-only` as well.
- A memory entry or a doc that runs `worktrees setup` as the second command after `worktrees add`
  drops it.

## 2026-12-12

### `worktrees rm` stops processes instead of leaving them to a person

**What changes.** `./project.sh worktrees rm <worktree>` no longer just removes a clean worktree:
it first stops any process still working inside it — a stand, a stray shell, another agent's work
— each by its process group when the process leads one of its own (the shape `stand_start`'s
`setsid` and an interactive shell's job control give a backend or a foreground job), or alone when
it does not, so a process sharing a group with something outside the worktree — a non-interactive
script's own backgrounded job, say — is never signalled as a whole group. `worktrees rename` keeps
refusing on a match rather than stopping it, now off the same scan. `commands/lib.sh` gains:

- `worktree_processes <path>` — processes whose cwd is inside `<path>`, one "pid comm" per line,
  except the calling command's own shell and its ancestors; factored out of `worktrees rename`;
- `pgid_of <pid>`, `leads_own_group <pid>` — a live process's process-group id, and whether it
  leads that group;
- `stop_pid <pid> <grace>` — TERM then KILL on a single pid, the `stop_group` of a process that is
  not its own group.

**How to move.** Copy the updated `commands/lib.sh`, `commands/worktrees/rm` and
`commands/worktrees/rename`. A project with its own `rm`/`rename` keeps its own commands and moves
them onto `worktree_processes` instead of a duplicated `/proc` scan.

## 2026-12-11

### A worktree's development stand: `dev up` and `dev down`

**What changes.** A new group `commands/dev/`: `./project.sh dev up [<worktree>]` starts a
worktree's stand in the background and waits until every part is ready, `dev down` stops it. Both
are stubs that refuse until the project writes its parts, as `env up` and `env down` are; the
handbook page `/eng-environment/stand` gives the contract and an example. `commands/lib.sh` gains
the stand's helpers:

- `stand_select <folder>` — the stand's folder inside the worktree, one the worktree's `.gitignore`
  ignores; `$stand_dir`, `$stand_started`;
- `stand_lock` — one `dev up` or `dev down` of a worktree at a time, fd 6;
- `stand_pid <part> <marker>` — the part's pid while its process lives, works in the worktree and
  holds the marker in its command line; `pid_alive <pid>` — alive and not a zombie;
- `stand_start <part> <marker> <command…>` — the part in a process group of its own, without the
  stand's lock; returns once `stand_pid` knows the part;
- `stand_wait <part> <marker> <seconds> <check…>` — waits for the project's own readiness check; a
  part that exits or is not ready in time takes down what the run started (`stand_abort <message>`);
- `stand_stop <part> <marker> <seconds>` — TERM to the part's group, KILL once the budget is spent;
  prints `<part>: stopped` or `<part>: not running`;
- `stop_group <pgid> <seconds>`, `port_taken <port>`.

**How to move.**

- Copy `commands/dev/` and, from `commands/lib.sh`, the block from «The development stand of the
  selected worktree» to the end of the file.
- A project that wrote a stand of its own keeps its commands and moves them onto the helpers, its
  own functions of the same names deleted:
  - `stand_select` takes the stand's folder: `stand_select runtime/dev/stand`;
  - start a part with `stand_start <part> <marker> <command…>` instead of `( … ) &` and writing the
    pid file by hand: right after `&` the part may still have the launching shell's folder and
    command line, and a check of it then reads it as gone;
  - wait with `stand_wait` and a check command instead of a bare URL, so that readiness is the
    app's own verdict — a health address that answers 200 with a degraded status is not ready;
  - stop with `stand_stop`; a `stop_group` with one argument takes the stop budget as the second.
- Add the stand's folder to the worktree's `.gitignore` if git does not ignore it yet.

### Commands for worktrees with uncommitted edits

**What changes.** Three commands take over recipes that were done by hand:

- `./project.sh worktrees update [<worktree>] [--to <commit> | --merge <ref>]` moves a worktree's
  branch forward and keeps its uncommitted edits, without stash, restore or reset: each edited file
  that the new commits change gets both changes (`git merge-file`), the index gets the new version,
  then `git merge --ff-only`. `--merge` makes the merge commit with `git merge` in a temporary
  worktree. Overlapping changes, an edit against a deletion, a staged change, a symlink, a submodule,
  a file under a git filter and an ignored file in the way are refused before anything changes; a
  move git itself refuses puts the edits back.
- `./project.sh worktrees rename <worktree> <new-branch>` renames the branch and moves the folder
  after it by absolute paths: a relative path of `git worktree move` resolves against the bare
  repository, the folder lands in its admin folder, and `git worktree prune` deletes it. Refuses
  while a process works inside the worktree; an upstream of the old name is unset; the last line
  names `worktrees setup`, since installed dependencies carry the old absolute path.
- `./project.sh repos rm-branch <branch>` deletes a local branch once origin's base or default
  branch holds its last commit: `git branch -d` in the bare repository checks against its HEAD, the
  default branch, and refuses a branch merged only into the base. The branch in origin stays.

**How to move.** Copy `commands/worktrees/update`, `commands/worktrees/rename` and
`commands/repos/rm-branch`. A memory entry or a doc that spells out one of these recipes points at
its command instead.

### The tests: a fake docker in every sandbox, `listen()` survives TIME_WAIT

**What changes.** In `commands/test.sh`:

- `fakes()` writes a fake `docker` into every sandbox, and `run_in` passes it
  `FAKE_DOCKER_DIR=$sb/docker-state`: every call is a line in `calls`; `running` is the state —
  `compose up` creates it, `compose down` removes it; `compose port <service> <port>` prints the file
  `port.<service>.<port>` a test writes; flag files `daemon_down`, `fail_up`, `recreate`. A command
  under test never reaches the real Docker.
- `listen()` binds with `SO_REUSEADDR`: a port a test server has just closed a connection on sits
  in TIME_WAIT, and a plain bind fails with «Address already in use».
- New sections — `dev`, `stand`, `worktrees rename`, `worktrees update`, `repos rm-branch` — and
  checks of the fake docker itself; the `env` stubs are checked to call no docker.

**How to move.**

- Take `fakes()`, `run_in` and `listen()` from the template's `commands/test.sh`, and the new
  sections; the project's own sections stay.
- A project with a fake docker of its own — a sandbox function that writes `$sb/bin/docker` — keeps
  it, as it overwrites the shared one, or moves to the shared one: the state folder is then
  `$sb/docker-state`, and `compose port` answers from the `port.<service>.<port>` files.

### A README in every bench folder

**What changes.** The handbook page `/eng-environment/bench` asks for a `README.md` in every
`bench/<topic>/`: what is checked there and why — the task or the research it serves — how to run
it and which ports and services it takes.

**How to move.** Write the README of each bench folder that has none.

### `AGENTS/memory/MEMORY.md`: no example note in the header

**What changes.** The header line «The entries below are example data…» is gone: it outlived the
examples once real entries replaced them. The sections lose «(example)», and each example line says
it goes with the first real entry.

**How to move.** Delete that line from the project's `MEMORY.md` if it is still there, and the
«(example)» marks of sections that hold real entries.

### `PROBLEMS.md` is gone

**What changes.** The template keeps no log of its problems; what changes and how to move is
written here.

**How to move.** Delete `PROBLEMS.md` if the environment has a copy of it.
