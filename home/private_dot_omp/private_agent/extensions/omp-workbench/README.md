# omp-workbench

A session history for [omp](https://omp.sh). `/workbench` lists past sessions
grouped by project with the transcript outline of the selected one, and
switches the terminal to the session you pick. It is drawn on the alternate
screen, so the conversation underneath keeps working.

Keys: type to filter · `↑`/`↓` move · `Enter` open a group or switch to a
session · `Tab` scope (all projects / this project) · `Ctrl+S` switch ·
`Ctrl+R` reload · `PageUp`/`PageDown` scroll the outline · `?` key map · `Esc` close.
Open groups are remembered in `${XDG_STATE_HOME:-~/.local/state}/omp-workbench/state.json`.

## Typecheck

In a scratch copy only — the deployed directory must not grow a `node_modules`:

```sh
bun add -d typescript @types/node @oh-my-pi/pi-tui @oh-my-pi/pi-coding-agent
bunx tsc -p tsconfig.json
```
