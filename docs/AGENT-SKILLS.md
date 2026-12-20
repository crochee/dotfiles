# AGENT-SKILLS.md — 技能安装、版本更新与回滚

> 本机只有 omp 消费 skills。第三方技能**不要手改** `~/.agents/skills/` 里的文件；
> 更新走各自安装器。自建技能改 `~/.dotfiles/home/dot_agents/skills/`，再 `da` 部署。
> 全局调用约定在 `~/.agents/AGENTS.md`（chezmoi 源 `home/dot_agents/AGENTS.md`）。
> `docs/` 只存在于本仓，不部署到 `$HOME`。

## 0. 一张表

| 目标 | 命令 |
|---|---|
| 看装了哪些 | `npx skills@latest ls -g` / `omp skills list` |
| 看 mattpocock 现状 | `npx skills@latest ls -g` |
| 更新 mattpocock | `npx skills@latest update -g <name>...` |
| 更新 ub-mode | `npx skills@latest update -g ub-mode` |
| 更新 ub-mode 的三个闸门 | 改 `run_after_40-install-ub-mode-tools.sh` 里的 pin，再 `da` |
| 更新 ponytail | `npx skills@latest update -g <名单同 §3.5>` |
| 更新 deep-research | `da`（自建技能，走 chezmoi） |
| 看 omp 实际解析到哪个文件 | `omp read skill://<name> \| head -1` |
## 1. 来源与安装器

| 来源 | 安装器 | 源 | 落点 | 状态 |
|---|---|---|---|---|
| 自建 skills | chezmoi | `home/dot_agents/skills/` | `~/.agents/skills/<name>/` | git |
| `mattpocock/skills` | `npx skills`（vercel-labs） | GitHub `mattpocock/skills` | `~/.agents/skills/<name>/` | `~/.local/state/skills/.skill-lock.json` |
| `DietrichGebert/ponytail` | `npx skills` | GitHub `DietrichGebert/ponytail` | `~/.agents/skills/ponytail*/` | `~/.local/state/skills/.skill-lock.json` |
| `unclebob/ub-mode` | `npx skills` | GitHub `unclebob/ub-mode` | `~/.agents/skills/ub-mode/` | `~/.local/state/skills/.skill-lock.json` |

**自建技能与第三方技能不能同名**：两者都写 `~/.agents/skills/<name>/`，最后写的赢。

上游技能只认 `npx skills` 装的那些；`npx skills` 不认识的（ub-mode 的三个质量闸门
crapper / dryer / mutator）由本仓的 `home/.chezmoiscripts/run_after_40-install-ub-mode-tools.sh`
管（见 §3.4）。

本机无第三方插件技能（`omp plugin list` 为空）；全局调用约定在 `~/.agents/AGENTS.md`。

## 2. 当前台账（2026-12-20）

升级/装卸后同步改本节数量。

| 组件 | 数量 | 说明 |
|---|---|---|
| 自建 | 15 个 | 见 `home/dot_agents/skills/`，由 chezmoi 部署；含 `deep-research` |
| mattpocock | 27 个 | 上游 promoted：engineering 20 + productivity 7，见下表 |
| ub-mode | 1 个 | 上游 `unclebob/ub-mode`（MIT），同样用 `npx skills` 装；见 §3.4 |
| ponytail | 7 个 | 上游 `DietrichGebert/ponytail`（MIT）；6 个 AUTO + 1 个 user-invoked（`ponytail-task-to-pr`，v5.4.0 新增）；见 §3.5 |
| omp 插件 | 0 个 | `omp plugin list` 为空 |

实际加载 50 个 = `~/.agents/skills/` 50 个目录（自建 15 + mattpocock 27 + ub-mode 1 + ponytail 7），omp 插件 0 个。

