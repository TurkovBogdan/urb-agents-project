# AGENTS.md — instructions for the agent

## About the project

One paragraph: what the project is, its stack, how it runs end to end, its single goal.

## Structure

Top-level folders by role — developed, runs it, tests it, reference — not by technology.

## Inventory: dev / prod / test

Where runtime artifacts live per environment — databases, caches, logs, build output — and what is
never committed.

## Running and building

Commands to bring up, build and deploy; the single entry point; a link to the full runbook.

## Testing

Suite layout — markers, layers, opt-in parts — and the exact commands; a link to the full doc.

## At session start

| Read | When |
| --- | --- |
| [`AGENTS/memory/MEMORY.md`](AGENTS/memory/MEMORY.md) — short rules, gotchas, index of memory topic files | Every session |
| `handbook_index` in `urb-workbench`, then `handbook_get` on the root page of each handbook the work touches — the rules you work by | Before any work |
| [`AGENTS/tools/INDEX.md`](AGENTS/tools/INDEX.md) — project scripts for the environment | Before improvising a raw command |

## Where a fact goes

- Write a short rule or gotcha straight into `AGENTS/memory/MEMORY.md`, one or two lines — the fact
  and its reason, not the story of how it was found.
- Move entries that cluster around one topic into `AGENTS/memory/<topic>.md`; replace them in
  `MEMORY.md` with one index row saying what the file holds.
- Read a memory topic file only when the task touches its topic.
- Keep `MEMORY.md` under 150 lines — it loads every session; past that, group entries into topic
  files.
- Put a fact that needs sections and prose in a handbook, not in memory.
- Keep each topic in one place — never in both memory and a handbook.
- Follow this memory format over the harness's own — no file per fact, no front matter.
- Put this project's subsystem or decision in the project's handbook; an open problem goes to a
  task.
- Put an approach that would serve another project in a general handbook of `urb-workbench` —
  how to write a handbook is in the `/handbook` handbook.
- Put a repeatable operation on the environment in a script in `tools/` — read
  [`AGENTS/tools/CREATE.md`](AGENTS/tools/CREATE.md) first.
- Put a temporary file in the system temp dir (`mktemp -d`); move a result worth keeping to the
  task or a handbook before the work is done.
- Check a fact from memory or a handbook against the code before relying on it — code wins; fix the
  stale text in the same pass.

## Tasks

- Run, check and store every task and plan in the `urb-workbench` MCP: brief, plan, stages,
  journal and status live there and nowhere else.
- Use workspace `WORKSPACE@…` (…) — the only one for this project.
- Bind it at session start, before any task call — the MCP client config does not pin it — then run
  `tasks_list` for open work:

```
mcp__urb-workbench__workspace_use(workspace_code="WORKSPACE@…")
```

- Before starting work, check whether it was done or started before: `tasks_list` with
  `status="any"` and a `query`, then `task_get` on a match.
- Get a skill with `skills_list` / `skill_get` when its guidance is needed.
- Run the work in the MCP: `task_create` → `task_status` → the plan via `content_set` after reading
  the code → `stage_add` / `stage_close` with evidence → `journal_add` for decisions, findings and
  facts.
- Keep a plan inside its task, never as a separate document: the approach and the files go in the
  plan, the steps in stages. Work that needs steps with their own evidence is an `extended` task.
- Clear open decisions before hand-over — `task_get` shows what is still open.
- Stop at `in_review`. `done` and `canceled` are the user's to set.
- Never create a task or plan file in the repo, and never copy a brief, plan or journal into one —
  a copy rots and diverges from the original silently. Refer to a task by its `TASK@` code.

## Worktrees

- Work in worktrees `worktrees/<branch>/`, one per branch. When to start a new branch is decided by
  the project's rules and the user.
- A new worktree: `./project.sh repos fetch`, then `./project.sh worktrees add <branch>`.
- Work only inside your worktree.
- On `Permission denied (publickey)` stop and ask the user to run `./project.sh keys activate` —
  never look for another key.

## Research

- Do and store all research in the `urb-research` MCP: write-up, areas, notes and cited
  sources live there and nowhere else.
- Before any research the user asks for, check it does not exist already: `research_list` /
  `research_get`.
- Conduct it in the MCP: `research_create` → `area_create` → `body_add` / `note_create`, citing kept
  sources as `RESEARCH_SOURCE@`.
- Get a skill with `skills_list` / `skill_get` when its guidance is needed — the `mermaid` skill
  before drawing a diagram.
- Never copy findings, conclusions or numbers out of the MCP into a repo file — a copy rots; refer to
  a research by its `RESEARCH@` code.
