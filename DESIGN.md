# MetaFS v1 架构设计文档

> **状态**：v1 设计定稿（待 M0 实测校准）  
> **实现技术栈**：Zig 0.16.0（锁定单一版本、单静态二进制、内置编译 SQLite3 C 源码）  
> **目标平台**：macOS（APFS）+ Linux（Btrfs / XFS reflink / bcachefs / ext4 降级 + 可选 loopback 池）  
> **核心定位**：面向自研可控 AI Coding Agent 的**宿主机原生块级 CoW 工作区引擎 + 双层克隆状态树 + 外置 Git Plumbing 层 + 编译器缓存协同层**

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
- 不在工作区内维护 `.git` 目录，不追求直接兼容强依赖在目录内执行 `git` 命令的外部闭源 Agent。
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
| `store` | `src/store/` | 内嵌 `vendor/sqlite3/sqlite3.c`（`build.zig` 通过 `addCSourceFile` 编译，启用 `-DSQLITE_THREADSAFE=1`、`-DSQLITE_OMIT_LOAD_EXTENSION=1`，封装约 250 行类型化接口）、WAL 迁移脚本、双层克隆状态树 CRUD、递归 CTE 谱系查询、`op_journal` 与崩溃恢复、`build_slot_leases` + `flock` 并发槽位与 PID 活性回收 | `core`、`sqlite3.c` |
| `cow` | `src/cow/` | `CowBackend` vtable 接口与平台实现（macOS APFS `clonefile(2)`、Linux `FICLONE` / Btrfs subvolume、ext4 并行拷贝降级、可选 loopback 池管理）、早期排除遍历、macOS Spotlight / Time Machine 排除标记、安全删除 | `core` |
| `git` | `src/git/` | 系统 `git` plumbing 封装（无 `.git` 工作树操作、外置 `GIT_INDEX_FILE`、基线 `B0` 冻结、隐藏 `ckpt-N` 写入、`diff`、强制 `mtime = now()` 回滚、无工作树导出 `refs/heads/metafs/<task>`、隐藏 ref 回收校验） | `core` |
| `adapter` | `src/adapter/` | `LanguageAdapter` vtable 接口、项目栈自动探测、一期 C/C++ / Rust / Zig 适配器、环境变量/编译参数合成、主机 CPU/内存预算估算 | `core` |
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
│   └── build_slots.lock             # 编译槽位获取与僵尸回收串行锁
├── pool.img                         # （可选）Linux ext4 用户的 Btrfs/XFS 稀疏镜像文件
├── pool/                            # （可选）loopback 池挂载点
├── cache/                           # 跨工作区共享内容寻址编译缓存（按工具隔离）
│   ├── ccache/
│   ├── sccache/
│   ├── cargo-home/
│   └── zig-global/
└── repos/
    └── <repo_id>/                   # 仓库主路径规范化哈希的前 16 hex
        ├── nodes/
        │   └── <node_id>/
        │       ├── index            # 该节点专属外置 GIT_INDEX_FILE
        │       └── work/            # 暴露给 Agent 的真实目录（无 .git）
        └── ephemeral/               # 可选：分离存放的易失构建目录（如 build/ / target/）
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
│   └── ws-a1 (fork from ws-a @ ckpt-1, state=committed -> refs/heads/metafs/task-1)
│       └── ws-a1-hotfix (fork from ws-a1 @ ckpt-2, state=ready)
└── ws-b (from host_root @ B0_b, state=pruned  <-- 逻辑墓碑，物理目录已删)
    └── ws-b1 (fork from ws-b @ ckpt-1, state=ready  <-- 仍完全可用！)