进系统提示的是 33 个（自建 15 + 上游 AUTO 11 + ub-mode 1 + ponytail 6），另外 17 个上游技能**不在**系统提示里：
上游在 SKILL.md frontmatter 标了 `disable-model-invocation: true`，omp 据此把它们排除在
技能清单之外（实测：新会话里问「系统提示的 <skills> 块有哪些」，只回得出 33 个；
另外 17 个仍能用 `read skill://<name>` / `/skill:<name>` 取到）。
所以上游的 AUTO / user-invoked 划分**在本机是生效的**：那 17 个不抢自动触发位。
它们的模型侧发现路径是 `~/.agents/AGENTS.md` §2 的名字列表——那份清单是每个会话都加载的
user 级 context 文件，也是自建技能 `Not for` 段与上游技能分工的落点。

自建 15 个：`agent-engineering`、`api-design`、`architecture-design`、`brainstorming`、
`de-ai-tone`、`deep-research`、`frontend-design`、`golang-dev`、`k8s-operator`、
`legal-risk-auditor`、`local-k8s`、`python-dev`、`repo-wiki`、`rust-dev`、
`technical-writing`。

mattpocock 27 个（上游路径 `skills/engineering/<name>` 或 `skills/productivity/<name>`；
AUTO = 上游未标 `disable-model-invocation: true`，进系统提示、可被模型自动触发；
user-invoked = 上游标了它，不进系统提示，只能点名调用）：

| Skill | 上游目录 | 模式 | 用途 |
|---|---|---|---|
| `ask-matt` | engineering | user-invoked | 问上游作者本人的工程实践问答 |
| `code-review` | engineering | AUTO | 对 `HEAD` 与用户指定基准点之间的 diff 做双轴评审 |
| `codebase-design` | engineering | AUTO | 深模块 / 接缝的接口设计 |
| `diagnosing-bugs` | engineering | AUTO | bug 诊断循环（复现 → 定位 → 验证） |
| `domain-modeling` | engineering | AUTO | glossary / ADR 的术语与决策落地 |
| `grill-with-docs` | engineering | user-invoked | 别名入口：拷问 + 同步产出 ADR/glossary（= `grilling` + `domain-modeling`） |
| `implement` | engineering | user-invoked | 按 spec 或 tickets 实施 |
| `implement-spec` | engineering | user-invoked | 按已有 spec 实施 |
| `improve-codebase-architecture` | engineering | user-invoked | 架构改进建议 |
| `pr` | engineering | AUTO | PR 正文模板 |
| `prototype` | engineering | AUTO | 一次性逻辑/UI 原型 |
| `research` | engineering | AUTO | 快查：起后台 agent + 一手源 + 落一份 MD |
| `retro` | engineering | user-invoked | 复盘：给编码过程提改进建议 |
| `setup-matt-pocock-skills` | engineering | user-invoked | 上游脚手架：本地 issue-tracker 模板等 |
| `tdd` | engineering | AUTO | 红-绿-重构循环 |
| `to-spec` | engineering | user-invoked | 把当前对话与代码库理解转成 spec |
| `to-tickets` | engineering | user-invoked | 把 spec 拆成带验收标准的 tickets |
| `triage` | engineering | user-invoked | 问题分诊 |
| `wayfinder` | engineering | user-invoked | 需求太大、路径不清时定位下一步 |
| `wizard` | engineering | AUTO | 交互式 bash 向导（WSL URL、gh secret、.env） |
| `grill-me` | productivity | user-invoked | 别名入口：等价 `grilling` |
| `grilling` | productivity | AUTO | 按设计树逐轮拷问计划/决策，frontier 清空才停 |
| `handoff` | productivity | user-invoked | 写交接文档，让新 agent 接手当前会话 |
| `teach` | productivity | user-invoked | 多会话教学工作区（`lessons/` + 格式文件） |
| `to-questionnaire` | productivity | user-invoked | 向他人收集决策 |
| `wait-what` | productivity | user-invoked | 对方没听懂时重讲一遍 |
| `writing-for-agents` | productivity | AUTO | 写给 agent 消费的文档（skill / AGENTS.md / CLAUDE.md） |

研究技能并存（本机两个 AUTO 研究技能）：

| Skill | 来源 | 模式 | 用途 |
|---|---|---|---|
| `deep-research` | 自建 | AUTO | 证据优先的深度研究：自适应 effort（quick→exhaustive）+ 证据台账 + 反证检索 + 每条结论打标签（`single-source`/`contested`/`stale`）；纯标准库脚本。源码 `home/dot_agents/skills/deep-research/` |
| `research` | 上游 | AUTO | 快查：后台 agent 读一手源，落一份 MD，无台账与不确定性标签 |

