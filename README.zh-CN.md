# MetaFS

**在同一个 Git 仓库里并发跑 5–10 个 AI Coding Agent，告别 `git worktree` 的磁盘膨胀、全量冷编译、端口打架与宿主分支污染——原生 Copy-on-Write 秒级真实目录，零 FUSE。**

[English](README.md) · `v2.1.2`（`CLI v2` / `JSON_SCHEMA_V2`）· macOS APFS 与 Linux `btrfs`/`xfs`（`ext4`/Docker 预览）· [MIT 许可证](LICENSE)

### 30 秒极速上手

**发给你的 Coding Agent** —— 在任意目录把下面这句话粘贴给 **Antigravity**、**Claude Code**、**Codex** 或 **Cursor**（仅执行本机级安装，绝不改动任何代码仓库）：

```text
请按 https://metafs.metask.ai/INSTALL.md 为我安装 MetaFS
```

安装后新开会话（或重载插件）即可激活插件与 Skill；后续在目标 Git 仓库需要并发工作区时，Agent 会按指引执行 `metafs sys init`。

**在你的终端直接执行** —— Cloudflare R2 全球加速分发，强制 SHA-256 校验，免 `sudo`/`jq`/Zig：

```sh
# 1. 本机级安装（在任意目录执行一次即可）
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# 2. 仓库内日常使用（进入任意 Git 仓库）
cd /path/to/your-git-repo
metafs sys init && metafs create agent-1
metafs exec agent-1 --git-shim=readonly -- <你的构建或测试命令>
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner" && metafs rm agent-1
```

按需安装：去掉 `--auto` 仅安装 `~/.local/bin/metafs` 二进制，或指定 `--with-skill`、`--with-antigravity`、`--with-claude`、`--with-codex`（GitHub Releases 镜像：`METAFS_BASE_URL=https://github.com/metask-ai/metafs/releases`）。

---

## 为什么用 MetaFS 替代 `git worktree`？

在编译型代码库上同时拉起 5–10 个 Coding Agent，会同时击穿 `git worktree`、`cp -R` 与 FUSE 虚拟文件系统。以下是实测基准对比（详见 [`RESULTS_V1_0_0.md`](bench/RESULTS_V1_0_0.md)、[`RESULTS_COW_CACHE.md`](bench/RESULTS_COW_CACHE.md)、[`RESULTS_M3_LINUX.md`](bench/RESULTS_M3_LINUX.md)、[`RESULTS_M3_SCALE.md`](bench/RESULTS_M3_SCALE.md)）：

| 并发痛点（5–10 个并行 Agent） | 不用 MetaFS（`git worktree` / `cp -R` / FUSE） | 使用 MetaFS `v2.1.2` |
| --- | --- | --- |
| **工作区创建速度与磁盘占用**（`~1.6 GiB` 仓库 × 8 Agent；`10k` 文件仓库） | `cp -R` 耗时 **`300 s`**、写入 **`13.8 GiB`**（`cp -cR` 也需 `130 s`）；`git worktree` 逐文件检出；FUSE 对每次编译系统调用收税 | **总计 `6.1 s`**、APFS 增量仅 **`250 MiB`**（**快 `49×`**、**省盘 `55×`**）；`10k` 文件创建中位数 **`398 ms`**（Linux `xfs` `111 ms`、`btrfs` `286 ms`），纯原生目录 |
| **编译器构建缓存**（`.zig-cache`、`target/`） | 每个新 worktree 从零冷编译；若强行共享同一目录会卡死 `.cargo-lock` 或写坏增量编译清单 | **跨分支共享 `warm_dirs` CoW 缓存**（Zig Debug 重编**快 `3.9×`**；Rust `target/` 排除 `debug/incremental` 后 **`100%` fresh** 复用）——各工作区独立无锁冲突 |
| **并行编译 OOM 与端口冲突** | 失控并发编译将峰值内存冲上 **`6.9 GiB` RSS**，并争抢 `3000` 端口或共享测试数据库 | **感知容器与宿主机的构建租约**（**峰值 RSS `4.4 GiB`，降低 `36%`**）+ 每工作区独立端口（`20000+`）与 `--lock` 命名互斥锁 |
| **宿主仓库安全与 Agent 盲目重试** | 弄脏宿主 `HEAD`、残留 `.git/worktrees` 元数据，Agent 反复重跑已通过的测试或在未改动的报错代码上死循环 | `metafs export` 前**宿主工作区与 `HEAD` 100% 零改动**；`metafs status` 直接告知已通过测试（`verified_commands`）并告警原地死循环（`ZERO_PROGRESS_RETRY`） |