Layer B: 物化策略与种子清单树 (Materialization Policy & Seed Manifest Tree)
============================================================
每个 clone_node 下挂两类元数据：
├── node_policy_map   : 目录/路径级策略决策（cow / excluded_git / ephemeral / fallback_copy / shared_cache）
└── node_seed_entries : 创建/分叉瞬间继承的忽略本地文件清单（如 .env.local，记录 size/mtime/mode/sha256）
```

**为什么父节点墓碑删除不会破坏子节点（相对 OverlayFS 的结构优势）**：
- 在 APFS `clonefile` 与 Linux `FICLONE`/Btrfs 子卷中，底层数据块由内核按**引用计数（refcount）**管理；删掉父目录 `ws-b/work/` 只释放不再被引用的块，`ws-b1/work/` 的所有数据块毫发无损。
- Git 提交对象由隐藏 ref `refs/metafs/nodes/<node_id>/ckpt-<N>` 钉住；只要还有子节点通过 `origin_checkpoint_id` 引用父节点的某个 checkpoint，GC 就**禁止**删除该隐藏 ref 和父节点墓碑行。

### 3.2 节点生命周期状态机

```text
  [create / fork]
        │
        v
    creating ────(克隆/冻结 B0 失败)────> corrupted
        │                                     │
   (B0 冻结成功)                              │ (rm --force / doctor clean)
        │                                     v
        v                                  pruning
      ready <────(rollback / 再编辑)───────   │
        │                                     │ (物理目录与 index 删除完毕)
   (metafs commit)                            v
        │                                   pruned  (保留墓碑直到无子引用，再 gc --purge-tombstones)
        v
    committed ──(rm)──> pruning ──> pruned
```

合法状态转移表：

| 当前状态 | 允许转移至 | 触发条件 / 守卫 |
| --- | --- | --- |
| *(无)* | `creating` | 开启 `op_journal`，预分配 `node_id` 与工作区路径 |
| `creating` | `ready` | CoW/降级克隆完成 + 外置 index 就绪 + 基线 `B0` 写入成功 + `node_seed_entries` 落库 |
| `creating` | `corrupted` | 任意步骤失败或 `doctor` 发现 `pid` 已死亡且未完成 |
| `ready` | `committed` | `metafs commit` 成功写入 `refs/heads/metafs/<task>` |
| `committed` | `ready` | 节点继续产生新的编辑/检查点（仅记录 `last_export_ref` 而不锁死） |
| `ready` / `committed` / `corrupted` | `pruning` | `metafs rm`（默认拒绝删除存在未导出改动的 `ready` 节点，除非 `--force`） |
| `pruning` | `pruned` | 物理 `work/`、`ephemeral/`、`index` 删除完成；若无子引用则同时清理隐藏 Git refs，否则保留被引用 ref 并记为墓碑 |
| `pruned` | *(物理行删除)* | 仅 `metafs gc --purge-tombstones` 在确认无任何子节点 `parent_node_id` 与 `origin_checkpoint_id` 引用时执行 |

### 3.3 SQLite WAL 完整 DDL

每个 SQLite 连接打开时**必须**显式执行：

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;
```

