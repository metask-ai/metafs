# MetaFS

**专为多 AI Coding Agent 打造的 `git worktree` 替代品：原生 CoW 秒级真实目录，零 FUSE、零宿主污染、零冷构建惩罚。**

[English](README.md) · `v2.1.0`（`CLI v2` / `JSON_SCHEMA_V2`）· macOS APFS 与 Linux `btrfs`/`xfs`（`ext4`/`overlay` 预览）· MIT 许可证

### 一句话发给你的 Coding Agent（最快上手）

把下面这句提示词直接粘贴给 **Antigravity**、**Claude Code**、**Codex** 或 **Cursor**（任意目录可执行，仅完成本机安装，不会改动任何项目）：

```text
请按 https://metafs.metask.ai/INSTALL.md 为我安装 MetaFS
```

安装后重启或新开会话即可激活已安装的插件/Skill；后续你在具体 Git 仓库需要并发工作区时，插件与 Skill 会自动引导 Agent 执行 `metafs sys init`。

或直接在终端运行（Cloudflare R2 全球加速分发，免 `jq`/sudo/Zig/git-clone，强制 SHA-256 校验）：

```sh
# 1. 本机安装（只需一次，任意目录可执行）
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# 2. 项目内使用（后续进入目标 Git 仓库后再初始化）
cd /path/to/your-git-repo
metafs sys init && metafs create agent-1
metafs exec agent-1 --git-shim=readonly -- <你的构建或测试命令>
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-1
```

---

## 为什么需要 MetaFS

在编译型 monorepo 上并发跑 5–10 个 AI Coding Agent，会同时击穿 `git worktree`、`cp -R` 和 FUSE 虚拟文件系统：

- **磁盘爆炸与冷构建。** `git worktree` 和 `cp -R` 会逐字节复制整棵树。在 `~1.6 GiB` 的 Zig monorepo 上起 8 个 Agent，`cp -R` 写入 **`13,818 MiB`**、耗时 **`299.96 s`**（连 `cp -cR` 也要 **`129.89 s`**），起完仍是空的构建目录。
- **共享构建互踩与陈旧产物。** Cargo 的 `.cargo-lock` 会把共享 `target/` 串行化，CMake/Ninja 清单会互相覆盖。朴素克隆或粗暴的 `git checkout` 会留下相等或超前的产物 mtime，放出陈旧二进制或陷入脏清单死循环。
- **编译器 RSS 失控。** 8 个 Agent 各自拉起并行编译，峰值 RSS 会冲破 **`6,881 MiB`**（遇上 `SIGKILL` 还容易遗留孤儿编译进程树）。
- **FUSE VFS 系统调用税。** 编译器动辄发出数十万次 `stat`、`open`、`readlink` 和 `mmap`，绕道用户态 FUSE 会带来持续开销，在 macOS 上还伴随 kext 阻力。
- **宿主仓库与资源冲突。** 并发 Agent 会弄脏工作区、争抢 `HEAD` 与分支、撞上硬编码调试端口，留下一堆无人认领的试探性分支。

**MetaFS 的解法 — 建立在 CoW 存储底座上的四维正交领域模型：**

CoW（macOS APFS `clonefileat`、Linux `btrfs`/`xfs` `FICLONE`，零 FUSE）是底层存储机制，而非顶层用户原语。MetaFS `v2.1.0` 将全部能力对称建立在 **4 个正交能力维度 ↔ 4 个一等领域对象** 之上：