两者分工写在 `~/.agents/AGENTS.md` §3：结论要经得起推敲用 `deep-research`，查资料用 `research`。

**故意不装**：上游非 promoted 目录。`in-progress/` 8 个（`chief-of-staff`、`claude-handoff`、
`loop-me`、`setup-ts-deep-modules`、`software-factory`、`writing-beats`、`writing-fragments`、
`writing-shape`）、`misc/` 4 个（`git-guardrails-claude-code`、`migrate-to-shoehorn`、
`scaffold-exercises`、`setup-pre-commit`）。上游 `deprecated/` 只剩一个 README，没有技能。
`-s '*'` 会把这 12 个也装进来，别用（见 §5）。

## 3. 安装

### 3.1 自建技能

```bash
# 新 skill：直接写进 chezmoi 源，避免 ~/.agents 成为第二个真身
mkdir -p ~/.dotfiles/home/dot_agents/skills/<name>
$EDITOR ~/.dotfiles/home/dot_agents/skills/<name>/SKILL.md
da            # diff-then-apply
```

`SKILL.md` 必须有一层目录：`~/.agents/skills/<name>/SKILL.md`，omp 不递归发现。

**从源里删文件后要清部署目录**：chezmoi 不删源里已删的目标文件，`chezmoi diff` 也不报漂移，
残留留在 `~/.agents/skills/<name>/` 里。`da`/`daf` 跑完 `chezmoi apply` 会调
`bin/prune-orphans` 清理它（只清本仓自建技能目录，上游技能与用户自己的二进制不动）；
单独跑用 `bin/prune-orphans [--dry-run]`。

自建技能的前置检查：frontmatter 只允许 `name`、`description`、`license`、`compatibility`、
`metadata`、`allowed-tools` 六个键。`version` 放 `metadata` 里；顶层写 `version` 会被
`agentskills validate` 判不合格（见 §4.6）。

### 3.2 mattpocock

上游 39 个目录 = promoted 27（`skills/engineering/` 20 + `skills/productivity/` 7）
+ `in-progress/` 8 + `misc/` 4。先看清单：

```bash
npx skills@latest add mattpocock/skills --list
```

按名字装，**必须同时带 `-g`、`-a pi` 和 `-s`**：`-g` 是全局 scope，`-a pi` 指定落点
`~/.agents/skills/`（不带 `-a pi` 时 CLI 会挑别的 target，并给 Claude Code 建
`~/.claude/skills/` 软链目录，见 §5），`-s` 显式列名字（`-s '*'` 会把 `in-progress/` 与
`misc/` 那 12 个也装进来）。

```bash
npx skills@latest add mattpocock/skills -g -y -a pi \
  -s ask-matt -s code-review -s codebase-design -s diagnosing-bugs -s domain-modeling \
  -s grill-with-docs -s implement -s implement-spec -s improve-codebase-architecture -s pr \
  -s prototype -s research -s retro -s setup-matt-pocock-skills -s tdd -s to-spec \
  -s to-tickets -s triage -s wayfinder -s wizard \
  -s grill-me -s grilling -s handoff -s teach -s to-questionnaire -s wait-what -s writing-for-agents
```

装完必须确认 `~/.claude/skills` 不存在（有就 `rm -rf`，真身仍在 `~/.agents/skills/`），
并核对完整安装后的 `ls ~/.agents/skills | wc -l` 为 50。

### 3.3 deep-research

**自建**，不走 npx。源码在 `home/dot_agents/skills/deep-research/`，由 chezmoi 部署到 <!-- scan: ignore E3 标题是章节名，首行给的是安装方式和源码位置 -->
`~/.agents/skills/deep-research/`。

源码树（`references/` 6 篇，`scripts/` 纯标准库，`tests/` 不部署到别处）：

```
home/dot_agents/skills/deep-research/
├── SKILL.md
├── agents/openai.yaml
├── references/{research-protocol,source-quality,query-playbook,academic-sources,report-template,evaluation}.md
├── scripts/research_ledger.py
└── tests/{run.py}
```