完整 Schema（v1）：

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
    state                TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'committed', 'pruning', 'pruned', 'corrupted')),
    backend_used         TEXT NOT NULL CHECK (backend_used IN ('host_direct', 'clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    work_path            TEXT NOT NULL,
    ephemeral_root_path  TEXT,
    index_path           TEXT,
    base_commit_sha      TEXT,                   -- B0 (40 hex)；host_root 为 NULL
    host_head_sha        TEXT,                   -- 创建瞬间宿主机 HEAD
    host_dirty_at_clone  INTEGER NOT NULL DEFAULT 0 CHECK (host_dirty_at_clone IN (0, 1)),
    active_checkpoint_id TEXT REFERENCES checkpoints(checkpoint_id) ON DELETE SET NULL,
    last_export_ref      TEXT,                   -- e.g. refs/heads/metafs/task-1
    last_export_sha      TEXT,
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
    pinned_for_fork      INTEGER NOT NULL DEFAULT 0 CHECK (pinned_for_fork >= 0), -- 引用计数缓存，GC 时以实际子行校验为准
    created_at_ms        INTEGER NOT NULL,
    UNIQUE (node_id, seq)
);

CREATE INDEX IF NOT EXISTS idx_checkpoints_node_seq
    ON checkpoints(node_id, seq DESC);

-- Layer B1: 节点级目录/路径物化策略解析结果
CREATE TABLE IF NOT EXISTS node_policy_map (
    node_id     TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
    rel_path    TEXT NOT NULL,                   -- 相对 repo root，使用 POSIX '/' 分隔，无前导 '/'
    entry_kind  TEXT NOT NULL CHECK (entry_kind IN ('dir', 'file', 'symlink', 'pattern')),
    policy      TEXT NOT NULL CHECK (policy IN ('cow', 'excluded_git', 'ephemeral', 'fallback_copy', 'shared_cache')),
    source_rule TEXT NOT NULL,                   -- e.g. 'builtin:git', 'adapter:rust', 'config:.metafs.json'
    bytes_hint  INTEGER NOT NULL DEFAULT 0 CHECK (bytes_hint >= 0),
    PRIMARY KEY (node_id, rel_path)
);

-- Layer B2: 创建/分叉瞬间继承的忽略本地文件清单（rollback 时保护、doctor 时核验）
CREATE TABLE IF NOT EXISTS node_seed_entries (
    node_id      TEXT NOT NULL REFERENCES clone_nodes(node_id) ON DELETE CASCADE,
    rel_path     TEXT NOT NULL,
    origin       TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    entry_kind   TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink')),
    size_bytes   INTEGER NOT NULL CHECK (size_bytes >= 0),
    mtime_ns     INTEGER NOT NULL,
    mode         INTEGER NOT NULL,
    sha256       TEXT,                           -- 仅对 <= 1 MiB 常规文件计算，大文件为 NULL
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

-- 多步操作日志（支持崩溃后 `metafs doctor` 幂等恢复）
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
```

### 3.4 关键树查询与不变量

渲染 `metafs tree` 使用标准递归 CTE：

```sql
WITH RECURSIVE tree AS (
    SELECT node_id, name, node_kind, parent_node_id, origin_checkpoint_id,
           depth, state, backend_used, base_commit_sha, last_export_ref
    FROM clone_nodes
    WHERE repo_id = :repo_id AND node_kind = 'host_root'
    UNION ALL
    SELECT c.node_id, c.name, c.node_kind, c.parent_node_id, c.origin_checkpoint_id,
           c.depth, c.state, c.backend_used, c.base_commit_sha, c.last_export_ref
    FROM clone_nodes c
    JOIN tree t ON c.parent_node_id = t.node_id
    WHERE (:include_pruned = 1 OR c.state != 'pruned')
)
SELECT * FROM tree ORDER BY depth, name;
```

> **注意**：当某父节点 `state = 'pruned'` 且存在 `state != 'pruned'` 的后代时，即便用户未传 `--all`，查询仍须把**仍有存活后代的墓碑节点**作为虚线占位节点保留，避免森林断链。

**GC 墓碑与隐藏 Ref 回收不变量**：
1. 绝不信任缓存列 `pinned_for_fork` 作为唯一删除依据；`metafs gc` 删除任意 `checkpoints` 行及其 Git `refs/metafs/nodes/...` 之前，必须在同一事务内验证 `NOT EXISTS (SELECT 1 FROM clone_nodes WHERE origin_checkpoint_id = :cid)`。
2. 删除 `clone_nodes` 的 `pruned` 墓碑行之前，必须验证 `NOT EXISTS (SELECT 1 FROM clone_nodes WHERE parent_node_id = :nid)` 且无 `pending` / `needs_doctor` 的 `op_journal` 记录。

---

## 4. 块级 CoW 存储引擎（macOS + Linux）

### 4.1 后端抽象

```zig
const std = @import("std");

pub const BackendKind = enum {
    apfs_clonefile,
    linux_ficlone,
    linux_btrfs_subvol,
    copy_fallback,
};

pub const CloneReport = struct {
    backend: BackendKind,
    entries_cloned: u64,
    entries_excluded: u64,
    bytes_logical: u64,
    fallback_copies: u64,
    duration_ms: u64,
};

pub const FsProbe = struct {
    same_fs: bool,
    fs_type: []const u8,
    cow_capability: BackendKind,
};

pub const CowBackend = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        kind: *const fn (ptr: *anyopaque) BackendKind,
        probeSameFs: *const fn (ptr: *anyopaque, src: []const u8, dst_parent: []const u8) anyerror!FsProbe,
        /// 按策略树克隆 src -> dst，在到达排除目录前短路，绝不先克隆再删除
        cloneTree: *const fn (ptr: *anyopaque, allocator: std.mem.Allocator, src: []const u8, dst: []const u8, policy: *const CompiledPolicy) anyerror!CloneReport,
        /// 安全删除目录（校验路径必须位于 allowed_root 内，防止符号链接逃逸）
        removeTree: *const fn (ptr: *anyopaque, target: []const u8, allowed_root: []const u8) anyerror!void,
    };
};
```

底层平台调用直接走 C ABI / Linux syscall，无需第三方绑定层：
- macOS：直接声明 `extern "c" fn clonefile(src: [*:0]const u8, dst: [*:0]const u8, flags: u32) c_int;`（`CLONE_NOFOLLOW = 0x0001`）。
- Linux：直接调用 `std.os.linux.ioctl(dst_fd, FICLONE, @intCast(src_fd))`（`FICLONE = 0x40049409`）。

### 4.2 平台实现矩阵

| 平台 / 文件系统 | 原语 | 权限 | 关键实现细节 |
| --- | --- | --- | --- |
| **macOS（APFS）** | `clonefile(2)`（`CLONE_NOFOLLOW`） | 免 root | **先过滤后克隆**：顶层遇到 `.git`、`build/`、`target/` 等排除项直接跳过；其余子目录可直接目录级 `clonefile`（若子目录内部无排除规则命中）。克隆后在 `work/` 与 `ephemeral/` 根目录写入 `.metadata_never_index` 并调用 `tmutil addexclusion`（静默失败不阻断）以防 Spotlight 索引风暴与 Time Machine 爆盘 |
| **Linux（Btrfs）** | `ioctl(FICLONE)`；纯子树且无内部排除规则时可选 Btrfs subvolume snapshot | 默认免 root（子卷删除视内核挂载选项） | 优先 `FICLONE` 做文件级块克隆，天然无子卷删除权限陷阱；若检测到整棵 `src` 可直接作为子卷且用户显式启用 `--btrfs-subvol`，再切为 O(1) 快照 |
| **Linux（XFS `reflink=1` / bcachefs）** | `ioctl(FICLONE)` | 免 root | 与 Btrfs 共用 `LinuxFiclone` 路径；遇到单个不支持文件（`EOPNOTSUPP`）记录到 `node_policy_map(policy='fallback_copy')` 并退化为常规拷贝 |
| **Linux（ext4 默认）** | 并行常规拷贝（跳过 `.git` 与 `ephemeral`） | 免 root | 明确在 `init`/`create` 输出与 JSON `warnings` 中标注 `copy_fallback`；源码与小型种子文件并行复制，编译加速仍 100% 依赖 `ccache`/`sccache`/`ZIG_GLOBAL_CACHE_DIR` |
| **Linux（ext4 可选加速）** | `metafs pool init --size 40G --fs btrfs` 创建 `~/.metafs/pool.img` 稀疏镜像并挂载到 `~/.metafs/pool/` | 仅初始化需一次性 `sudo` | 解锁完整 `FICLONE`；未配置时零侵入 |

### 4.3 克隆与删除安全不变量

1. **符号链接不穿透**：遍历时严禁跟随符号链接（macOS 传 `CLONE_NOFOLLOW`；Linux 使用 `openat` + `O_NOFOLLOW`），符号链接本身原样复制其 target 字符串。
2. **禁止跨根删除**：`remove_tree(target, allowed_root)` 必须规范化父路径并确认 `target` 是 `allowed_root` 的严格子路径（非相等、非 `..` 逃逸）。
3. **先建临时目录再原子 rename**：克隆写入 `<node_dir>/.work.tmp.<op_id>`，完成后再 `rename` 至 `<node_dir>/work`，避免中断留下半成品被 Agent 误挂载。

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
git -c core.checkStat=minimal -c core.fileMode=true -c core.quotepath=false ...
```