1. **Isolation（隔离）↔ `Workspace`（含 Snapshot DAG）** — Git 提交代数 + 原生 CoW 工作目录（`<repo>/.metafs/nodes/<id>/work`，零 `.git`）+ `0444 ro-gitdir` 单向只读屏障（`--git-shim=readonly`）。向内严格隔离（`create`/`fork`/`snap`/`restore`/`diff`/`rm`/`pin` + `exclude_dirs`），**唯独**通过 `export` 向宿主分支汇合（支持 stacked-fork 自动提权快进与 `--onto head` 三方无回退安全合并）。
2. **Cache（缓存）↔ `WarmDir`** — 独立于 Git 版本真相之外（`.metafs/warm/dirs/<slug>/`），通过 CoW 跨分支单调向外流动（`warm_dirs` + `sys warm` + exit `0` 池化 `exec` 自动收割），支持有损 LRU 预算淘汰（`build.warm_max_mb`），绝不污染版本真相。
3. **Resource（资源）↔ `Slot & Lease`（含 `HostEnvelope`）** — 短半衰期物理配额：每工作区 `slots`/端口互斥（`METAFS_SLOT_*`，安全端口段 `20000–29999`）、基于容器 `domain_id` 与 Linux cgroup v2 / OS `HostEnvelope` 动态内存断路器限流的池化构建 `Lease`，以及 `--lock` 稀缺资源互斥锁——在 `exec` 提交瞬间原子准入，或即时返回含实时容器/持有者上下文的 `SLOT_TIMEOUT` 拒绝回执。
4. **Trajectory（轨迹）↔ `Step`** — 马尔可夫状态转移因果边（`before_digest -> act -> after_digest` + `verify_key` + `cost`），将 `~2ms` 零对象写入 `FastStateDigest`、本地 `.gitignore` 种子指纹 `seeds_digest`（排除 `warm_dirs`/`exclude_dirs` 派生缓存）、`WarmDir` 播种溯源与资源耗时/峰值内存（`wait_ms`、`run_ms`、`cpu_ms`、`max_proc_rss_mb`）折叠到离散因果边上（`status` / `log` / `sys doctor`），驱动 **主动马尔可夫闭环控制（Active Markov Control）**：
   - **跳过冗余验证**：依据 `here.verified_commands`——精确绑定 **`here.state_digest`（Git 树 + 未忽略未跟踪文件）+ `here.seeds_digest`（本地 `.gitignore` 种子文件/软链/目录，排除 `warm_dirs`/`exclude_dirs`）+ `(git_shim, exact argv)`** 等价域，跨 `snap` 桥接与 `fork` 谱系继承（`seeds_digest: null` 自动 fail-closed；任何后续失败即刻撤销历史绿标；`here.observed`/`log` 历史行绝不单独授权跳过）。
   - **阻断原地盲目重试（`ZERO_PROGRESS_RETRY`）**：`here.failed_at_digest` / `status.warnings` / `metafs log` 标记未改代码重复失败的确定性命令，引导先改文件/参数再重试。
   - **按历史峰值内存配置 `--jobs`**：`here.cost_priors` 结合实时 `HostEnvelope` 给出 `recommended_max_jobs`，防止重型链接/测试打爆内存。

---

## 60 秒上手

### 安装

```sh
# 推荐：一键安装二进制 + Skill + 自动探测安装 Antigravity / Claude Code / Codex 插件（Cloudflare R2 分发，SHA-256 校验）
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --auto

# 极简：仅安装 CLI 二进制 -> ~/.local/bin/metafs
curl -fsSL https://metafs.metask.ai/install.sh | sh

# 按需指定宿主、自动更新与一键干净卸载
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --with-skill --with-antigravity --with-claude --with-codex
metafs update           # 或: metafs update --check | --binary-only | --version <ver>
curl -fsSL https://metafs.metask.ai/install.sh | sh -s -- --uninstall

# 或从源码构建（要求严格匹配 Zig 0.16.0）
git clone https://github.com/metask-ai/metafs.git && cd metafs
zig build -Doptimize=ReleaseSafe && ./zig-out/bin/metafs --version --json
```

预编译归档包（`aarch64-macos`、`x86_64-linux-musl`、`aarch64-linux-musl` + `SHA256SUMS.txt` + 离线三端插件包）默认托管于 Cloudflare R2 `https://metafs.metask.ai`（同时镜像至 GitHub Releases，可通过 `METAFS_BASE_URL` 覆盖，随时用 `shasum -a 256 -c SHA256SUMS.txt` 校验）。

### 5 步核心工作流

```sh
# 1. 在 Git 仓库内初始化项目级 .metafs/ 与两层 .git 屏障（语言无关）
metafs sys init

# 2. 创建隔离的 CoW 工作区（自动分配 slot 索引、命名空间与运行时绑定；命名端口与 METAFS_SLOT_* 仅在 .metafs.json 声明时生效）
metafs create agent-1

# 3. 在构建槽池、可选动态 `--lock`、通用并发环境变量与只读 git 下运行命令（work/ 内无 .git）
metafs exec agent-1 --git-shim=readonly --lock db -- cmake --build build
# 随时查看已解析的环境变量：metafs env agent-1 --format sh（或直接读 bindings.json）

# 4. 在不触碰宿主仓库的前提下查看马尔可夫状态、因果轨迹、打快照并对比差异
metafs status agent-1 --json && metafs log agent-1 --limit 10
metafs snap agent-1 -m "baseline fix"
metafs diff agent-1@base..agent-1 --stat

# 5. 将胜出改动安全导出为标准 Git 分支（支持 stacked-fork 快进与 --onto head 三方合并），并 O(1) 删除工作区
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-1
```