部署与自检：

```bash
da                                     # diff-then-apply
python3 ~/.agents/skills/deep-research/tests/run.py                    # 期望：OK
uvx --from skills-ref agentskills validate ~/.agents/skills/deep-research  # 期望：Valid skill
```

台账 run 目录统一用 `~/.local/state/research_runs`：

```bash
python3 ~/.agents/skills/deep-research/scripts/research_ledger.py init \
  --question "<问题>" --out-dir ~/.local/state/research_runs --effort standard
```

### 3.4 ub-mode

**上游技能**，走 `npx skills`（同 §3.2 的规矩：`-g -y -a pi -s` 一起给）：

```bash
npx skills@latest add unclebob/ub-mode -g -y -a pi -s ub-mode
```

上游 README 只教人「把 SKILL.md 拷进技能目录」，所以 `npx skills` 是这里唯一顺手的安装器；
装完 `~/.agents/skills/ub-mode/` 里是上游原样的 `SKILL.md` + `README.md` + `LICENSE`，
**不要手改**（改了会被下次 `update -g ub-mode` 冲掉，见 §5.9）。

SKILL.md 正文提到三个质量闸门（crapper / dryer / mutator），但上游不提供安装器，
而且它们**不在 PyPI 上**：`crapper` 404，`dryer` 与 `mutator` 在 PyPI 上是同名的无关包。
所以本仓用 `uv tool install` 直接装上游 git commit，落在 `~/.local/bin/`（PATH 内）：

| 闸门 | 上游 | pin（commit） |
|---|---|---|
| `crapper` | `unclebob/crapper` | `fdd0c01387e4211c74b23c2cdd11c06d90883838` |
| `dryer` | `unclebob/dryer` | `ad371d460854b937039410d2c3889a4da94a753a` |
| `mutator` | `unclebob/mutator` | `264dc965fa79b60942018143e7e323b517635a69` |

pin 与安装逻辑都在 `home/.chezmoiscripts/run_after_40-install-ub-mode-tools.sh`：
每次 `chezmoi apply` 跑一次，先读 `uv` 的 receipt 看 rev 对不对，对得上就跳过（不联网），
对不上或没装才重装。mutator 要 import crapper 取函数名，所以 crapper 同时装进 mutator 的环境。

```bash
da                                            # diff-then-apply（顺带装闸门）
command -v crapper dryer mutator              # 期望：三个都在 ~/.local/bin
uv tool list                                  # 期望：crapper / dryer / mutator 各 v0.1.0
```

`mutator` 认的是「环境里能 import crapper」，跟上游 README 说的「把 crapper 克隆到 mutator 旁边」
是两条路：前者不用克隆，后者要维护两份源码。


### 3.5 ponytail

**上游技能**，当前 7 个：6 个 AUTO，`ponytail-task-to-pr` 标 `disable-model-invocation: true`
（user-invoked，v5.4.0 新增，需 `gh` CLI 且只由用户点名触发），装法同 §3.2 的规矩。上游自带
十几种宿主的 adapter（`.cursor/`、`.windsurf/` 等），omp 用不到它们，`npx skills` 只取
`skills/<name>/SKILL.md`，其余不落地：

```bash
npx skills@latest add DietrichGebert/ponytail -g -y -a pi \
  -s ponytail -s ponytail-audit -s ponytail-debt -s ponytail-gain -s ponytail-help -s ponytail-review -s ponytail-task-to-pr
```

它没有随附的可执行工具（`ponytail-task-to-pr` 另需已登录的 `gh` CLI）；与 ub-mode 的分工
（Ponytail 管「做多少」、ub-mode 管「做得对不对」）写在 `~/.agents/AGENTS.md` §3 的阶段路由里。

## 4. 更新

### 4.1 检查

```bash
npx skills@latest ls -g
omp skills list
omp read skill://no-such-skill 2>&1 | head -2   # 列出实际加载的 skill 名
```

**不要用 `npx skills@latest check`。** 2026-11-01 实测：本机在 agent 内运行时，它不只是检查，
而是直接更新了 lock 里全部 18 个陈旧条目、把它们装回 `~/.agents/skills/`。要看版本用 `ls -g`。

