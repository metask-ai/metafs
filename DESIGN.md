# MetaFS v1 架构设计文档（历史基线 + `v2.1.0` 四维正交架构演进索引）

> **状态**：Historical M0/v0.2.0 Baseline — superseded by the **`v2.1.0` Symmetrical Four-Dimensional Orthogonal Domain Model** ([`docs/JSON_SCHEMA_V2.md`](docs/JSON_SCHEMA_V2.md), [`docs/RFC_V2_DOMAIN_MODEL.md`](docs/RFC_V2_DOMAIN_MODEL.md), [`docs/RFC_LOCAL_STORAGE_AND_SLOTS.md`](docs/RFC_LOCAL_STORAGE_AND_SLOTS.md), and [`specs/tla/COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md)).
>
> **`v2.1.0` 现行架构对照（阅读下文 `v0.2.0` 历史设计时以此为准）**：
> 1. **Isolation（隔离）↔ `Workspace`（含 Snapshot DAG）**：存储从全局 `~/.metafs/repos/` 迁回项目内可搬迁 `<repo>/.metafs/`（两层 `.git` 屏障 + `0444 ro-gitdir` + `831L` 只读子命令白名单 `src/cli/git_shim.zig`，`exit 126` fail-closed）；生命周期收敛为无墓碑 4 状态（`creating | ready | deleting | corrupted` + `deleted_workspaces` 审计），仅通过 `export` 向宿主汇合（支持 stacked-fork 自动提权快进与 `--onto head` 对象库三方无回退合并 / `EXPORT_MERGE_CONFLICT`）。
> 2. **Cache（缓存）↔ `WarmDir`**：`src/adapter/` 语言耦合适配器与多调用 `zig` 劫持垫片已彻底移除；统一为语言无关声明式 `warm_dirs`（`<repo>/.metafs/warm/dirs/<slug>/`，`sys warm` 预热 + exit `0` 池化 `exec` 自动收割 + LRU 淘汰）与 `exclude_dirs`。
> 3. **Resource（资源）↔ `Slot & Lease`（含 `HostEnvelope` & `domain_id`）**：跨项目零元数据账本 `~/.metafs/resources.db`（端口 `20000–29999`）、容器 `domain_id`（`<boot_id>:<pid_ns_ino>`）PID 命名空间隔离、Linux cgroup v2 / OS `HostEnvelope` 动态内存断路器、`--lock` 命名资源互斥锁，以及超时的 `SLOT_TIMEOUT` 拒绝回执。
> 4. **Trajectory（轨迹）↔ `Step`**：一等公民马尔可夫因果边（`before_digest -> act -> after_digest` + `verify_key` + `cost`），基于 `~2ms` 零对象写入 `FastStateDigest`、受预算保护的本地 `.gitignore` 种子指纹 `here.seeds_digest`（排除 `warm_dirs`/`exclude_dirs` 派生缓存；超预算或越界软链 fail-closed 为 `null`）、`metafs log` 与主动闭环反馈（`here.verified_commands` 限定于 `(state_digest, seeds_digest, git_shim, exact argv)` 等价域、任何后续失败即刻撤销历史绿标、`here.observed`/`log` 仅作历史诊断且不单独授权跳过、明确不指纹化外部 OS 环境变量与 `PATH` 工具链；辅以 `here.failed_at_digest` / `ZERO_PROGRESS_RETRY` 与 `here.cost_priors`）；形式化验证收敛为 `<15s` 3 规范 TLA+ 套件（`MetaFSWorkspaceTrajectory`、`MetaFSResourcePlane`、`MetaFSGitSubstrate`：`41/41` 安全不变量、`144/144` 动作覆盖 + `MetaFSResourcePlaneTrace`），端到端测试收敛为单次链接 6 分片并行黑盒预言机二进制（`src/cli/e2e/suite_all.zig` + `oracle.zig` + `verification_oracle_test.zig`）。
>
> **实现技术栈**：Zig 0.16.0（锁定单一版本、单静态二进制、内置 `cwd_relative` 静态库编译 `vendor/sqlite3/sqlite3.c`）  
> **目标平台**：macOS（APFS）+ Linux（Btrfs / XFS reflink / bcachefs / ext4 降级 + 可选 loopback 池）  
> **历史 v0.2.0 定位（下文保留 M0 实测数据备查）**：面向自研可控 AI Coding Agent 的宿主机原生块级 CoW 工作区引擎 + 外置 Git Plumbing 层

---

## 1. 背景、定位与竞品边界

### 1.1 问题陈述

当开发者在**单台本地开发机（macOS / Linux）**上同时运行 **10–20 个 AI Coding Agent** 并行开发与编译时，传统方案同时撞上四堵墙：

1. **工作区冷启动与磁盘膨胀**：`git clone` / 完整拷贝导致每个 Agent 复制源码与第三方依赖，启动慢且吞吐剧烈抖动。
2. **Git 卫生与并发破坏**：Agent 直接操作共享 `.git/` 或 `git worktree` 时，易触发 `packed-refs.lock` 争用、误改主仓 `HEAD` / 分支，或触发 `git gc --auto` 爆盘。
3. **编译缓存跨路径失效与链接写放大**：不同宿主机目录路径会使 `CMakeCache.txt`、Rust `build.rs` `OUT_DIR`、`.d` 依赖文件失效；且底层库改动一次会触发链接器重写数 GB 可执行文件，击穿 CoW 块共享。
4. **缺少可审计、可递归分叉的本地工作区谱系**：只靠临时目录脚本无法表达 `host_root → ws → child_ws` 任意深度派生关系，也无法在 `rollback`、`fork`、崩溃恢复时精确区分「源码 tracked 变更」「宿主继承的忽略配置（如 `.env.local`）」与「可弃置构建目录（如 `build/` / `target/`）」。

### 1.2 与现有路线的边界对比

| 方案 | 解决的核心层级 | 核心优势 | MetaFS 不采用 / 差异化原因 |
| --- | --- | --- | --- |
| **Anthropic Scion / OpenAI Pando** | 云端 / 企业级 VCS 控制面 | 解决超大规模 monorepo（100 GB 历史、30k+ 合并/日）的中心化拉取与推送吞吐 | 不同层级问题；MetaFS 聚焦单机本地多 Agent 执行态与编译复用 |
| **LayerFS (v2.0.0)** | 用户态 CAS + FUSE / 回环 NFSv3 + 多机 DB Store + VM/Sandbox | 全树内容级去重（157 快照较 Btrfs+zstd 小 19.9×）、1,000 分支 51.1 ms 挂载、跨机共享 | **性能税与复杂度过高**：LayerFS 自测在挂载盘重编底层 crate 慢约 40%（378 s vs 269 s，单样本，2026-12-16），Workspace 单锁争用，macOS 需回环 NFSv3，且含大量 VM/容器编排负担 |
| **Linux Kernel OverlayFS（Docker）** | 内核态联合挂载（Linux-only） | 零 FUSE 损耗、极快挂载 | **不跨平台**（macOS 无原生 OverlayFS）；非特权挂载对宿主机不可见；文件级 Copy-Up 写放大；严禁修改挂载中的 `lowerdir`（内核 UB） |
| **原生 `git worktree`** | 轻量共享 `.git` 对象库的工作树 | 零拷贝、生态无缝 | 不接管 `.gitignore` 中的本地种子/依赖与构建缓存；并发共享 `refs/`；工作区内暴露 `.git` 无法防止 Agent 破坏仓库 |
| **MetaFS v1（本文）** | **宿主机原生块级 CoW + 双层克隆状态树 + 外置 Git Plumbing + 语言级编译缓存协同** | **零 FUSE/NFS 税、零 VM、macOS/Linux 双端一等公民、工作区无 `.git`、真实 Git 底层存历史、原生编译速度** | 明确放弃多机共享 Store、用户态内容级全树去重、容器/MicroVM 强安全沙箱与内建合并/冲突引擎 |

### 1.3 明确非目标（Non-Goals）

MetaFS v1 **刻意不做**以下事情：

- 不实现用户态文件系统（FUSE / NFSv3 / FSKit）。
- 不自建内容寻址对象数据库（CAS / CDC / Delta Pack）来取代 Git；**Git 对象库是唯一持久历史**。
- 不内置容器 / MicroVM / 远程 SSH / 跨机器调度器；沙箱隔离作为可选外挂由上层执行。
- 不在工作区内维护 `.git` 目录（仅提供默认关闭、需显式开启的只读 `git` 兼容垫片 `--git-shim=readonly`，用于降低外部 Agent 误操作门槛；非 OS 级安全沙箱）。
- 不负责将 Agent 分支自动 `merge` / `rebase` 进 `main` 或解决三方代码冲突；MetaFS 的出口严格止步于生成干净的独立分支 `refs/heads/metafs/<task>`。
- 不对运行中的宿主机主目录提供操作系统级读写快照（克隆瞬间存在有界非原子读窗口，见第 8 节）。

---

## 2. 系统总体架构与 Zig 模块分层

### 2.1 总体架构图

```text
+------------------------------------------------------------------------+
|  上层调用者：自研 Agent 编排器 / 开发者 CLI / (未来) libmetafs·Daemon·MCP |
+------------------------------------+-----------------------------------+
                                     | JSON CLI (`metafs ... --json`)
                                     v
+------------------------------------------------------------------------+
|  metafs (src/cli：无状态 CLI + `exec` 环境注入与并发槽位守卫)           |
+---+--------------------+--------------------+---------------------+----+
    |                    |                    |                     |
    v                    v                    v                     v
+------------+   +---------------+   +----------------+   +--------------+
| src/store  |   | src/cow       |   | src/git        |   | src/adapter  |
|            |   |               |   |                |   |              |
| 内嵌       |   | macOS: APFS   |   | 外置 GIT_DIR   |   | 一期:        |
| sqlite3.c  |   |   clonefile   |   | GIT_WORK_TREE  |   |  - C / C++   |
| 双层克隆   |   | Linux:        |   | GIT_INDEX_FILE |   |  - Rust      |
| 状态树 +   |   |   FICLONE /   |   | checkStat=min  |   |  - Zig       |
| op_journal |   |   Btrfs subvol|   | 冻结 B0 / ckpt |   | .metafs.json |
| 编译并发池 |   |   ext4 降级/  |   | mtime=now 回滚 |   | + 自动探测   |
| + flock    |   |   loopback 池 |   | 分支轻量导出   |   |              |
+-----+------+   +-------+-------+   +--------+-------+   +------+-------+
      |                  |                    |                  |
      +------------------+--------------------+------------------+
                         |
                         v
              +---------------------+
              |      src/core       |
              | 领域模型、ID、状态机|
              | 错误码、策略解析器  |
              +---------------------+
```

### 2.2 Zig 模块划分与依赖约束

根目录通过 `build.zig` + `build.zig.zon` + `.zigversion` 组织单仓库多模块，单向依赖规则禁止循环引用：

| 模块 | 路径 | 职责 | 允许依赖 |
| --- | --- | --- | --- |
| `core` | `src/core/` | 核心领域类型（`RepoId`、`NodeId`、`CheckpointId`、`NodeState`、`PolicyKind`）、错误集、`.metafs.json` 解析（直接基于 `std.json`）与路径匹配规则、状态机转移校验 | 仅 Zig `std` |
| `store` | `src/store/` | 内嵌 `vendor/sqlite3/sqlite3.c`（`build.zig` 通过 `addCSourceFile` 编译，启用 `-DSQLITE_THREADSAFE=1`、`-DSQLITE_OMIT_LOAD_EXTENSION=1`、`-USQLITE_ENABLE_FTS5`、`-DSQLITE_DQS=0`）、连接内强制 PRAGMA 初始化、WAL 迁移脚本、双层克隆状态树 CRUD、两段式谱系查询、`op_journal` 部分唯一索引与崩溃安全 GC 协议、`build_slot_leases` + `flock` 并发槽位与 PID 活性回收 | `core`、`sqlite3.c` |
| `cow` | `src/cow/` | `CowCapability` / `BackendUsed` 与 `CowBackend` vtable 接口及平台实现（macOS APFS `clonefile(2)`、Linux `FICLONE` / Btrfs subvolume、ext4 并行拷贝降级、可选 loopback 池管理）、FD 锚定安全遍历与删除、显式区分 `EXDEV` 与 `EOPNOTSUPP`、macOS Spotlight / Time Machine 排除标记 | `core` |
| `git` | `src/git/` | 系统 `git` plumbing 封装（无 `.git` 工作树操作、带守卫 Method B `B0` 快路径与 Method A 回退、隐藏 `ckpt-N` 写入、`diff`、持锁 `mtime` + `build_generation` 回滚、压平至 `public_base_sha` 的无工作树导出 `refs/heads/metafs/<task>`、隐藏 ref CAS 回收） | `core` |
| `adapter` | `src/adapter/` | `LanguageAdapter` vtable 接口、项目栈自动探测、一期 C/C++（`ccache` + 工作区内 `build/`）/ Rust（`CARGO_INCREMENTAL=0`，默认空 `target/`；M2 目标为 `fork` 优先 `cow_from_parent`，以及按键校验或差异文件 `mtime` 刷新的 opt-in `warm_target_cow`；`sccache` 跨路径实测 0%）/ Zig（`ZIG_GLOBAL_CACHE_DIR` + 可选 `.zig-cache` CoW）适配器、正交 `placement` + `seed_mode` 策略、环境变量/编译参数合成、主机 CPU/内存预算估算 | `core` |
| `cli` | `src/cli/` | 无状态命令行入口、参数解析、统一 JSON 信封与退出码、`metafs exec` 子进程托管与信号转发（SIGINT/SIGTERM 回收槽位） | 全部 5 个内部模块 |
| `capi`（预留） | `src/capi/` | 未来扩展层：导出 C-ABI `libmetafs.{a,dylib,so}` 供 Daemon / MCP / 外部语言通过 FFI 接入 | 全部 5 个库模块 |

> **零外部运行时依赖**：单二进制内置 `sqlite3.c`，无需 `pkg-config`、动态库或包管理器安装 SQLite，发布体积约 2–3 MB。

### 2.3 Zig 0.16.0 工程纪律

Zig 仍处 1.0 之前，跨版本 `std` 变更频繁；为保证人类与 AI Coding Agent 协同开发不跑偏，强制以下 3 条纪律：

1. **硬版本锁定与约定文档**：根目录提交 `.zigversion`（内容 `0.16.0`），并在 `build.zig` 顶部校验 `builtin.zig_version`（版本不匹配立即失败）；同时维护 `ZIG_CONVENTIONS.md`，固定记录 0.16.0 的 `std.Io`、`std.json`、`std.process`、`std.Thread.Pool` 标准写法，禁止混用 0.13/0.14 历史 API。
2. **内存与错误安全门禁**：无状态 CLI 单次命令生命周期统一使用 `std.heap.ArenaAllocator` 管理临时数据；`sqlite3` 句柄、文件描述符及有界线程池 worker 缓冲必须显式 `defer` / `errdefer` 释放；`zig build test` 全量使用 `std.testing.allocator`，任何内存泄漏直接视为测试失败。
3. **单命令跨平台交叉编译**：在 macOS 本机即可通过 `zig build -Dtarget=x86_64-linux-musl` 或 `zig build -Dtarget=aarch64-linux-musl` 直接产出零依赖 Linux 静态二进制，无需搭建容器构建环境。

### 2.4 本机目录布局

```text
~/.metafs/                           # 可由 METAFS_HOME 覆盖
├── state.db                         # 全局 SQLite WAL（双层克隆状态树 + 并发槽位 + op_journal）
├── state.db-wal / state.db-shm
├── locks/
│   ├── store.lock                   # 极短生命周期 flock（跨进程池初始化 / gc 互斥）
│   ├── build_slots.lock             # 编译槽位获取与僵尸回收串行锁
│   └── nodes/
│       └── <node_id>.lock           # 节点级 flock（串行化 checkpoint / rollback / fork / commit / rm）
├── pool.img                         # （可选）Linux ext4 用户的 Btrfs/XFS 稀疏镜像文件
├── pool/                            # （可选）loopback 池挂载点
├── cache/                           # 跨工作区共享内容寻址编译缓存与预热底座（按工具隔离）
│   ├── ccache/
│   ├── sccache/
│   ├── cargo-home/
│   ├── rust-warm-target/            # （可选）剥离 incremental/ 的预热 Rust 依赖 target/ 底座
│   └── zig-global/
└── repos/
    └── <repo_id>/                   # 仓库主路径规范化哈希的前 16 hex
        ├── nodes/
        │   └── <node_id>/
        │       ├── index            # 该节点专属外置 GIT_INDEX_FILE
        │       └── work/            # 暴露给 Agent 的真实目录（无 .git；统一 placement=in_work_tree：build/、target/、.zig-cache/）
        └── ephemeral/               # 仅保留给显式选择 placement=external_dir 的构建目录
            └── <node_id>/
```

**核心隔离原则**：
- 若工作区位于 `~/.metafs/repos/<repo_id>/nodes/<node_id>/work/`，其**上层和内部均不得包含 `.git` 目录**（防止 `git` 或 `rg` 向上遍历误命中其他仓库）。
- 若宿主机 `~/.metafs` 与目标仓库位于**不同挂载点/文件系统**（例如外置盘仓库），`metafs init` 必须明确提示并支持 `--ws-root <same-fs-dir>`，否则 APFS `clonefile(2)` / Linux `FICLONE` 会因 `EXDEV` 无法执行块级克隆。

---

## 3. 克隆状态树（Clone State Tree）与持久化模型

MetaFS 自己维护一棵持久化的**双层克隆状态树**（存储于 `~/.metafs/state.db`），使系统无需依赖 OS 文件系统私有的快照元数据，即可在 macOS 与 Linux 上保持完全一致的谱系语义、策略审计与回滚确定性。

### 3.1 双层树结构

```text
Layer A: 克隆谱系与生命周期树 (Genealogy & Lifecycle Tree)
============================================================
host_root (repo:/abs/path/to/repo, state=ready)
├── ws-a (from host_root @ B0_a, state=ready)
│   ├── ckpt-0 (kind=base, git=sha_b0_a)
│   ├── ckpt-1 (kind=checkpoint, git=sha_1)
│   └── ws-a1 (fork from ws-a @ ckpt-1, state=ready, last_export_ref=refs/heads/metafs/task-1)
│       └── ws-a1-hotfix (fork from ws-a1 @ ckpt-2, state=ready)
└── ws-b (from host_root @ B0_b, state=pruned  <-- 逻辑墓碑，物理目录已删)
    └── ws-b1 (fork from ws-b @ ckpt-1, state=ready  <-- 仍完全可用！)

Layer B: 物化策略与种子清单树 (Materialization Policy & Seed Manifest Tree)
============================================================
每个 clone_node 下挂两类元数据：
├── node_policy_map   : 目录/路径级策略（policy + 正交 placement / seed_mode，不再把 ephemeral 写成“永不克隆”）
└── node_seed_entries : 非版本化免删种子集合（file / symlink / dir；size_bytes 可空，sha256 仅对 <=1 MiB 常规文件惰性计算）
```

**为什么父节点墓碑删除不会破坏子节点（相对 OverlayFS 的结构优势）**：
- 在 APFS `clonefile` 与 Linux `FICLONE`/Btrfs 子卷中，底层数据块由内核按**引用计数（refcount）**管理；删掉父目录 `ws-b/work/` 只释放不再被引用的块，`ws-b1/work/` 的所有数据块毫发无损。
- Git 提交对象由隐藏 ref `refs/metafs/nodes/<node_id>/ckpt-<N>` 钉住；只要还有子节点通过 `origin_checkpoint_id` 引用父节点的某个 checkpoint，GC 就**禁止**删除该隐藏 ref 和父节点墓碑行。

### 3.2 节点生命周期状态机

状态收敛为 **5 个正交生命周期状态**：`creating | ready | pruning | pruned | corrupted`（**移除 `committed`**；导出新鲜度改为派生值 `exported_clean = (last_export_tree_sha IS NOT NULL AND last_export_tree_sha == current_tree_sha)`，避免 Agent 直接修改工作区文件后状态失真）。

```text
  [create / fork]
        │
        v
    creating ────(克隆/冻结 B0 失败)────> corrupted
        │                                  ^  │
   (B0 冻结成功)                           │  │ (rm --force / doctor --repair)
        │              (外部删目录/损坏)   │  │
        v                                  │  v
      ready ───────────────────────────────┴─> pruning ──(中断/失败)──> corrupted
        │                                         │
        └────────(rm，无活跃租约且已导出/--force)─┘
                                                  │ (物理目录与 index 删除完毕)
                                                  v
                                                pruned (墓碑，无引用后再 gc --purge-tombstones)
```

合法状态转移表：

| 当前状态 | 允许转移至 | 触发条件 / 守卫 |
| --- | --- | --- |
| *(无)* | `creating` | 持有节点级互斥锁 + 开启 `op_journal(status='pending')`，预分配 `node_id` 与工作区路径 |
| `creating` | `ready` | CoW/降级克隆完成 + 外置 index 就绪 + 基线 `B0` 写入成功 + `node_seed_entries` 落库 |
| `creating` | `corrupted` | 任意步骤失败或 `doctor` 发现 `pid` 已死亡且未完成 |
| `ready` | `pruning` | `metafs rm`：若存在活跃 `build_slot_leases` 持有 `node_id` 则拒绝（退出码 `3`）；若 `last_export_tree_sha` 与当前树不一致且无 `--force` 则拒绝（退出码 `3`） |
| `ready` | `corrupted` | `doctor` 发现 `work/` 被外部删除、外置 index 不可恢复等损坏 |
| `pruning` | `pruned` | 物理 `work/`、`ephemeral/`、`index` 删除完成；若无子引用则走崩溃安全 GC 协议清理隐藏 Git refs，否则保留被引用 ref 并记为墓碑 |
| `pruning` | `corrupted` | 删除过程崩溃/失败，待 `doctor --repair` 收敛 |
| `corrupted` | `pruning` | `rm --force` / `doctor --repair` |
| `pruned` | *(物理行删除)* | 仅 `metafs gc --purge-tombstones` 在§3.4 崩溃安全 GC 协议下确认无任何引用时执行 |

> **Rollback 后的 checkpoint 谱系规则**：`rollback` 将 `active_checkpoint_id` 移动至回滚目标；下一次 `checkpoint` 以新的 `active_checkpoint_id` 为 `parent_checkpoint_id`，`seq` 在节点内单调递增永不复用；原后续 checkpoint 只要仍被子节点 `origin_checkpoint_id` 或其他 `parent_checkpoint_id` 引用即严格保留。

### 3.3 SQLite WAL 完整 DDL

每个 SQLite 连接在 **`Db.openFile()`（及 `Db.openMemory()`）内部**必须按以下顺序强制执行并校验（任一步失败立即 `errdefer sqlite3_close(db)`）：

```sql
PRAGMA busy_timeout = 5000;   -- 必须最先执行，避免并发打开在 journal_mode=WAL 处直接 SQLITE_BUSY
PRAGMA journal_mode = WAL;    -- file-backed 连接断言返回 "wal"；:memory: 返回 "memory"
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;     -- 断言查询返回 1
```

完整 Schema（v1.1）：

```sql
CREATE TABLE IF NOT EXISTS repos (
    repo_id          TEXT PRIMARY KEY,
    host_root_path   TEXT NOT NULL UNIQUE,
    git_dir_path     TEXT NOT NULL,
    ws_root_path     TEXT NOT NULL,
    fs_type          TEXT NOT NULL CHECK (fs_type IN ('apfs', 'btrfs', 'xfs_reflink', 'bcachefs', 'ext4_fallback', 'loopback_btrfs', 'loopback_xfs')),
    cow_capability   TEXT NOT NULL CHECK (cow_capability IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    default_adapters TEXT NOT NULL DEFAULT '[]', -- JSON array: ["cpp","rust","zig"]
    created_at_ms    INTEGER NOT NULL,
    updated_at_ms    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS clone_nodes (
    node_id              TEXT PRIMARY KEY,
    repo_id              TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    name                 TEXT NOT NULL,
    node_kind            TEXT NOT NULL CHECK (node_kind IN ('host_root', 'workspace')),
    parent_node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
    origin_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
    depth                INTEGER NOT NULL CHECK (depth >= 0),
    state                TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'pruning', 'pruned', 'corrupted')),
    backend_used         TEXT NOT NULL CHECK (backend_used IN ('host_direct', 'clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    work_path            TEXT NOT NULL,
    ephemeral_root_path  TEXT,
    index_path           TEXT,
    base_commit_sha      TEXT,                   -- B0 (40 hex)；host_root 为 NULL
    host_head_sha        TEXT,                   -- 创建瞬间宿主机 HEAD
    public_base_sha      TEXT,                   -- 导出压平目标（最近公开祖先 commit）；depth>=2 继承父节点
    host_dirty_state     TEXT NOT NULL DEFAULT 'clean' CHECK (host_dirty_state IN ('clean', 'dirty', 'merging', 'rebasing')),
    active_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE SET NULL,
    last_export_ref      TEXT,                   -- e.g. refs/heads/metafs/task-1
    last_export_sha      TEXT,
    last_export_tree_sha TEXT,                   -- 用于派生导出新鲜度，替代原 committed 状态
    build_generation     INTEGER NOT NULL DEFAULT 0 CHECK (build_generation >= 0), -- 每次 rollback 递增
    created_at_ms        INTEGER NOT NULL,
    updated_at_ms        INTEGER NOT NULL,
    pruned_at_ms         INTEGER,
    metadata_json        TEXT NOT NULL DEFAULT '{}',
    CHECK (
        (node_kind = 'host_root' AND parent_node_id IS NULL AND depth = 0 AND origin_checkpoint_id IS NULL)
        OR
        (node_kind = 'workspace' AND parent_node_id IS NOT NULL AND depth >= 1)
    ),
    CHECK (
        (state = 'pruned' AND pruned_at_ms IS NOT NULL)
        OR
        (state != 'pruned' AND pruned_at_ms IS NULL)
    )
);

-- 同一仓库下未 pruned 节点名称唯一；删除后允许同名重建，旧节点保留为历史墓碑
CREATE UNIQUE INDEX IF NOT EXISTS idx_clone_nodes_active_name
    ON clone_nodes(repo_id, name)
    WHERE state != 'pruned';

CREATE UNIQUE INDEX IF NOT EXISTS idx_clone_nodes_host_root
    ON clone_nodes(repo_id)
    WHERE node_kind = 'host_root';

CREATE INDEX IF NOT EXISTS idx_clone_nodes_parent
    ON clone_nodes(parent_node_id);

CREATE INDEX IF NOT EXISTS idx_clone_nodes_repo_state
    ON clone_nodes(repo_id, state);

CREATE TABLE IF NOT EXISTS checkpoints (
    checkpoint_id        TEXT PRIMARY KEY,
    node_id              TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE RESTRICT,
    seq                  INTEGER NOT NULL CHECK (seq >= 0),
    kind                 TEXT NOT NULL CHECK (kind IN ('base', 'checkpoint', 'export')),
    git_commit_sha       TEXT NOT NULL,
    git_ref              TEXT NOT NULL UNIQUE,   -- e.g. refs/metafs/nodes/<node_id>/ckpt-1
    parent_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE RESTRICT,
    message              TEXT NOT NULL DEFAULT '',
    files_changed        INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0), -- 引用计数缓存，GC 禁止仅凭此列删除
    created_at_ms        INTEGER NOT NULL,
    UNIQUE (node_id, seq)
);

CREATE INDEX IF NOT EXISTS idx_checkpoints_node_seq
    ON checkpoints(node_id, seq DESC);

-- Layer B1: 节点级目录/路径物化策略（policy 与 placement / seed_mode 正交解耦）
CREATE TABLE IF NOT EXISTS node_policy_map (
    node_id     TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
    rel_path    TEXT NOT NULL,                   -- 相对 repo root，使用 POSIX '/' 分隔，无前导 '/'
    entry_kind  TEXT NOT NULL CHECK (entry_kind IN ('dir', 'file', 'symlink', 'pattern')),
    policy      TEXT NOT NULL CHECK (policy IN ('cow', 'excluded_git', 'ephemeral', 'fallback_copy', 'shared_cache')),
    placement   TEXT NOT NULL DEFAULT 'in_work_tree' CHECK (placement IN ('in_work_tree', 'external_dir')),
    seed_mode   TEXT NOT NULL DEFAULT 'empty' CHECK (seed_mode IN ('empty', 'cow_from_parent', 'cow_from_warm_base')),
    source_rule TEXT NOT NULL,                   -- e.g. 'builtin:git', 'adapter:cpp', 'config:.metafs.json'
    bytes_hint  INTEGER NOT NULL DEFAULT 0 CHECK (bytes_hint >= 0),
    PRIMARY KEY (node_id, rel_path)
);

-- Layer B2: 非版本化免删种子集合（rollback 默认保护；fork --at 墓碑回退见 §5.3）
CREATE TABLE IF NOT EXISTS node_seed_entries (
    node_id      TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
    rel_path     TEXT NOT NULL,
    origin       TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    entry_kind   TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink', 'dir')),
    size_bytes   INTEGER CHECK (size_bytes IS NULL OR size_bytes >= 0), -- dir 可为 NULL
    mtime_ns     INTEGER NOT NULL,
    mode         INTEGER NOT NULL,
    sha256       TEXT,                           -- 仅对 <= 1 MiB 常规文件惰性计算，其余为 NULL
    PRIMARY KEY (node_id, rel_path)
);

-- 全局本机编译并发槽位租约表（跨仓库共享）
CREATE TABLE IF NOT EXISTS build_slot_leases (
    slot_id           INTEGER PRIMARY KEY AUTOINCREMENT,
    holder_pid        INTEGER NOT NULL,
    pid_start_time_ms INTEGER NOT NULL,          -- 防止 OS PID 复用导致误杀/误留
    node_id           TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    adapter           TEXT NOT NULL,
    jobs_granted      INTEGER NOT NULL CHECK (jobs_granted > 0),
    mem_budget_mb     INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    acquired_at_ms    INTEGER NOT NULL,
    heartbeat_at_ms   INTEGER NOT NULL,
    command           TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_build_slots_pid
    ON build_slot_leases(holder_pid, pid_start_time_ms);

-- 多步操作日志（支持崩溃后 `metafs doctor` 幂等恢复 + 每节点至多 1 个 pending 操作）
CREATE TABLE IF NOT EXISTS op_journal (
    op_id         TEXT PRIMARY KEY,
    repo_id       TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    node_id       TEXT REFERENCES clone_nodes(node_id) ON DELETE SET NULL,
    op_type       TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'fork', 'checkpoint', 'rollback', 'commit', 'rm', 'gc')),
    step          TEXT NOT NULL,
    status        TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
    payload_json  TEXT NOT NULL DEFAULT '{}',
    pid           INTEGER NOT NULL,
    started_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL,
    error_message TEXT
);

CREATE INDEX IF NOT EXISTS idx_op_journal_status
    ON op_journal(status, updated_at_ms);

-- 节点级 DB 互斥约束：同一 node_id 同一时刻至多存在 1 条 pending 操作
CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending
    ON op_journal(node_id)
    WHERE status = 'pending' AND node_id IS NOT NULL;
```

> **节点级互斥双保险**：进程层通过 `locks/nodes/<node_id>.lock`（`flock`）串行化 `checkpoint` / `rollback` / `fork` / `commit` / `rm` 与构建前校验；数据库层由 `idx_op_journal_node_pending` 兜底。`metafs rm` 若检测到 `build_slot_leases` 存在该 `node_id` 的活跃租约，立即拒绝（退出码 `3`）。

### 3.4 两段式树查询与崩溃安全 GC 协议

原单条递归 CTE 在递归步过滤 `pruned` 会截断存活后代（与虚线占位语义自相矛盾）。`metafs tree` 默认视图改为**两段式祖先回溯查询**：

```sql
-- 步骤 1：选取所有存活节点；步骤 2：沿 parent_node_id 向上回溯补齐其所有墓碑祖先（标记 is_placeholder=1）
WITH RECURSIVE live AS (
    SELECT node_id
    FROM clone_nodes
    WHERE repo_id = :repo_id AND state != 'pruned'
),
kept(node_id) AS (
    SELECT node_id FROM live
    UNION
    SELECT c.parent_node_id
    FROM clone_nodes c
    JOIN kept k ON c.node_id = k.node_id
    WHERE c.parent_node_id IS NOT NULL
)
SELECT c.node_id, c.name, c.node_kind, c.parent_node_id, c.origin_checkpoint_id,
       c.depth, c.state, c.backend_used, c.base_commit_sha, c.public_base_sha,
       c.last_export_ref, c.last_export_tree_sha, c.build_generation,
       CASE WHEN c.state = 'pruned' THEN 1 ELSE 0 END AS is_placeholder
FROM clone_nodes c
JOIN kept k ON c.node_id = k.node_id
ORDER BY c.depth, c.name;
```

传入 `--all` 时直接查询 `WHERE repo_id = :repo_id ORDER BY depth, name`（含无存活后代的叶子墓碑）。

- **Track 1–4 与 `v0.2.0` 加固摘要**：
  - **并行克隆遍历（`src/cow/parallel_walk.zig`）**：FD 锚定 `openat(O_NOFOLLOW)` 并行拷贝/reflink 遍历，对只读目录（`0o555`）按最深优先 `fchmod` 恢复原权限；Linux `btrfs`/`xfs (reflink=1)` 原生内核验证 `12/12 PASS`。
  - **纯 Zig `index_fast` 与 Tier 0/1/2 检查点（`src/git/index_fast.zig`、`src/git/checkpoint.zig`）**：零 libc 并发扫描（macOS `getattrlistbulk` / Linux `statx`），`TREE` 递归深度上限 `256`；Tier 1 哈希前捕获 `stat_before`、完成后核对 `stat_after`，延迟 index rename 至 ref CAS 成功之后，并以 `pre_root_matches_parent` 门禁防止引用已被回收对象；只读 `git diff` 显式注入 `-c diff.autoRefreshIndex=false`（`index_fast` 对 stat-dirty 同大小文件做 SHA-1 复核；`isWorkTreeCleanAgainst` 使用 `--numstat -z` 并对纯二进制回退 patch 检查，对未忽略空目录回退慢路径）；`tmp_obj_metafs_` 前缀配合 `git prune`。
  - **O(1) 隐藏引用收敛与原子迁移（`src/store/sqlite.zig`、`src/store/gc.zig`、`src/cli/doctor.zig`）**：每节点维护 `base` + 单条前进 `head` + 回滚分叉按需创建的 `pin-<seq>`，并由 `node_git_refs` 投影表追踪与 Fast-Delete / Fast-Rewind GC 回收；`v0.1.0 -> v0.2.0` SQLite 迁移收敛为单事务 `BEGIN IMMEDIATE ... COMMIT` + `PRAGMA user_version = 2` 幂等回填；写操作统一在 `beginOp` 前用 `hasRecoverableOpForNode` 阻塞 `pending`/`needs_doctor`（允许 `rm --force` 清理卡死 `creating`/`pruning`），`doctor` 校验 `git_commit_sha == ref_sha` 且仅在 `revert_ok` 时清理 `pin`。
  - **可选只读 `git` Shim（`src/cli/git_shim.zig`）**：`$METAFS_HOME/shims/readonly/git` multi-call 符号链接（`work/` 零 `.git`），全 token 危险选项扫描（不在 `--` 处提前中断），拦截 `describe --dirty/--di/--broken/--b` 等写/逃逸选项与环境（exit `126`）；`runner.zig` 无条件跳过自身可执行文件与 shim 符号链接（不依赖 `METAFS_GIT_SHIM_*` 环境变量）；非静默处理 `deleteRefCas` 错误。

**崩溃安全 GC 协议（解决 SQLite 与 Git 无法跨库原子回滚）**：
绝不信任缓存列 `pinned_for_fork` 作为删除依据。`metafs gc` 回收任意隐藏 `checkpoint` ref 或 `pruned` 墓碑行必须严格走 4 步：

1. **持锁校验引用闭包（`BEGIN IMMEDIATE`）**：同一事务内校验 3 类依赖均为空：
   - `NOT EXISTS (SELECT 1 FROM clone_nodes WHERE origin_checkpoint_id = :cid)`
   - `NOT EXISTS (SELECT 1 FROM checkpoints WHERE parent_checkpoint_id = :cid)`
   - `NOT EXISTS (SELECT 1 FROM clone_nodes WHERE active_checkpoint_id = :cid)`
   （物理删除 `pruned` 墓碑行前，另校验 `NOT EXISTS (SELECT 1 FROM clone_nodes WHERE parent_node_id = :nid)` 且无 `pending` / `needs_doctor` 的 `op_journal` 记录。）
2. **先持久化删除意图**：在同一 `BEGIN IMMEDIATE` 事务中插入 `op_journal(op_type='gc', step='delete_ref_pending', status='pending', payload_json='{"checkpoint_id":"...","git_ref":"...","old_sha":"..."}')` 并提交，阻止并发 `fork` 再次引用该行。
3. **Git CAS 删除 ref**：调用 `git update-ref -d <git_ref> <old_sha>`（仅当当前 ref 仍指向预期 `<old_sha>` 才删除）。若进程在步骤 2–4 之间崩溃，`metafs doctor --repair` 根据 `op_journal` 幂等重放（确认 ref 已不存在或仍等于 `old_sha` 后推进）。
4. **最终提交 SQL 清理**：新开 `BEGIN IMMEDIATE` 事务删除 `checkpoints`（及叶子 `pruned` `clone_nodes`）行，并将 `op_journal.status` 更新为 `'committed'`。

---

## 4. 块级 CoW 存储引擎（macOS + Linux）

### 4.1 后端抽象

```zig
const std = @import("std");

pub const CowCapability = enum {
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,
    // dbName() -> "clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"
};

pub const BackendUsed = enum {
    host_direct,
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,
    // dbName() -> "host_direct" | "clonefile" | "ficlone" | "btrfs_subvol" | "copy_fallback"
};

pub const CowError = error{
    CrossDeviceExdev,      // EXDEV：跨文件系统，不可静默退化（ext4 -> Btrfs pool 需显式初始拷贝）
    UnsupportedCapability, // EOPNOTSUPP：单文件或文件系统不支持块级克隆
    SymlinkEscape,         // 检测到符号链接逃逸，拒绝穿越或删除
    NotFound,
    IoFailed,
    OutOfMemory,
};

pub const CloneReport = struct {
    backend: BackendUsed,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
};

pub const FsProbe = struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: CowCapability,
};

pub const CowBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        capability: *const fn (ptr: *anyopaque) CowCapability,
        probeSameFs: *const fn (ptr: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe,
        /// 按策略树（含 placement / seed_mode）克隆 src -> dst，在到达排除目录前短路
        cloneTree: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, src: []const u8, dst: []const u8, policy: *const CompiledPolicy) anyerror!CloneReport,
        /// FD 锚定安全删除：先打开受信任 allowed_root_path FD，再逐级 openat(O_NOFOLLOW) + unlinkat 删除 rel_subpath
        removeSubtree: *const fn (ptr: *anyopaque, allowed_root_path: []const u8, rel_subpath: []const u8) anyerror!void,
    };
};
```

底层平台调用直接走 C ABI / Linux syscall，无需第三方绑定层：
- macOS：直接声明 `extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;`。**安全区分**：`CLONE_NOFOLLOW = 0x0001` 仅阻止跟随末端组件，遍历受信任工作区路径时优先使用 **`CLONE_NOFOLLOW_ANY = 0x0008`**（注：macOS SDK `sys/clonefile.h` 中 `CLONE_ACL = 0x0004`、`CLONE_RESOLVE_BENEATH = 0x0010`，或逐级 FD 校验）。
- Linux：直接调用 `std.os.linux.ioctl(dst_fd, FICLONE, @intCast(src_fd))`（`FICLONE = std.os.linux.IOCTL.IOW(0x94, 9, c_int)`，x86_64/aarch64 下为 `0x40049409`）。

### 4.2 平台实现矩阵

| 平台 / 文件系统 | 原语 | 权限 | 关键实现细节 |
| --- | --- | --- | --- |
| **macOS（APFS）** | `clonefile(2)`（`CLONE_NOFOLLOW_ANY` / `CLONE_NOFOLLOW`） | 免 root | **强制目录级短路**：顶层遇到 `.git`、`build/` 等排除项直接跳过；其余无内部排除规则的子目录直接目录级 `clonefile`（M0 实测 10k 仓库目录短路 `74.7 ms` vs 逐文件 `748.3 ms`，**快 10×**）。在 `<ws_root>/` 与 `<node_id>/`（`work/` 上层，绝不污染 Git 工作树）写入 `.metadata_never_index` 并调用 `tmutil addexclusion`（静默失败不阻断）以防 Spotlight 索引风暴与 Time Machine 爆盘 |
| **Linux（Btrfs）** | `ioctl(FICLONE)`；纯子树且无内部排除规则时可选 Btrfs subvolume snapshot | 默认免 root（子卷删除视内核挂载选项） | 优先 `FICLONE` 做文件级块克隆，天然无子卷删除权限陷阱；若检测到整棵 `src` 可直接作为子卷且用户显式启用 `--btrfs-subvol`，再切为 O(1) 快照 |
| **Linux（XFS `reflink=1` / bcachefs）** | `ioctl(FICLONE)` | 免 root | 与 Btrfs 共用 `LinuxFiclone` 路径；遇到单文件不支持（`EOPNOTSUPP` → `UnsupportedCapability`）记录到 `node_policy_map(policy='fallback_copy')` 并退化为常规拷贝；**`EXDEV`（跨卷）严禁静默退化** |
| **Linux（ext4 默认）** | 并行常规拷贝（跳过 `.git` 与空 `ephemeral`） | 免 root | 明确在 `init`/`create` 输出与 JSON `warnings` 中标注 `copy_fallback`；源码与小型种子文件并行复制，编译加速依赖 `ccache` / `ZIG_GLOBAL_CACHE_DIR` / 可选 `warm_target_cow` |
| **Linux（ext4 可选加速）** | `metafs pool init --size 40G --fs btrfs` 创建 `~/.metafs/pool.img` 稀疏镜像并挂载到 `~/.metafs/pool/` | 仅初始化需一次性 `sudo` | **注意 `EXDEV` 边界**：ext4 宿主机无法直接向 Btrfs loopback 池 `FICLONE`，首次入池须执行一次性显式拷贝，之后池内所有 `fork` 才享完整 `FICLONE` |

### 4.3 克隆与删除安全不变量

1. **FD 锚定遍历与删除（消除 TOCTOU 符号链接竞态）**：禁止“先 canonicalize 父路径再按绝对路径删除”。`removeSubtree(allowed_root_path, rel_subpath)` 必须先打开受信任 `allowed_root_path` 目录 FD，拒绝包含 `..` 或前导 `/` 的 `rel_subpath`，逐级 `openat(..., O_NOFOLLOW | O_DIRECTORY)` 进入子目录并用 `unlinkat` 删除。macOS 克隆区分 `CLONE_NOFOLLOW` 与全路径 `CLONE_NOFOLLOW_ANY`。
2. **全错误路径 FD 释放**：任何提前返回或错误路径都必须关闭已打开目录 FD（使用 Zig `std.Io.Dir.SelectiveWalker` 时，须在 `defer` 中先 `while (walker.stack.items.len > 1) walker.leave(io);` 再 `walker.deinit()`）。
3. **符号链接不穿透**：遍历时严禁跟随符号链接，符号链接本身原样复制其 target 字符串。
4. **先建临时目录再原子 rename**：克隆写入 `<node_dir>/.work.tmp.<op_id>`，完成后再 `rename` 至 `<node_dir>/work`，避免中断留下半成品被 Agent 误挂载。

---

## 5. 外置 Git Plumbing 引擎与硬不变量

### 5.1 无 `.git` 隔离与外置 Index 机制

Agent 工作区 `<ws>` 内**绝对不存在 `.git` 目录或 `.git` 文件**。MetaFS 对该工作区的一切 Git 操作统一注入：

```text
GIT_DIR        = <host_repo>/.git
GIT_WORK_TREE  = <node_work_path>
GIT_INDEX_FILE = ~/.metafs/repos/<repo_id>/nodes/<node_id>/index
```

并固定传递命令行覆盖（不修改主仓 `.git/config`）：

```text
git -c core.checkStat=minimal -c core.fsmonitor=false -c core.splitIndex=false -c core.fileMode=true -c core.quotepath=false ...
```

**关键 Pitfall：`core.checkStat=minimal` 不可省略且禁止与 `default` 混用**。APFS `clonefile` 与 `FICLONE` 会为副本分配新的 `inode` 编号；M0 实测省略 `minimal` 会让克隆后 `diff --stat` 慢 **34.1×（10k）** 与 **61.5×（50k）**，而同一外置 index 混切回 `default` 会触发一次性全树重哈希毛刺（50k 达 `7.66 s`）。同时强制禁用 `core.fsmonitor` 与 `core.splitIndex`，防止外置 index 读取宿主监控位或往宿主 `.git/` 写入 `sharedindex`。

### 5.2 创建瞬间冻结基线 `B0`（带守卫 Method B 快路径 + Method A 兜底）

M0 实测显示：字面 `read-tree` + `add -A`（**Method A**）会清空 `lstat` 缓存，10k `clone + B0` P95 为 **`1,296.90 ms`**（未达 `< 1.0 s`）；而复制宿主 index + `core.checkStat=minimal`（**Method B**）为 **`175.44 ms` P95（快 7.6×）**。但无条件使用 Method B 会继承危险索引标志与扩展，因此 v1.1 采用**带守卫快路径**：

1. **宿主状态、`--from` 禁用与嵌套 `.git` 预检**：
   - 检查宿主 `.git/MERGE_HEAD`、`.git/rebase-merge`、`.git/rebase-apply`，映射 `host_dirty_state` 为 `merging | rebasing`（否则初判 `clean` / `dirty`）。
   - 若调用方传入 **`--from <path>`**，直接**禁用 Method B**（严禁把宿主 `.git/index` 配对给另一棵源目录树），强制走 Method A。
   - **gitlink `160000` / 嵌套 `.git` 拒绝（M1 策略）**：工作区不允许包含嵌套 `.git` 目录/文件（如子模块或 Agent 自行 `git clone` 的子仓库）；索引含 `160000`（gitlink）条目或工作树出现嵌套 `.git` 时一律明确拒绝（子模块支持留待后续单独设计）。空仓（无 `HEAD`）或缺失宿主 index 同样不准入 Method B。
2. **Method B（先复制后校验的快路径）**：
   - **强制 copy-then-validate 顺序**：先使用 APFS `clonefile`（Linux 使用保留 `mtime` 的拷贝或 `FICLONE`）将 `<host>/.git/index` 复制至节点专属外置 `index`，**保持 index 文件自身 `mtime` 不变以维持 racy-git 保护**；随后**仅针对这份不可变候选副本**执行全部准入校验（`ls-files -v -t -u` 检查 `assume-unchanged`、`skip-worktree`、unmerged 条目；解析扩展头拒绝 `splitIndex` / `sparseIndex` / 未安全隔离的 `fsmonitor` 扩展；拒绝 `160000` gitlink 条目）。绝不允许“先查宿主 index 再二次按路径复制”。
   - 任一守卫失败即丢弃候选副本并回退 Method A；全部通过后，在 `-c core.checkStat=minimal -c core.fsmonitor=false -c core.splitIndex=false` 下执行 `git add -A` → `git write-tree`。
   - **`core.checkStat=minimal` 有界权衡说明**：保留候选 index 的 `mtime` 仅能保护 Git 的 racy-index 窗口（`minimal` 下为整秒精度）；因为 `minimal` 会忽略亚秒时间戳与 inode 编号，对于**早于 index `mtime`（落在 racy 窗口之外）、字节数完全相同且整秒 `mtime` 恰好一致**的就地篡改，仅靠 stat 元数据无法检出，此类场景必须依赖内容校验或 Method A。
3. **准入拒绝 → Method A（安全兜底）**：
   - 将主仓 `HEAD` 对应的树读入节点专属外置 index：`git read-tree <host_head_sha>`（空仓跳过），再执行 `git add -A` → `git write-tree`。
4. **写入 `B0` 与种子清单**：
   - 若 `T0 == tree(host_head_sha)`：置 `B0 = host_head_sha`、`host_dirty_state = 'clean'`（除非处于 `merging`/`rebasing`）。
   - 否则：用 `git commit-tree T0 -p <host_head_sha> -m "metafs:base:<node_id>"` 生成隐藏基线提交 `B0`，非 `merging`/`rebasing` 时置 `host_dirty_state = 'dirty'`。
   - 统一记录 `public_base_sha = host_head_sha`（空仓为 `NULL`），写入隐藏引用 `refs/metafs/nodes/<node_id>/base -> B0` 与 `checkpoints(seq=0, kind='base')`，并扫描被 `.gitignore` 忽略且已克隆进 `<ws>` 的种子（`file | symlink | dir`，`<= 1 MiB` 常规文件惰性算 SHA-256）写入 `node_seed_entries`。

> **M1 强制对抗等价门禁**：自动化测试必须覆盖 `assume-unchanged`、`skip-worktree`、同秒等字节修改、**早于 index 的等字节同秒碰撞（明确其内容校验 / Method A 边界）**、**检查与复制之间替换宿主 index**、`--from` 禁用 Method B、**gitlink `160000` 与嵌套 `.git` 拒绝**、已暂存未提交、已删除、未合并冲突、split/sparse index 与 `fsmonitor` 矩阵，断言 `tree(Method A) == tree(Method B_guarded)`。

**收益**：
- `metafs diff <ws>` 默认对比 `<ws>` vs **`B0`**，精确剥离开发者原有的脏改动，只展示该 Agent 真正做的修改。
- 开发者在 `create` 返回后继续在主目录编辑、切换分支甚至 `git reset`，完全不影响已冻结的 `<ws>` 与 `B0`。

### 5.3 递归 `fork`（任意深度派生与墓碑种子回退）

执行 `metafs fork <parent_ws> [--at <ckpt>] <child_ws>`（持父节点 `flock`）：

- **实时模式（省略 `--at`）**：**强制先给父节点自动执行一次 `checkpoint`**（无新改动则复用当前 `active_checkpoint_id`），再按策略树（含正交 `placement` / `seed_mode`）CoW 克隆 `<parent_ws>/work` 并冻结 `B0_child`（M1 默认仍排除构建目录；M2 优先为 `fork` 启用同树安全的 `cow_from_parent` 作为默认），建立硬不变量 **`tree(B0_child) == tree(origin_ckpt)`**。子节点设置 `parent_node_id = parent.node_id`、`origin_checkpoint_id = parent_ckpt.id`、`public_base_sha = parent.public_base_sha`、`host_dirty_state = parent.host_dirty_state`、`depth = parent.depth + 1`。
- **历史定点模式（`--at <ckpt>`）**：用外置 index 从 `<ckpt>` 的 `git_commit_sha` 检出 tracked 文件（应用 §5.4 时间戳规则），再按**非版本化免删种子语义**补齐忽略本地文件：
  - 若父节点仍存活：从 `<parent_ws>/work` CoW 补齐种子（`seed_origin = "parent"`）。
  - 若父节点已 `pruned`（物理 `work/` 已删除）：依次回退至**最近存活祖先**或**宿主机工作目录** CoW 补齐（`seed_origin = "nearest_living_ancestor:<node_id>" | "host_root" | "none"`），并在 JSON `warnings` 中显式说明种子来自当前存活源而非 `<ckpt>` 历史时刻。

### 5.4 `checkpoint` 与 `rollback` 硬不变量

- **`metafs checkpoint <ws> -m "..."`**（持节点级 `flock`）：
  - 使用外置 index 执行 `git add -A` → `write-tree` → `commit-tree -p <active_checkpoint_sha>` → `update-ref refs/metafs/nodes/<node_id>/ckpt-<N> <sha>`。
  - 若与 `active_checkpoint_id` 的 tree SHA 完全一致，默认幂等返回 `unchanged: true`（不产生冗余提交）。
  - `seq` 节点内单调递增永不复用；写入 `checkpoints` 行并更新 `clone_nodes.active_checkpoint_id`。
- **`metafs rollback <ws> --to <base|ckpt-N>`**（持节点级 `flock`；若存在活跃 `build_slot_leases` 持有 `node_id` 则拒绝，防与并发构建竞态）：
  1. **防陈旧二进制双保险（`mtime` + `build_generation`）**：所有被恢复或重新写入的 tracked 文件刷新为 **`mtime = max(now(), artifact_max_mtime + 1s)`**（解决文件系统粗粒度时间戳、时钟调整与同秒产物导致 `make`/`ninja`/`cargo` 跳过重编的问题）；同时将 `clone_nodes.build_generation` 原子加 1；若适配器无法证明增量产物新鲜（如删除头文件、生成依赖图变更或中断构建残留），自动触发适配器级局部清理或干净重编兜底。
  2. **4 类文件精确处置表**（消除未跟踪与忽略文件歧义）：

| 文件类别 | 判定依据 | `rollback` 默认行为 |
| --- | --- | --- |
| `tracked` | 位于目标 `ckpt` 或当前基线 Git tree | 恢复至目标 `ckpt` 内容并刷新 `mtime`；目标树已移除者删除 |
| `inherited_seed` | 位于 `node_seed_entries`（如 `.env.local`） | 保留不删（非版本化，不还原其内部修改） |
| `post_clone_ignored` | 克隆后新增、被 `.gitignore` 忽略且不属于 `ephemeral`（如 Agent 临时安装的依赖） | 默认保留不误删（`--dry-run`/JSON 单独列出；显式 `--clean-ignored` 时清理） |
| `untracked` | 不在目标 tree、不在 `.gitignore`、不在种子/易失白名单 | 删除（支持 `--dry-run` 预览） |

  3. **`ephemeral` 构建目录**（含 `in_work_tree` 与 `external_dir`）：默认保留不清空（依赖第 1 条触发精确重编/失效），除非显式传 `--clean-build`。
  4. **移动游标**：更新 `clone_nodes.active_checkpoint_id` 指向回滚目标；后续 `checkpoint` 以它为父、`seq` 单调递增，原后续被钉住的 checkpoint 严格保留。

### 5.5 轻量导出 `metafs commit`（绝不触碰主仓工作树、禁止泄漏隐藏链）

`metafs commit <ws> --branch metafs/<task> -m "..." [--onto head|base] [--allow-non-metafs-branch] [--force]`（持节点级 `flock`）：

1. 将当前 `<ws>` 拍成临时提交树 `T_final`。
2. **明确选择导出基线并严防隐藏链外泄**：
   - 若 `host_dirty_state != 'clean'` 且未显式传 `--onto head` 或 `--onto base`，**直接拒绝导出（退出码 `4`）**，提示用户明确选择。
   - **所有 `fork` 子节点（`depth >= 2`）一律压平至 `public_base_sha`**（即以最近公开提交为唯一父提交，构造单个干净提交 `C_export`），**严禁**将任何隐藏 `metafs:base:*` 或 `ckpt-*` 提交链带入公开分支 `refs/heads/metafs/<task>`。
   - `--onto head`：以 `public_base_sha`（即 `host_head_sha`）为父提交，将改动压成单提交；JSON 的 `includes_host_dirty` 如实反映导出提交的祖先链或树是否包含宿主未提交改动（不隐式做三方剥离/冲突合并，严格遵守 §1.3 非目标）。
   - `--onto base`：仅当 `depth == 1` 且用户显式接受以冻结基线 `B0` 为父提交时允许（`depth >= 2` **必须报错拒绝**，禁止静默忽略，杜绝隐藏链外泄）；由于 `B0` 含宿主脏改动，`includes_host_dirty` 应为 `true`（当 `host_dirty_state != 'clean'`）。
   - 执行 `git commit-tree T_final -p <export_parent> -m "<msg>"`。
3. 原子 CAS 更新目标分支：`git update-ref --no-deref refs/heads/metafs/<task> <C_export> <expected_old_sha_or_zeros>`。
   - **默认命名空间守卫**：默认仅允许写入 `refs/heads/metafs/*`；写入其他分支命名空间必须显式传入 `--allow-non-metafs-branch`。
   - **符号引用拒绝与 `--no-deref`**：所有受管 ref 写入与隐藏 ref 删除一律使用 `--no-deref`，并在更新前显式拒绝符号引用目标（防止 `refs/heads/metafs/<task>` 作为 symbolic ref 间接改写受检出的 `refs/heads/main`）。
   - **主仓与 linked worktree 分支保护**：通过 `git worktree list --porcelain`（而不仅是主仓 `git symbolic-ref HEAD`）禁止写入主仓及任意 linked worktree 当前检出的分支；禁止修改主仓 `.git/index` 与工作目录文件。
   - **基于 `last_export_sha` 的 CAS 重导出规则**：无 `--force` 时，仅允许目标分支不存在（期望全零 SHA）或**当前 tip 恰好等于 `clone_nodes.last_export_sha`**（支持同一工作区安全重导出，同时防止静默覆盖他人追加或分叉的提交）；其余不一致情况一律拒绝（退出码 `4`，需显式 `--force`）。
4. 记录 `checkpoints` 行（`kind = 'export'`），并更新 `clone_nodes.last_export_ref`、`last_export_sha`、`last_export_tree_sha`（节点 `state` 保持 `ready`，导出新鲜度由 `last_export_tree_sha == current_tree_sha` 派生）。

### 5.6 `.git` 缺失兼容环境变量

部分构建脚本（如 `build.rs`、`CMake`、`vergen`）会探测当前 Git commit。`metafs exec` 与 `metafs env` 统一注入只读元数据（不暴露可写 `.git`）：

- `METAFS_NODE_ID` / `METAFS_NODE_NAME`
- `METAFS_WORK_DIR`
- `METAFS_BASE_COMMIT=<B0>`
- `METAFS_GIT_HEAD=<host_head_sha>`
- `METAFS_EPHEMERAL_DIR=<ephemeral_dir>`

---

## 6. 插件化语言适配器与全局编译并发治理（一期：C++ / Rust / Zig）

### 6.1 适配器接口与 `.metafs.json`

```zig
const std = @import("std");

pub const AdapterContext = struct {
    repo_root: []const u8,
    work_dir: []const u8,
    ephemeral_dir: []const u8,
    cache_root: []const u8, // ~/.metafs/cache
    build_jobs: u32,        // 由全局并发槽位池动态分配
    config: *const AdapterConfig,
};

pub const LanguageAdapter = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        id: *const fn (ptr: *anyopaque) []const u8, // "cpp" | "rust" | "zig"
        detect: *const fn (ptr: *anyopaque, repo_root: []const u8) bool,
        policyRules: *const fn (ptr: *anyopaque) []const PolicyRule,
        buildEnv: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, ctx: *const AdapterContext) anyerror!AdapterEnvPlan,
        healthCheck: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator) AdapterHealth,
    };
};
```

仓库根目录可选 `.metafs.json` 声明式覆盖（直接由 Zig 内置 `std.json.parseFromSlice` 解析，零第三方 TOML 依赖）：

```json
{
  "version": 1,
  "adapters": {
    "enabled": ["rust", "cpp", "zig"],
    "rust": {
      "warm_target_cow": false
    }
  },
  "paths": {
    "seed_include": [".env.local", "config/local.yaml"],
    "ephemeral_exclude": ["out/temp-bench"]
  },
  "build": {
    "mem_per_job_mb": 900,
    "max_jobs_per_ws": 8
  }
}
```

字段说明：
- `adapters.enabled`：省略时自动探测仓库标记文件。
- `paths.seed_include`：额外需要保持 CoW 克隆（即使在 `.gitignore` 中）的本地文件/目录。
- `paths.ephemeral_exclude`：额外易失构建目录（不克隆源码语义下的缓存目录、回滚不删）。
- `PolicyRule` 正交语义：构建目录策略拆分为 **`placement`（`in_work_tree` | `external_dir`）** 与 **`seed_mode`（`empty` | `cow_from_parent` | `cow_from_warm_base`）**，避免将“物理位置”与“是否 CoW 播种热状态”混写进单一 `ephemeral` 枚举。
- `build.mem_per_job_mb`：单个编译任务估算内存峰值（MB），用于全局槽位防 OOM 调度；`max_jobs_per_ws` 为 `0` 时自动按全局预算分配。
- `adapters.rust.warm_target_cow`：**已提升至 v1/M2 设计范围（opt-in 开关）**；默认仍为 `false`。在将默认改为 `true` 前，除 200+ crate crates.io 仓库的链接与磁盘放大实测外，还**必须通过 M2 对抗性“底座树 ≠ 工作区树且工作区文件 mtime 更旧”反例基准**；同时 `fork` 实时路径优先实现同树安全的 `cow_from_parent` 作为默认。

### 6.2 一期三类语言适配器精确规格（已按 M0 实测校准）

| 语言 | 探测标志 | 目录策略（`placement` / `seed_mode`） | 共享缓存与路径重映射环境变量 | 关键避坑点与 M0 实测结论 |
| --- | --- | --- | --- | --- |
| **C / C++** | `CMakeLists.txt`、`meson.build`、`Makefile`、`compile_commands.json` | 源码 + `third_party/`/`vendor/`：`cow`；**`build/` 锁定 `placement=in_work_tree`**（`<work_dir>/build/`，排除克隆与 Git）、`seed_mode=empty` | `CCACHE_DIR=<cache>/ccache`<br>`CCACHE_BASEDIR=<realpath(work_dir)>`<br>`CCACHE_NOHASHDIR=true`<br>`CCACHE_SLOPPINESS=pch_defines,time_macros,locale`<br>`CMAKE_C_COMPILER_LAUNCHER=ccache`<br>`CMAKE_CXX_COMPILER_LAUNCHER=ccache`<br>`CMAKE_BUILD_PARALLEL_LEVEL=<jobs>`<br>附加编译标志 `-ffile-prefix-map=<work_dir>=/metafs/ws`（经 `CFLAGS`/`CXXFLAGS` 或工具链 wrapper 合并保留原值） | **硬性陷阱（M0 实测）**：`ccache 4.14.4` 仅在 `build/` 位于 `<work_dir>/build/` 时达到 **`100.0%` 直接命中（26/26，`6,554.7 -> 267.9 ms`，24.47×）**；移至兄弟 `ephemeral/<node_id>/build/` 后，`CCACHE_BASEDIR` 将相对路径改写为 `../ws1/src/...` vs `../ws2/src/...`，命中率暴跌至 **`0.0% (0/26)`**。**严禁 CoW 克隆 CMake `build/` 目录**（`CMakeCache.txt` 与 `.d` 写死绝对路径）。<br>**`sccache 0.15.0` 兜底警告**：仅作未装 `ccache` 时的降级选项，且须设 `SCCACHE_DIRECT=false` 并去掉随路径变化的 `-ffile-prefix-map=<ws>=/metafs/ws`（否则 `0.0%`；若含 `__FILE__` 宏也会失效）。 |
| **Rust** | `Cargo.toml` | 源码：`cow`；**`target/`：统一 `placement=in_work_tree`（`<work_dir>/target/`，Git 忽略）**；M1/默认 `seed_mode=empty`；**M2 优先为 `fork` 启用同树安全的 `seed_mode=cow_from_parent` 作为默认**；opt-in `warm_target_cow`（`seed_mode=cow_from_warm_base`）**必须剥离 `target/**/incremental`，且仅允许按 `(B0 tree SHA, Cargo.lock, toolchain)` 作键匹配时播种，或在播种后对差异文件强制刷新 mtime**（或退而仅播种 registry 依赖，见 17/17 fresh 实测） | `CARGO_HOME=<cache>/cargo-home`<br>`CARGO_INCREMENTAL=0`<br>`CARGO_BUILD_JOBS=<jobs>`<br>（主路径**不**注入 `sccache`；M0 实测其在独立 `CARGO_TARGET_DIR` 下跨路径命中率为 `0.0%`） | **硬性陷阱 1（M0 实测更正）**：`CARGO_INCREMENTAL=1` 在 `sccache 0.15.0` 下**直接硬失败（`rc=101`: `incremental compilation is prohibited`）**，不是静默跳过；`CARGO_INCREMENTAL` 默认强制置 `0`。<br>**硬性陷阱 2（M0 实测否定原假设）**：独立 `CARGO_TARGET_DIR` 下 `sccache 0.15.0` + `rustc 1.95.0` 跨路径命中率为 **`0.0%`（0/9 本地 crate，0/4 含固定路径 `ext_dep`）**；本地 path crate 跨 `ws1->ws2` 仍为 `0.0%`，且 `proc-macro`/`build.rs`/`bin` 永远不可缓存。<br>**CoW mini-bench 实测（`CARGO_INCREMENTAL=0`，无 `sccache`，剥离 `incremental/`，同树 + 更新 mtime）**：`in_work_tree` `target/` 跨路径 `clonefile` 后离线 12-crate+`ext_dep` 达 **`13/13 = 100.0%` fresh（`68.32 ms`，`30.08×` vs 冷编，`1.47×` vs 同路径热编）**，真实 crates.io（`serde` + `serde_derive` + `serde_json` 等 18 产物/6 build script/`42.5 MiB`）达 **`18/18 = 100.0%` fresh（`70.03 ms`，`68.58×` vs 冷编，`1.50×` vs 同路径热编，`17/17` registry fresh）**；移至外部 `ephemeral/<node_id>/target/` 则跌至 `3/13 (23.08%)`（离线）与 `17/18 (94.44%)`（`serde_json`）。<br>**防陈旧二进制与 M2 门槛**：mini-bench 仅覆盖“底座源码相同 + 事后编辑 mtime 更新”，未覆盖错配树/更旧 mtime 风险。**禁止**从任意未校验底座直接 `clonefile` `target/`：必须按 `(B0 tree SHA, Cargo.lock, toolchain)` 作键（失配则跳过）**或**对差异文件刷新 mtime。将默认改为开启前，**必须先在 M2 完成对抗性错配树 + 更旧 mtime 反例基准**与 200+ crate 链接写放大验证；`build.rs` 若硬编码 `OUT_DIR` / `CARGO_MANIFEST_DIR` 到运行时字符串，仍会在对应 crate 重编前保留底座路径。 |
| **Zig** | `build.zig`、`build.zig.zon` | 源码：`cow`；**`.zig-cache/`：`placement=in_work_tree`（`<work_dir>/.zig-cache/`）**，推荐 `seed_mode=cow_from_parent \| cow_from_warm_base`；`zig-out/`：`empty` | `ZIG_GLOBAL_CACHE_DIR=<cache>/zig-global`<br>`ZIG_LOCAL_CACHE_DIR=<work_dir>/.zig-cache` | **M0 + CoW mini-bench 实测真相**：`ZIG_GLOBAL_CACHE_DIR` 仅共享 stdlib/运行时/已拉取包（`o=1`, `43.44 MiB`），项目自身 Zig/C 对象（`o=4`, `~20–22 MiB`）全在 `ZIG_LOCAL_CACHE_DIR`；隔离空缓存跨路径仅 `1.40× (Debug)` / `1.19× (ReleaseSafe)`。经 APFS `clonefile` 跨路径播种 `.zig-cache/` 后，原有 `4/4` `o/` 对象目录全部复用，但因路径敏感入口产物重建仍新增 `+2` 个 `o/`：`Debug` **`2,019.82 ms`（`4.76×` vs 冷编 / `3.93×` vs 空缓存 / `10.54×` vs 同路径热编 `191.62 ms`）**，`ReleaseSafe` **`8,428.63 ms`（`1.82×` vs 冷编 / `1.61×` vs 空缓存 / `38.62×` vs 同路径热编 `218.25 ms`）**。勿承诺 Zig 跨路径 `1.5×` 热编等价。 |

> **工具缺失降级规则**：若本机未安装 `ccache` 或 `sccache`，`metafs exec` 不硬失败，仅跳过对应 wrapper 注入并在 `metafs doctor` / JSON `warnings` 中显式报告性能降级；用户也可通过 `metafs exec --strict-cache` 要求缺失时直接退出非零。

### 6.3 全局本机编译并发槽位治理（防 OOM 抖动）

15 个并发 C++/Rust Agent 同时拉满 `-j <num_cpus>` 会瞬间打爆本机内存（单个 `rustc` / `clang++` 模板编译峰值 0.5–1.2 GB）。

- **预算公式**：
  - `cpu_budget = max(1, total_cpus - 1)`（预留 1 核给宿主机 UI / IDE / 调度）
  - `mem_budget_mb = min(total_ram_mb * 0.70, avail_ram_mb * 0.85)`
  - `global_max_jobs = max(1, min(cpu_budget, mem_budget_mb / mem_per_job_mb))`
- **申请与回收流程**（全部在 `locks/build_slots.lock` + SQLite 事务内完成）：
  1. 清理僵尸租约：遍历 `build_slot_leases`，读取 OS 进程活性与进程启动时间（macOS `proc_pidinfo` / Linux `/proc/<pid>/stat`），凡 PID 不存在或 `start_time` 不匹配的记录立即删除。
  2. 计算剩余 `free_jobs = global_max_jobs - sum(active.jobs_granted)`。
  3. 按策略分配本次命令的 `granted_jobs = clamp(requested, 1, min(free_jobs, max_jobs_per_ws))`；若 `free_jobs == 0`，默认按指数退避轮询等待至多 `--slot-wait-timeout`（默认 300 s）。
  4. 写入 `build_slot_leases` 后立即启动子进程；`metafs exec` 守护子进程直至退出（并转发 `SIGINT`/`SIGTERM`），在 `finally` 路径释放租约；即便 `metafs exec` 被 `SIGKILL` 硬杀，下一位申请者也会通过 PID + `start_time` 自动回收槽位。

---

## 7. CLI 契约与 JSON 协议

所有命令支持 `--json` 输出结构化结果；所有需要变更状态的命令支持 `--dry-run`（至少 `rm`、`rollback`、`gc`、`commit` 必选）。

### 7.1 命令表

| 命令 | 作用 | 关键参数 |
| --- | --- | --- |
| `metafs init` | 注册当前仓库，创建 `host_root` 节点，探测后端与语言适配器 | `[--ws-root <path>] [--adapters cpp,rust,zig]` |
| `metafs create <name>` | 从当前宿主机工作目录 CoW 克隆新工作区，冻结基线 `B0` | `[--from <path>] [--no-build-dir-isolation]` |
| `metafs fork <parent> <child>` | 从既有工作区递归派生子工作区 | `[--at <base\|ckpt-N>]` |
| `metafs tree` | 输出双层克隆状态树（谱系 + 可选策略/种子摘要） | `[--all] [--detail]` |
| `metafs list` | 列出工作区及状态、后端、脏文件数、导出分支 | `[--all]` |
| `metafs status <ws>` | 查看单节点状态、相对 `B0` 改动、种子清单校验结果 | — |
| `metafs diff <ws>` | 对比工作区改动（默认相对 `B0`，可切 `HEAD` 或 `ckpt-N`） | `[--against base\|head\|ckpt-N] [--stat]` |
| `metafs exec <ws> -- <cmd...>` | 注入语言缓存 env 与 `METAFS_*` 元数据，申请全局编译槽位并运行命令 | `[--jobs N] [--no-slot] [--strict-cache]` |
| `metafs env <ws>` | 仅打印需注入的环境变量（供外部工具或 shell 集成） | `[--format dotenv\|sh\|json]` |
| `metafs checkpoint <ws>` | 将当前改动写入隐藏 Git ref `refs/metafs/nodes/<id>/ckpt-N` | `-m <message>` |
| `metafs rollback <ws>` | 回滚 tracked 改动至目标快照，执行 `mtime` + `build_generation` 双保险，按 4 类文件处置表保留种子与 `post_clone_ignored` | `--to <base\|ckpt-N> [--clean-build] [--clean-ignored] [--dry-run]` |
| `metafs commit <ws>` | 无工作树导出到独立 Git 分支（`fork` 子节点一律压平至 `public_base_sha`），绝不修改主仓工作区与 `HEAD` | `--branch <name> -m <msg> [--onto head\|base] [--force]` |
| `metafs rm <ws>` | 校验无活跃编译租约后删除物理目录与外置 index；存在子引用时转为 `pruned` 墓碑 | `[--force] [--dry-run]` |
| `metafs gc` | 回收未被引用的隐藏 Git refs 与叶子 `pruned` 墓碑 | `[--purge-tombstones] [--dry-run]` |
| `metafs doctor` | 诊断后端、缓存工具、Spotlight 排除、`op_journal` 残留、孤儿目录与僵尸槽位 | `[--repair] [--dry-run]` |
| `metafs pool init` | （仅 Linux ext4 可选）创建并挂载 Btrfs/XFS loopback 稀疏池 | `--size <40G> --fs <btrfs\|xfs>` |

### 7.2 JSON 响应信封与退出码

成功响应：

```json
{
  "ok": true,
  "schema_version": 1,
  "command": "create",
  "data": {
    "node_id": "n_01j...",
    "name": "agent-rust-1",
    "parent_node_id": "n_host_...",
    "depth": 1,
    "state": "ready",
    "backend_used": "clonefile",
    "work_path": "/Users/dev/.metafs/repos/a1b2c3d4e5f60718/nodes/n_01j.../work",
    "base_commit_sha": "9f2c...",
    "public_base_sha": "9f2c...",
    "host_dirty_state": "clean",
    "build_generation": 0,
    "seed_origin": "host_root",
    "seed_files_count": 2,
    "duration_ms": 175
  },
  "warnings": []
}
```

失败响应：

```json
{
  "ok": false,
  "schema_version": 1,
  "command": "commit",
  "error": {
    "code": "REF_NOT_FAST_FORWARD",
    "message": "target branch refs/heads/metafs/task-1 already exists with divergent history",
    "retryable": false,
    "hint": "choose a new branch name or pass --force explicitly"
  }
}
```

退出码约定：

| 退出码 | 含义 |
| --- | --- |
| `0` | 成功（`exec` 透传子进程退出码 `0`） |
| `1` | 通用运行错误 / 内部 I/O 错误 |
| `2` | CLI 参数或 `.metafs.json` 配置错误 |
| `3` | 状态机冲突（如对 `pruned` 节点执行 `exec`、名称冲突、非空未导出拒绝 `rm`） |
| `4` | Git / Ref 冲突（如试图覆盖主仓当前分支、非快进更新） |
| `5` | 外部环境缺失（如 `--strict-cache` 下缺少 `ccache`/`sccache`、`EXDEV` 跨文件系统） |
| `6` | 资源槽位等待超时（`build_slot_leases`） |

---

## 8. 已知风险、物理边界与故障自愈矩阵

| 风险 / 边界 | 根因 | 影响 | 缓解 / 自愈机制 |
| --- | --- | --- | --- |
| **宿主机并发编辑的非原子读窗口** | 克隆当前工作目录不具备 FS 级全局写冻结 | 极小概率在克隆瞬间读到半写入文件 | 仅影响单次 `create`；基线 `B0` 从克隆副本冻结，后续彻底隔离；若 `status` 发现异常，支持 `rm --force` 后重克隆 |
| **Rust 链接器 / `sccache` 跨路径失效与 `OUT_DIR` 固化** | `sccache 0.15.0` 在独立 `CARGO_TARGET_DIR` 下对 Rust 跨路径 0% 命中，且 `CARGO_INCREMENTAL=1` 硬失败（`rc=101`）；`build.rs` 若将 `OUT_DIR`/`CARGO_MANIFEST_DIR` 写入运行时字符串会固化底座路径 | 新 `target/` 首次编译耗时；少数 `build.rs` 产物含底座路径 | 强制 `CARGO_INCREMENTAL=0`；将 `warm_target_cow`（`in_work_tree` `target/`，剥离 `target/**/incremental`）提升至 v1/M2 范围（mini-bench 已验证 `100%` fresh），待 M2 200+ crate 大仓校准链接写放大与默认开关 |
| **C/C++ `ccache` 跨路径位置陷阱** | `CCACHE_BASEDIR` 在兄弟 `ephemeral/<node_id>/build/` 下改写为 `../ws1/src/...` vs `../ws2/src/...` | `ccache` 命中率从 `100%` 暴跌至 `0%` | 硬性锁定 CMake `build/` 为 `placement=in_work_tree`（`<work_dir>/build/`，克隆与 Git 排除）；`sccache` 兜底须设 `SCCACHE_DIRECT=false` 并去掉变动 prefix-map |
| **Method B 索引标志/竞态/racy-git 漏检** | 复制宿主 `.git/index` 若带入 `assume-unchanged`/`skip-worktree`/`splitIndex`/`160000` gitlink、检查与复制间被替换，或丢失 `mtime`；`core.checkStat=minimal` 亦不比对亚秒时间戳与 inode | `B0` 静默漏记录改动，回滚销毁宿主改动 | 强制 copy-then-validate 顺序（先复制再对不可变候选副本校验 flags/扩展头/`160000`）、`--from` 禁用 Method B、拒绝嵌套 `.git`、保留候选 index `mtime`；不满足即回退 Method A，并注明早于 index 的同秒等字节改需内容校验 / Method A |
| **路径级删除 TOCTOU 符号链接竞态** | 先 canonicalize 再按绝对路径删除存在并发替换窗口 | 可能误删工作区外文件 | `removeSubtree` 全程 FD 锚定（`openat` + `O_NOFOLLOW` + `unlinkat`）；macOS 区分 `CLONE_NOFOLLOW_ANY`；全错误路径关闭 FD |
| **陈旧二进制（等时间戳/未来产物/删头文件）** | 单纯 `mtime=now()` 无法覆盖粗粒度时间戳、时钟调整、删除输入文件或重叠构建 | 回滚后构建产出陈旧代码 | 节点级 `flock` 互斥活跃构建 + `mtime = max(now(), artifact_max_mtime + 1s)` + `build_generation` 递增 + 适配器局部清理兜底 |
| **SQLite 与 Git 跨库 GC 崩溃窗口** | SQLite 回滚不能撤销 Git ref 删除 | ref 被删而 DB 仍留无保护行 | 强制 `Db.openFile()` 内 PRAGMA 初始化 + `BEGIN IMMEDIATE` 检查 3 类引用闭包 + 先写 `op_journal` 意图再 `update-ref -d <ref> <old_sha>` CAS + `doctor` 幂等重放 |
| **macOS Spotlight / Time Machine 索引风暴** | 15 个工作区同时产生大量编译文件变化 | CPU 被 `mds`/`mdworker` 吃满、TM 暴涨 | 在 `<ws_root>/` 与 `<node_id>/`（`work/` 上层）写入 `.metadata_never_index` + 尝试 `tmutil addexclusion`；`doctor` 检测缺失则自动补写 |
| **外置盘跨文件系统 (`EXDEV`)** | `~/.metafs` 与宿主机仓库不在同一卷（或 ext4 宿主写入 Btrfs loopback 池） | APFS `clonefile` / Linux `FICLONE` 报 `EXDEV` | `init` 时探测设备号 (`st_dev`)；显式区分 `EXDEV` 与 `EOPNOTSUPP`，跨卷提示 `--ws-root` 或一次性显式拷贝入池，拒绝静默退化 |
| **操作中途崩溃 / `SIGKILL`** | 克隆、导出或删除为多步 FS+DB+Git 操作 | 残留 `.work.tmp.*`、半成品 `creating` 节点、僵尸编译槽位 | 所有变更写 `op_journal`；`metafs doctor --repair` 扫描 `pending`/`needs_doctor` 日志与孤儿临时目录并幂等清理；编译槽位靠 `pid + start_time` 自动回收 |
| **Linux `ext4` 无原生 CoW** | 主流 Linux 默认 `ext4` 不支持 `FICLONE` | 克隆退化为并行拷贝，源码占多份盘空间 | 默认优雅降级并保留全部编译器缓存收益；提供 `metafs pool init` 一次性创建稀疏 Btrfs/XFS 镜像池解锁 CoW |
| **构建脚本依赖 `.git` 存在** | `vergen` / `build.rs` 调 `git rev-parse` | 找不到 `.git` 导致构建失败 | `metafs exec` 注入 `METAFS_GIT_HEAD` / `METAFS_BASE_COMMIT`；在适配文档指引构建脚本优先读取环境变量 |
| **主仓 `git gc` 误回收 MetaFS 对象** | 若未写 ref 直接留孤立提交会被 GC | 历史 checkpoint 丢失 | 所有 `B0` 与 `ckpt-N` 均强绑定 `refs/metafs/nodes/<node_id>/{base,ckpt-N}`；主仓 `git gc` 不会回收可达对象 |
| **Zig 0.16.0 标准库演进与 AI Agent 代码生成漂移** | Zig 仍处 1.0 之前，Agent 易混用 0.13/0.14 废弃 `std` API | 编译报错增多、返工耗 token | `.zigversion` 锁死 `0.16.0` + `build.zig` 强校验 `builtin.zig_version` + 维护 `ZIG_CONVENTIONS.md` 规范 + `zig build test` 使用 `std.testing.allocator` 强制 0 泄漏 |

---

## 9. 实施路线图与量化验收基准（M0–M3）

### 9.1 里程碑划分

| 阶段 | 交付内容 | 退出条件 |
| --- | --- | --- |
| **M0：原语实测与骨架** | 初始化 Zig 0.16.0 项目骨架（`build.zig` + `build.zig.zon` + `.zigversion` + `vendor/sqlite3/sqlite3.c` + `ZIG_CONVENTIONS.md`）；编写 macOS/Linux 基准脚本实测 `clonefile`/`FICLONE`、外置 index `diff`、`ccache`/`sccache`/`zig` 跨路径命中率与磁盘占用 | 拿到真实本机数据，确认是否需要调整 Rust `warm_target_cow` 优先级 |
| **M1：核心闭环（状态树 + CoW + Git）** | 完成 `src/core` / `src/store`（v1.1 5-state DDL + 连接内 PRAGMA + `op_journal` 部分唯一索引 + 崩溃安全 GC 协议）/ `src/cow`（FD 锚定安全遍历与删除 + `EXDEV`/`EOPNOTSUPP` 分离）/ `src/git`（带守卫 Method B `B0` + Method A 对抗等价测试、自动 checkpoint 实时 `fork`、`mtime` + `build_generation` `rollback`、压平至 `public_base_sha` 的 `commit`）/ `src/cli` 基础命令 | `zig build test` 全量通过且 `std.testing.allocator` 0 泄漏；`tree(A)==tree(B)` 对抗矩阵全绿；10+ 并发创建、3 层递归 `fork`、删父留子墓碑与种子回退、零主仓污染 |
| **M2：语言适配器与并发治理** | 完成 `src/adapter`（C/C++ `ccache` + 工作区内 `build/`、Rust `CARGO_INCREMENTAL=0` + `fork` 优先默认 `cow_from_parent` + 按 `(B0 tree SHA, Cargo.lock, toolchain)` 作键或刷新差异文件 `mtime` 的 opt-in `warm_target_cow`、Zig + 正交 `placement`/`seed_mode` + `.metafs.json`）、`build_slot_leases` + `flock` + PID 活性回收、`metafs exec` / `env` / `doctor --repair`（`sccache` 跨路径实测 0%，不再作为 Rust 主路径） | MetaFS 自身（Zig）及真实 C++/Rust（200+ crate crates.io）样例仓跑通 10 并发编译验收；**完成 M2 对抗性错配树 + 更旧 mtime 反例基准（0 陈旧产物）**后，再决定是否默认开启 `warm_target_cow` |
| **M3：可靠性加固、Linux 池与交叉发布** | 补齐崩溃注入恢复测试（含 GC Step 2–4 中断重放）、`metafs pool init`（Linux ext4 loopback + 显式入池拷贝）、`gc --purge-tombstones` 压力验证、macOS→Linux `musl` 交叉编译静态发布产物、可选 `libmetafs` C-ABI 导出与 `--json` 契约冻结 | 全部 M3 验收门槛通过 |

### 9.2 量化验收目标（Goals，已按 M0 基线与 `v0.1.0` `b01dc26` 实测校准）

| 维度 | 指标 | 验收目标、M0 基线与 `v0.1.0`（`b01dc26`）实测 |
| --- | --- | --- |
| **克隆延迟** | APFS / Btrfs 克隆含 10k 源码文件的仓库并冻结 `B0` | 目标 P95 **< 1.0 s**（M0：Method B `175.44 ms` / Method A `1,296.90 ms`）<br>**`v0.1.0` 实测（PASS）**：Method B **`317.55 ms` P95**（med `290.28 ms`；`9427e47` `274.60 ms`）；Method A `--from` 兜底 `1,349.19 ms` P95 |
| **状态操作延迟** | 单次 `diff` / `checkpoint`（50k 文件仓，10 文件改动） | 目标 **`diff` P95 < 60 ms**、**`checkpoint` P95 < 150 ms**（M0 裸 git：`51.34 ms` / `128.43 ms`）<br>**`v0.1.0` 实测（未达标）**：含并发负载 `diff --stat` **`100.48 ms` P95**（med `86.30 ms`；静载 `9427e47` `78.56 ms` P95 / `71.63 ms` med）、`checkpoint` **`250.25 ms` P95**（med `182.36 ms`；静载 `9427e47` `182.84 ms` P95 / `174.10 ms` med）；`rollback --to base` med `1,912.31 ms`（`5/5` 回滚正确） |
| **并发扩展性** | 10 个工作区并发 `create` + `checkpoint` + `exec` | 0 SQLite `SQLITE_BUSY` 失败、0 租约泄漏、0 主仓 `HEAD`/index 变更、0 `op_journal` 越界并发（**PASS**：`10× 10k create` `10/10 ok`, `1,611.27 ms`, `0 SQLITE_BUSY`；private Zig monorepo `8× exec` `8/8 ok`, `pooled=5/9`, `0 SQLITE_BUSY`） |
| **Method B 等价性** | 覆盖 `assume-unchanged`、`skip-worktree`、同秒等字节改、冲突、split/sparse index、`fsmonitor` | **`100%`** 满足 `tree(Method A) == tree(Method B_guarded)`（`src/git/tests.zig` 与 E2E 验证） |
| **递归谱系与墓碑** | `host_root → A → B → C` 后 `metafs rm A`（`B` 存活），且对 `A` 执行 `fork --at` | `metafs tree` 默认以虚线占位保留 `A`、`B`/`C` 读写与 `rollback` 正常；`fork --at` 按最近存活祖先/宿主回退种子并标明 `seed_origin`；`gc` 不会误删被 `origin_checkpoint_id` / `parent_checkpoint_id` / `active_checkpoint_id` 引用的 ref |
| **防陈旧二进制矩阵** | C++（CMake/Ninja）、Rust（Cargo）、Zig：修改→编译→回滚→再编译（含**等时间戳、未来时间戳产物、删除头文件/模块、中断构建**四类对抗场景） | **100%** 产出与回滚目标一致的二进制（0 陈旧产物）<br>**`v0.1.0` 实测（PASS）**：真实 `metafs` 跑通 **`12/12`（C++ `4/4`、Rust `4/4`、Zig `4/4`）**，含 `+120 s` 未来产物自动 clamp 至 `wall clock - 2s`（终态 `fb2e333` `loadavg_1m=3.22` 复核 `12/12`） |
| **跨路径编译性能比值** | 第二全新绝对路径工作区（`ws2`）编译耗时 vs 同工作区热重编耗时比值（替代原武断命中率指标） | **C/C++（`ccache`, `in_work_tree` `build/`）**：M0 实测 **`267.9 ms`（26/26 direct, `24.47×` vs 冷编）**；W3D 8-agent Arm B `1,903.33 ms`（`1.02×` of `cp -R + ccache`）；<br>**Rust（`warm_target_cow`, `in_work_tree` `target/`, 剥离 `incremental/`）**：目标 `≤ 2.0×` 同路径热编（CoW mini-bench 实测离线 12-crate **`68.32 ms` / `13/13` fresh / `1.47×` vs 热编**，真实 `serde_json` **`70.03 ms` / `18/18` fresh / `1.50×` vs 热编**；W3D 8-agent 生产路径 `1,559.38 ms`, `17/18` fresh, `1.75×` less RSS）；<br>**Zig（`ZIG_GLOBAL_CACHE_DIR` + `in_work_tree` `.zig-cache` CoW）**：实测 `4/4` `o/` 复用 + `+2` 路径敏感重建，**Debug `2,019.82 ms`**、**ReleaseSafe `8,428.63 ms`**；private Zig monorepo (`~1.6 GiB`) 8-agent `create 6.02 s / 198.68 MiB`、`exec 32.31 s`（复核：`create 6.10 s / 250.65 MiB`、`exec 31.55 s`、`RSS 4,402.16 MiB`） |
| **磁盘占用控制** | 10 个并行源码工作区（无重复构建产物 CoW 爆炸） | 目标额外源码增量占用 **< 1.5× 单份源码**（M0：`0.679×` / `33.21 MiB`，对比 `cp -R` `13.895×`）<br>**`v0.1.0` 实测（PASS）**：`10× 10k create` `5.65 MiB`（`0.116×`，含后台 APFS 回收波动；前次静载 `49.35 MiB` = `1.009×`、`58.67 MiB` = `1.199×`；`du` 虚报 `652.27 MiB` = `13.334×`） |
| **崩溃恢复** | 在 `creating` / `pruning` / `gc`（Step 2–4）/ `exec` 中途发送 `SIGKILL` | 下次 `doctor --repair` 自动清理残留临时目录、幂等重放 GC ref 删除并回收编译槽位，树状态保持一致（E2E 21 + Linux Docker `--init` / 非 `--init` `12/12 PASS` 实证） |