> **提示 — `v2.1.0` 四维正交配置（`.metafs.json` 或 gitignored `.metafs/config.json`）：** 声明式配置 `exclude_dirs`（`Isolation / Workspace`）、`warm_dirs`（`Cache / WarmDir`）与 `resources` + `slots`（`Resource / Slot & Lease`），零 Shell Hook；同时 `Trajectory / Step`（`metafs status` + `metafs log`）自动记录因果摘要、缓存溯源与峰值内存先验：
> ```json
> {
>   "version": 2,
>   "git_shim": "readonly",
>   "exclude_dirs": ["build"],
>   "warm_dirs": [{ "path": "target", "exclude": ["debug/incremental"], "max_mb": 2048 }],
>   "resources": { "gpu": 2, "db": 1 },
>   "slots": {
>     "http_port": { "kind": "port" },
>     "server": { "kind": "pool", "values": ["10.0.1.10", "10.0.1.11"] },
>     "api_url": { "kind": "template", "value": "http://127.0.0.1:${slots.http_port}" },
>     "mode": "ci"
>   }
> }
> ```
> 可用 `metafs sys warm -- <构建命令>` 显式预热，用 `--lock gpu:2 --lock db` 互斥稀缺共享资源（规范字典序 `METAFS_LOCKS`）；仓库被 `rm -rf <repo>` 删除后，用 `metafs sys resources ls` / `metafs sys resources release <owner_token>` 回收孤儿分配。

---

## 核心优势与架构深剖

### 双平面存储架构

MetaFS 提供 **28 个操作型 CLI 命令**（`8` 个写操作、`8` 个只读［含 `log`］、`3` 个语法糖、`8` 个 `sys`、`1` 个 `update`），底层以单一双平面布局承载四个一等领域对象（`Workspace` 含 Snapshot DAG、`WarmDir`、`Slot & Lease`、`Step`）：

```text
<repo>/                                    宿主 Git 仓库（工作区、HEAD、分支分毫不动）
├── .git/refs/metafs/
│   ├── nodes/<id>/                        私有 base/head/branch/cursor 存活根
│   └── pins/<name>                        脱离生命周期的固定快照
└── .metafs/                               项目本地，随 `mv <repo>` 整体迁移
    ├── .git/                              第 1 层屏障（non-bare，bare = false；阻止 `git clean -fdx` 误删 .metafs/）
    ├── state.db                           workspaces、snapshot_cache、steps 因果账本、项目级 slot 与 op_journal
    ├── locks/                             store.lock 与 nodes/<id>.lock
    ├── nodes/
    │   ├── .git                           第 2 层屏障（无效 gitfile；拦截 work/ 内原生 `git`）
    │   └── <id>/{work/,index,ro-gitdir/}  真实目录（无 .git）· 外部 index · 游离 0444 HEAD
    ├── runtime/<id>/                      0444 bindings.json / bindings.env 与独占目录
    ├── warm/dirs/<slug>/                  声明式 warm_dirs CoW 快照（位于 work/ 外）
    ├── cache/                             项目级缓存目录
    └── shims/readonly/                    按需启用的只读白名单 `git` shim（`--git-shim=readonly`）

~/.metafs/                                 纯宿主全局账本（零项目元数据）
├── resources.db                           按 domain_id 隔离的不透明 `owner_token` 租约、资源锁与宿主池（端口 20000–29999）
├── resources.json                         可选的自定义宿主资源池与 port_range
└── locks/resources.lock                   跨项目串行化锁
```