### 4.2 mattpocock

只更新已装的名字，不要裸 `update -g`（lock 里还有已删技能的陈旧记录）；
名字清单照抄 §3.2 安装命令的 `-s` 参数逐个列出：

```bash
npx skills@latest update -g <名单同 §3.2>
```

### 4.3 deep-research

自建技能，更新走 chezmoi，没有独立安装器：

```bash
git -C ~/.dotfiles pull && da       # 取上游改动并 diff-then-apply
```

要回退某个版本：`git -C ~/.dotfiles revert <commit> && da`（见 §6）。

### 4.4 ub-mode

技能本身走上游安装器（跟 §4.2 同样的理由：只点名更新，不裸 `update -g`）：

```bash
npx skills@latest update -g ub-mode
```

三个闸门没有独立安装器，pin 在本仓的脚本里：改
`home/.chezmoiscripts/run_after_40-install-ub-mode-tools.sh` 里的 SHA，再 `da`。
脚本读 `uv` 的 receipt 判 rev，对得上就跳过，所以没改 pin 时 `da` 不联网。

### 4.5 ponytail

只点名更新 7 个名字（名单同 §3.5），别裸 `update -g`：

```bash
npx skills@latest update -g ponytail ponytail-audit ponytail-debt ponytail-gain ponytail-help ponytail-review ponytail-task-to-pr
```

### 4.6 更新后验收

```bash
npx skills@latest ls -g                    # 期望：mattpocock 组 27 行、General 组 23 行
ls ~/.agents/skills | wc -l                # 期望：50
omp skills list | wc -l                    # 期望：50
omp plugin list                            # 期望：空（本机不再有插件技能）

omp read skill://to-spec | head -1         # 期望：[Skill file: …/.agents/skills/to-spec/SKILL.md]
omp read skill://tdd | head -1              # 同理指向 ~/.agents/skills/tdd
omp read skill://research | head -1        # 同理指向 ~/.agents/skills/research
omp read skill://grill-with-docs | head -1  # user-invoked 也能解析
omp read skill://deep-research | head -1    # 期望指向 ~/.agents/skills/deep-research
omp read skill://ub-mode | head -1         # 期望指向 ~/.agents/skills/ub-mode
omp read skill://ponytail | head -1        # 期望指向 ~/.agents/skills/ponytail
omp read skill://ponytail-task-to-pr | head -1  # 期望指向 ~/.agents/skills/ponytail-task-to-pr

ls ~/.agents/skills/deep-research/         # 期望：SKILL.md agents evals references scripts tests
```

进系统提示的技能数（user-invoked 的 17 个不在其中）：

```bash
cd /tmp && omp -p --mode=text --no-session --cwd /tmp \
  "List every skill name that appears in the <skills> block of your system prompt, one per line." \
  | grep -cx 'ponytail-review'   # 期望：1。模型偶发漏列，逐名校验比计数可靠；应为 33 = 50-17
```

上游技能的 lock 记录（`.skill-lock.json` 里应正好 27 条 mattpocock + 1 条 ub-mode + 7 条 ponytail）：

```bash
jq -r '.skills | keys[]' ~/.local/state/skills/.skill-lock.json | sort
```

ub-mode 的文件与上游一致（blob SHA 相同），三个闸门 rev 与 pin 一致：

```bash
git hash-object -t blob ~/.agents/skills/ub-mode/SKILL.md
curl -fsSL https://api.github.com/repos/unclebob/ub-mode/contents/SKILL.md | jq -r .sha

for t in crapper dryer mutator; do grep -o 'rev=[0-9a-f]*' ~/.local/share/uv/tools/$t/uv-receipt.toml; done
```

自建技能过一遍规格闸门（frontmatter 只允许六个键；`version` 必须在 `metadata` 里）：

```bash
uvx --from skills-ref agentskills validate ~/.agents/skills/deep-research   # 期望：Valid skill
python3 ~/.agents/skills/deep-research/tests/run.py                       # 期望：OK
chezmoi diff ~/.agents/skills/deep-research                                # 期望：无输出
```