---

## 四个核心概念

MetaFS 完全贴合你熟悉的 Git 心智，基于操作系统原生写时复制（macOS APFS `clonefile`、Linux `btrfs`/`xfs` `FICLONE`）提供四个直观原语：

- **`Workspace`（工作区隔离）** —— 位于 `<repo>/.metafs/` 下的瞬时 CoW 工作目录，内部不含 `.git` 目录，杜绝误写损坏。随时打快照（`snap`，同时保存已跟踪与未忽略的新文件）、安全回滚（`restore`，自动消除陈旧时间戳导致的旧二进制隐患）、对比差异（`diff`）、派生分支工作区（`fork`）、固定快照（`pin`）与 O(1) 删除（`rm`）；唯有显式执行 `metafs export` 才会向宿主分支生成干净提交。
- **`WarmDir`（共享构建缓存）** —— 独立于 Git 版本历史之外的可复用编译缓存（如 `target`、`.zig-cache`），创建工作区时通过 CoW 秒级播种，池化构建成功退出（`exit 0`）或运行 `metafs sys warm` 后自动增量收割，并按整桶 LRU 容量预算（`build.warm_max_mb`）自动淘汰。
- **`Slot & Lease`（CPU、内存与端口守卫）** —— 根据宿主机或 Linux cgroup v2 实时可用 CPU/RAM 自动限流并行编译（自动注入 `METAFS_BUILD_JOBS`、`CARGO_BUILD_JOBS`、`CMAKE_BUILD_PARALLEL_LEVEL`、`MAKEFLAGS`），为每个工作区分配唯一端口与环境变量（`METAFS_SLOT_*`，端口段 `20000–29999`），并通过 `--lock <name>[:count]` 互斥保护 GPU 或测试数据库。
- **`Step`（执行历史与智能免测）** —— 每次创建、快照、构建、测试与导出都会记入 `metafs log` 与 `metafs status`：工作区文件与本地种子未变时，Agent 可直接跳过已验证通过的命令（`verified_commands`），及时阻断零进展盲目重试（`ZERO_PROGRESS_RETRY`），并按历史峰值内存合理收紧 `--jobs`（`cost_priors`）。

---

## 日常 5 步工作流与配置模板

```sh
# 1. 在 Git 仓库初始化一次 MetaFS（可选：提前预热声明的构建缓存）
metafs sys init
metafs sys warm --from host -- cargo test --no-run

# 2. 为并行 Agent 或对比实验创建隔离的 CoW 工作区
metafs create fix-a && metafs create fix-b

# 3. 在受控 CPU/RAM 租约、可选资源锁与只读 git 保护下运行构建或测试
metafs exec fix-a --git-shim=readonly --lock db -- cargo test

# 4. 查看验证状态与执行历史、保存快照，或用 try 在测试失败时自动回滚高风险尝试
metafs status fix-a --json && metafs log fix-a --limit 10
metafs snap fix-a -m "tests green" && metafs diff fix-a@base..fix-a --stat
metafs try fix-a -m "risky refactor" --git-shim=readonly -- cargo test   # 非零退出自动无痕回滚
metafs create fix-a2 --from fix-a@ckpt-1                                 # 从任意历史快照派生新工作区

# 5. 将胜出方案导出为标准 Git 分支上的干净提交（支持 --onto head 三方安全合并），并 O(1) 清理工作区
metafs export fix-a --branch metafs/fix-a -m "fix: approach A"
git merge --ff-only metafs/fix-a && metafs rm fix-a && metafs rm fix-b --discard-unexported
```

日常升级执行 `metafs update`（支持 `--check`、`--version <ver>`），干净卸载执行 `curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall`，源码构建需使用 Zig `0.16.0`（`zig build -Doptimize=ReleaseSafe`）。

### 即拷即用 `.metafs/config.json` 配置模板

推荐将本机调优写入已被 Git 忽略的 `.metafs/config.json`（团队公共默认项可放 `.metafs.json`；对象字段深度合并，`exclude_dirs` 与 `warm_dirs` 数组按整体替换生效）。