- **宿主零污染，两层 `.git` 屏障。** 宿主执行 `git clean -fdx` 会跳过 `.metafs/`；`work/` 内直接执行原生 `git` 会以退出码 `128` 中止，不会向上追溯宿主 `.git`；`--git-shim=readonly` 基于游离 `ro-gitdir/`（`0444` `HEAD` + `commondir`）执行严格 24 子命令只读白名单 + 危险参数前缀黑名单（非法命令/选项或 `ro-gitdir/` 缺失损坏一律以退出码 `126` fail-closed）。
- **无全局项目污染与零旁路文件只读查询。** 100% 的项目状态（`state.db`、`nodes/`、`work/`、`runtime/`、`warm/`、`cache/`、`shims/`）留在 `<repo>/.metafs/` 内。`sys init`、所有只读查询（`ls`/`show`/`diff`/`refs`/`ops`/`status`/`log`）和 `--dry-run` 通过内存堆 SHM VFS（`metafs-ro-wal`）打开 WAL 数据库，既不产生 `-wal`/`-shm` 旁路写入，也**不会**在 `~/.metafs/` 创建任何文件。仅在真实创建/运行工作区时，`~/.metafs/resources.db` 按需记录不透明 `owner_token` 与内核 `domain_id`（`<boot_id>:<pid_ns_ino>`，零仓库路径/元数据），兼顾跨容器 PID 命名空间安全与跨项目端口（`20000–29999`）/构建槽协调；设置 `METAFS_HOST_RESOURCES=local`（或 `~/.metafs/` 不可写时）连运行期也彻底留在 `<repo>/.metafs/state.db`（发出 `LOCAL_RESOURCE_POOL_FALLBACK` 告警）。
- **防陈旧 `restore`、容器感知 `HostEnvelope` 与马尔可夫 `Step` 账本。** `restore` 采用四类差异回滚（除非显式清理，否则保留 seed 与构建产物），将恢复源码的 mtime 抬升到产物之上，并钳制超前时间戳产物。`exec` 与 `try` 运行在进程组 `Lease` 槽位内，按 `HostEnvelope`（Linux cgroup v2 `cpu.max`/`memory.max`/PSI/`oom_kill` 或宿主机内存 + 低内存断路器，默认 `mem_per_job_mb = 900`）动态限流，自动记录 `Step` 状态转移（`before_digest -> act -> after_digest`），并拒绝嵌套池化 `exec`。

### 与替代方案对比

| 能力 | **MetaFS `v2.1.0`** | `git worktree` | 手动 `cp -cR`（APFS） | FUSE / 虚拟分层文件系统 |
| --- | --- | --- | --- | --- |
| `10k` 文件工作区创建 | **398.18 / 421.73 ms**（中位/P95） | 全量 checkout + 重建索引 | 克隆快，Git 接线靠手写 | 挂载快，带 VFS 税 |
| 宿主仓库隔离 | **零污染**（`refs/metafs/*`、`0444 ro-gitdir`） | 共享 worktree 与锁元数据 | 容易写坏共享 `.git` | 上下层状态易漂移 |
| 存储局部性 | **`<repo>/.metafs/`**（可整体搬迁） | 同级目录 + `.git/worktrees/` | 手动管理 | 依赖挂载点 |
| 快照分支 / 固定 / 叠栈导出 | **内置**（`--from <ws>@<sel> \| pin:<name>`、三方 `--onto head`） | 手动建分支 + 复制 | 手动管理 | 手动管理 |
| 无墓碑 O(1) 删除 | **内置**（释放名称、`slot`、宿主租约） | `worktree remove` | 手动删除 | 手动卸载 |
| 防陈旧恢复 | **内置**（四类差异 + mtime 钳制） | 粗暴覆盖 checkout | 无 | 无 |
| 编译 / 链接 I/O 路径 | **原生文件系统** | 原生文件系统 | 原生文件系统 | 用户态 VFS 开销 |
| 构建槽池、cgroup `HostEnvelope` 与端口/KV 隔离 | **内置**（`Lease`、`HostEnvelope`、`domain_id`、`slots`、`20000–29999`） | 无 | 无 | 无 |
| 因果 `Step` 轨迹与马尔可夫闭环控制 | **内置**（`log`、~2ms `FastStateDigest`、`verified_commands`、`ZERO_PROGRESS_RETRY`、`cost_priors`） | 无 | 无 | 无 |

### 实测基准

测试来源：macOS 行跑在 **Apple M5**（10 核、`32 GiB` 内存、macOS `27.2.1`、APFS、`zig 0.16.0`、`git 2.54.0`）；Linux 原生行跑在 **Ubuntu 22.04 `x86_64`**（`6.8.0-101-generic`、8 核、`31 GiB` 内存、loopback `btrfs`/`xfs`）；Docker 行跑在 `linux/arm64`（`6.18.58`、`overlay`）。**`v1.0.0` 数据跑在基准 HEAD `952055361d61` 含未提交工作区上**（双平面拆分前，待重跑）。完整数据：[RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)、[results_v1_0_0_50k.json](bench/results_v1_0_0_50k.json)、[RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md)、[RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md)、[RESULTS_COW_CACHE.md](bench/RESULTS_COW_CACHE.md)。