上游文件与上游一致（blob SHA 与 GitHub API 的 `.sha` 相同）：

```bash
git hash-object -t blob ~/.agents/skills/grilling/SKILL.md
curl -fsSL https://api.github.com/repos/mattpocock/skills/contents/skills/productivity/grilling/SKILL.md | jq -r .sha
```

## 5. 坑

1. **裸 `add` 在 agent 里会全装到当前项目。** `npx skills` 检测到 `CLAUDECODE=1` 等标记后自动
   设 `-y`，跳过选择与 scope 询问，默认 **project**（`./.agents/skills/`），38 个全下。
   永远显式 `-g -s`。
2. `-s '*'` 不是「装上游 promoted 的 27 个」，CLI 按目录递归发现 38 个（含 `in-progress/` 8 个、
   `misc/` 4 个）。要 promoted 就把 27 个名字逐个列出来。
3. **`disable-model-invocation: true` 在本 harness 真的会隐藏技能。** 上游用它表示「只能人手动触发」，
   omp 据此把技能排除在系统提示的技能清单之外。上游 27 个里有 16 个是 user-invoked
   （见 §2 表的「模式」列）；它们仍能用 `read skill://<name>` / `/skill:<name>` 取到，
   但模型不会自己想到它们——模型侧的名字清单在 `~/.agents/AGENTS.md` §2。
   对照实验：在临时项目里放四个技能，只有带 `disable-model-invocation: true` 的两个不出现在系统提示里；
   `agents/openai.yaml` 里的 `policy.allow_implicit_invocation: false` 不起作用。
4. **上游技能正文写 `Call the Skill tool with "X"`，本 harness 没有 `Skill` 工具。** 等价写法是
   `read skill://X`。两个纯别名技能正文只有这一行：`grill-me`（等价 `grilling`）、
   `grill-with-docs`（等价依次 `grilling` + `domain-modeling`）。读到它们时按别名展开即可。
5. **不带 `-a pi` 时 npx 会建 `~/.claude/skills/` 软链目录。** 只选中 claude-code 目标才会建，
   但 omp 优先解析 `~/.claude/skills/`（`~/.omp/agent/config.yml` 的 `skills.enableClaudeUser: true`），
   留着会让 `omp read skill://X` 指向那里。装完一律 `rm -rf ~/.claude/skills`（真身仍在
   `~/.agents/skills/`），删后 omp 回到 `~/.agents/skills/`。
6. `.skill-lock.json` 会保留已删除技能的记录；判断实际安装看 `ls -g`，不要只看 jq。
7. 本机 omp 走 XDG 根 `~/.local/share/omp/plugins`；旧 `~/.omp/plugins` 已清理。
   换机器时先 `omp plugin list` 确认生效根，别按旧路径排查。
8. 安装摘要里的 `Failed to install N` 不等于失败：那是 PromptScript 目标不支持 `-g` 的逐目标报错，
   universal/agents 目标已经写进 `~/.agents/skills/`。判定用目录内容或 `npx skills ls -g`。
9. **自建技能与第三方技能不能同名。** `npx skills` 与 chezmoi 都写 `~/.agents/skills/<name>/`，
   谁后写谁赢，`chezmoi apply` 会把 npx 装的版本覆盖掉，npx 的 update 又会把 chezmoi 的版本盖掉。
   迁移一个技能到自建时，先 `npx skills@latest remove -g <name> -y` 腾出路径，再建 chezmoi 源。
10. **自建技能的 frontmatter 只有六个键。** `name`、`description`、`license`、`compatibility`、
    `metadata`、`allowed-tools`。顶层写 `version` 会被 `agentskills validate` 判不合格
    （`Unexpected fields in frontmatter: version`）；版本号放 `metadata.version`。
    规格闸门：`uvx --from skills-ref agentskills validate ~/.agents/skills/<name>`。
11. **改了 `~/.agents/AGENTS.md` 要重开会话。** omp 在 session 启动时装载 context 文件，
    热会话里读到的还是旧版本。同理，技能列表变化（增删技能、装卸插件）也要重开会话才反映到
    system prompt。