**关键 Pitfall：`core.checkStat=minimal` 不可省略**。APFS `clonefile` 与 `FICLONE` 会为副本分配新的 `inode` 编号；若不设 `minimal`，外置 index 从主仓复制后第一次 `git status` 会误判全部文件已变更并触发全量哈希重读。同时，由于 `metafs create` 刚克隆完成时会立刻重写一次外置 index（用于冻结 `B0`），后续所有 `status` / `diff` / `checkpoint` 均保持在 15–30 ms 级。

### 5.2 创建瞬间冻结基线 `B0`（隔离宿主脏改动）

因为 MetaFS 直接克隆当前宿主机工作目录（包含开发者未提交改动和 `.env.local` 等本地忽略文件），**必须**在克隆完成瞬间执行以下 4 步：

1. 将主仓 `HEAD` 对应的树读入节点专属外置 index：`git read-tree <host_head_sha>`（若主仓为无提交空仓，跳过并记 `empty tree`）。
2. 执行 `git add -A`（遵循主仓 `.gitignore` 与全局排除规则，绝不把 `ephemeral` 构建目录和 `.env.local` 纳入 Git）。
3. 调用 `git write-tree` 得到树对象 `T0`：
   - 若 `T0 == tree(host_head_sha)`：说明宿主机 tracked 文件干净，置 `B0 = host_head_sha`、`host_dirty_at_clone = 0`。
   - 否则：用 `git commit-tree T0 -p <host_head_sha> -m "metafs:base:<node_id>"` 生成隐藏基线提交 `B0`，置 `host_dirty_at_clone = 1`。