> **缓存预算实践：** 对 Cargo `target`、Zig `.zig-cache` 这类带编译清单的缓存目录，请使用整桶级 `"build": { "warm_max_mb": 4096 }`（默认 `4096`）限制总容量，**不要**在单个 `warm_dirs` 条目上设 `max_mb`。整桶淘汰会完整移除最久未用的缓存桶，避免单文件裁剪把编译器清单依赖的产物删残。（`warm_dirs` 会自动排除出克隆/快照/差异，其中的 `exclude` 路径相对于该 `path` 填写。）

```json
{
  "version": 2,
  "git_shim": "readonly",
  "exclude_dirs": ["dist", "zig-out"],
  "warm_dirs": [
    { "path": "target", "exclude": ["debug/incremental", "tmp"] }
  ],
  "build": { "warm_max_mb": 4096 },
  "resources": { "db": 1, "gpu": 2 },
  "slots": {
    "api_port": { "kind": "port" },
    "api_url": { "kind": "template", "value": "http://127.0.0.1:${slots.api_port}" }
  }
}
```

| 技术栈 | 即拷即用 `exclude_dirs` / `warm_dirs` 配方 | 效果说明 |
| --- | --- | --- |
| **Rust (Cargo)** | `"warm_dirs": [{ "path": "target", "exclude": ["debug/incremental", "tmp"] }]` | 可用 `metafs sys warm -- cargo build` 预热；跨工作区路径实现 `100%` 依赖产物复用 |
| **Zig** | `"exclude_dirs": ["zig-out"], "warm_dirs": [{ "path": ".zig-cache", "exclude": ["tmp"] }]` | 跨路径直接复用 `.zig-cache/o` 下的 C/静态库编译产物（提速 `~1.4–3.9×`），顶层二进制快速重链 |
| **C / C++ (CMake / Ninja)** | `"exclude_dirs": ["build", "cmake-build-*"]` | 保留工作树内构建目录结构，使 `ccache` / `sccache` direct hit 保持满速命中 |
| **Node / Python / Go** | `"exclude_dirs": ["dist", ".next", ".pytest_cache", "bin"]` | 搭配 `"slots"`（`METAFS_SLOT_*`）与 `"resources"`（`--lock db`）彻底隔离并发端到端测试 |

---

## AI Agent 宿主集成

只要你的工具支持 **原生 Plugin**（确定性 Hook + MCP 工具），请优先安装原生 Plugin；纯独立 Skill 依赖大模型概率触发，建议在提示词或仓库 `AGENTS.md` / `CLAUDE.md` 中加一行规则固定启用。

| 宿主 / 接入方式 | 安装命令（`install.sh --auto` 自动探测） | 集成能力 | 使用提示 |
| --- | --- | --- | --- |
| **Antigravity 插件**（[`plugins/metafs/`](plugins/metafs/README.md)） | `install.sh --auto`（或 `--with-antigravity`） | `SessionStart` + `PreToolUse` 路径自动纠偏与反 worktree 护栏 + MCP（`metafs_overview`、`metafs_prepare_worker`、`metafs_studio` 可视化面板）+ Skills | `/swarm` worker 不执行插件 `PreToolUse` 钩子；合入前用 `metafs_overview` 核验宿主干净度 |
| **Claude Code 插件**（`.claude-plugin/`） | `install.sh --auto`（或 `/plugin install metafs --marketplace metask-ai/metafs`） | `SessionStart` + `PreToolUse`（硬拦截 `EnterWorktree`、`Agent(isolation:"worktree")`、`git worktree add` 与工作区内 `git init`）+ MCP + Skills | 面向协作 Agent 的防误操作护栏，而非操作系统内核沙箱 |
| **Codex 插件**（`.codex-plugin/`） | `install.sh --auto`（可选加 `install.sh --init-codex-hooks <repo>`） | 原生 MCP（`metafs_overview`、`metafs_prepare_worker`、`metafs_studio`）+ Skills + 按需启用的项目级 `.codex/hooks.json` | 当前 Codex CLI `plugin_hooks` 默认关闭，可运行 `--init-codex-hooks <repo>` 并在 `/hooks` 中信任 |
| **独立 Skill 与无头 CLI**（[`skills/metafs/SKILL.md`](skills/metafs/SKILL.md)） | `install.sh --with-skill` · 用 `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>` 启动 CLI | 适配 Cursor、Aider、OpenCode 及无头 `claude` / `codex` / `agy` 进程 | 外层 Agent 会话务必加 `--no-slot`，把池化构建槽留给内层实际的编译与测试命令 |