12. **ub-mode 的三个闸门不在 PyPI 上，别按包名装。** `crapper` 在 PyPI 404；`dryer`
    （"coerce and serialize data structures"）和 `mutator`（"Mutates the value of a however
    nested dictionary"）是同名的无关包——`pip install dryer` 装到的是别的东西。
    只能从上游 git 装，本仓脚本做的就是这件事。
13. **闸门不是 mise 管的。** `mise` 是本仓工具版本的唯一来源，但这三个没有 mise 可用的后端
    （`pypi:` 后端 404，本机 `uv:` 后端因 vfox 的 lua 插件缺失直接报错），所以单独用
    `uv tool install` 装，pin 写在 `run_after_40-install-ub-mode-tools.sh` 里。
    代价是 `mise upgrade` 管不到它们。

## 6. 回滚 / 卸载

```bash
# 上游 mattpocock：按名字移除（同时清 lock 记录与目录）
npx skills@latest remove -g to-spec tdd research

# 上游 ub-mode：同上
npx skills@latest remove -g ub-mode

# 上游 ponytail：同上（7 个名字一起删）
npx skills@latest remove -g ponytail ponytail-audit ponytail-debt ponytail-gain ponytail-help ponytail-review ponytail-task-to-pr

# ub-mode 的三个闸门：删 uv tool（脚本还在，下次 apply 会装回来）
uv tool uninstall crapper dryer mutator

# 自建技能：回退 dotfiles 即可
git -C ~/.dotfiles revert <commit> && da
```

整栈回滚：`git -C ~/.dotfiles revert <commit> && da`，再按 §3.2 重装上游，最后
`rm -rf ~/.claude/skills`（如果被建出来）。

Trae CN 旧副本已清理，需要时从备份恢复：
`tar -C ~/.trae-cn -xzf ~/.local/share/skill-cleanup-backups/trae-skills-2026-11-01.tgz`。

## 7. 自建技能写作标准

15 个自建技能（`home/dot_agents/skills/`）共同遵守下面五条。它们来自 Agent Skills 开放规格
（frontmatter 与目录结构）加本仓的两条额外约束（常驻 token 预算、零 harness 依赖）。

### 7.1 frontmatter

只允许六个键：`name`、`description`、`license`、`compatibility`、`metadata`、`allowed-tools`。
本仓 15 个统一 `license: MIT`，版本写在 `metadata.version`（加引号的 `"x.y.z"`），改内容就
bump 一个 minor。

```bash
uvx --from skills-ref agentskills validate ~/.agents/skills/<name>   # 期望：Valid skill
```

### 7.2 description

三段式，一行写完，≤1024 字符：

```
<产出物>。Use when <场景 + 可检索关键词>。Not for <排除项>。中文：<中文关键词>
```

- `Not for` 段点名邻接技能（`api-design`、`technical-writing` …），描述之间互相排斥，触发才分得开。
- 中文触发行让中文提问也能命中；已经用中文写的 description 不必再加。
- `name` 必须等于目录名，全小写、单词间单连字符。

### 7.3 body ≤150 行

计的是 frontmatter 之后的行：

```bash
for f in home/dot_agents/skills/*/SKILL.md; do
  printf '%4d %s\n' "$(awk '/^---$/{c++;next} c>=2' "$f" | wc -l)" "$f"
done | sort -rn | head -3        # 期望：最大 ≤150
```

body 只放「什么时候用、按什么顺序做、每步的退出标准、交付物、验收清单」。表格、对照表、长示例
下沉到 `references/`，body 里留一到三行指针。

### 7.4 零 harness 依赖

技能在任意 agent 下都要能读：不写宿主工具名、URI 协议、部署路径、插件名。

```bash
rg -n --no-heading '(skill://|xd://|agent://|\bomp\b|~/\.agents|/home/crochee|Claude Code|\bCodex\b|\bGemini\b|`grilling`|`prototype`|`research`|`ask-matt`|`code-review`|`codebase-design`|`diagnosing-bugs`|`domain-modeling`|`grill-me`|`grill-with-docs`|`handoff`|`improve-codebase-architecture`|`setup-matt-pocock-skills`|`tdd`|`to-spec`|`to-tickets`|`triage`|`wayfinder`|`writing-for-agents`)' \
  home/dot_agents/skills --glob 'SKILL.md' --glob 'references/**'
```