4. 写入隐藏引用 `refs/metafs/nodes/<node_id>/base -> B0`，同时在 `checkpoints` 表记录 `seq = 0, kind = 'base'`；另行扫描被 `.gitignore` 忽略且已克隆进 `<ws>` 的文件，写入 `node_seed_entries`（Layer B2）。

**收益**：
- `metafs diff <ws>` 默认对比 `<ws>` vs **`B0`**（而非主仓 `HEAD`），精确剥离开发者原有的脏改动，只展示该 Agent 真正做的修改。
- 开发者在 `create` 返回后继续在主目录编辑、切换分支甚至 `git reset`，完全不影响已冻结的 `<ws>` 与 `B0`。

### 5.3 递归 `fork`（任意深度派生）

执行 `metafs fork <parent_ws> [--at <ckpt>] <child_ws>`：

- 若省略 `--at`：先对 `<parent_ws>` 隐式拍一个当前状态快照（或要求 `--auto-checkpoint` / 显式确认），否则默认使用父节点 `active_checkpoint_id` 对应的树，**并明确在 JSON 中返回实际克隆的基准来源**（实时工作目录 vs 指定 `ckpt`）：
  - **默认实时模式**：直接 CoW 克隆 `<parent_ws>/work`（排除 `ephemeral`），在 `<child_ws>` 上冻结新的 `B0_child`（其父提交为父节点最新 `ckpt`），并在 `clone_nodes` 中设置 `parent_node_id = parent.node_id`、`origin_checkpoint_id = parent_ckpt.id`、`depth = parent.depth + 1`。
  - **历史定点模式（`--at <ckpt>`）**：先从父节点克隆目录结构或空目录，再用外置 index 从 `<ckpt>` 的 `git_commit_sha` 检出 tracked 文件（强制 `mtime = now()`），并按 `node_seed_entries` CoW 补齐父节点继承的忽略本地种子文件（`.env.local`）。

### 5.4 `checkpoint` 与 `rollback` 硬不变量

