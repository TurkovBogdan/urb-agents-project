# memory — index

Loaded every session, so it stays small. A short fact lives here as one or two lines. Facts that
cluster around one topic live in a topic file in this folder, listed in the table below and read
only when the task touches that topic. Keep this file under 150 lines.

## Rules

- Example, to delete with the first real rule: never write to a stand database by hand — go
  through `AGENTS/tools/db-query/`, it logs every query.

## Gotchas

- Example, to delete with the first real gotcha: the queue worker caches config — restart it after
  editing `.env`, or the old value stays live.

## Topic files

| When you need it | Read |
| --- | --- |
| Example, to delete with the first topic file: calling the payment provider's sandbox — test keys, test cards, webhook replay | `payments-sandbox.md` |