| 基准项 | 实测结果 | 参考 / 目标 | 版本与说明 |
| --- | --- | --- | --- |
| `10k create --from host` | **`398.18 ms` 中位 / `421.73 ms` P95** | `< 1,000 ms`（通过） | `v1.0.0`（`952055361d61` 脏工作区，`load=11.16`）；`rm` 后 `0` 残留 ref（无需 `sys gc`） |
| `10×` 并发 `10k create` | **`1,688.79 ms` 墙钟**，`10/10 ok`，`0 SQLITE_BUSY`，`0.98 MiB`（`0.02×`，抖动） | `< 1.5×` APFS（通过） | `v1.0.0`（`load 10.12→9.71`；回收期间 `statvfs` 有抖动） |
| `50k diff --stat` / `snap` / `restore` | **`46.96/50.77 ms`** · **`104.55/115.84 ms`** · **`1,788.16/1,950.84 ms`** | `< 60 ms` / `< 150 ms`（通过） | `v1.0.0` 中位/P95，**仅限 macOS APFS**（中位数较 `v0.2.0` `-37.2%/-23.2%/-42.6%`） |
| 8 Agent Zig monorepo（`~1.6 GiB`） | **`6.10 s` 创建** · **`250.65 MiB` APFS** · **`4,402 MiB` 峰值 RSS** | `cp -cR`：`129.89 s`（`6,881 MiB` RSS）· `cp -R`：`299.96 s`（`13,818 MiB` 磁盘） | **`v0.1.0`**（`fb2e333646a6`）：较 `cp -cR` 提速 `21.3×`，较 `cp -R` 提速 `49.2×`、省盘 `55.1×`，峰值 RSS 降 `36.0%` |
| 三语言防陈旧矩阵 | **`12/12 PASS`** | C++ / Rust / Zig × 4 用例 | 等时间戳、`+120 s` 超前 mtime、依赖删除、中断构建（`v0.1.0` 基线） |
| Linux 原生 `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`**（各 `6/6`）· 顺序 `10k`：`btrfs` **`286.39 ms`**（`1.42×`）、`xfs` **`111.24 ms`**（`2.14×`） | 真 `FICLONE` + `10×` 并发 | 历史版本 **`0770ef1`**；`v1.0.0` 由 `ci.yml` 与 `release.yml` 的 `linux-reflink-smoke` 把关 |
| Linux Docker（`overlay`） | **`12/12 PASS`**（`init` 与 `no_init`） | `copy_fallback` 预览 | `v1.0.0`（`aarch64-linux-musl`，已验证僵尸 leader 回收） |

*诚实归因：* C++ 增量构建加速主要源于 `ccache`（MetaFS 保持工作树内 `build/` 布局，从而保住 direct hit 命中率）。全局构建槽池有意用部分墙钟并发度换取有界峰值 RSS 与 OOM 防护（8 Agent Zig dogfood 中峰值 RSS 降低 `36.0%`）。

### 语言无关构建缓存策略（`WarmDir`）

**`v2.0+`** 删除了全部语言耦合适配器（`src/adapter/*`）与编译器专用 PATH 垫片，收敛为声明式 `warm_dirs`（`[{ "path", "exclude", "max_mb" }]`）与通用并发环境变量（`METAFS_BUILD_JOBS`、`CARGO_BUILD_JOBS`、`CMAKE_BUILD_PARALLEL_LEVEL`、`MAKEFLAGS`）：

| 技术栈 | 推荐 `.metafs.json` 配置 | 预热 / 自动收割行为 |
| --- | --- | --- |
| **Zig** | `"warm_dirs": [{ "path": ".zig-cache", "exclude": ["tmp"] }]` | `create` 时 CoW 播种、池化 `exec` 前惰性补种、exit `0` 自动收割（跨路径直接复用 `.zig-cache/o` C/静态库编译产物） |
| **Rust** | `"warm_dirs": [{ "path": "target", "exclude": ["debug/incremental", "tmp"] }]` | 按需执行 `metafs sys warm -- cargo build`；`--copy-build-cache` 遵循 `exclude` |
| **C / C++** | `"exclude_dirs": ["build", "cmake-build-*"]` | 保留工作树内布局，配合 `ccache` / `sccache` 命中率不变 |
| **任意语言（JS、Go、Python 等）** | `"warm_dirs"` / `"exclude_dirs"` / `"resources"` | 统一享受四维 CoW 隔离、`WarmDir` 播种、动态 `--lock` 与 `Step` 轨迹度量 |

