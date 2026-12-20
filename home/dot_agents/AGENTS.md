# Global skill conventions

## 1. How to invoke a skill

Skills live at `~/.agents/skills/<name>/SKILL.md`. Read one with `read skill://<name>`.

This harness has no `Skill` tool. When a skill body says `Call the Skill tool with "X"`,
that means: read `skill://X`, then follow that skill's instructions.

## 2. Routing discipline

- The skill list in your system prompt is authoritative. If any entry matches the task, read that
  `skill://<name>` before acting — do not improvise the workflow from memory.
- Process skills outrank domain skills. Default order:
  `grilling` → `to-spec` → `to-tickets` → `implement` → `code-review` → `retro`.
- A project's own `## Agent skills` block (issue tracker, triage labels, domain docs, written by
  `setup-matt-pocock-skills`) configures those skills for that repo. It wins on project facts;
  this file only adds the cross-repo flow.
- 17 installed skills are **not** in your skill list: upstream marks them
  `disable-model-invocation: true`, so they are user-invoked only. They run when named —
  the names are below, and a project's own AGENTS.md may name them too:
  `ask-matt`, `grill-me`, `grill-with-docs`, `handoff`, `implement`, `implement-spec`,
  `improve-codebase-architecture`, `ponytail-task-to-pr`, `retro`, `setup-matt-pocock-skills`,
  `teach`, `to-questionnaire`, `to-spec`, `to-tickets`, `triage`, `wait-what`, `wayfinder`.
- Whether to use one of those is the human's call — never auto-trigger them.

## 3. Phase flow — three sets, one pipeline

The three sets answer different questions: Ponytail how little to build, the Matt Pocock
set which step you are on, ub-mode whether the result holds. Route by phase:

| Phase | Who | Done when |
|---|---|---|
| Bootstrap | `setup-matt-pocock-skills`, once per project, when its `## Agent skills` block is missing | the project root has the block plus `docs/agents/` |
| Clarify | `grilling` (or `grill-with-docs` when docs must land), `to-spec`, `to-tickets` | the spec names what is not being done |
| Shrink | `ponytail` decision ladder, before any code exists | the plan stops at the first rung that holds |
| Build | `implement` / `implement-spec`, loop by `tdd` | one vertical slice green, smallest edit that solves it |
| Verify | ub-mode gates `crapper <path>` and `dryer <path>` from the project root; reports land in `.metrics/` | both pass — thresholds belong to the tools |
| Review | `code-review` plus `ponytail-review` for over-design and unneeded lines, ub-mode metrics as evidence | every finding triaged |
| Retrospect | `retro` | one process change written down |

`mutator` stays on demand (it reruns the suite once per mutant). The blocking rules —
failing test first, gates before done, no in-place suppression — live in
`~/.omp/agent/RULES.md`: sticky there, so subagents carry them too. This file is not.

## 4. Overlapping skills

| Skill | Use for | Not for |
|---|---|---|
| `deep-research` | Conclusions that must survive scrutiny: multiple sources, evidence ledger, inline citations, uncertainty labels | Quick lookups |
| `research` | Fast lookups, background agents, one markdown output | Anything that needs a ledger or stated uncertainty |
| `architecture-design` | Decision records: ADR, NFRs, candidates that lost, failure modes | Deep-module and seam vocabulary |
| `brainstorming` | Finding out what to build before anything gets built: intent, approaches, an approved design doc | Writing an implementation plan, or the interface design of a module |
| `codebase-design` | Deep modules, seams, interface design | Producing decision documents |
| `python-dev` / `golang-dev` / `rust-dev` | Language-level review and idiom | The red-green-refactor loop itself |
| `tdd` | The red-green-refactor loop | Language idiom review |
| `diagnosing-bugs` | The bug diagnosis loop | Writing the fix's regression test |
| `ub-mode` | A whole-discipline mode (First Make it Work, Then Make it Right, Follow Practice) with three deterministic gates | One narrow task; reach for the task-shaped skills instead |
| `code-review` | Two-axis review of a diff against a base | Whole-repo audits (`ponytail-audit`), over-design hunting (`ponytail-review`) |
| `ponytail-review` | Over-design and unneeded lines in a change; reads the connected code, not only the diff | Judging a diff against a base (`code-review`) |

`research` (upstream) and `deep-research` (self-built) coexist on purpose. Prefer `deep-research`
when the answer has to hold up under questioning; use `research` for lookups.

## 5. Removed stack

There is no OpenSpec CLI, no `openspec-*` skills, and no `writing-plans` or
`subagent-driven-development` skills. `brainstorming` exists as a self-built skill (a copy of
upstream superpowers v7.1.0 with the plan-writing stage removed): it finds out what the requester
actually wants and produces an approved design doc, and it never writes an implementation plan.
The planning flow stays:

`grilling` → `to-spec` → `to-tickets` → `implement` → `code-review` → `retro`