- **`metafs checkpoint <ws> -m "..."`**：
  - 使用外置 index 执行 `git add -A` → `write-tree` → `commit-tree -p <prev_ckpt_sha>` → `update-ref refs/metafs/nodes/<node_id>/ckpt-<N> <sha>`。
  - 若与上一个 checkpoint 的 tree SHA 完全一致，默认幂等返回 `unchanged: true`（不产生冗余提交）。
  - 同时记录 `checkpoints` 行并更新 `clone_nodes.active_checkpoint_id`。
- **`metafs rollback <ws> --to <base|ckpt-N>`** 必须严格遵守 4 条不变量：
  1. **强制刷新 `mtime = now()`**：所有被恢复或重新写入的 tracked 文件，**严禁保留旧时间戳**；必须刷新为当前系统时间（解决 `make` / `ninja` / `cargo` 看到 `source.mtime < artifact.mtime` 跳过重编导致产出陈旧二进制的经典 bug）。
  2. **保留宿主种子文件**：根据 `node_seed_entries` 清单，严禁删除 `.env.local` 等在基线时继承的忽略文件。
  3. **保留易失构建目录**：`node_policy_map` 中标记为 `ephemeral` 的目录（如 `build/` / `target/` / `.zig-cache/`）在回滚中不清空，仅靠第 1 条触发精确增量重编（除非用户显式加 `--clean-build`）。
  4. **清理 Agent 新增未跟踪垃圾**：不在目标 `ckpt` tree 中、且不在 `node_seed_entries` 与 `ephemeral` 白名单内的未跟踪文件，必须删除（支持 `--dry-run` 预览）。

### 5.5 轻量导出 `metafs commit`（绝不触碰主仓工作树）

`metafs commit <ws> --branch metafs/<task> -m "..."`：

1. 将当前 `<ws>` 拍成临时提交树 `T_final`。
2. 构造新提交 `C_export`：
   - **默认基线模式（`--onto base`）**：`parent = B0`（若 `host_dirty_at_clone == 0`，则直接等价于基于宿主机 `HEAD` 的干净提交；若 `host_dirty_at_clone == 1`，可提供 `--squash-onto-head` 显式选项决定是否把宿主脏改动一并打进分支，避免隐式混入）。
   - 执行 `git commit-tree T_final -p <parent> -m "<msg>"`。
3. 原子 CAS 更新目标分支：`git update-ref refs/heads/metafs/<task> <C_export> <expected_old_sha_or_zeros>`。
   - **硬约束**：禁止直接写入主仓当前检出的分支（检查 `git symbolic-ref HEAD`），禁止修改主仓 `.git/index` 与工作目录文件。
   - 默认拒绝覆盖已存在且非快进的 `refs/heads/metafs/<task>`（需显式 `--force`）。
4. 记录 `checkpoints` 行（`kind = 'export'`）与 `clone_nodes.state = 'committed'`、`last_export_ref`、`last_export_sha`。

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
- `paths.ephemeral_exclude`：额外易失构建目录（不克隆、回滚不删）。
- `build.mem_per_job_mb`：单个编译任务估算内存峰值（MB），用于全局槽位防 OOM 调度；`max_jobs_per_ws` 为 `0` 时自动按全局预算分配。
- `adapters.rust.warm_target_cow`：v1 默认 `false`；阶段二验证后再开放剥离 `incremental/` 的预热 `target/` CoW 池。

### 6.2 一期三类语言适配器精确规格