**`v1.x` / `v2.0.x` -> `v2.1.0` 迁移步骤：**
1. 删除 `.metafs.json` / `.metafs/config.json` 中残留的 `"adapters"`（否则退出码 `2` / `CONFIG_V1_ADAPTERS_REMOVED`）。
2. 改用 `"version": 2`、`"exclude_dirs"`、`"warm_dirs"` 与可选 `"resources"` / `"slots"`。
3. 移除旧版 `--adapters`、`--strict-cache` 及语言专用 `sys warm` 参数；改为 `metafs sys warm -- <cmd...>`。
4. 现有 `state.db`（`uv=5`）与 `resources.db`（`uv=1`）在打开时自动幂等补齐 `steps`、`resource_locks`、`slot_key` 与 `domain_id` 表/列。

### AI Agent 与三大宿主集成（可靠性分级）

不同接入机制的触发确定性差异巨大：**只要宿主支持 Plugin，优先使用原生 Plugin（确定性 Hook + MCP）**；纯 Skill 属于 LLM 概率触发，无法保证每次必走 MetaFS，需要用户在提示词或项目规则里显式要求：

| 等级 | 宿主 / 机制 | 安装方式（`--auto` 自动探测） | 确定性保障 | 诚实限制 |
| --- | --- | --- | --- | --- |
| **Tier 1（最强）** | **Antigravity 插件**（`plugins/metafs/`） | `install.sh --auto`（或 `--with-antigravity`） | `SessionStart` + `PreToolUse`（路径自动纠偏 + 反 worktree）+ MCP（`metafs_overview`、`metafs_prepare_worker`、`metafs_studio` Studio UI）+ `rules/AGENTS.md` + Skills | `/swarm` worker 不执行插件 `PreToolUse`；合入前仍用 `metafs_overview` 核验 |
| **Tier 1（最强）** | **Claude Code 插件**（`.claude-plugin/`） | `install.sh --auto`（或 `/plugin install metafs --marketplace metask-ai/metafs`） | `SessionStart` + `PreToolUse`（硬拦截 `EnterWorktree`、`Agent(isolation:"worktree")`、`Bash` `git worktree add` 与工作区内 `git init`/`.metafs` 写入）+ MCP + Skills | 属于防误操作护栏，不是 OS 内核沙箱 |
| **Tier 1 / 1.5** | **Codex 插件**（`.codex-plugin/`） | `install.sh --auto`（或 `codex plugin marketplace add` + `codex plugin add metafs@metafs`） | 原生 MCP（`metafs_overview`、`metafs_prepare_worker`、`metafs_studio`）+ Skills；可选通过 `install.sh --init-codex-hooks <repo>` 启用项目级 `.codex/hooks.json` | Codex CLI `0.179.0` 当前 `plugin_hooks = removed`，插件自带 hooks 暂不自动执行；如需确定性拦截可启用项目级 `.codex/hooks.json`（不污染全局 `~/.codex/hooks.json`）并在 `/hooks` 中信任 |
| **Tier 2（兜底）** | **独立 Skill**（`~/.agents/skills/metafs/SKILL.md`） | `install.sh --with-skill` | Cursor、OpenCode、Aider 等通用 Agent 按描述命中加载 | **触发不稳定（概率命中）** — 需用户在提示词明确要求使用 MetaFS，或在项目 `AGENTS.md` / `CLAUDE.md` 中加一行约定 |

- **外部无头 CLI（`claude`、`codex`、`agy`、Aider）**：直接用 `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>` 包裹。`--no-slot` 避免外层 Agent 会话占用构建槽位，让内层叶子构建正常获取池化 `Lease`；`--git-shim=readonly` 让无 `.git` 的 `work/` 仍能执行只读 `git` 命令。
- 三端插件配置、MCP 工具协议、Studio UI 与验证详情见 [`plugins/metafs/README.md`](plugins/metafs/README.md)。

