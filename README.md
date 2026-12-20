# dotfiles

Managed by chezmoi. Bootstrap: `bash install/install.sh` — detects the system PM (pacman/apt/brew), installs git/curl/shell completion/chezmoi/mise, and drops the shadowing `~/.local/bin` curl copies; every other tool comes from mise.

- Tool versions: `home/dot_config/mise/config.toml.tmpl` (single source).
- Bootstrap / dialect reset / `OMP_CONFIG_FORCE=1` / `chezmoi init --apply` flow lives in `install/install.sh` — the only place that touches the system package manager.
- Docker daemon: `bin/docker-daemon {setup|start|stop|restart|status|revert} [--dry-run]` — Linux=systemd (own unit), macOS=colima (mise-managed). Daemons are owned by `aqua-docker-cli` (mise).
- Cron：chezmoi 没有 crontab 目标类型，条目写在 `home/dot_config/cron/crontab.tmpl`，由 `home/.chezmoiscripts/run_after_install-crontab.sh` 装进用户 crontab（marker 块替换，手工加的条目不动）。调度时间等在 `.chezmoidata/{defaults,local}.yaml` 的 `chezmoi_cron_*`。守护进程 Linux=cronie（systemd），macOS=launchd。cron 环境 PATH 只有 `/usr/bin:/bin`，脚本一律用绝对路径。
- Local overrides + secrets: `home/.chezmoidata/local.yaml` (gitignored, 0600). Don't put git identity in `~/.config/chezmoi/chezmoi.toml [data]` — that source overrides `local.yaml`.
- Maintenance: `da` (diff-then-apply), `daf` (force apply), `./install/cleanup.sh --only={cache|docker|dups}`. `da`/`daf` 跑完 `chezmoi apply` 后调 `bin/prune-orphans`——chezmoi 不删源里已删的文件，残留的孤儿文件由它清（只清本仓自建技能目录）。
- Wox Custom Commands catalog: `home/dot_wox/wox-user/shortcuts.json` (sachadvr/Wox.Custom.Commands.Plugin). Mirror of Wox store runs on WSL host (see `home/.chezmoiscripts/run_after_sync-windows.sh.tmpl`).
- Agent Skills：源码 `home/dot_agents/skills/`，部署到 `~/.agents/skills/`（omp 原生加载；Claude Code 只读 `~/.claude/skills/`，故不再同步）。本仓自建 15 个（名单与台账见 `docs/AGENT-SKILLS.md` §2）；上游 mattpocock 27 个 + ub-mode 1 个 + ponytail 7 个用 `npx skills` 装（安装/更新/回滚见同文档）；写作标准见其 §7。
- ub-mode 的三个质量闸门（`crapper` / `dryer` / `mutator`）不在 PyPI 上，由 `home/.chezmoiscripts/run_after_40-install-ub-mode-tools.sh` 按上游 git commit 装进 `~/.local/bin/`（pin 见 `docs/AGENT-SKILLS.md` §3.4）。
- 全局调用约定：源码 `home/dot_agents/AGENTS.md`，部署到 `~/.agents/AGENTS.md`（omp 的 Agent Dirs provider 在 user 级加载，每个项目每个会话都读到）：技能怎么调、流程先后、三套技能的阶段路由（§3）、相似技能分工。硬门禁（TDD 先行、`crapper`/`dryer` 不过不放行、禁就地屏蔽）不放 AGENTS.md——omp 里它不进子代理、也非 sticky——放 `home/private_dot_omp/private_agent/RULES.md`（部署到 `~/.omp/agent/RULES.md`：sticky，每请求携带，子代理可见）。
- 智能体（agents）：**omp 私有**，源码 `home/private_dot_omp/agent/agents/`，部署到 `~/.omp/agent/agents/`，共 4 个：`code-scout`（只读搜索：工具面钉死 read/find/grep/glob，三档深度，回报 `path:line`）/ `plan`（只读规划：分步计划 + 关键文件 + 架构取舍）/ `coder`（实施：改代码、跑命令、交结果）/ `code-reviewer`（只读评审：五维 + 安全审计）。
  - frontmatter 基本只写 `name` + `description`（omp 套默认值）；例外 `code-scout` 钉死只读工具面（不钉模型，跟会话）。
  - `plan` / `code-reviewer` 的只读是提示词约束，非工具级裁剪——补 `tools:` 即可恢复。
  - 需要 omp 内建原始定义时 `omp agents unpack --dir <tmp> --json`（不入库）。
- Layout / keymap / housekeeping rationale: `docs/KEYMAP.md`, `home/dot_config/nvim/README.md`, `note.txt`.

## Hosts

- WSL ↔ Windows: Windows host owns wezterm, Wox; everything else lives in WSL under this repo (`~/.dotfiles`). WSL↔Windows sync hooks mirror wezterm config, `shortcuts.json` (overwrite), and `settings/wox.json` (jq deep-merge) to the Windows side.
- Native Linux: wezterm + Wox (Linux build) run directly; no WSL↔Windows step.
- macOS: wezterm + Wox (mac build) run directly; docker via colima (mise-managed).

## rg 优先

User-facing 搜索 / 文件列举一律用 rg；例外见 `note.txt`。 <!-- scan: ignore E3 标题给的是主题，首行给的是适用范围和例外 -->