```sh
# 在隔离工作区内直接启动任意无头 Coding Agent（外层 --no-slot 不占构建槽，内置只读 git 与独立端口）
metafs create worker-1 && metafs env worker-1 --format sh
metafs exec worker-1 --no-slot --git-shim=readonly -- claude -p "修复解析器缺陷并跑通测试"
```

---

## 平台支持矩阵与诚实边界

| 平台 / 文件系统 | 支持状态 | CoW 后端 | 说明 |
| --- | --- | --- | --- |
| **macOS `aarch64` / APFS** | **生产可用** | `clonefile` | 提供 SHA-256 校验预编译二进制；亚秒级 O(1) 原生目录克隆 |
| **Linux `x86_64` & `aarch64` / `btrfs`、`xfs (reflink=1)`** | **生产可用** | `ficlone` | 静态链接 `musl` 二进制；在 `ext4` 机器上可通过 `metafs sys pool init` 挂载 loopback `btrfs`/`xfs` CoW 存储池 |
| **Linux `ext4` / Docker `overlay`** | **预览支持** | `copy_fallback` | 在容器与常规 CI 环境中具备完整功能语义，但不享受块级 CoW 克隆加速 |

**诚实边界：**
- **防误操作工程护栏，而非 OS 安全沙箱：** `PreToolUse` 钩子与 `--git-shim=readonly` 用于防止可信协作 Agent 误改宿主文件、污染分支或滥建 `git worktree`——运行不可信代码请使用容器或虚拟机。
- **有明确边界的 `verified_commands`，而非 Bazel 密闭构建哈希：** 智能免测仅校验工作区文件、本地 `.gitignore` 种子文件（排除 `warm_dirs`/`exclude_dirs`）及 `(git_shim, exact argv)`——**不会**对外部 OS 环境变量、`PATH` 工具链版本或外部网络服务做指纹，且任何后续失败都会即刻撤销此前的绿标资格。
- **仅面向非交互式批处理 `exec` / `try`：** 专为批处理编译、测试套件与无头 Agent 命令设计，不提供交互式 TTY 作业控制（收到 `SIGINT`/`SIGTERM` 时 `try` 会等待子进程组退出后干净回滚；遇 `SIGKILL` 会保留 `pre_snap` 供手动 `metafs restore`）。
- **单机本地作用域：** 负责单台开发机（或容器 PID 命名空间）内的工作区、端口（`20000–29999`）及 CPU/RAM 租约编排，不是跨机器或云端同步引擎。
- **原生 CoW 与复制回退：** 亚秒级创建依赖 macOS APFS 或 Linux `btrfs` / `xfs (reflink=1)`；`ext4` 与 Docker `overlay` 若未配置 `metafs sys pool init` 将自动退化为普通文件复制。

---

## 文档导航

### 用户与 Agent 指南
- [`docs/AGENT_INSTALL.md`](docs/AGENT_INSTALL.md) —— 面向 AI Agent 的本机安装与验收手册（`https://metafs.metask.ai/INSTALL.md`）
- [`plugins/metafs/README.md`](plugins/metafs/README.md) —— Antigravity、Claude Code 与 Codex 三端统一插件、MCP 协议、Studio UI 与护栏说明
- [`skills/metafs/SKILL.md`](skills/metafs/SKILL.md) —— 四维 AI Agent 运行时契约与主动马尔可夫控制规则
- [`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md) —— 冻结的 `JSON_SCHEMA_V2` 信封规范、退出码与全部 28 个 CLI v2 命令 Schema
- [`CHANGELOG.md`](CHANGELOG.md) · [`SECURITY.md`](SECURITY.md) · [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) · [`LICENSE`](LICENSE)

### 内部架构与贡献者规范
- [`docs/internal/ARCHITECTURE.md`](docs/internal/ARCHITECTURE.md) —— 对称四维领域模型、双平面存储不变量、单向模块 DAG 与三层验证体系
- [`docs/internal/ENGINEERING_DISCIPLINE.md`](docs/internal/ENGINEERING_DISCIPLINE.md) —— 反膨胀正交红线、黑盒预言机测试纪律与 Zig `0.16.0` 文件系统安全范式
- [`CONTRIBUTING.md`](CONTRIBUTING.md) —— 贡献流程、验证门禁与 MetaFS 自举开发约定
- [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md) —— TLA+ 形式化规范套件、SQLite 增量 Trace 回放与运行时校验追溯矩阵
