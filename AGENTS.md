# Repository Guidelines

## Commands

- test: `bun test`

## Test seams

- `bun test tests/<name>.test.ts` (narrowest covering seam first; full `bun test` last)

## Agent skills

### Issue tracker

Issues 以 markdown 文件存在 `.scratch/<feature-slug>/`（本地跟踪，不用 `gh`）。见 `docs/agents/issue-tracker.md`。

### Triage labels

五个标准 triage 角色，标签字符串与角色名相同（`needs-triage` / `needs-info` / `ready-for-agent` / `ready-for-human` / `wontfix`）。见 `docs/agents/triage-labels.md`。

### Domain docs

single-context：根 `GLOSSARY.md` + `docs/adr/`。见 `docs/agents/domain.md`。