| 语言 | 探测标志 | 目录策略 | 共享缓存与路径重映射环境变量 | 关键避坑点 |
| --- | --- | --- | --- | --- |
| **C / C++** | `CMakeLists.txt`、`meson.build`、`Makefile`、`compile_commands.json` | `cow` 源码 + `third_party/`/`vendor/`；`ephemeral` `build/`、`cmake-build-*`、`out/build/` | `CCACHE_DIR=<cache>/ccache`<br>`CCACHE_BASEDIR=<work_dir>`<br>`CCACHE_NOHASHDIR=true`<br>`CCACHE_SLOPPINESS=pch_defines,time_macros,locale`<br>`CMAKE_C_COMPILER_LAUNCHER=ccache`<br>`CMAKE_CXX_COMPILER_LAUNCHER=ccache`<br>`CMAKE_BUILD_PARALLEL_LEVEL=<jobs>`<br>附加编译标志 `-ffile-prefix-map=<work_dir>=/metafs/ws`（经 `CFLAGS`/`CXXFLAGS` 或工具链 wrapper 合并保留原值） | **严禁 CoW 克隆 `CMake` 的 `build/` 目录**（`CMakeCache.txt` 与 `.d` 写死绝对路径会导致配置拒绝或错编）；`ccache` 跨路径 `.o` 命中率高，且避免 15 份链接产物爆盘 |
| **Rust** | `Cargo.toml` | `cow` 源码；v1 `ephemeral` `target/`（可选独立置于 `ephemeral_dir`） | `CARGO_HOME=<cache>/cargo-home`<br>`RUSTC_WRAPPER=sccache`<br>`SCCACHE_DIR=<cache>/sccache`<br>`CARGO_INCREMENTAL=0`<br>`CARGO_TARGET_DIR=<ephemeral_dir>/target`<br>`CARGO_BUILD_JOBS=<jobs>`<br>`CARGO_ENCODED_RUSTFLAGS` 追加 `--remap-path-prefix=<work_dir>=/metafs/ws`（使用 `0x1f` 分隔，保留已有 flags） | **硬性陷阱 1**：`CARGO_INCREMENTAL=1` 时 `sccache` 会直接跳过缓存，**必须强制 `0`**。<br>**硬性陷阱 2**：`build.rs` 的 `OUT_DIR` 会把绝对路径写死进产物，且底层 crate 变动会触发数 GB 测试二进制重链接（LayerFS 实测单次 4.5–5 GB）；v1 不默认 CoW 克隆 `target/`。<br>**阶段二可选扩展**：若实测三方 proc-macro / `build.rs` 首次编译仍占主导，再增设「单 builder 预热 `target/`（剥离 `incremental/`）CoW 底座」开关 |
| **Zig** | `build.zig`、`build.zig.zon` | `cow` 源码；`ephemeral` `.zig-cache/`、`zig-out/` | `ZIG_GLOBAL_CACHE_DIR=<cache>/zig-global`<br>`ZIG_LOCAL_CACHE_DIR=<ephemeral_dir>/zig-cache` | Zig 原生内容寻址全局缓存，天然跨绝对路径高命中；注意区分 `ZIG_GLOBAL_CACHE_DIR` 与本地工作区 `.zig-cache/` 避免多进程误清缓存 |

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
| `metafs rollback <ws>` | 回滚 tracked 改动至目标快照，强制 `mtime = now()`，保留种子文件与 `ephemeral` | `--to <base\|ckpt-N> [--clean-build] [--dry-run]` |
| `metafs commit <ws>` | 无工作树导出到独立 Git 分支，绝不修改主仓工作区与 `HEAD` | `--branch <name> -m <msg> [--squash-onto-head] [--force]` |
| `metafs rm <ws>` | 删除物理目录与外置 index；存在子引用时转为 `pruned` 墓碑 | `[--force] [--dry-run]` |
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
    "host_dirty_at_clone": false,
    "seed_files_count": 2,
    "duration_ms": 412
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
| **Rust 链接器 / proc-macro 不被 `sccache` 缓存** | `sccache` 不缓存 `ld`/`lld` 与部分 `build.rs` 输出 | 新 `target/` 首次完整链接仍耗时 | 一期如实暴露并在 M0 基准实测；若三方依赖首编成为主瓶颈，阶段二开启 `warm_target_cow`（剥离 `incremental/`） |
| **macOS Spotlight / Time Machine 索引风暴** | 15 个工作区同时产生大量编译文件变化 | CPU 被 `mds`/`mdworker` 吃满、TM 暴涨 | `work/` 与 `ephemeral/` 根目录写入 `.metadata_never_index` + 尝试 `tmutil addexclusion`；`doctor` 检测缺失则自动补写 |
| **外置盘跨文件系统 (`EXDEV`)** | `~/.metafs` 与宿主机仓库不在同一卷 | APFS `clonefile` / Linux `FICLONE` 报错 | `init` 时探测设备号 (`st_dev`)；若跨卷则提示用户传 `--ws-root` 至同卷目录，拒绝静默退化为全盘慢拷贝 |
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
| **M1：核心闭环（状态树 + CoW + Git）** | 完成 `src/core` / `src/store`（完整双层树 DDL + `op_journal`）/ `src/cow`（APFS + Linux FICLONE + ext4 降级）/ `src/git`（`B0`、递归 `fork`、`checkpoint`、`mtime=now` `rollback`、轻量 `commit`）/ `src/cli` 基础命令 | `zig build test` 全量通过且 `std.testing.allocator` 0 泄漏；支持 10+ 并发工作区创建、3 层递归 `fork`、删父留子墓碑验证、零主仓工作树污染 |
| **M2：语言适配器与并发治理** | 完成 `src/adapter`（C/C++、Rust、Zig + `.metafs.json`）、`build_slot_leases` + `flock` + PID 活性回收、`metafs exec` / `env` / `doctor --repair` | MetaFS 自身（Zig）及真实 C++/Rust 样例仓跑通 10 并发编译验收 |
| **M3：可靠性加固、Linux 池与交叉发布** | 补齐崩溃注入恢复测试、`metafs pool init`（Linux ext4 loopback）、`gc --purge-tombstones` 压力验证、macOS→Linux `musl` 交叉编译静态发布产物、可选 `libmetafs` C-ABI 导出与 `--json` 契约冻结 | 全部 M3 验收门槛通过 |