自建技能不引用第三方技能名：上游技能可能不在别的机器上装，`Not for` 段只点名**自建**的邻接技能。
黑名单只收上游技能名，且都用反引号包住，避免命中正文里的普通词；`implement`、`pr`、`retro`、
`teach`、`to-questionnaire`、`wait-what`、`wizard` 是常用词，不进黑名单。

唯一的历史例外是 `api-design` 讲分页时用到的 `Cursor` 一词（泛指分页游标，不是编辑器），它不在
这个正则的命中范围里；加载技能一律写成「the way your agent loads it」。期望：无输出（`rg` 退出码 1）。

### 7.5 references 与链接

`references/` 一层深，正文用相对路径 `references/<file>.md`；每个 reference 开头一句 <!-- scan: ignore E3 标题里的 references 指章节主题，首行说的是目录层级 -->
「Load this reference when: …」，并在 `## References` 表里有一行。模板放 `assets/`。

## 8. 变更记录

### 2026-12-20 — 开发技能接入 `mutator`（提交 `4afe599`）

6 个自建开发技能把 `mutator` 定为默认变异测试入口，未改其它技能：

| Skill | 版本 | 改动落点 |
|---|---|---|
| `golang-dev` | 2.4.0 → 2.5.0 | `references/testing.md` 的 Testing the tests 节；`SKILL.md` 的 References 描述 |
| `python-dev` | 2.3.0 → 2.4.0 | `references/testing.md` 的 Mutation testing 节（工具表新增 `mutator` 行）；`SKILL.md` 的 Review Mode 与 Sources |
| `rust-dev` | 2.6.0 → 2.7.0 | `references/testing.md` 的 Mutation testing 节（`mutator` + `cargo-mutants` 两套变异体）；`SKILL.md` 的 References 描述 |
| `frontend-design` | 2.3.0 → 2.4.0 | `references/testing.md` 新增 Mutation 节、决策表行、命令表；`SKILL.md` 的 References 描述 |
| `k8s-operator` | 3.1.0 → 3.2.0 | `references/testing.md` 新增 Mutation: the decision layer 节、决策表行、命令表；`SKILL.md` 的 References 描述 |
| `agent-engineering` | 1.2.0 → 1.3.0 | `references/evals.md` 新增 Mutation-testing the deterministic parts 节；`SKILL.md` 的 References 描述 |

各技能内统一的口径（均有实测依据，细节写在各自 `references/`）：

- 退出码：`2` = baseline 失败（未记录任何结果）；`3` = 至少一个 mutant 存活；`0` = 全杀**或什么都没跑**（例如覆盖率命令没跑到测试，所有 site 标 uncovered）。
- `killed` 判据是测试命令失败或超时（10× baseline，下限 2s），**不等于**有断言触发：编译失败（实测 Go 字符串 `+` → `-` 判 KILLED）与卡死都记为 killed。
- uncovered site 不运行、不计分；score = killed / (killed + survived)。
- Python 的 baseline 在项目根用项目解释器跑；未安装的 `src/` 布局需在 `--test-command` 里加 `PYTHONPATH=src`（实测 exit 2）。
- 范围与限制：`mutator` 只做操作符 / 一元 / 布尔 / `0`、`1` 常量变异，不删语句、不改返回值——语句级变异仍留给 `mutmut` / `cargo-mutants` / `gremlins`。
- `--changed` 只在 git 仓库内可用（仓库外报 `fatal: not a git repository`）。

未纳入：`local-k8s`（纯 shell/YAML，`mutator` 不支持）；`api-design`（不负责测试策略层）；`ub-mode` 是上游第三方技能，按 §1 不改。

验收：6 个技能 `uvx --from skills-ref agentskills validate ~/.agents/skills/<name>` 全过；§7.4 的 `rg` 闸门无新增命中（既有的 `rust-dev/SKILL.md` `llmposter` 行除外）；`chezmoi apply --exclude=scripts` 只部署这 12 个文件，`chezmoi diff` 为 0。