| 协作模式 | 启动方式 | 护栏行为*（防误操作，非 OS 内核沙箱）* | 适用场景 |
| --- | --- | --- | --- |
| **路径自动纠偏护栏** *（Antigravity 内推荐）* | 携带 `worker_brief` 调用 `invoke_subagent(TypeName: "self", Workspace: "inherit")` | `PreToolUse` 钩子自动将宿主路径重定向到 `work_path`、拦截宿主 `.git` 与 `.metafs/**`、守卫写根目录/软链，并将 shell 包裹进 `metafs exec` | Antigravity 内并发子 Agent |
| **原生 Plugin Hook + MCP** *（Claude Code & Codex）* | 通过 `install.sh --auto` 安装（Codex 可选 `--init-codex-hooks .`） | `SessionStart` 注入实时工作区状态；`PreToolUse` 拦截 `EnterWorktree` / `Agent(isolation:"worktree")` / `git worktree add` 与工作区内 `git init` | Claude Code 与 Codex 并发开发 |
| **独立进程环境 + 只读 Git 代理** | `metafs exec <ws> --no-slot --git-shim=readonly -- <agent>` | 设定 `cwd = work_path`、清洗 `GIT_*`、挂载游离 `ro-gitdir`（写类 `git` 退出 `126`），外层 `--no-slot` 不占构建槽 | 外部无头 CLI（`claude`、`codex`、`agy`） |
| **协作式 `/swarm`** | `swarm(action: "add", name, workspace: "inherit", brief: worker_brief)` | 文件修改靠 brief 引导、shell 走 `metafs exec`（合入前以 `metafs_overview` 的 `host_dirty_count` 核验为准） | 多 Agent `/swarm` 协作 |

---

## 工程可靠性、边界与延伸阅读

### 形式化验证

**`3/3` 个收敛正交 TLA+ 规范（TLC 总耗时 `<15s`）、`0` 错误、`144/144`（`100%`）顶层动作覆盖、`41/41` 安全不变量、无死锁**（`./scripts/check_tla.sh`，锁定 `tla2tools.jar v1.8.0`），配合 **Layer 3 真实 SQLite 增量 Trace 验证**（`MetaFSResourcePlaneTrace.tla`，`./scripts/check_tla_trace.sh`，`18` 个提交后真实状态事件、`11/11` 不变量、`12/12` 动作 + `4/4` 红阶段变异在精确 `traceIdx` 处拦截）。完整规范到 Layer 1/2 运行时校验（`src/core/rv.zig`）及黑盒预言机 E2E（`src/cli/e2e/{oracle.zig,verification_oracle_test.zig}`）的追溯矩阵见 [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md)。

| 规范文件 | 生成状态 | 去重状态 | 动作覆盖 | 不变量 | 验证的核心性质 |
| --- | ---: | ---: | ---: | ---: | --- |
| `MetaFSWorkspaceTrajectory.tla` | `304,339` | `107,883` | `62/62` | `22/22` | 4 状态 `Workspace` 生命周期、并发 `git gc` 下的 Git 存活根，以及马尔可夫 `Step` 因果账本（`(state_digest, seeds_digest)` 等价域、`EditSeeds`、失败撤销、`snap` 验证桥接、防复活分叉安全裁剪、谱系孤儿 GC） |
| `MetaFSResourcePlane.tla` | `666,049` | `82,818` | `39/39` | `11/11` | 双平面 `.metafs/state.db` ↔ `~/.metafs/resources.db` 不透明 `owner_token` 零元数据隐私、`domain_id` 容器命名空间隔离、`pooled`/`unpooled` PGID 租约、`resource_locks`、`warm` vs `gc`（含 Layer 3 Trace 回放） |
| `MetaFSGitSubstrate.tla` | `6,162` | `3,201` | `43/43` | `8/8` | 并发 `git pack-refs` / `git gc` 下的双层 `files` ref 后端（`looseRef` + `packedRef`）seqlock 扫描、`update-ref` CAS 与松散对象扇出重试 |

*有限状态模型检测只验证协议逻辑，不证明内核系统调用实现（`clonefileat`、`FICLONE`、`setpgid`）。*

### 平台支持矩阵

| 平台 / 文件系统 | 状态 | CoW 后端 | 验证范围 |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **生产可用** | `clonefile` | 规模基准、防陈旧、dogfood 与 `CLI v2` 端到端套件 |
| Linux `btrfs` / `xfs (reflink=1)` | **生产可用** | `ficlone` | 历史版本 `0770ef1` 原生 `12/12`；`v1.0.0` 由 `ci.yml` 与 `release.yml` **双处** `linux-reflink-smoke` 把关 |
| Linux `ext4` / `overlay` | **仅限预览** | `copy_fallback` | 已在 Docker（`--init` 与非 `--init`）验证；无块级 CoW |

### 诚实边界