### 9.2 量化验收目标（Goals）

以下数值为 **v1 设计验收门槛（待 M0/M2 实测验证，非已测结果）**：

| 维度 | 指标 | 验收目标 |
| --- | --- | --- |
| **克隆延迟** | APFS / Btrfs 克隆含 10k 源码文件的仓库并冻结 `B0` | P95 **< 1.0 s**（100k 文件场景单次记录并与 `cp -r` 对比） |
| **状态操作延迟** | 单次 `diff` / `checkpoint`（50k 文件仓，10 文件改动） | P95 **< 50 ms**（无 `.git` 全量内容重读） |
| **并发扩展性** | 10 个工作区并发 `create` + `checkpoint` + `exec` | 0 SQLite `SQLITE_BUSY` 失败、0 租约泄漏、0 主仓 `HEAD`/index 变更 |
| **递归谱系与墓碑** | `host_root → A → B → C` 后 `metafs rm A`（`B` 存活） | `A` 标记为 `pruned`、`B`/`C` 读写与 `rollback` 完全正常；`gc` 不会误删被 `B` 引用的 `ckpt` ref |
| **防陈旧二进制矩阵** | C++（CMake/Ninja）、Rust（Cargo）、Zig：`修改 -> 编译 -> rollback -> 再编译` | **100%** 产出与回滚目标一致的二进制（0 陈旧产物） |
| **跨路径编译复用** | 第二个全新路径工作区冷编同一 C++ / Rust / Zig 仓 | `ccache`（C++）与 `ZIG_GLOBAL_CACHE_DIR`（Zig）直接命中率 **≥ 90%**；Rust `sccache` 可缓存 crate 命中率 **≥ 80%**（单列proc-macro/链接占比） |
| **磁盘占用控制** | 10 个并行源码工作区（无重复构建产物 CoW 爆炸） | 除各工作区当前活跃 `ephemeral` 外，额外源码增量占用 **< 1.5× 单份源码**（CoW 后端） |
| **崩溃恢复** | 在 `creating` / `pruning` / `exec` 中途发送 `SIGKILL` | 下次 `doctor --repair` 自动清理残留临时目录并回收编译槽位，树状态保持一致 |
