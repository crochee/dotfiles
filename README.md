# dotfiles

chezmoi 管理。前提是 git 已配置并加入 GitHub SSH key（dotfiles 与 nvim 插件都走 SSH；macOS 先装 Homebrew）。新机器 clone 到 `~/.dotfiles`，跑 `bash ~/.dotfiles/install/install.sh`（不带参数）。两步系统包管理器：第一步装 git / curl / chezmoi / mise 和 node 26 需要的 libatomic（Arch 是 gcc-libs），第二步向 host profile 要 shell，装该方言的包（bash-completion，或 zsh 加其插件）；apt / dnf 缺少 chezmoi 或 mise 时自动回退到 `~/.local/bin` 用户版；然后删掉托管的 rc 和 shell init 文件，`chezmoi init --apply` 重建。其余工具都由 mise 装；apply 时 cron 钩子会在缺 cron 的系统上 sudo 安装 cronie / cron，其余例外只有 ub-mode 的三个闸门 `crapper` / `dryer` / `mutator`，见 `home/dot_agents/skills/README.md`。

## Host 层

每台机器是四种之一，每次 apply 重新探测：`wsl`（Windows 管 wezterm，其余在 WSL 的 `~/.dotfiles`）、`linux`（Linux 桌面）、`mac`、`headless`（服务器，只有 base 层）。新机器不用写一行机器标识。

- base，每台都有：git 配置、本机方言的 rc 与 init 文件、nvim、mise 工具、docker CLI / buildx / kind、omp 与 agents。
- GUI，除 `headless` 外都有：wezterm 配置。nvim 的系统剪贴板每台都有：GUI 走系统 provider，`headless` 走 OSC 52。
- WSL，仅 `wsl`：Windows 镜像 hook、环境文件里的 WSLg socket 块。
- mac，仅 `mac`：装工具 hook 里的 brew 初始化、cron hook 的 launchd 分支、mise 配置里的 lima / colima、alias 文件的 `ls -G`。

按层拦整份文件的只有两块，方言和 GUI 层，写在 `home/.chezmoiignore.tmpl`；WSL 层和 mac 层不拦文件，是共享文件里的条件段。离开 GUI 层的机器留着已部署的文件，un-manage 不删。shell 方言跟 kind 走：`mac` 用 zsh，其余用 bash。

探测按顺序问三件事：是不是 macOS（`mac`）、kernel release 里有没有 `microsoft`（`wsl`）、装没装图形会话栈（`linux`），都不是就是 `headless`。图形会话栈看装没装，不看当前会话（PATH 上有 `Xorg` / `X` / `Xwayland`，或 `/usr/share/xsessions`、`/usr/share/wayland-sessions` 存在），所以 SSH 下和首次启动时同样成立。问一台机器它解析成了什么：

```sh
chezmoi execute-template '{{ template "host" . }}{{ .host.kind }} / {{ .host.shell }}'
```

探测错了才覆盖：`home/.chezmoidata/local.yaml` 里的 `chezmoi_host`（四种之一）和 `chezmoi_shell`（`bash` / `zsh`）压过探测；非法值让 apply 失败，报错列出合法值。

## 布局

- 源根是 `home/`，`.chezmoiroot` 指定它。
- `home/.chezmoitemplates/host`：模板、脚本和 ignore 模板里唯一读机器的地方；要用机器信息就引它，读 `.host.kind` / `.host.shell` / `.host.gui` / `.host.wsl` / `.host.mac`。
- `home/.chezmoiignore.tmpl`：层映射，每个层写明没有它的机器拿不到什么。
- `home/.chezmoidata/defaults.yaml` 放旋钮；`local.yaml`（gitignored，`0600`）放本机覆盖与 secrets。git 身份别写进 `~/.config/chezmoi/chezmoi.toml` 的 `[data]`，那份会压过 `local.yaml`。
- `home/dot_config/mise/config.toml.tmpl`：工具版本的唯一来源。
- `bin/docker-daemon`：docker daemon，Linux 用 systemd（自建 unit），macOS 用 colima。
- `bin/prune-orphans`：清源里已删、目标还在的自建技能文件。chezmoi 不删源里删掉的文件，所以 `da` / `daf`（diff 后 apply / 强制 apply）跑完会调它。
- `k8s/`：kind 集群配置、host 的 `/etc/docker/daemon.json` 存档、cert-manager 固定版本的上游清单；后两者带 README。
- 自建技能在 `home/dot_agents/skills/`，部署到 `~/.agents/skills/`；约定和门禁在 `home/dot_agents/AGENTS.md`（`~/.agents/AGENTS.md`），主会话在派发 subagent 时把适用规则写进任务提示；安装、更新、回滚见 `home/dot_agents/skills/README.md`。
- `AGENTS.md`、`docs/agents/`：给 agent 的项目事实——issue tracker、triage 标签、领域文档各在哪里。
- 测试：`bun test`。host 层用临时副本跑真 chezmoi，bootstrap 用 shim 记包管理器调用，都不碰真 HOME；macOS 的 Darwin/Homebrew 分支由 `.github/workflows/ci.yml` 在 `macos-latest` 上真实跑。

## Agent 约定

`home/dot_agents/AGENTS.md`（部署为 `~/.agents/AGENTS.md`）是全局约定，内容对所有项目通用；它是指导，不是自动强制机制。

- 加载：omp 主会话启动时读 `~/.agents/AGENTS.md`；任务子代理不继承任何 `AGENTS.md`，主会话按约定把适用规则写进任务提示；项目自己的 `AGENTS.md` 额外加载，monorepo 就近优先，仓库命令和约定优先；Codex / Claude Code 不读该路径，需要各自的全局文件（`~/.codex/AGENTS.md`、`~/.claude/CLAUDE.md`）指向它。
- 强制：真正的门禁放在各仓库的测试、lint、`crapper`、`dryer`、CI 或 pre-commit 里；本仓库目前没有 git hook，Codex / Claude Code 的全局链接也尚未创建（需要时手动建 symlink）。
- 不单独建 `workflow.md`：流水线、质量方法和 Definition of done 已在 `home/dot_agents/AGENTS.md`；这里只记录部署和生效范围，避免两份流程漂移。

## 规则

- rg 优先：user-facing 搜索 / 文件列举一律用 rg；例外见 `note.txt`。
- cron：chezmoi 没有 crontab 目标类型，条目写在 `home/dot_config/cron/crontab.tmpl`，由 `run_after_install-crontab.sh.tmpl` 装进用户 crontab。命令一律绝对路径：cron 的 PATH 里没有 `~/.local/bin`，也没有 mise shim。
- 注释只写代码看不出来的东西：一行原因、坑、不成文的约定。不复述路径，不叙述下一行，不写历史，不贴工具输出，不留注释掉的旧方案；`shortcut` 标记照留。