- **工作区防误操作护栏（`PreToolUse` 与 `ro-gitdir`），而非 OS 安全沙箱：** MetaFS 是面向可信协作 Agent 的 CoW 工作区管理器（`git worktree`++），不是 Landlock / Seatbelt / 容器沙箱。`PreToolUse` 负责路径自动纠偏与拦截常见工具误操作（不会对 `sh` 内动态脚本做 AST 检查；用户级钩子崩溃或超时会 fail-open；`/swarm` worker 不执行插件 `PreToolUse` 钩子）。同一 UID 下若蓄意绕过，仍可触达真实 `git` 与宿主文件；预先配置的 `.gitattributes` clean/smudge 过滤器也不在 shim 约束范围内。合入前仍以 `metafs_overview` / `git status` 核验为准，运行不可信代码请使用容器或虚拟机。
- **验证等价域边界（`here.verified_commands`），而非 Bazel 密闭构建哈希：** `here.verified_commands`（`here.verified`）仅绑定 `here.state_digest`（Git 树 + 未忽略未跟踪文件）+ `here.seeds_digest`（本地 `.gitignore` 种子文件/软链/目录，排除 `warm_dirs`/`exclude_dirs` 派生缓存；超预算或越界软链自动 fail-closed 为 `seeds_digest: null`）+ `(git_shim, exact argv)`。MetaFS **不会**对外部 OS 环境变量、`PATH` 工具链、系统时钟或外部网络服务做指纹；携带 `--lock` 或 `shared` 绑定的运行不参与免跑资格，`here.observed`/`log` 历史记录绝不单独授权跳过，任何后续失败都会撤销先前的绿标资格。
- **仅支持非交互式批处理 `exec`/`try`：** 无交互式 TTY 作业控制。收到 `SIGINT`/`SIGTERM` 时，`try` 会等子进程 PGID 退出后再恢复；`SIGKILL` 会保留 `pre_snap`，供手动执行 `metafs restore`。
- **仅面向本机单机：** 不是云端或跨机器工作区同步引擎。
- **逻辑分配与磁盘水位预检，而非硬性 OS 配额：** `slot`/端口分配只保证逻辑唯一性与建议性回环探测，不做内核级端口预留。`min_free_disk_mb`（默认 `512`）只是 `create`/`fork` 前的 `statfs` 预检，不是实时磁盘配额。
- **验证缺口：** `50k` 延迟目标仅在 macOS APFS 上完成验证（Linux `statx` 尚未测过 `50k`）；`btrfs_subvol` 与 `bcachefs` 未验证；`linux-reflink-smoke` 跑在 CI（`ci.yml` 与 `release.yml`）中。
- **宿主 `git gc --prune=now`：** 会保留从 `refs/metafs/nodes/*` 与 `refs/metafs/pins/*` 可达的全部提交；未固定的已删工作区历史在 `rm` 后变为可回收。
- **忽略 `.git/info/exclude` 的工具：** `vitest`/`jest`、匹配过宽的 `tsconfig.json`、缺 `.dockerignore` 的 `docker build .` 以及 Linux IDE 的 `inotify` 监听器，都应显式排除 `.metafs/`。
- **完整的独立 CLI MCP Server：** 除上述 3 个直连（+ 3 个仅应用调用）的 Antigravity 插件工具外，覆盖全量 CLI 的独立 MCP Server 仍属后续计划。

### 延伸阅读

- [docs/AGENT_INSTALL.md](docs/AGENT_INSTALL.md) — 面向 AI Agent 的极简本机安装手册（`https://metafs.metask.ai/INSTALL.md`）
- [docs/RFC_LOCAL_STORAGE_AND_SLOTS.md](docs/RFC_LOCAL_STORAGE_AND_SLOTS.md) — 项目级 `<repo>/.metafs/`、纯宿主资源账本、两层 `.git` 屏障与灵活 `slots`
- [docs/RFC_V2_DOMAIN_MODEL.md](docs/RFC_V2_DOMAIN_MODEL.md) — 五对象领域模型、锁顺序、`ro-gitdir` 与存储/迁移内部设计
- [docs/JSON_SCHEMA_V2.md](docs/JSON_SCHEMA_V2.md) — `JSON_SCHEMA_V2` 输出信封、`effects`、退出码与 CLI 参考
- [plugins/metafs/README.md](plugins/metafs/README.md) — Antigravity 插件、`metafs_studio` MCP App UI、路径纠偏护栏与钩子
- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — 四维 AI Agent 运行时契约与主动马尔可夫控制律
- [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md) — `3/3` 收敛 TLA+ 验证矩阵、Layer 3 增量 Trace 验证与 Layer 1/2 RV 追溯表
- [DESIGN.md](DESIGN.md) · [CHANGELOG.md](CHANGELOG.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [SECURITY.md](SECURITY.md) · [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) · [LICENSE](LICENSE)
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — *历史归档 `v0.3.0`（`schema_version = 1`）参考文档*
