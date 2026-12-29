# MetaFS v2 Domain Model RFC (`v1.0.0` / `CLI v2` / `JSON_SCHEMA_V2`)

> **状态**：**Frozen / Implemented in `v1.0.0`**（全部 6 项架构合同与 5 项人工决策已签字冻结；`v1.1.0+` 在本规范之上由 [`RFC_LOCAL_STORAGE_AND_SLOTS.md`](RFC_LOCAL_STORAGE_AND_SLOTS.md) 增量扩展项目本地 `<repo>/.metafs/` 双平面存储、`PRAGMA user_version = 5`、声明式 `slots` 与 `sys resources`，`v1.1.1` 移除 `v3 -> v4` 旧库自动迁移）  
> **基线版本**：MetaFS `v0.3.0`（Zig `0.16.0`、内嵌 SQLite3 `PRAGMA user_version = 3`、`schema_version = 1`）  
> **目标版本**：MetaFS `v1.0.0`（`CLI v2`、`PRAGMA user_version = 4`、`JSON_SCHEMA_V2`、`schema_version = 2`）  
> **核心哲学红线**：**不惧怕暴露底层本质，不做掩盖性封装；对象极简且完备，原语严格正交，风险与副作用全部显式可控。**

---

## 0. 执行摘要与相对 `v0.3.0` 的结构性重构

`v0.3.0` 在工程上已经跑通了 APFS/Linux CoW 克隆、外置 Git index、`build_slot_leases` 与 `Binding` 槽位绑定，但领域模型仍保留了 5 处历史包袱：

1. **伪根节点与墓碑污染**：`clone_nodes` 用 `node_kind = 'host_root'` 伪造宿主行，用 `state = 'pruned'` 保留跨节点外键墓碑，导致 `rm` 退化为多阶段标记、`tree` 需要两段式 CTE 回溯、`gc` 背负引用安全正确性负担。
2. **双源真相（Split SoT）**：Git refs 与 SQLite `checkpoints` / `node_git_refs` 同时充当存活与映射权威，迫使 `v0.2.0` 维护复杂的 `pin-<seq>` 回卷与 `QuiescentRefsMatchDb` 对账。
3. **动词混淆与隐式兜底**：`fork --at`、`rollback`、`commit --force` 混杂了「实时工作树」「不可变快照」「破坏性覆写」三种语义；`fork --at` 在父节点删除后静默回退祖先或宿主种子，违反显式性原则。
4. **副作用不透明**：`create`（可能自动 `snap` 或带脏降生 `born_dirty`）、`rollback`（丢弃未快照改动）、`rm`（丢弃未导出变更）缺少统一的结构化 `effects` 与命名豁免。
5. **命名与语法割裂**：`diff --against`、`rollback --to`、`fork --at`、`list`、`tree` 各自发明一套选择器，缺乏统一的 `<tree>` / `<snapshot>` / `<range>` 寻址文法。

本 RFC 冻结 Stage 1 全部 **6 项架构合同**，将 MetaFS 升级为 **Git 级正交** 的 `v1.0.0`：

| 合同 | 章节 | 冻结要点 |
| --- | --- | --- |
| 1. 极简五对象本体 + `Binding` + 四面文件模型 | §1 | `Snapshot` / `Workspace` / `Root` / `Lease` / `Op`；`host` 回归一等寻址目标；全命令四面文件矩阵 |
| 2. 去墓碑化与单一真相源分区 | §2 | 4 态活动生命周期（无 `pruned`）；O(1) 单锁 `rm`；Git SoT vs SQLite SoT；`PRAGMA user_version = 4` DDL 与 `v3 -> v4` 迁移 |
| 3. 实时树与不可变快照寻址文法 | §3 | 精确 EBNF；`create --from <tree>` / `<snapshot>` 语义分离；零静默种子回退；四象限无副作用 `diff <range>` |
| 4. 正交 `CLI v2` 命令集与 `v1 -> v2` 硬切 | §4 | 8 变更原语 + 7 只读观测 + 3 语法糖 + 6 `sys` 运维；零 v1 别名、零 `DEPRECATED` shim，全部移除命令与旧参数硬报错 exit `2` |
| 5. 显式护栏、命名豁免、`JSON_SCHEMA_V2` 与锁序 | §5 | 6 个命名豁免 + `--ack-unsafe`；零绕过红线；统一 `effects` 信封与错误码；全局严格锁序证明 |
| 6. TLA+ V2 验证、`ro-gitdir` 裁决与 Stage 2 路线图 | §6–§7 | 合入 `MetaFSNodeLifecycleV2` 实测统计与 `ro-gitdir` 5 项不变量评估，给出 Stage 2 执行清单与已签字冻结决策 |

---

## 1. 极简五对象本体、Workspace `Binding` 与四面文件模型

MetaFS `v1.0.0` 的领域模型由 **5 个不可再分（irreducible）的一等对象** 构成；所有其他概念（`branch`、`pin`、`ckpt-N`、`fork`、`status`、`try`）均为这 5 个对象的视图、ref 命名空间或组合语法糖。

```mermaid
flowchart LR
    Repo["repos (Host Git Repo, non-workspace)"]
    WS["Workspace (node_id, work/, index, cursor, slot/Binding)"]
    Snap["Snapshot (immutable 40-hex Git commit)"]
    Root["Root (refs/metafs/nodes/* | refs/metafs/pins/*)"]
    Lease["Lease (PID/PGID interlock + job pool)"]
    Op["Op (op_journal intent & audit)"]

    Root -->|"survival reachability"| Snap
    WS -->|"base_commit_sha / cursor_commit_sha"| Snap
    WS -.->|"derived slot -> ports/dirs/env"| Repo
    Lease -->|"guards active exec/warm"| WS
    Op -->|"1 pending max per node_id (no FK)"| WS
```

### 1.1 五个不可再分对象

#### (1) `Snapshot`（不可变快照）
- **物理本质**：真实 Git commit 对象，由 40 位小写十六进制 SHA-1（`<40-hex>`）唯一标识。MetaFS 不自建 CAS/CDC 对象库。
- **采集边界**：**仅包含 Versioned 面**（Git-tracked 文件/符号链接）；**永远不包含** `.git`、Seed、Local-Ignored 与 Ephemeral 面。
- **MetaFS 创建的 commit trailers**（位于 commit message 尾部标准 Git trailer 区块）：
  - `MetaFS-Node: <node_id>`（必填）
  - `MetaFS-Seq: <0 | 1..>`（必填；脏 `base` 为 `0`，`snap` 在节点内单调递增 `1, 2, ...`，`restore` 后绝不复用）
  - `MetaFS-Kind: base | snap`（必填）
  - `MetaFS-Origin: <40-hex>`（可选；`create --from <tree>` 或 `create --from <snapshot>` 的来源提交 SHA；无提交/unborn 场景省略）
  - `MetaFS-Public-Base: <40-hex>`（可选；`snap` 写入的宿主公共基线提交 SHA，用于 `pin` / `<sha>` 继承时的 O(1) 基线解析）
  - `MetaFS-Host-Dirty: true`（可选；`snap` 时若源工作区 `host_dirty_state != clean` 则写入，用于 `rm` 后经 `pin` 恢复或 `export --onto base|head` 时保留脏宿主语义）
  - `MetaFS-Born-Dirty: true`（可选；仅当克隆窗口检测到并发变更时写入）
- **Clean `base` 复用规则**：当 `create --from host` 且宿主工作树与 index 干净、或 `create --from <snapshot>` 时，MetaFS **直接复用已有 commit SHA**（不制造空壳提交）。`refs/metafs/nodes/<node_id>/base` 本身确立该节点 `seq = 0`，因此**不要求**宿主或外部 Git commit 携带 `MetaFS-*` trailers。
- **不可变性**：一旦 `Snapshot` commit 写入 Git 对象库，其 tree、parent 与 trailers 永不修改；存活完全取决于 §1.1(3) `Root` 可达性。

#### (2) `Workspace`（可变物化工作区）
- **身份与标签**：主键为不可变 `node_id`（格式 `ws_<16 lowercase hex>`，由 CSPRNG 生成，见 `src/store/layout.zig` `generateId`）；`name` 是同一 `repo_id` 下存活工作区之间唯一的可变/可复用标签。**禁止在 `workspaces` 中插入伪 `host_root` 行**；`host` 是由 `repos` 表直接支撑的一等寻址目标。
- **物理与逻辑资产**：
  - `work/`：真实目录（APFS `clonefile` / Linux `FICLONE` / Btrfs subvolume / 显式降级拷贝），**内部与上层严禁出现 `.git`**。
  - 外置 `index`：`<metafs_home>/repos/<repo_id>/nodes/<node_id>/index`（独占 `GIT_INDEX_FILE`）。
  - `ephemeral/<node_id>/`：仅当某构建目录显式配置 `placement = "external_dir"` 时存在（默认 `placement = "in_work_tree"`）。
  - `ro-gitdir/`：`<metafs_home>/repos/<repo_id>/nodes/<node_id>/ro-gitdir/`（目录权限 `0755`，内含 `HEAD` 与 `commondir` 两个 `0444` 只读文件），用于 `--git-shim=readonly` 隔离宿主分支/`HEAD`/merge/rebase 泄漏；经 §6.2 实证裁决为 **`INCLUDE`**（`v1.0.0` 纳入）。**不是** GC 存活根，随 `rm` 删除。
  - `base_commit_sha`（40-hex）：创建根提交 SHA，终身不可变。
  - `cursor_commit_sha`（40-hex）：当前 `work/` 物理基线所对应的 `Snapshot` SHA；创建时等于 `base_commit_sha`，`snap` 后推进为新 `snap` SHA，`restore` 后切换为目标 `Snapshot` SHA。
  - `public_base_sha`（可空 40-hex）：宿主公共基线提交 SHA，用于父节点 `rm` 后仍可确定性执行 `export --onto head` fork 压平导出。
  - `next_seq`（`INTEGER >= 1`，默认 `1`）：节点内单调递增 `MetaFS-Seq` 分配计数器，`restore` 或缓存重建后绝不回退或复用。
  - `build_generation`（`INTEGER >= 0`）：每次 `restore` 单调递增，用于驱动反陈旧构建产物（配合文件 `mtime=now` 刷新）。
- **`Binding`（纯派生运行时绑定）**：延续 `v0.3.0` (`src/core/bindings.zig`) 的声明式模型，所有值均由仓库内存活唯一非负整数 `slot` 确定性派生（**不从父节点继承**）：
  - `namespace = "ws_<slot>"`
  - `port_pool = { base (>= 1024, default 20000), stride (>= 1, default 16) }`，`port_base = base + slot * stride`，`ports[i] = port_base + i <= 65535`（`ports.len <= stride`）。
  - `dirs`：`<metafs_home>/repos/<repo_id>/runtime/<node_id>/<name>` 独占目录（禁名 `"bindings.json"`、`"bindings.env"`），随 `rm` 删除。
  - `shared`：外部共享路径 `{ path, mode: "ro" | "rw" }`（默认 `"ro"`），位于 `work/` 与 `runtime/<node_id>/` 之外，**`rm` 绝不触碰**。
  - `env`：受白名单模板（`${slot}`, `${namespace}`, `${ws_name}`, `${node_id}`, `${work_dir}`, `${ports.<name>}`, `${dirs.<name>}`, `${shared.<name>}`）约束的环境变量；禁止覆盖 `METAFS_*`、`GIT_*`、`PATH` 及适配器/shim 保留键（跳过并产生 warning）。
  - 物化文件：`runtime/<node_id>/bindings.json` 与 `runtime/<node_id>/bindings.env`，权限 **`0444`**（只读）。
  - **诚实性边界**：`slot` 仅保证 MetaFS 存活工作区间逻辑编号不冲突，**不是** OS 内核端口预留；`ports.<name>.probe`（`"free" | "in_use" | "probe_error"`）属于启动前建议性探测。

#### (3) `Root`（Git 存活根引用）
所有 MetaFS 存活根统一收敛在 `refs/metafs/` 命名空间下：

| Ref 模式 | 归属 | 生命周期与语义 |
| --- | --- | --- |
| `refs/metafs/nodes/<node_id>/base` | 节点私有 | 创建时以 CAS `zero_sha` 写入，**终身不可变**，确立该节点 `seq = 0`；随 `rm` 删除 |
| `refs/metafs/nodes/<node_id>/head` | 节点私有 | 指向该节点最新一次 `snap` 的 commit；线性推进时 CAS `old_head -> new_snap`；随 `rm` 删除 |
| `refs/metafs/nodes/<node_id>/branch/<seq>` | 节点私有 | **内部偏离根**（由 `v1` 的 `pin-<seq>` 重命名，避免与用户 `pin` 混淆）。当 `restore` 后执行 `snap` 且当前 `cursor` 不是 `head` 后继（即旧 `head` 非新 `snap` 祖先）时，**严格在推进 `head` 之前**写入 `branch/<old_head_seq> -> old_head_sha`；随 `rm` 删除 |
| `refs/metafs/nodes/<node_id>/cursor` | 节点私有 | **仅**在 `restore` 目标为外部 `Snapshot`（不被本节点 `base`/`head`/`branch/*` 任一提交可达覆盖）时创建；当后续 `snap` 或新的 `restore` 使 `cursor` 重新被覆盖、或 `rm` 时删除 |
| `refs/metafs/nodes/<node_id>/cursor-next` | 节点私有（瞬态） | **仅**在外部 `restore` 替换已有 `cursor`（`A -> B`）期间作为暂存根创建（严格保护 `B` 而不提前撤销 `cursor -> A`）；提交后 CAS 提升 `cursor: A -> B` 并删除 `cursor-next`；中止、`rm` 或 `sys doctor --repair` 负责回收（详参 §5.2.1） |
| `refs/metafs/pins/<name>` | 用户显式 | 独立于任何 `Workspace` 生命周期；`pin <snapshot> <name>` 创建（覆写需 `--overwrite-ref`），`unpin <name>` 删除。即使创建该快照的 `Workspace` 已被 `rm`，`pins/<name>` 仍钉住其完整 DAG 历史 |

> **Reachability Axiom（可达性公理）**：一个 `Snapshot` 在 `git gc --prune=now` 下存活，**当且仅当**它从至少一个 `Root`（或某条合法的宿主 `refs/heads/*` / `refs/tags/*` / 正在进行的 `Op` 临时引用窗口）按 Git parent 边可达。

#### (4) `Lease`（进程组互锁与单标量构建池）
- 复用并冻结 `v0.3.0` (`src/store/liveness.zig` + `src/store/slots.zig`) 的双元组身份模型：
  - `holder_pid + pid_start_time_ms` **OR** `holder_pgid + pgid_start_time_ms`（启动时间容差 `start_time_tolerance_ms = 2000`）。
  - Linux `/proc` 采用三态分类（`alive | dead | indeterminate`），遇到权限/目录读错误/解析失败时 **fail-closed 判定为 `indeterminate`**（等同存活，阻止回收与变更），绝不误删活构建。
- **启动屏障（Launch Barrier）**：`fork -> setpgid -> bind_cb（写回 holder_pgid 与 pgid_start_time_ms）-> go_pipe -> execve`；若 `bind_cb` 失败则终止子进程后报错，杜绝无主进程逃逸。
- **单标量并发池**：`lease_mode ∈ { "pooled", "unpooled" }`。`pooled` 消耗全局 `jobs_granted` 配额；`--no-slot` (`unpooled`) 绕过全局配额预算（用于外层长驻会话/dev server），但**同样**作为活跃 `Lease` 阻断 `rm` / `restore`。在 `METAFS_LEASE_MODE=pooled` 环境内禁止嵌套调用 pooled `exec`（exit `3`, `NESTED_POOLED_EXEC`）。

#### (5) `Op`（跨文件系统/Git/SQLite 意图日志与审计面）
- 持久化于 `op_journal` 表，字段冻结：`op_id`、`repo_id`、`node_id`（**无外键**，保障工作区 `rm` 后审计完整留存）、`op_type`、`step`、`status ∈ { pending, committed, aborted, needs_doctor }`、`payload_json`、`pid`、`pid_start_time_ms`、`started_at_ms`、`updated_at_ms`、`error_message`。
- **互斥约束**：部分唯一索引 `idx_op_journal_node_pending` 保证同一 `node_id` 同一时刻**至多存在 1 条 `status = 'pending'` 的操作**；同时任何 `status IN ('pending', 'needs_doctor')` 的未关闭 `Op` 都构成零绕过护栏 `NODE_BUSY`（除非 `sys doctor --repair` 回收/收敛）。
- **PID 复用防护**：`op_journal.pid_start_time_ms` 与 `build_slot_leases` 共用 `liveness.isOpHolderAlive` 判定，防止进程崩溃后 OS 复用 PID 导致僵尸 `pending` 操作永久锁死节点。

### 1.2 四面文件契约表（Four-Facet File Contract）

除 4 个工作区内文件面外，表末显式列出 3 个外部/禁区边界（`.git` 禁区、`Binding.dirs.*` / `0444` 文件、`Binding.shared.*`）。

| 动作 | Versioned (Git-tracked) | Seed (继承的 gitignored 基线) | Local-Ignored (克隆后新增的 gitignored) | Ephemeral (`build/`、`target/`、`.zig-cache/`、`ephemeral_exclude`) | `.git` 禁区 (`work/` 内) | `Binding.dirs.*` & `0444` (`runtime/<id>/`) | `Binding.shared.*` (`ro` / `rw`) |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `create --from <tree>`（默认 `host`） | CoW 克隆（降级需 `--allow-cross-fs-copy`）；若 `<ws>` 脏则先在源上 `snap`（除非 `--no-snap-source`）；若 `host` 脏则建 `B0`（`seq=0`） | 从源树 CoW 克隆并写入 `node_seed_entries`（源为 `<ws>` 则 `origin='parent_inherited'`，源为 `host` 则 `origin='host_ignored'`） | 源为 `host` 时纳入初始 Seed 集合；源为 `<ws>` 时按策略随树克隆并纳入子 `node_seed_entries`（不含 Ephemeral） | 默认空置（`seed_mode='empty'`）；若显式传 `--copy-build-cache`（或配置 `warm_target_cow`）则 CoW 拷贝/预热 | **拒绝**（嵌套 `.git` 目录/文件/linked worktree 均触发 `NESTED_GIT_UNSUPPORTED`） | 新分配 `slot`，新建独占目录并物化 `0444` `bindings.json` / `bindings.env` | 仅记录引用路径与 `ro\|rw`；**不拷贝、不修改** |
| `create --from <snapshot>` | 按目标 commit SHA 确定性检出并构建全新外置 `index` | **零静默回退**：仅从显式或默认 `--seeds <tree>` 克隆（`<ws>@<sel>` 默认 `<ws>`，删则 `SEED_SOURCE_DELETED`；`host@<rev>` 默认 `host`；`pin:`/`<sha>` 必传 `--seeds <tree>\|none`）；`none` 则为空 | 不从 `<snapshot>` 读取（快照不含此面）；仅取决于 `--seeds` 树规则 | 默认空置（`placement=in_work_tree` 不预填充） | **拒绝**（目标 commit 若含非法嵌套 `.git`/gitlink 按 `SUBMODULE_GITLINK_UNSUPPORTED` 或 `NESTED_GIT_UNSUPPORTED` 拦截） | 新分配 `slot`，新建独占目录并物化 `0444` 文件 | 仅记录引用；**不拷贝、不修改** |
| `snap <ws> -m <msg>` | 若树相对 `cursor` 有变更（含未追踪非忽略文件），写入新 commit 并推进 `head`（偏离时先写 `branch/<old_seq>`）；若无变更则幂等返回 `unchanged: true` | **不写入 Snapshot**，磁盘原样保留 | **不写入 Snapshot**，磁盘原样保留 | **不写入 Snapshot**，磁盘原样保留 | 扫描若发现嵌套 `.git` 则拒绝（`NESTED_GIT_UNSUPPORTED`） | 只读/不触碰 | 不触碰 |
| `restore <ws> <snapshot>` | 前置检查：若有未提交改动或未追踪非忽略文件且无豁免则拒绝（`DIRTY_WORKTREE`）；`--snap-first` 先 `snap` 再恢复；`--discard-changes` 丢弃改动与未追踪文件；差异恢复目标 tracked 文件/删多余 tracked，推进 `cursor`（外部快照走 `cursor` / `cursor-next` 6 步协议与发布处原子可达复核，§5.2.1）并刷新 `mtime=now` + `build_generation += 1` | **默认完整保留**（即使不在目标快照中也不删） | **默认完整保留**；仅当显式传入 `--clean-ignored` 时清空克隆后新增的 gitignored 文件 | **默认保留**；仅当显式传入 `--clean-build` 时清空（同时覆盖 `in_work_tree` 与 `external_dir`） | **拒绝** | 不触碰（仅保持既有 `slot`/`Binding` 不变） | 不触碰 |
| `export <ws\|snapshot> --branch <name> -m <msg>` | 仅导出目标 Versioned 树（实时 `<ws>` 或不可变 `<snapshot>`；无工作树操作、不碰宿主 index/`HEAD`）；以单 commit 压平至 `--onto head\|base`（默认需满足宿主保护规则）并原子 CAS 更新目标 ref | **绝不导出** | **绝不导出** | **绝不导出** | 拒绝导出含嵌套 `.git` / 违反宿主保护规则的 ref | 不触碰 | 不触碰 |
| `rm <ws>` | 随 `work/` 与外置 `index` 一并删除；删除 `refs/metafs/nodes/<id>/*` | 随 `work/` 删除（`node_seed_entries` 级联删除） | 随 `work/` 删除 | 删除 `work/` 内及 `ephemeral/<id>/` | — | **删除** `runtime/<id>/`（含 `dirs.*` 与 `0444` 文件）；`slot` 立即释放 | **绝不触碰**（外部路径独立于工作区） |
| `pin` / `unpin` | 纯 Git `refs/metafs/pins/<name>` 原子 CAS 增删；不修改任何 `work/` 或 `index` | 不触碰 | 不触碰 | 不触碰 | 不触碰 | 不触碰 | 不触碰 |
| `exec <ws> -- <cmd...>` | 子进程可自由读写；不自动 `snap` | 子进程可读写 | 子进程可读写 | 子进程构建输出落于此（经适配器环境变量导向） | 严禁 `git init`；若启用 `--git-shim=readonly`，写型 git 以 exit `126` 拒绝 | 注入 `METAFS_*` 绑定 env；`0444` 文件禁止写入；`dirs.*` 可自由读写 | 按 `mode`: `ro` 合约禁止写/删/chmod，`rw` 需上层协调（注：非 OS 级沙箱强制） |

> **未追踪非忽略文件（Untracked）说明**：它既不是已提交的 Versioned 基线，也不是 gitignored，因此在 `snap` / `export` 中会被纳入新生成的 Versioned 面，在 `restore` 的脏检查中被视作 dirty（触发 `DIRTY_WORKTREE`），并在 `restore --discard-changes` 时被安全 FD 锚定删除。

---

## 2. 去墓碑化与单一真相源（Single Source of Truth）分区

### 2.1 四态活动生命周期（移除 `pruned` 墓碑）

`v1.0.0` 将工作区状态从 `v0.3.0` 的 5 态（`creating | ready | pruning | pruned | corrupted`）收敛为 **4 个存活态 + 逻辑缺席态 `absent`**：

- 存活态（存在于 `workspaces` 表）：`creating | ready | deleting | corrupted`
- `absent`：物理目录、私有 refs 与 `workspaces` 行均已删除，不可变审计留存于 `deleted_workspaces` 表。**不存在 `pruned` 墓碑态。**

```text
  [create]
     │
     v
  creating ───(克隆 / B0 / 种子落库失败或进程死亡)───> corrupted
     │                                                    ^  │
 (完成落库)                                               │  │ (rm / doctor --repair)
     │                    (外部删目录 / index 损坏)       │  v
     v                                                    │ deleting ──(中断/失败)──> corrupted
   ready ─────────────────────────────────────────────────┘    │
     │                                                         │ (物理删 + CAS 删 refs + 记 deleted_workspaces + 删 workspaces 行)
     └──(rm：无 Lease / 无未闭 Op / 已导出或 --discard-unexported)┘
                                                               v
                                                            absent (name & slot 立即释放)
```

#### 合法状态转移表（`5×5` 穷举：7 条合法，18 条非法）

| 当前状态 | 允许转移至 | 守卫与副作用 | 非法转移示例 |
| --- | --- | --- | --- |
| *(absent)* | `creating` | 持有 `NodeLock(new_id)` + `op_journal(pending, create)`，预分配 `node_id` 与 `slot` | 直接进 `ready` / `deleting` |
| `creating` | `ready` | 克隆/检出完成 + 外置 `index` 就绪 + `base` ref 写入 + `node_seed_entries` 落库 + `Binding` 物化 | `creating -> deleting`（需先经 `corrupted` 或 `doctor --repair` 回滚删除） |
| `creating` | `corrupted` | 任意步骤失败，或 `doctor` 确认创建进程已死亡且未完成 | — |
| `ready` | `deleting` | `rm`：持有 `NodeLock(id) -> BuildSlotsLock -> BEGIN IMMEDIATE`，校验无活跃 `Lease`、无未闭 `Op`、导出新鲜（或 `--discard-unexported`） | `ready -> absent`（跳过 `deleting`） |
| `ready` | `corrupted` | `doctor` 发现 `work/` 被外部删除或外置 `index` 不可恢复 | `ready -> creating` |
| `deleting` | `absent` | 物理目录删完 + 私有 `refs/metafs/nodes/<id>/*` CAS 删完 + 同事务写 `deleted_workspaces` 并 `DELETE FROM workspaces` | `deleting -> ready`（禁止撤销删除） |
| `deleting` | `corrupted` | 删除过程崩溃/IO 失败，待 `sys doctor --repair` 幂等续完 | — |
| `corrupted` | `deleting` | `rm`（仍校验无活跃 `Lease` 与 `--discard-unexported`）或 `sys doctor --repair` | `corrupted -> ready`（禁止跳过验证直接标绿） |

> 注：相比 `v0.3.0`，取消 `pruning -> pruned` 与 `pruned` 常驻墓碑；`creating` 节点在 `sys doctor --repair` 中可由 `.create` abort 直接经 `corrupted -> deleting -> absent` 清理，或原子删临时产物后回滚清除。

### 2.2 零墓碑、零跨节点外键与 O(1) `rm <ws>`

1. **去跨节点外键的谱系溯源**：`workspaces` 与 `deleted_workspaces` **没有任何** 指向其他工作区或 `snapshot_cache` 的外键。血缘信息存为：
   - `origin_commit_sha TEXT`（40-hex，可空仅用于 unborn 宿主创建）
   - 非外键只读审计列：`origin_kind TEXT`（`'host' | 'workspace' | 'snapshot' | 'pin'`）、`origin_source_node_id TEXT`、`origin_source_name TEXT`、`born_dirty INTEGER NOT NULL DEFAULT 0`
2. **O(1) 单锁 `rm <ws>` 协议**：
   1. 严格按锁序获取 **仅目标节点** 的 `NodeLock(<ws>) -> BuildSlotsLock -> BEGIN IMMEDIATE`（**绝不**加锁父/子/兄弟节点，**绝不**遍历其他节点）。
   2. 校验：存在性（已删则报错并提示 `deleted_workspaces`）、`state ∈ { ready, corrupted }`（`deleting` 幂等续删，`creating` 仅可经 `doctor --repair` 或失败转 `corrupted` 后删）、`build_slot_leases` 中无该 `node_id` 活跃/不确定 `Lease`（否则 `ACTIVE_LEASE`，exit `3`）、`op_journal` 中无未闭 `pending`/`needs_doctor` 操作（否则 `NODE_BUSY`，exit `3`；可续删自身 `deleting` 失败的 `needs_doctor` rm op）、若 `export_fresh == false` 且无 `--discard-unexported` 则拒绝（`UNEXPORTED_CHANGES`，exit `3`）。
   3. 事务内：写 `op_journal(pending, 'rm', step='deleting')`，更新 `workspaces.state = 'deleting'`，释放 `BuildSlotsLock` 后 `COMMIT`。
   4. 物理清理（幂等、FD 锚定防符号链接逃逸）：依次删除 `work/`、`ephemeral/<id>/`、`runtime/<id>/`、`index`、`ro-gitdir/` 与 `nodes/<id>/` 空壳目录。
   5. Git 清理：枚举并原子 CAS 删除 `refs/metafs/nodes/<id>/*`（`base`、`head`、`branch/*`、`cursor`、`cursor-next`），**绝不**触碰 `refs/metafs/pins/*` 或任何其他节点 refs。
   6. 终态提交（新 `BEGIN IMMEDIATE`）：插入不可变审计行 `deleted_workspaces`，执行 `DELETE FROM workspaces WHERE node_id = ?`（`ON DELETE CASCADE` 自动清除同节点 `node_policy_map`、`node_seed_entries`、`snapshot_cache`），**`name` 与 `slot` 立即释放**，并将 `op_journal` 置为 `committed`。
   - **崩溃安全**：第 3–5 步之间任一点崩溃，`workspaces` 行仍处于 `deleting` 且挂着 `op_journal(pending, 'rm')`，`sys doctor --repair` 仅凭 `node_id` 幂等重入第 4–6 步收敛至 `absent`。
3. **跨删除保留机制**：若用户希望在 `rm ws-a` 后继续保留 `ws-a` 的某个快照供未来 `create --from` 使用，必须显式执行 `metafs pin ws-a@ckpt-3 my-save`。`refs` 命令枚举全部存活根（`nodes/*` 与 `pins/*`）。
4. **`sys gc` 的纯卫生定位**：移除 `v1` 的墓碑清理与 ref 剪枝逻辑。`sys gc` 仅清理：孤儿 `.work.tmp.*` 临时目录、显式 `--purge-warm-cache` 下的冷预热底座（跳过持锁/活跃 staging）、已无进程占用的孤儿 `locks/nodes/<id>.lock` 文件、以及超过保留期（如默认 30 天）的 `committed`/`aborted` `op_journal` 历史行。**即使永不运行 `sys gc`，系统正确性、并发安全与命名空间回收也不受任何影响。**

### 2.3 Git SoT vs SQLite SoT 权责分区

| 数据维度 | 唯一真相源（SoT） | 说明与重建能力 |
| --- | --- | --- |
| Snapshot commit 内容、tree、parent DAG、trailers (`MetaFS-Node`, `MetaFS-Seq`, `MetaFS-Kind`, `MetaFS-Origin`, `MetaFS-Public-Base`, `MetaFS-Host-Dirty`, `MetaFS-Born-Dirty`) | **Git 对象库** | 不可变；SQLite 只缓存摘要 |
| 存活根（`base` / `head` / `branch/<seq>` / `cursor` / `cursor-next`（瞬态） / `pins/<name>`） | **Git `refs/metafs/*`** | **废弃 `node_git_refs` 表**；所有 `refs` 查询直接读 Git `for-each-ref` |
| `Workspace` 身份（`node_id`, `name`, `state`, `slot`, `base_commit_sha`, `cursor_commit_sha`, `public_base_sha`, `next_seq`, `build_generation`, `origin_*`, `last_export_*`） | **SQLite (`workspaces`)** | 仅存活动工作区状态、轻量 40-hex 锚点与单调序列计数器 |
| `snapshot_cache`（`seq -> commit_sha` 快速索引、message、files_changed） | **Git（缓存于 SQLite）** | **零入站外键**，随时可丢弃并由 `sys doctor --rebuild-cache` 从 Git 完整重建 |
| `node_policy_map` / `node_seed_entries` | **SQLite** | 非版本化策略与种子元数据（Git 不保存 gitignored 面） |
| `build_slot_leases` / `op_journal` / `deleted_workspaces` / `repos` | **SQLite** | 本机并发租约、操作日志、删除审计与仓库注册表 |

### 2.4 完整 SQLite v2 DDL（`PRAGMA user_version = 4`）

每个 SQLite 连接在 `Db.openFile()` / `Db.openMemory()` 内仍强制按以下顺序初始化并断言校验：

```sql
PRAGMA busy_timeout = 5000;   -- 必须最先设置，防止 WAL 协商期直接返回 SQLITE_BUSY
PRAGMA journal_mode = WAL;    -- file-backed 断言返回 "wal"；:memory: 断言 "memory"
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;     -- 断言查询返回 1
```

完整 v4 Schema（8 张表，零墓碑、零跨节点外键、`snapshot_cache` 零入站外键、`op_journal` 无节点外键）：

```sql
CREATE TABLE IF NOT EXISTS repos (
    repo_id          TEXT PRIMARY KEY,
    host_root_path   TEXT NOT NULL UNIQUE,
    git_dir_path     TEXT NOT NULL,
    ws_root_path     TEXT NOT NULL,
    fs_type          TEXT NOT NULL CHECK (fs_type IN ('apfs', 'btrfs', 'xfs_reflink', 'bcachefs', 'ext4_fallback', 'loopback_btrfs', 'loopback_xfs')),
    cow_capability   TEXT NOT NULL CHECK (cow_capability IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    default_adapters TEXT NOT NULL DEFAULT '[]',
    default_excludes TEXT NOT NULL DEFAULT '[]',
    created_at_ms    INTEGER NOT NULL,
    updated_at_ms    INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS workspaces (
    node_id               TEXT PRIMARY KEY,
    repo_id               TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    name                  TEXT NOT NULL,
    state                 TEXT NOT NULL CHECK (state IN ('creating', 'ready', 'deleting', 'corrupted')),
    backend_used          TEXT NOT NULL CHECK (backend_used IN ('clonefile', 'ficlone', 'btrfs_subvol', 'copy_fallback')),
    work_path             TEXT NOT NULL,
    ephemeral_root_path   TEXT,
    index_path            TEXT NOT NULL,
    base_commit_sha       TEXT NOT NULL,             -- 40-hex; creating 阶段（及旧 v3 失败迁移的 corrupted 节点）暂写 '' 直到 base 冻结后更新
    cursor_commit_sha     TEXT NOT NULL,             -- 40-hex; 当前 work/ 基线快照；creating 阶段（及旧 v3 失败迁移的 corrupted 节点）暂写 ''
    public_base_sha       TEXT,                      -- 40-hex; 宿主公共基线 SHA（nullable；保障父节点 rm 后 export --onto head 压平导出）
    next_seq              INTEGER NOT NULL DEFAULT 1 CHECK (next_seq >= 1), -- 节点级单调 MetaFS-Seq 计数器（restore 后绝不复用）
    origin_commit_sha     TEXT,                      -- 40-hex; 无跨节点 FK
    origin_kind           TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    origin_source_node_id TEXT,                      -- 非 FK 审计列
    origin_source_name    TEXT,                      -- 非 FK 审计列
    born_dirty            INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    host_dirty_state      TEXT NOT NULL DEFAULT 'clean' CHECK (host_dirty_state IN ('clean', 'dirty', 'merging', 'rebasing')),
    last_export_ref       TEXT,
    last_export_sha       TEXT,
    last_export_tree_sha  TEXT,                      -- 用于派生 export_fresh
    build_generation      INTEGER NOT NULL DEFAULT 0 CHECK (build_generation >= 0),
    slot                  INTEGER CHECK (slot IS NULL OR slot >= 0),
    created_at_ms         INTEGER NOT NULL,
    updated_at_ms         INTEGER NOT NULL,
    metadata_json         TEXT NOT NULL DEFAULT '{}'
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_name
    ON workspaces(repo_id, name);

CREATE UNIQUE INDEX IF NOT EXISTS idx_workspaces_repo_slot
    ON workspaces(repo_id, slot)
    WHERE slot IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_workspaces_repo_state
    ON workspaces(repo_id, state);

-- 纯可重建缓存：零入站外键，权威数据全部来自 Git refs/metafs/nodes/<id>/* 与 commit trailers
CREATE TABLE IF NOT EXISTS snapshot_cache (
    node_id           TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    seq               INTEGER NOT NULL CHECK (seq >= 0),
    git_commit_sha    TEXT NOT NULL,
    kind              TEXT NOT NULL CHECK (kind IN ('base', 'snap')),
    parent_commit_sha TEXT,                          -- 40-hex; base 可空
    message           TEXT NOT NULL DEFAULT '',
    files_changed     INTEGER NOT NULL DEFAULT 0 CHECK (files_changed >= 0),
    born_dirty        INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    created_at_ms     INTEGER NOT NULL,
    PRIMARY KEY (node_id, seq)
);

CREATE INDEX IF NOT EXISTS idx_snapshot_cache_sha
    ON snapshot_cache(node_id, git_commit_sha);

CREATE TABLE IF NOT EXISTS node_policy_map (
    node_id     TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    rel_path    TEXT NOT NULL,
    entry_kind  TEXT NOT NULL CHECK (entry_kind IN ('dir', 'file', 'symlink', 'pattern')),
    policy      TEXT NOT NULL CHECK (policy IN ('cow', 'excluded_git', 'ephemeral', 'fallback_copy', 'shared_cache')),
    placement   TEXT NOT NULL DEFAULT 'in_work_tree' CHECK (placement IN ('in_work_tree', 'external_dir')),
    seed_mode   TEXT NOT NULL DEFAULT 'empty' CHECK (seed_mode IN ('empty', 'cow_from_parent', 'cow_from_warm_base')),
    source_rule TEXT NOT NULL,
    bytes_hint  INTEGER NOT NULL DEFAULT 0 CHECK (bytes_hint >= 0),
    PRIMARY KEY (node_id, rel_path)
);

CREATE TABLE IF NOT EXISTS node_seed_entries (
    node_id    TEXT NOT NULL REFERENCES workspaces(node_id) ON DELETE CASCADE,
    rel_path   TEXT NOT NULL,
    origin     TEXT NOT NULL CHECK (origin IN ('host_ignored', 'parent_inherited')),
    entry_kind TEXT NOT NULL CHECK (entry_kind IN ('file', 'symlink', 'dir')),
    size_bytes INTEGER CHECK (size_bytes IS NULL OR size_bytes >= 0),
    mtime_ns   INTEGER NOT NULL,
    mode       INTEGER NOT NULL,
    sha256     TEXT,                                 -- 仅对 <= 1 MiB 常规文件惰性计算
    PRIMARY KEY (node_id, rel_path)
);

-- 不设 node_id 外键：rm 在 NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE 下强制零活跃租约，
-- 避免历史/待回收租约与工作区删除耦合；slot_id 为全局递增租约 ID
CREATE TABLE IF NOT EXISTS build_slot_leases (
    slot_id            INTEGER PRIMARY KEY AUTOINCREMENT,
    holder_pid         INTEGER NOT NULL,
    pid_start_time_ms  INTEGER NOT NULL,
    holder_pgid        INTEGER NOT NULL DEFAULT 0,
    pgid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    node_id            TEXT,
    adapter            TEXT NOT NULL,
    jobs_granted       INTEGER NOT NULL CHECK (jobs_granted > 0),
    mem_budget_mb      INTEGER NOT NULL CHECK (mem_budget_mb >= 0),
    acquired_at_ms     INTEGER NOT NULL,
    heartbeat_at_ms    INTEGER NOT NULL,
    command            TEXT NOT NULL DEFAULT '',
    lease_mode         TEXT NOT NULL DEFAULT 'pooled' CHECK (lease_mode IN ('pooled', 'unpooled'))
);

CREATE INDEX IF NOT EXISTS idx_build_slots_pid
    ON build_slot_leases(holder_pid, pid_start_time_ms);

CREATE INDEX IF NOT EXISTS idx_build_slots_node
    ON build_slot_leases(node_id)
    WHERE node_id IS NOT NULL;

-- 不设 node_id 外键：保证工作区 rm 后 op_journal 审计历史完整保留
CREATE TABLE IF NOT EXISTS op_journal (
    op_id             TEXT PRIMARY KEY,
    repo_id           TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    node_id           TEXT,
    op_type           TEXT NOT NULL CHECK (op_type IN ('init', 'create', 'snap', 'restore', 'export', 'rm', 'gc', 'warm', 'doctor', 'pool')),
    step              TEXT NOT NULL,
    status            TEXT NOT NULL CHECK (status IN ('pending', 'committed', 'aborted', 'needs_doctor')),
    payload_json      TEXT NOT NULL DEFAULT '{}',
    pid               INTEGER NOT NULL,
    pid_start_time_ms INTEGER NOT NULL DEFAULT 0,
    started_at_ms     INTEGER NOT NULL,
    updated_at_ms     INTEGER NOT NULL,
    error_message     TEXT
);

CREATE INDEX IF NOT EXISTS idx_op_journal_status
    ON op_journal(status, updated_at_ms);

CREATE INDEX IF NOT EXISTS idx_op_journal_node
    ON op_journal(node_id, started_at_ms DESC)
    WHERE node_id IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_op_journal_node_pending
    ON op_journal(node_id)
    WHERE status = 'pending' AND node_id IS NOT NULL;

-- 不可变删除审计表（零被引用外键；仅用于 ls --deleted 与 TARGET_NOT_FOUND 提示）
CREATE TABLE IF NOT EXISTS deleted_workspaces (
    node_id                TEXT PRIMARY KEY,
    repo_id                TEXT NOT NULL REFERENCES repos(repo_id) ON DELETE RESTRICT,
    name                   TEXT NOT NULL,
    origin_commit_sha      TEXT,
    origin_kind            TEXT NOT NULL CHECK (origin_kind IN ('host', 'workspace', 'snapshot', 'pin')),
    origin_source_node_id  TEXT,
    origin_source_name     TEXT,
    base_commit_sha        TEXT NOT NULL,             -- 40-hex; 旧 v3 中未冻结 base 即失败删除的节点写 ''
    last_cursor_commit_sha TEXT,
    last_export_ref        TEXT,
    last_export_sha        TEXT,
    born_dirty             INTEGER NOT NULL DEFAULT 0 CHECK (born_dirty IN (0, 1)),
    discarded_unexported   INTEGER NOT NULL DEFAULT 0 CHECK (discarded_unexported IN (0, 1)),
    slot_released          INTEGER,
    created_at_ms          INTEGER NOT NULL,
    deleted_at_ms          INTEGER NOT NULL,
    deleted_by_op_id       TEXT
);

CREATE INDEX IF NOT EXISTS idx_deleted_workspaces_repo_name
    ON deleted_workspaces(repo_id, name, deleted_at_ms DESC);

-- Sentinel compatibility view (Item A.2): prevents legacy v0.3.0 binaries from
-- running `CREATE INDEX ... ON clone_nodes(...)` and silently corrupting v4 DBs.
-- `hasTable("clone_nodes")` strictly filters `type = 'table'`.
CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;
```

### 2.5 原子幂等 `v3 -> v4` 迁移策略

由于 Git ref 重命名无法参与 SQLite 事务回滚，迁移严格分为 **3 个幂等阶段**（且仅在静默状态下执行）：

1. **Pre-flight 静止校验与备份**：
   - 若 `PRAGMA user_version >= 4`，直接幂等校验表结构并返回（不重跑数据回填）。
   - 若 `user_version < 3`，先复用现有 `v0/v1/v2 -> v3` 迁移逻辑升级到 `v3`。
   - 检查无 `op_journal.status IN ('pending', 'needs_doctor')`、无存活 `build_slot_leases`、无 `clone_nodes.state = 'pruning'`；否则中止并返回 `MIGRATION_REQUIRES_QUIESCENT`（exit `3`，提示先用 `v0.3.0 doctor --repair` 收敛）。
   - 对 `state.db` 做原子一致性备份（`VACUUM INTO '<metafs_home>/state.db.v3.bak'` 或持 `store.lock` 后拷贝）。
2. **Git Refs 幂等规范化（迁移前）**：
   - 对每个 `node_id` 的 `refs/metafs/nodes/<id>/pin-<seq>`，通过 Git CAS `update-ref` 创建等价的 `refs/metafs/nodes/<id>/branch/<seq>`（**先建后删**旧 `pin-<seq>`，故中断后可安全重入）。
   - 对 `state = 'pruned'` 且其某个 checkpoint 仍被存活工作区的 `origin_checkpoint_id` 引用、但该 commit 未被该存活工作区自身 `base`/`head`/`branch/*` 覆盖的情况，先创建 `refs/metafs/pins/migrated-<pruned_id>-ckpt-<seq>` 保护该提交，再清理已删除节点的 `refs/metafs/nodes/<pruned_id>/*`。（确保**零可达提交丢失**。）
3. **单事务原子 SQLite 重建（`PRAGMA foreign_keys = OFF` 外包 `BEGIN IMMEDIATE .. COMMIT`）**：
   - 建齐 `workspaces`、`snapshot_cache`、`deleted_workspaces` 及新结构 `build_slot_leases_v4`、`op_journal_v4`。
   - **转换墓碑**：将 `clone_nodes cn WHERE cn.node_kind = 'workspace' AND cn.state = 'pruned'`（左连接 `clone_nodes parent ON parent.node_id = cn.parent_node_id`）插入 `deleted_workspaces`：
     - `base_commit_sha = COALESCE(cn.base_commit_sha, '')`（兼容 `v3` `clone_nodes.base_commit_sha` 可空历史行，例如 `creating -> corrupted -> pruned`）
     - `last_cursor_commit_sha = COALESCE((SELECT git_commit_sha FROM checkpoints WHERE checkpoint_id = cn.active_checkpoint_id), cn.base_commit_sha)`（可空）
     - `origin_commit_sha = COALESCE((SELECT git_commit_sha FROM checkpoints WHERE checkpoint_id = cn.origin_checkpoint_id), cn.host_head_sha, cn.base_commit_sha)`
     - `origin_kind = CASE WHEN parent.node_kind = 'host_root' OR cn.parent_node_id IS NULL THEN 'host' ELSE 'workspace' END`
     - `origin_source_node_id = CASE WHEN parent.node_kind = 'workspace' THEN cn.parent_node_id ELSE NULL END`、`origin_source_name = CASE WHEN parent.node_kind = 'workspace' THEN parent.name ELSE 'host' END`
     - `born_dirty = 0`（若 `metadata_json` 含该键则沿用）、`slot_released = cn.slot`、`created_at_ms = cn.created_at_ms`、`deleted_at_ms = cn.pruned_at_ms`、`deleted_by_op_id = NULL`
   - **转换活动工作区**：将 `clone_nodes cn WHERE cn.node_kind = 'workspace' AND cn.state != 'pruned'`（同样左连接 `parent`）插入 `workspaces`（`pruning` 已在 Pre-flight 拒绝）：
     - `base_commit_sha = COALESCE(cn.base_commit_sha, '')`（兼容从未冻结 `base` 的 `corrupted` 行）
     - `cursor_commit_sha = COALESCE((SELECT git_commit_sha FROM checkpoints WHERE checkpoint_id = cn.active_checkpoint_id), cn.base_commit_sha, '')`
     - `public_base_sha = cn.public_base_sha`（可空 40-hex；确保父节点 `rm` 后仍可完成 `export --onto head` fork 压平）
     - `next_seq = COALESCE((SELECT MAX(seq) + 1 FROM checkpoints WHERE node_id = cn.node_id), 1)`（单调序列起点，绝不复用历史 `seq`）
     - `origin_commit_sha = COALESCE((SELECT git_commit_sha FROM checkpoints WHERE checkpoint_id = cn.origin_checkpoint_id), cn.host_head_sha, cn.base_commit_sha)`
     - `origin_kind` / `origin_source_node_id` / `origin_source_name` / `born_dirty` 同上。
   - **迁移缓存与子表**：迁移 `checkpoints`（仅 `kind IN ('base', 'checkpoint')` 且所属为活动工作区）到 `snapshot_cache`（映射 `'checkpoint' -> 'snap'`，`parent_commit_sha` 由 `parent_checkpoint_id` 关联解析）；迁移活动节点的 `node_policy_map`、`node_seed_entries`；迁移 `build_slot_leases` 与 `op_journal`（映射旧 `op_type`: `'checkpoint' -> 'snap'`, `'rollback' -> 'restore'`, `'commit' -> 'export'`, `'fork' -> 'create'`）。
   - **丢弃旧表与伪行**：`DROP TABLE node_git_refs; DROP TABLE checkpoints; DROP TABLE clone_nodes;`（同步移除全部 `host_root` 伪行与跨节点 FK），重命名 `*_v4` 表、重建索引，创建兼容哨兵视图 `CREATE VIEW IF NOT EXISTS clone_nodes AS SELECT 1 WHERE 0;`（阻断旧版 `v0.3.0` 二进制向 `v4` 库建索引或篡改版本），并设置 `PRAGMA user_version = 4;`。
   - **提交前校验（Pre-`COMMIT`）**：必须在 `COMMIT` **之前**执行 `PRAGMA foreign_key_check;`；若返回任意违例行则立即回滚事务（保留 `user_version = 3` 与原表完整）并中止，同时提示必要时从 `state.db.v3.bak` 恢复。若发现 `user_version > 4`，直接拒绝（`UnsupportedFutureSchema`）；若 `user_version < 4` 且已存在 `workspaces` 表，仅当旧表（`clone_nodes` [仅 `type='table'`]、`checkpoints`、`node_git_refs`）全部为空或不存在时才自愈回 `user_version = 4` + 哨兵视图，否则返回 `MixedSchemaState`（严禁静默清库）。

### 2.6 `sys doctor --rebuild-cache` 重建算法

当 `snapshot_cache` 被清空、损坏或与 Git 失同步时，逐个活动 `Workspace`（各自独立持 `NodeLock(node_id)`）执行：

1. 执行 `git for-each-ref --format='%(refname) %(objectname)' refs/metafs/nodes/<node_id>/` 获取该节点当前存活的 `base`、`head`、`branch/*`、`cursor`、`cursor-next`（`base` 若缺失则标记 `corrupted` 并报警 `MISSING_BASE`；若静止态残留 `cursor-next` 则提示运行 `--repair`）。
2. 从所有**节点自有根**（`head` 及全部 `branch/*`；**不含**外部 `cursor` 与瞬态 `cursor-next`）出发做 BFS/DFS commit 遍历（带 `visited` 集合防重复，严格对应 `MetaFSNodeLifecycleV2.tla:176-182` `WalkToBaseBounded` + `RebuildCacheFromGit`）：
   - **停止规则 1（本节点 `base`）**：若当前 commit SHA 等于 `<base_sha>`，记录为 `seq = 0, kind = 'base'` 并**包含性停止（inclusive stop）**，不再继续遍历其父提交（即使 `<base_sha>` 本身是干净复用的其他节点/宿主提交）。
   - **停止规则 2（非 MetaFS / 宿主提交）**：若当前 commit **不含** `MetaFS-Node` trailer（例如在 `restore <ws> host@<git-rev>` 后继续 `snap` 进入了无关联宿主历史），立即**停止**沿该分支向上遍历——既避免无界扫描整个宿主 Git 历史，也不报 `CACHE_TRAILER_MISMATCH`。
   - **旧版 `v0.3.0` 无标签 `ckpt-N` 保留例外（Item A.3）**：`v0.3.0` 历史提交不携带 `MetaFS-Node` trailer。当调用方显式传入 `legacy_preserve_shas` 白名单（如 `walkOwnedCommitsForRebuildWithLegacy`）时，若某无标签提交命中该白名单则**继续**沿其父链遍历并记录于 `legacy_preserved_shas`，防止链式 `v0.3.0` 提交（如 `ckpt-2 -> ckpt-1 -> base`）在重建时被提前截断；未命中白名单的普通宿主提交仍严格执行停止规则 2。
   - **跳过规则（外部 MetaFS 节点提交）**：若当前 commit 携带合法 `MetaFS-Node` 且 `MetaFS-Node != node_id`（例如合法流程 `n1: base=s1 -> n2: fork s1, snap s2 -> n1: restore n2@s2, snap s3` 中经过 `s2`），**跳过**写入 `n1` 的 `snapshot_cache`（**不**报 `CACHE_TRAILER_MISMATCH`），继续沿其父链向上回溯直到命中 `<base_sha>`、无 `MetaFS-Node` 提交或 `visited`。
   - **归属校验（`MetaFS-Node == node_id`）**：仅对宣称归属当前节点的提交严格校验 `MetaFS-Seq`（合法正整数 `>= 1`）与 `MetaFS-Kind == 'snap'`；若缺失/畸形则发出诊断告警 `CACHE_TRAILER_MISMATCH` 且不伪造虚假 `seq`；若同一 `seq` 出现两个不同 SHA，报错 `DUPLICATE_SEQ_CONFLICT` 交由人工介入（不静默覆盖）。
   - *与 TLA+ 对齐注*：模型中 `RebuildCacheFromGit(n)` 取 `{c \in walked : gitCommitLive[c] /\ gitCommitNode[c] = n}`，等价地过滤掉外来 `MetaFS-Node` 与 `NoSnap` 锚点，并以 `Cardinality(Snaps)` 界定有界深度。
3. 可选通过 `git diff-tree -r --name-only` 估算 `files_changed`（与 `parent_commit_sha` 对比），读取 commit author timestamp 作为 `created_at_ms`，读取 `MetaFS-Born-Dirty: true` 置 `born_dirty = 1`。
4. 在单个 `BEGIN IMMEDIATE` 事务中执行：
   `DELETE FROM snapshot_cache WHERE node_id = ?;` -> 批量插入重建结果 -> 仅上调（绝不回退）单调计数器 `UPDATE workspaces SET next_seq = MAX(next_seq, COALESCE((SELECT MAX(seq) + 1 FROM snapshot_cache WHERE node_id = ?), 1)) WHERE node_id = ?;` -> 校验 `workspaces.base_commit_sha == base_ref_sha`（不一致则报告而不静默篡改），提交事务。

---

## 3. 实时树与不可变快照寻址文法（Addressing Grammar）

### 3.1 精确 EBNF

```text
tree     := host | <ws> | id:<node_id> | path:<dir>
snapshot := <tree>@<sel> | pin:<name> | <sha>
sel      := base | cursor | tip | ckpt-N | <git-rev>     # <git-rev> ONLY valid on host
range    := <a>..<b>                                     # arbitrary tree or snapshot endpoints
```

> 说明：`ckpt-N` 中 `N` 为无前导零或纯十进制非负整数（`ckpt-0` 等价于 `base`）；`<sha>` 为 7..40 位小写十六进制 Git commit SHA 前缀或完整 40-hex。

### 3.2 词法校验与消歧规则

- **工作区名 `INVALID_NAME`（exit `2`）**：创建或校验 `<ws>` 名称时，必须满足 `1 <= len <= 128`，**严禁**：
  - 保留字：`host`、`none`、`.`、`..`
  - 禁止字符：`@`、`..`（连续双点）、`:`、`/`、`\`、任意 ASCII 空白（空格/制表符/换行）、控制字符（`< 0x20`）、NUL（`\0`）
  - 40 位全小写十六进制字符串（`^[0-9a-f]{40}$`，防止与完整 commit SHA 永久冲突）
- **`pin` 名称校验**：必须通过 `git check-ref-format refs/metafs/pins/<name>`，且禁止包含 `..`、空白、`@`、`:`、`\`、`NUL`。
- **目标解析优先级（精确顺序）**：
  - 显式前缀优先处理：`id:`（查活动 `workspaces.node_id`；未命中则查 `deleted_workspaces` 提示）、`path:`（规范化目录匹配宿主或活动 `work_path`）、`pin:`（仅查 `refs/metafs/pins/<name>`，否则 `PIN_NOT_FOUND`）。
  - 裸标识（无前缀）严格按以下顺序消歧（Item B.9）：
    1. 字面量 `host` -> 宿主工作树（`host_root_path` / `git_dir_path`）；
    2. 活动 `<ws>` -> `workspaces(repo_id, name)`（在 `7..39` 位短 hex 前缀与活动工作区名重合时优先命中活动 `<ws>`；注意底层纯解析器 `core.parseTarget` 会把 `7..40` 位小写 hex 返回为 `.snapshot { .sha = raw }`，故调用方须先查 `getWorkspaceByName`）；
    3. 唯一 `7..40` 位小写十六进制 SHA -> `git rev-parse --verify --quiet <raw>^{commit}`（必须唯一匹配 commit；多义报 `AMBIGUOUS_SHA`）；
    4. 仍未命中 -> 查 `deleted_workspaces(repo_id, name)`，若存在则在 `error.hint` 附带 `node_id`、删除时间、`origin_commit_sha` 与 `last_cursor_commit_sha`，返回 `TARGET_NOT_FOUND`（exit `3`）。
  - *注*：由于 40-hex 已被 `INVALID_NAME` 禁止，满 40 位 SHA 永远不会与活动工作区名冲突。

### 3.3 选择器 `<sel>` 语义

| 选择器 | 适用 `<tree>` | 物理映射 | 失败行为 |
| --- | --- | --- | --- |
| `base` | `<ws>` / `id:<id>`（`host@base` 非法） | `refs/metafs/nodes/<id>/base`（`seq = 0`） | 缺失报 `MISSING_BASE` |
| `cursor` | `<ws>` / `id:<id>` | `workspaces.cursor_commit_sha`（外部快照时同步有 `cursor` ref） | 非法树报 `INVALID_SELECTOR` |
| `tip` | `<ws>` / `id:<id>` | 若 `refs/metafs/nodes/<id>/head` 存在则取之，否则退回 `base`（新创建尚无 `snap` 的工作区其最新快照即 `seq=0`） | `host@tip` 报 `INVALID_SELECTOR`（请用 `host@HEAD`） |
| `ckpt-N` | `<ws>` / `id:<id>` | `ckpt-0` 取 `base`；`N >= 1` 查 `snapshot_cache(node_id, N)` 并经 `git cat-file -e` 核验（缓存缺失提示 `sys doctor --rebuild-cache`） | 未找到报 `SNAPSHOT_NOT_FOUND` |
| `<git-rev>` | **仅 `host`** | `git rev-parse --verify <rev>^{commit}`（支持 `HEAD`、`main`、`v1.0`、`HEAD~2` 等） | 在 `<ws>` 上使用报 `INVALID_SELECTOR`（exit `2`） |

### 3.4 `create` 的两条正交路径

#### 路径 A：`create <name> --from <tree>`（默认 `--from host`）
克隆实时工作树的状态与种子：
1. **源为活动 `<ws>`（或 `id:<id>`）**：
   - 在 `NodeLock(src)` 下检查源工作区是否有未快照改动（tracked 修改/暂存/未追踪非忽略文件）：
     - 若干净：直接以 `src.cursor_commit_sha` 作为新工作区的 `base_commit_sha` 与 `origin_commit_sha`（零多余 commit）。
     - 若脏且**未**传 `--no-snap-source`：自动执行一次源节点 `snap`（遵循偏离 `branch/<seq>` 协议，写 `op_journal(pending, 'snap')`），并在返回结果的 `effects.snapshots_created`、`effects.refs_written` 中**显式记录**该自动快照！
     - 若脏且传了 `--no-snap-source`：拒绝，返回 `SOURCE_DIRTY`（exit `3`）。
2. **源为 `host`**：
   - 若宿主工作树/index 脏且传了 `--no-snap-source`：拒绝，返回 `SOURCE_DIRTY`（exit `3`）。
   - 若宿主干净：复用 `host` `HEAD` SHA（`unborn` 仓库返回 `NO_HOST_HEAD`）。
   - 若宿主脏且允许快照：走带守卫的 Method B / Method A 生成脏 `B0` commit（`MetaFS-Kind: base`, `MetaFS-Seq: 0`, `MetaFS-Origin: <host_head_sha>`）。
3. **源为 `path:<dir>`**：
   - 若 `<dir>` 不存在或非目录：返回 `INVALID_PATH`（exit `2`）。
   - 规范化 `<dir>` 后：若精确匹配当前仓库 `repos.host_root_path` 则等价于 `host`；若精确匹配某个活动 `workspaces.work_path` 则等价于对应 `<ws>`；**未注册目录（含任意外部目录或已删工作区路径）直接拒绝**，返回 `TARGET_NOT_FOUND`（exit `3`，提示 `create --from path:<dir>` 仅接受已注册宿主路径或活动工作区路径，不隐式导入任意目录）。
4. **路径 A `--seeds` 矩阵（Item B.7）**：`--from host` 未传 `--seeds` 时默认 `--seeds host`；`--from <ws>` / `id:<id>` 未传 `--seeds` 时默认 `--seeds <ws>`；二者均允许显式覆盖为 `--seeds <tree>` 或 `--seeds none`（跳过种子克隆，`node_seed_entries` 为空；若显式指定的种子源工作区已删除则报 `SEED_SOURCE_DELETED`）。
5. **克隆窗口并发变更检测（Born-Dirty 诚实化）**：
   - 在克隆前后对比源目录快速指纹/stat 与 Git status（有界非原子读窗口，诚实承认无 OS 级实时快照）：
     - 若检测到克隆期间源文件被并发修改：
       - 默认：照常完成创建，但将新工作区 `workspaces.born_dirty = 1`、响应 `data.born_dirty = true`、在 `effects.degradations` 追加 `"BORN_DIRTY"` 记录（若新建了脏 `B0` 则附带 trailer `MetaFS-Born-Dirty: true`）。
       - 若用户传了 `--require-clean`：中止并清理临时目录，返回 `BORN_DIRTY`（exit `3`）。

#### 路径 B：`create <name> --from <snapshot>`
从不可变 Git commit 确定性检出工作树，**严禁任何静默种子回退**：
- **Seed 来源解析规则（显式合同）**：

| `<snapshot>` 形态 | 未传 `--seeds` 时的默认行为 | 若默认/指定种子源已删除或缺失 |
| --- | --- | --- |
| `<ws>@<sel>` / `id:<id>@<sel>` | 默认 `--seeds <ws>` | **拒绝**：`SEED_SOURCE_DELETED`（exit `3`），提示改用 `--seeds <tree>\|none` |
| `host@<git-rev>` | 默认 `--seeds host` | — |
| `pin:<name>` | **无默认，强制必传 `--seeds <tree>\|none`** | 缺失 `--seeds` 直接拒绝：`SEEDS_FLAG_REQUIRED`（exit `2`） |
| `<sha>` | **无默认，强制必传 `--seeds <tree>\|none`** | 缺失 `--seeds` 直接拒绝：`SEEDS_FLAG_REQUIRED`（exit `2`） |

- `--seeds none` 表示跳过种子克隆，`node_seed_entries` 为空集。
- `base_commit_sha = cursor_commit_sha = origin_commit_sha = <snapshot_sha>`；直接写 `refs/metafs/nodes/<new_id>/base -> <snapshot_sha>`（无需新建 commit）。

### 3.5 `diff <range>` 四象限与零副作用保证

支持全部 4 种端点组合，且**严禁修改任何工作区的外置 `index` 或宿主 `.git/index`**（读取脏 `<tree>` 时一律使用 `createTempIndexCopy` 或只读 `index_fast` 快路径，读毕销毁临时 index）：

| 象限 | 示例 | 语义 |
| --- | --- | --- |
| `snap..snap` | `diff ws-a@base..ws-a@ckpt-2`、`diff pin:v1..host@main` | 纯 `git diff-tree` / `git diff <shaA> <shaB>` |
| `snap..tree` | `diff ws-a@base..ws-a`、`diff host@main..ws-b` | 左端不可变 commit vs 右端实时工作树（含未追踪非忽略文件） |
| `tree..snap` | `diff ws-a..ws-a@tip`、`diff ws-a..host@HEAD` | 左端实时工作树 vs 右端不可变 commit |
| `tree..tree` | `diff host..ws-a`、`diff ws-a..ws-b` | 两个实时工作树的 Versioned 差异对比（两侧临时 tree SHA 比较，零写入持久化 refs） |

- **简写等价**：裸 `metafs diff <ws>` ≡ `metafs diff <ws>@base..<ws>`。

---

## 4. 正交 `CLI v2` 命令集与 `v1 -> v2` 迁移矩阵

### 4.1 24 个正交命令（8 + 7 + 3 + 6）

#### A. 8 个变更原语（Mutating Primitives）

| 命令签名 | 核心语义与关键参数 |
| --- | --- |
| `create <name> [--from <tree\|snapshot>] [--seeds <tree\|none>] [--no-snap-source] [--require-clean] [--copy-build-cache] [--config <path>] [--exclude <pat>] [--allow-cross-fs-copy]` | 从实时树或不可变快照创建工作区（默认 `--from host`）；`--copy-build-cache` 复制 Ephemeral 构建目录（§1.2） |
| `snap <ws> -m <msg>` | 将当前 `<ws>` 的 Versioned 变动（含未追踪非忽略）固化为不可变 `Snapshot`，单调递增 `seq`，推进 `head`（偏离时先写 `branch/<old_seq>`） |
| `restore <ws> <snapshot> [--discard-changes \| --snap-first] [--clean-build] [--clean-ignored]` | 将 `<ws>` 的 Versioned 面恢复至 `<snapshot>`（默认保留 Seed/Local-Ignored/Ephemeral；`--clean-build` 清 Ephemeral，`--clean-ignored` 清克隆后新增 Local-Ignored），更新 `cursor` 与 `build_generation` |
| `export <ws\|snapshot> --branch <name> -m <msg> [--onto head\|base] [--overwrite-ref] [--allow-branch-namespace]` | 无工作树原子 CAS 导出实时 `<ws>` 或不可变 `<snapshot>` 的 Versioned 树至宿主分支；默认仅限 `refs/heads/metafs/*` 且 fast-forward；遵守宿主零绕过保护。导出 `<ws>` 时使用 `public_base_sha`/`base_commit_sha` 压平并更新 `last_export_*`；导出不可变 `<snapshot>` 时零工作树变更、零 `NodeLock`：裸 `<sha>` 与 `pin:<name>` 在 `op_journal` 与 JSON 响应中 `node_id = NULL`（`<ws>@<sel>` 保留源 `node_id`），默认 `--onto head` 以当前宿主 `HEAD` 为父提交，`--onto base` 以 `<snapshot>` 自身 SHA 作为基线父提交（Item B.10） |
| `rm <ws> [--discard-unexported]` | O(1) 单锁删除工作区（物理目录 + 私有 refs + 写 `deleted_workspaces` + 删 `workspaces` 行释放 `name`/`slot`） |
| `pin <snapshot> <name> [--overwrite-ref]` | 零 `NodeLock` 原子 CAS 创建/覆写 `refs/metafs/pins/<name>` |
| `unpin <name>` | 零 `NodeLock` 原子 CAS 删除 `refs/metafs/pins/<name>` |
| `exec <ws> [--jobs N] [--no-slot] [--strict-cache] [--slot-wait-timeout S] [--git-shim=readonly\|off] -- <cmd...>` | 在 `<ws>` 注入适配器和 `Binding` 环境并受 `Lease` 守卫执行子命令；非 `--dry-run` 透传子进程 stdout/stderr 与 exit code (`0–255`) |

#### B. 7 个只读观测（Read-Only Observations）

| 命令签名 | 核心语义 |
| --- | --- |
| `ls [--deleted]` | 列出当前仓库所有活动工作区；`--deleted` 追加/切换查询 `deleted_workspaces` 不可变审计记录 |
| `show <ws \| snapshot>` | 展示单个活动工作区完整元信息（含 `Binding` 与实时端口 `probe`），或单个 `Snapshot` commit/trailers/所属 roots |
| `diff <range> [--stat]` | 四象限零副作用差异比较；裸 `diff <ws>` ≡ `diff <ws>@base..<ws>` |
| `refs [--node <ws>] [--pins]` | 直接枚举 Git `refs/metafs/*`（`nodes/<id>/{base,head,branch/*,cursor,cursor-next}` 与 `pins/*`；瞬态 `cursor-next` 仅在外部恢复进行中或崩溃残留时出现） |
| `leases` | 全局只读查看 `build_slot_leases`（不创建目录/DB，不触发迁移） |
| `ops [--all] [--node <ws>]` | 查看 `op_journal`；默认展示 `pending` / `needs_doctor`，`--all` 含 `committed`/`aborted` 历史 |
| `env <ws> [--format dotenv\|sh\|json] [--jobs N] [--strict-cache] [--git-shim=readonly\|off]` | 输出适配器 + `Binding`（+ 可选只读 git shim）环境变量 |

#### C. 3 个便捷语法糖（Isomorphic `effects` — 与展开后原语序列严格同构）

| 语法糖 | 严格等价展开 | 说明 |
| --- | --- | --- |
| `fork <a> <b> [flags]` | `create <b> --from <a> [flags]` | `effects` 完全一致；仅拒绝旧 `--at` 参数（见 §4.2） |
| `try <ws> [-m <msg>] [exec-flags] -- <cmd...>` | `snap <ws> -m <msg>` -> `exec <ws> [exec-flags] -- <cmd...>` -> 若非零退出或收到 `SIGINT`/`SIGTERM`（**严格等待子 PGID 完全退出且 `Lease` 释放后**）自动执行 `restore <ws> <pre_snap> --discard-changes` | **仅非交互批处理**（不透传交互式 TTY）。默认 `-m "try: <cmd0>"`；失败或 `SIGINT`/`SIGTERM` 中断后返回子进程退出码/信号码，并在 `effects` 显式列出 `pre_snap` 与 auto-`restore` 副作用；**`SIGKILL` 无法捕获与自动回滚**，输出提示携带 `<pre_snap>` 供手动 `restore` |
| `status <ws>` | `show <ws>` + `diff <ws>@base..<ws> --stat` | 合并输出活动工作区状态与相对 `base` 的统计摘要 |

#### D. 6 个 `sys` 运维面（Ops Plane）

| 命令签名 | 核心语义 |
| --- | --- |
| `sys init [--ws-root <path>] [--adapters csv] [--exclude pat] [--allow-cross-fs-copy]` | 初始化仓库注册表 `repos` 与探测 CoW 能力 |
| `sys doctor [--repair] [--rebuild-cache]` | 诊断并可选修复死锁/孤儿 ops、中断的 `deleting`/`creating` 节点、丢失的 Spotlight 标记，以及从 Git 重建 `snapshot_cache` |
| `sys gc [--purge-warm-cache]` | 纯卫生清理（孤儿 `.work.tmp.*`、无用锁文件、过期 `committed`/`aborted` `op_journal`、冷预热底座）；零正确性职责 |
| `sys pool init [--size <N><M\|G\|T>] [--fs btrfs\|xfs] [--path <dir>]` | Linux loopback CoW 池创建（非 Linux exit `2`, `POOL_LINUX_ONLY`） |
| `sys warm <ws> [--profile dev\|release] [--target triple] [--features csv] [--offline] [--jobs N] [--no-slot]` | 预热 Rust 依赖 `target/` 底座 |
| `sys lease revoke <slot_id> --ack-unsafe` | 强制吊销 `indeterminate` 租约（缺 `--ack-unsafe` 硬拒 exit `2`, `ACK_UNSAFE_REQUIRED`） |

### 4.2 `v1 -> v2` 硬切移除矩阵（零别名、零 `DEPRECATED` shim）

`v1.0.0` 直接硬切至 `CLI v2`：**不保留任何 `v1` 兼容别名，不提供 `DEPRECATED` shim，不引入 `METAFS_DISABLE_V1_ALIASES`**。所有已移除的 `v1` 命令与参数一律立即硬报错 **exit `2`**，并在 `error.hint` 中给出精确的 `v2` 替代命令。

| `v1` 命令 / 参数 | 处理策略（硬切） | 错误码（exit `2`） | 精确 `v2` 替代提示（`error.hint`） |
| --- | --- | --- | --- |
| `list` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs ls [--deleted]'` |
| `checkpoint` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs snap <ws> -m <msg>'` |
| `commit` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs export <ws\|snapshot> --branch <name> -m <msg> [--onto head\|base]'` |
| `init` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys init [--ws-root <path>] [--adapters csv] [--exclude pat] [--allow-cross-fs-copy]'` |
| `doctor` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys doctor [--repair] [--rebuild-cache]'` |
| `gc` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys gc [--purge-warm-cache]'` |
| `warm` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys warm <ws> [flags]'` |
| `pool` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys pool init [--size <N><M\|G\|T>] [--fs btrfs\|xfs] [--path <dir>]'` |
| `rollback` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs restore <ws> <snapshot> [--discard-changes\|--snap-first] [--clean-build] [--clean-ignored]'` |
| `tree` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs ls [--deleted]' or 'metafs refs'` |
| `--force`（任意命令） | 立即移除 | `FORCE_FLAG_REMOVED` | `use '--overwrite-ref' (export/pin) or '--discard-unexported' (rm)` |
| `fork --at <sel>` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs create <child> --from <parent>@<sel> [--seeds <tree>\|none]'` |
| `diff <ws> --against <sel>` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs diff <ws>@<sel>..<ws>'` |
| `gc --purge-tombstones` | 立即移除 | `CLI_V1_REMOVED` | `tombstones were removed in v2; use 'metafs rm' and 'metafs sys gc [--purge-warm-cache]'` |
| `doctor --revoke-lease <id>` | 立即移除 | `CLI_V1_REMOVED` | `use 'metafs sys lease revoke <slot_id> --ack-unsafe'` |

---

## 5. 显式护栏、命名豁免、`JSON_SCHEMA_V2` 与全局锁序

### 5.1 6 个命名豁免 + `--ack-unsafe`

彻底禁止笼统的 `--force`。每一项放宽都必须由调用方**精确声明它所承担的风险**：

| 豁免标志 | 适用命令 | 放宽的精确风险 | 互斥 / 约束 |
| --- | --- | --- | --- |
| `--discard-changes` | `restore` | 丢弃当前 `work/` 内所有未快照的 tracked 改动、暂存改动与未追踪非忽略文件 | 与 `--snap-first` 互斥（同传报 `MUTUALLY_EXCLUSIVE_FLAGS`, exit `2`） |
| `--snap-first` | `restore` | 在恢复前自动执行一次 `snap` 固化当前脏改动，随后切至目标快照 | 与 `--discard-changes` 互斥；副作用显式写入 `effects` |
| `--discard-unexported` | `rm` | 删除尚未导出（`export_fresh == false`）的 `Workspace` 改动 | 仅在 `rm` 有效；审计列 `deleted_workspaces.discarded_unexported = 1` |
| `--overwrite-ref` | `export`, `pin` | 允许非 fast-forward 强推分支或覆写已存在的 `refs/metafs/pins/<name>`（仍经原子 CAS 防并发踩踏） | 在 `export` 上**仍受**宿主保护零绕过红线约束 |
| `--allow-branch-namespace` | `export` | 允许导出到 `refs/heads/metafs/*` 之外的分支名 | **仍受**宿主保护零绕过红线约束 |
| `--allow-cross-fs-copy` | `sys init`, `create` | 当检测到 `EXDEV` 跨文件系统时允许退化为慢速完整拷贝 | 写入 `effects.degradations` |
| `--ack-unsafe` | **仅 `sys lease revoke`** | 确认操作员已人工核实 `indeterminate` 租约对应 PID/PGID 均已死亡，显式承接误杀活构建的风险 | 缺少则 `ACK_UNSAFE_REQUIRED`（exit `2`）；用于其他命令报 usage 错误 |

### 5.2 `restore` 脏工作树拒绝与零绕过不变量

- **`restore` 脏检查**：若 `work/` 相对 `cursor_commit_sha` 存在任意未提交 tracked 修改、外置 index 差异或未追踪非忽略文件，且未指定 `--discard-changes` 或 `--snap-first`，**硬拒绝**：`DIRTY_WORKTREE`（exit `3`）。（Seed / Local-Ignored / Ephemeral 不触发脏检查。）
- **零绕过不变量（Zero-Bypass Invariants — 任何 flag 都不可绕过）**：
  1. **活跃/不确定 `Lease` 护栏**：只要 `build_slot_leases` 存在持有目标 `node_id` 且 `classifyLeaseLiveness ∈ { alive, indeterminate }` 的记录，拒绝 `rm` / `restore`（`ACTIVE_LEASE`，exit `3`）。（`v0.3.0` 原错误码 `ACTIVE_BUILD_LEASE` 在 `v2` 规范化为 `ACTIVE_LEASE`。）
  2. **未关闭 `Op` 护栏**：只要 `op_journal` 存在目标 `node_id` 且 `status ∈ { pending, needs_doctor }` 的记录（PID 确认存活或待人工修复），拒绝一切变更与启动 `exec`/`warm`（`NODE_BUSY`，exit `3`）。
  3. **宿主 Git 保护护栏**：无论是否传入 `--overwrite-ref` 或 `--allow-branch-namespace`，`export` **永远拒绝**覆写：
     - 主仓或任意 linked `git worktree`（含相对/绝对 `gitdir:`）当前检出的分支（`CHECKED_OUT_BRANCH_CONFLICT` / `CANNOT_OVERWRITE_HOST_HEAD`, exit `4`）；
     - 处于 `rebase-merge/head-name`、`rebase-apply/head-name`、`BISECT_START`、`MERGE_HEAD`、`CHERRY_PICK_HEAD`、`REVERT_HEAD` 活跃状态的宿主分支（`CANNOT_OVERWRITE_HOST_HEAD`, exit `4`）；
     - 符号引用目标（`SYMBOLIC_REF_FORBIDDEN`, exit `4`）。
     - 且在 `git update-ref --no-deref` 原子 CAS 前必须复核一次保护条件以封闭 TOCTOU 窗口。

#### 5.2.1 `RestoreExternal` 6 步崩溃安全协议与 `cursor-next` 暂存根（TLC 捕获修复）

在 Stage 1 形式化建模中，TLC 在 `MetaFSNodeLifecycleV2.tla` 直接捕获了两处真实并发缺陷（详参 §6.1）：
1. **预检 TOCTOU（`ReachableDagClosed`）**：若仅在 `restore` 开始阶段检查目标快照 `B` 可达，而不立刻写入保护根，并发的 `rm <src>` + `git gc --prune=now` 可在 `cursor` 写入前回收 `B` 的祖先对象。
2. **单 `cursor` 覆盖窗口（`LiveWorkspaceCursorReachable`）**：当工作区 `cursor` 正在保护外部快照 `A` 时，若直接将单一 `cursor` ref 覆写为 `B`，在 SQLite `cursor_commit_sha` 尚未提交前若 `A` 的原创建节点被删且 GC 运行，`A` 将瞬间失去保护根。

为此，`restore <ws> <external_snapshot_B>`（即 `B` 不被 `<ws>` 自有 `base`/`head`/`branch/*` 覆盖）冻结为以下 **6 步协议**（在 `NodeLock(<ws>) -> BuildSlotsLock -> BEGIN IMMEDIATE` 校验无活跃 `Lease` 后，持 `NodeLock(<ws>)` 执行）：

1. **原子复核并写暂存根 `cursor-next -> B`**（若当前无既有 `cursor` ref，则直接 CAS `zero_sha -> B` 写 `cursor`；若已有 `cursor -> A`，则**保持 `cursor -> A` 不动**，写 `refs/metafs/nodes/<node_id>/cursor-next -> B`）。**必须**在发布 `cursor`/`cursor-next` 的同一受检临界点重新核验 `B` 可达且对象闭包完整（不依赖早期预检）；失败则中止（`OBJECT_PRUNED` / `SNAPSHOT_NOT_FOUND`）。
2. **检出 `B`**：差异恢复 `work/` 的 Versioned 面（保留 Seed / Local-Ignored；`--clean-build` 清 Ephemeral），更新外置 `index`、刷新 `mtime=now`。
3. **提交 SQLite**：单事务更新 `workspaces.cursor_commit_sha = B`、`build_generation += 1`（并将 `op_journal.step` 推进为 `'cursor_committed'`）。
4. **CAS 提升 `cursor`**：执行 `git update-ref refs/metafs/nodes/<node_id>/cursor B A`（`A` 为旧 `cursor` SHA；首次无 `cursor` 时已于第 1 步写入）。
5. **CAS 删除 `cursor-next`**：执行 `git update-ref -d refs/metafs/nodes/<node_id>/cursor-next B`。
6. **结束操作**：更新 `op_journal.status = 'committed'`。

- **中止与 `sys doctor --repair` 幂等恢复**：
  - 崩溃/中止在**步骤 3 之前**：`workspaces.cursor_commit_sha` 仍为 `A`（始终受既有 `cursor -> A` 保护）；`sys doctor --repair` CAS 删除孤儿 `cursor-next` 并将 op 置为 `aborted`。
  - 崩溃在**步骤 3 之后**：`workspaces.cursor_commit_sha` 已为 `B`（始终受 `cursor-next -> B` 或已提升的 `cursor -> B` 保护）；`sys doctor --repair` 幂等补完步骤 4–6。
  - 若某节点因后续 `snap` 或内部 `restore` 使 `cursor` 已重新被 `base`/`head`/`branch/*` 覆盖，则安全删除多余的 `cursor` 与 `cursor-next`。
  - `rm <ws>` 在 `NodeLock(<ws>)` 下 O(1) 删除 `refs/metafs/nodes/<node_id>/*`，一并清除 `cursor` 与 `cursor-next`。
- **诚实 Git 边界**：Git 对象库本身不提供跨进程的 `rm + git gc` 全局锁；在步骤 1 `git update-ref` 与外部操作员**手工**并发执行 `git gc --prune=now` 的极窄窗口内，仍存在 OS/Git 层物理竞态风险。跨工作区恢复未 `pin` 的外部快照前，推荐先执行 `metafs pin <snapshot> <name>` 永久钉住根。

### 5.3 `JSON_SCHEMA_V2` 信封、`effects` 契约与示例

`schema_version` 冻结为 `2`。所有 `--json` 命令向 `stdout` 输出**恰好一行** JSON 对象（非 `--dry-run` `exec` 例外，直通子进程流与退出码）。

#### 成功信封（Success Envelope）
```json
{
  "ok": true,
  "schema_version": 2,
  "command": "<canonical_v2_command>",
  "op_id": "<op_... | null>",
  "dry_run": false,
  "data": { "...": "..." },
  "effects": {
    "snapshots_created": [],
    "refs_written": [],
    "refs_deleted": [],
    "workspaces_mutated": [],
    "facets_touched": [],
    "runtime_paths": [],
    "degradations": []
  },
  "warnings": []
}
```

#### 错误信封（Error Envelope）
```json
{
  "ok": false,
  "schema_version": 2,
  "command": "<canonical_v2_command>",
  "op_id": "<op_... | null>",
  "dry_run": false,
  "error": {
    "code": "<UPPER_SNAKE_CODE>",
    "message": "<human-readable detail>",
    "retryable": false,
    "hint": "<actionable hint or empty string>"
  },
  "effects": null,
  "warnings": []
}
```

> **规则约束**：
> - **变更命令（`dry_run: false`）**：`op_id` 为持久化 `op_journal.op_id`；`effects` 必为完整对象。**唯一例外**：`pin` 与 `unpin` 为纯 Git 原子 CAS 操作（零 `NodeLock`、零 SQLite `op_journal` 写入，与 TLA+ 及 §5.5 严格一致），其 `op_id` 固定为 `null`，`effects.refs_written` / `effects.refs_deleted` 仍完整输出。
> - **`--dry-run` 变更命令**：`op_id: null`、`dry_run: true`，**`effects` 结构与真实执行完全一致**，填入预计会产生的所有快照、refs、工作区变更、接触的文件面与降级告警。
> - **只读命令**：`op_id: null`、`dry_run: false`、`effects: null`。
> - **`effects` 字段类型**：
>   - `snapshots_created`: `Array<{ sha: string, node_id: string, seq: integer, kind: "base"|"snap", reason: "explicit"|"auto_snap_source"|"snap_first"|"try_pre_snap"|"dirty_host_base" }>`
>   - `refs_written`: `Array<{ ref: string, old_sha: string|null, new_sha: string }>`
>   - `refs_deleted`: `Array<{ ref: string, old_sha: string }>`
>   - `workspaces_mutated`: `Array<{ node_id: string, name: string, action: "created"|"snapped"|"restored"|"exported"|"deleted"|"state_changed" }>`
>   - `facets_touched`: `Array<"versioned"|"seed"|"local_ignored"|"ephemeral"|"runtime"|"binding_files"|"git_refs">`
>   - `runtime_paths`: `Array<string>`（受影响的 `work/`、`ephemeral/`、`runtime/`、`index`、`ro-gitdir/` 绝对路径；当 `create`/`snap`/`restore` 刷新 `ro-gitdir/` 时必列，降级未写入时记入 `degradations`）
>   - `degradations`: `Array<{ code: string, message: string }>`（如 `BORN_DIRTY`、`COPY_FALLBACK`、`RO_GITDIR_STALE`、`RO_GITDIR_UNAVAILABLE`）
> - **Dispatcher Fallback**：除真实 `exec` 外，任何非零退出且未写出 JSON 的 `--json` 命令由分发器兜底输出 `code: "INTERNAL_ERROR"` 的 `schema_version: 2` 错误信封。

#### 具体 JSON 示例

**(1) 变更示例：`metafs create child --from parent --json`（`parent` 有脏改动，触发自动 `snap` 且发生克隆窗口并发写）**
```json
{"ok":true,"schema_version":2,"command":"create","op_id":"op_8f1a2b3c4d5e6f70","dry_run":false,"data":{"node_id":"ws_0123456789abcdef","name":"child","state":"ready","backend_used":"clonefile","work_path":"/home/u/.metafs/repos/ab12/nodes/ws_0123456789abcdef/work","base_commit_sha":"1111111111111111111111111111111111111111","cursor_commit_sha":"1111111111111111111111111111111111111111","origin_commit_sha":"1111111111111111111111111111111111111111","origin_kind":"workspace","origin_source_node_id":"ws_fedcba9876543210","origin_source_name":"parent","born_dirty":true,"seed_files_count":14,"bindings":{"slot":1,"namespace":"ws_1","port_base":20016,"runtime_dir":"/home/u/.metafs/repos/ab12/runtime/ws_0123456789abcdef"}},"effects":{"snapshots_created":[{"sha":"1111111111111111111111111111111111111111","node_id":"ws_fedcba9876543210","seq":3,"kind":"snap","reason":"auto_snap_source"}],"refs_written":[{"ref":"refs/metafs/nodes/ws_fedcba9876543210/head","old_sha":"0000000000000000000000000000000000000002","new_sha":"1111111111111111111111111111111111111111"},{"ref":"refs/metafs/nodes/ws_0123456789abcdef/base","old_sha":null,"new_sha":"1111111111111111111111111111111111111111"}],"refs_deleted":[],"workspaces_mutated":[{"node_id":"ws_fedcba9876543210","name":"parent","action":"snapped"},{"node_id":"ws_0123456789abcdef","name":"child","action":"created"}],"facets_touched":["versioned","seed","local_ignored","runtime","binding_files","git_refs"],"runtime_paths":["/home/u/.metafs/repos/ab12/nodes/ws_0123456789abcdef/work","/home/u/.metafs/repos/ab12/nodes/ws_0123456789abcdef/index","/home/u/.metafs/repos/ab12/nodes/ws_0123456789abcdef/ro-gitdir","/home/u/.metafs/repos/ab12/runtime/ws_0123456789abcdef"],"degradations":[{"code":"BORN_DIRTY","message":"source workspace mutated during clone window"}]},"warnings":[]}
```

**(2) Dry-run 示例：`metafs restore ws-a pin:saved --dry-run --json`**
```json
{"ok":true,"schema_version":2,"command":"restore","op_id":null,"dry_run":true,"data":{"node_id":"ws_fedcba9876543210","target_commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","external_snapshot":true,"build_generation_next":2},"effects":{"snapshots_created":[],"refs_written":[{"ref":"refs/metafs/nodes/ws_fedcba9876543210/cursor","old_sha":null,"new_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"refs_deleted":[],"workspaces_mutated":[{"node_id":"ws_fedcba9876543210","name":"ws-a","action":"restored"}],"facets_touched":["versioned","git_refs"],"runtime_paths":["/home/u/.metafs/repos/ab12/nodes/ws_fedcba9876543210/work","/home/u/.metafs/repos/ab12/nodes/ws_fedcba9876543210/index","/home/u/.metafs/repos/ab12/nodes/ws_fedcba9876543210/ro-gitdir"],"degradations":[]},"warnings":[]}
```

**(3) 只读示例：`metafs ls --json`**
```json
{"ok":true,"schema_version":2,"command":"ls","op_id":null,"dry_run":false,"data":{"repo_id":"ab12cd34ef567890","workspaces":[{"node_id":"ws_fedcba9876543210","name":"ws-a","state":"ready","slot":0,"base_commit_sha":"0000000000000000000000000000000000000001","cursor_commit_sha":"1111111111111111111111111111111111111111","export_fresh":false,"born_dirty":false}]},"effects":null,"warnings":[]}
```

**(4) 错误示例：`metafs create tmp --from pin:saved --json`**
```json
{"ok":false,"schema_version":2,"command":"create","op_id":null,"dry_run":false,"error":{"code":"SEEDS_FLAG_REQUIRED","message":"creating from pin: or raw SHA requires explicit --seeds <tree>|none","retryable":false,"hint":"re-run with --seeds host, --seeds <ws>, or --seeds none"},"effects":null,"warnings":[]}
```

### 5.4 完整错误码与退出码表

| Exit Code | 类别 | 代表错误码（`v2` 完整集） |
| --- | --- | --- |
| `0` | `ok` | 成功（非 `--dry-run` `exec` 透传子进程 `0–255`） |
| `1` | `general_error` | `INTERNAL_ERROR`, `DB_OPEN_FAILED`, `DB_QUERY_FAILED`, `DB_TX_FAILED`, `DB_COMMIT_FAILED`, `LOCK_FAILED`, `CLONE_FAILED`, `MKDIR_FAILED`, `REMOVE_FAILED`, `OOM` |
| `2` | `usage_or_config` | `INVALID_NAME`, `INVALID_CONFIG`, `INVALID_SELECTOR`, `INVALID_REF`, `INVALID_PATH`, `CLI_V1_REMOVED`, `FORCE_FLAG_REMOVED`, `SEEDS_FLAG_REQUIRED`, `MUTUALLY_EXCLUSIVE_FLAGS`, `ACK_UNSAFE_REQUIRED`, `POOL_LINUX_ONLY`, `UNKNOWN_ADAPTER`, `SYMLINK_ESCAPE` |
| `3` | `state_conflict` | `TARGET_NOT_FOUND`, `SEED_SOURCE_DELETED`, `SNAPSHOT_NOT_FOUND`, `PIN_NOT_FOUND`, `NAME_CONFLICT`, `REPO_NOT_INITIALIZED`, `INVALID_STATE`, `DIRTY_WORKTREE`, `SOURCE_DIRTY`, `BORN_DIRTY`, `UNEXPORTED_CHANGES`, `ACTIVE_LEASE`, `NESTED_POOLED_EXEC`, `NODE_BUSY`, `LEASE_NOT_FOUND`, `MIGRATION_REQUIRES_QUIESCENT`, `MISSING_BASE`, `MISSING_INDEX`, `POOL_IMAGE_EXISTS`, `POOL_DIR_NOT_EMPTY` |
| `4` | `git_conflict` | `NOT_A_GIT_REPO`, `NO_HOST_HEAD`, `NESTED_GIT_UNSUPPORTED`, `SUBMODULE_GITLINK_UNSUPPORTED`, `CANNOT_OVERWRITE_HOST_HEAD`, `CHECKED_OUT_BRANCH_CONFLICT`, `SYMBOLIC_REF_FORBIDDEN`, `REF_NOT_FAST_FORWARD`, `REF_CAS_CONFLICT`, `INVALID_EXPORT_NAMESPACE`, `AMBIGUOUS_SHA`, `OBJECT_PRUNED`, `CACHE_TRAILER_MISMATCH` *(diagnostic)*, `DUPLICATE_SEQ_CONFLICT`, `GIT_FAILED` |
| `5` | `env_missing` | `EXDEV_CROSS_FS`, `DISK_SPACE_LOW`, `CACHE_TOOL_MISSING`, `MKFS_TOOL_MISSING` |
| `6` | `slot_timeout` | `SLOT_TIMEOUT` |

### 5.5 全局锁序（Lock Hierarchy）与无死锁证明

所有进程级 OS 锁与 SQLite 写事务严格服从以下**全序（Strict Total Order）**：

```text
NodeLock(existing_source)  <  NodeLock(new_node)  <  BuildSlotsLock  <  SQLite BEGIN IMMEDIATE
```

*(独立运维锁 `store.lock` 仅用于 `sys init` / `sys pool init` / `sys gc`，绝不与任何 `NodeLock` 或 `BuildSlotsLock` 嵌套反向持有。)*

#### 全命令加锁矩阵（覆盖全部 24 个命令）

| 命令 | `NodeLock` 数量与顺序 | `BuildSlotsLock` | `SQLite BEGIN IMMEDIATE` |
| --- | --- | --- | --- |
| `pin`, `unpin` | **0**（纯 Git 原子 CAS） | 否 | 否（`op_id: null`，不写 `op_journal`） |
| `ls`, `show`, `diff`, `refs`, `leases`, `ops` | **0**（只读） | 否 | 否 |
| `env` | 默认 **0**；启用 `--git-shim=readonly` 且 `ro-gitdir/` 缺失/陈旧需惰性刷新时短持 **1**：`NodeLock(ws)`（失败降级告警，不阻塞主流程） | 否 | 否 |
| `status` | **0**（`show` + `diff`） | 否 | 否 |
| `snap`, `restore`, `export <ws>`, `rm` | **1**：`NodeLock(ws)` | `rm`/`restore` 是（检租约）；`snap`/`export` 否 | 是（在 `NodeLock` 内） |
| `export <snapshot>` | **0**（只读不可变 commit + 原子 CAS ref 写） | 否 | 是（记录 `op_journal` 时 `node_id = NULL`） |
| `exec` | **1**：`NodeLock(ws)`（用于校验及 `--git-shim=readonly` 惰性刷新 `ro-gitdir/`；获取租约前或 spawn 前释放，严格先于 `BuildSlotsLock`） | 是（`NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE`） | 是（短事务；子进程运行期间仅持 DB 租约行） |
| `create --from host` / `create --from host@<rev>` | **1**：`NodeLock(new_node)` | 否 | 是 |
| `create --from <pin\|sha> --seeds none\|host` | **1**：`NodeLock(new_node)` | 否 | 是 |
| `create --from <ws>` | **2**：`NodeLock(ws) -> NodeLock(new_node)` | 否 | 是 |
| `create --from <src_ws>@<sel>`（默认 `--seeds <src_ws>`） | **2**：`NodeLock(src_ws) -> NodeLock(new_node)` | 否 | 是 |
| `create --from <src_ws>@<sel> --seeds <other_ws>`（`src_ws != other_ws`） | **2**：`NodeLock(other_ws) -> NodeLock(new_node)` *(见下方显式竞态说明)* | 否 | 是 |
| `fork a b [flags]` | 与对应 `create b --from a [flags]` 完全同构 | 否 | 是 |
| `try <ws> -- <cmd...>` | 分段：`snap`（1 锁并释放）-> `exec`（1 锁获取租约并释放，等 PGID 退出释放租约）-> 条件 `restore`（1 锁并释放） | 仅在 `exec` 与条件 `restore` 阶段 | 分段短事务 |
| `sys warm` | **1**：`NodeLock(ws)`（获取租约前） | 是（`NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE`） | 是 |
| `sys doctor`（`--repair` / `--rebuild-cache`） | 逐节点串行，每次**至多 1 把** `NodeLock(n)`（绝不同时持两把已有节点锁） | 仅在回收死租约时短持 | 是 |
| `sys lease revoke` | **0** | 是（`BuildSlotsLock -> BEGIN IMMEDIATE`） | 是 |
| `sys init`, `sys gc`, `sys pool init` | **0**（使用 `store.lock`；`sys gc --purge-warm-cache` 不碰 `NodeLock`） | 否 | 是 |

#### 无死锁证明要点
1. **不可能出现 `child -> parent`**：`rm`、`snap`、`restore`、`export` 均只持有自身 `NodeLock(ws)`，零跨节点锁遍历。
2. **双锁调用严格无环**：唯一持有 2 把 `NodeLock` 的命令是 `create`（含语法糖 `fork`），其第二把锁 `NodeLock(new_node)` 的 `node_id` 由 CSPRNG 全新生成且尚未落库，在 `create` 提交前**对任何其他进程不可见**。因此不存在两个并发进程以 `(A -> B)` 与 `(B -> A)` 反向请求两把锁的可能；若两个并发 `create` 引用同一 `existing_source`，双方都在第一步争抢 `NodeLock(existing_source)` 而有序串行。
3. **锁级单调递减**：所有同时需要 `NodeLock`、`BuildSlotsLock` 与写事务的路径严格按 `NodeLock -> BuildSlotsLock -> BEGIN IMMEDIATE` 加锁，杜绝锁升级死锁。
4. **`create --from <src_ws>@<sel> --seeds <other_ws>`（`src_ws != other_ws`）显式边界说明**：为严守「至多 2 把 `NodeLock`」上界而不引入 3 锁，此组合只锁 `<other_ws>`（种子源）与 `<new_node>`；`<src_ws>@<sel>` 先无锁解析为 40-hex `<sha>`。若并发 `rm <src_ws>` + `git gc` 在创建 `base` ref 前回收了该未 `pin` 的 commit，本命令显式失败（`OBJECT_PRUNED` / `SNAPSHOT_NOT_FOUND`，exit `4`/`3`），绝不写悬空 `base` ref。需要强并发保证时，应先 `metafs pin <src_ws>@<sel> <name>` 再创建。

---

## 6. 形式化验证（TLA+ V2）与 `v0.2.1` `ro-gitdir` 评估

### 6.1 `MetaFSNodeLifecycleV2.tla` 模型检验结果

> 实证来源：`@tla-prover`（#20）与 `specs/tla/COVERAGE_MATRIX.md` §4，由 `./scripts/check_tla.sh`（2026-12-27 macOS 顺序运行，`tla2tools.jar v1.8.0`）实测通过：**总耗时 `1m14s`，退出码 `0`，`All TLA+ specs passed with 0 errors and 100% action coverage.`**，零 `*_TTrace_*` 残留。

#### 精确 TLC 统计表（4/4 规范通过）

| Specification | States Generated | Distinct States | Actions Fired | Search Depth | Result | Runtime |
| --- | ---: | ---: | ---: | ---: | --- | ---: |
| `MetaFSNodeLifecycle.tla` *(v0.3.0)* | 660,199 | 148,822 | 63/63 (10 revisit-only) | 45 | 0 errors, deadlock-free | 05s |
| `MetaFSBuildSlots.tla` *(v0.3.0)* | 387,081 | 58,284 | 48/48 (6 revisit-only) | 30 | 0 errors, deadlock-free | 01s |
| `MetaFSGitWorktree.tla` *(v0.3.0)* | 5,182,501 | 831,396 | 46/46 (0 revisit-only) | 29 | 0 errors, deadlock-free | 10s |
| **`MetaFSNodeLifecycleV2.tla` *(v2)*** | **5,577,299** | **825,702** | **71/71 (6 revisit-only)** | **38** | **0 errors, deadlock-free** | **55s** |

*(`MetaFSNodeLifecycleV2.tla` 中 6 个合法 revisit-only 动作为：`CreateFromWsAbortSrc` (`0:32,664`)、`RestoreInternalAbort` (`0:191,684`)、`DoctorRebuildCacheFromGit` (`0:115,930`)、`DoctorRepairSnapAbort` (`0:9,527`)、`DoctorRepairSnapAdopt` (`0:10,930`)、`DoctorRepairRestoreAbort` (`0:175,949`)。)*

#### TLC 实测捕获并修复的 2 处真实并发缺陷

| # | 被破坏的不变量 | 反例深度 | 根因 | 已合入 RFC 与规范的修复 |
| --- | --- | ---: | --- | --- |
| 1 | `ReachableDagClosed` | 15 | `RestoreExternalBegin` 仅预检 `target \in ReachableFromAllRoots` 而未立即写入保护根，并发 `Rm(n1)` + `GitGcPruneUnreachable` 可回收 `target` 父提交（`LiveInFlightTarget` 仅保 `target` 本身，形成 TOCTOU） | 从 `LiveInFlightTarget` 移除 `restore` / `restore_ext`；在 `RestoreExternalWriteCursorRef` 发布 `cursor` / `cursor-next` 时原子复核 `target \in ReachableFromAllRoots`（见 §5.2.1） |
| 2 | `LiveWorkspaceCursorReachable` | 17 | 当 `nodeCursor[n] = 3` 且单 `cursorRef[n]` 从 `3 -> 1` 直接覆写时，提交前并发 `Rm(n1)` 删掉 `n1` refs 会导致 `3` 失去全部存活根 | 引入瞬态暂存根 `cursorNextRef[n]`（`refs/metafs/nodes/<node_id>/cursor-next`）：替换既有 `cursorRef[n] # NoSnap` 时保留 `cursor -> A`，提交时 CAS 提升 `cursor -> B` 并删除 `cursor-next`；中止、`rm`、`doctor --repair` 负责回收（见 §5.2.1） |

#### 14/14 安全不变量（零 `STATE_CONSTRAINT`）

1. `TypeOK`
2. `ValidNodeTransitions`（4 存活态 `creating | ready | deleting | corrupted` + `absent`，零 `pruned`；单调 `hasDeletedAudit` 且 `deleting -> absent => hasDeletedAudit'[n]`）
3. `NoActiveNameCollision`
4. `SinglePendingOpPerNode`
5. `LockHierarchyDeadlockFree`（`pin`/`unpin` 0 锁；单节点操作 `<= 1` 锁；活源 `CreateFromWs`/`CreateFromSnapWs` 严格 `src -> new` 2 锁；零 `child -> parent`）
6. `LiveWorkspaceBaseReachable`（含 `ready` 节点 `nodeOriginSha` 可达）
7. `LiveWorkspaceCursorReachable`（全程全局可达；静默 `ready` 时必被自身核心根或 `cursorRef[n]` 覆盖）
8. `AllRootsPointToLiveCommits`（覆盖 `base`, `head`, `branch/*`, `cursor`, `cursor-next`, `pins/*`）
9. `ReachableDagClosed`（所有可达提交的祖先均存活、可达且无环）
10. `DivergentHeadOnlyAfterBranch`（偏离推进 `head` 前必已存在 `branch/<seq>`；静默时 `head \notin branchRefs`）
11. `NoLeakedRefsOnAbsentNode`（`base`, `head`, `branch`, `cursor`, `cursor-next` 全空；`userPins` 独立保留）
12. `SnapCacheSubsetOfOwnedReachable`（`absent`/`creating`/`ready` 下每条 `snapCache` 记录均存活、归属 `n` 且从 `n` 核心根可达）
13. `DoctorRebuildMatchesOwnedGitCommits`（`RebuildCacheFromGit` 自核心根遍历并于 `baseRef[n]` 包含性停止，与存活的 `n` 归属可达提交完全一致；在 `creating`/`ready` 且 `nodeCacheIntact[n]` 时等于 `snapCache[n]`）
14. `NoOpOnAbsentNode`（`absent` 节点无 op/name/origin/cursor/cache/lock；`hasDeletedAudit` 一致性在 `ValidNodeTransitions` 内断言）

#### 有限模型抽象边界与关键建模决策（与 `COVERAGE_MATRIX.md` §4.4 一一对应）

- **常量与乘积对称群**：`MetaFSNodeLifecycleV2.cfg` 采用两两不相交的 model values `Nodes = {n1, n2}`, `Names = {nm1, nm2}`, `Snaps = {s1, s2, s3}`, `Pins = {p1}`, `Workers = {w1, w2}` 与精确 48 元乘积对称群 `Symmetry == { pW @@ pN @@ pS @@ pNm : ... }`（规范内零 `CHOOSE`）。
- **哨兵与 `VIEW`**：`NoSnap`（`"none"`）表示宿主锚点/空引用哨兵；`VIEW StateView` 仅将只写历史位 `hasDeletedAudit` 排除出 TLC 指纹（仍由 `RmComplete`/`DoctorRepairRmFinish` 更新并在 `CheckTransitions` 内断言）。
- **全局死操作上界（`<= 1`）与保留 `RmFailToCorrupted`**：**完整保留 `RmFailToCorrupted`**（55s / 825,702 distinct，远低于预算上限）；`CrashWorker` 与 `RmFailToCorrupted` 限制 `\A m \in Nodes : ~DeadOp(m)`（仍将每个崩溃边界与任意并发活操作组合检验），略去无副作用的 `ws_src_locked` 崩溃。
- **单节点 `MetaFS-Seq` 抽象**：`RebuildCacheFromGit(n)` 检验 `MetaFS-Node == n` 与 `baseRef[n]` 包含性停止条件；单调递增计数器 `MetaFS-Seq` 与跨节点可达性正交，不在状态中显式携带。
- **`RestoreExternal` 提交粒度与 `DoctorMarkCorruptedAbortOp`**：TLC 中 `RestoreExternalWriteCursorRef` 对应 §5.2.1 步骤 1，`RestoreExternalCommit` 合并步骤 2–6（覆盖提交前崩溃边界；提交后步骤 4–5 幂等补完由 §5.2.1 契约及 Stage 2 E2E 覆盖）；`DoctorMarkCorruptedAbortOp` 守卫收窄为 `nodeState[n] = "corrupted"`（与 RFC 一致：崩溃在 `deleting` 的 `rm` op 由 `DoctorRepairRmFinish` 幂等收敛至 `absent`）。

### 6.2 `v0.2.1` 遗留项：`ro-gitdir`（`--git-shim=readonly`）评估结论

> 实证来源：`@git-shim-analyst`（#6），环境 `git version 2.54.0 (Apple Git-157)`，全量测试于 `/tmp/metafs-ro-gitdir-*` 隔离目录执行并已清理，仓库零改动。

**裁决：`INCLUDE`（纳入 `v1.0.0`）。**  
现有 `v0.3.0` (`src/cli/git_shim.zig:184`) 将 `METAFS_GIT_SHIM_GIT_DIR` 直接设为 `repo.git_dir_path`，实测证明宿主切换分支、提交、merge 或 rebase 会直接泄漏进工作区内的 `git status` / `diff HEAD` / `log` / `rev-parse HEAD` / `branch --show-current` / `blame` / `cat-file`。`ro-gitdir` 以极简的两个 `0444` 派生文件彻底消除该泄漏，全部 5 项纳入不变量通过。

#### 5 项纳入不变量实证表

| # | 不变量 | 状态 | 实证依据 |
| --- | --- | --- | --- |
| 1 | 分离式 SHA 派生缓存（仅 `HEAD` 40-hex `\n` `0444` 与 `commondir` 规范路径 `\n` `0444`，随 `nodes/<node_id>/` 在 `rm` 时删除） | **PASS**（目录用 `0755`） | 仅需上述 2 个文件；即使目录为 `0555`，Git 也执行 0 次写入。实现上目录**必须保持 `0755`**（`0555` 会阻断 `.HEAD.tmp` 原子创建：`rc=1, Permission denied`），文件通过 temp + `fchmod(0444)` + `rename` 保持 `0444`（与 `src/cli/bindings.zig:395-397,626` 一致）。`cmdRm` (`src/cli/commands.zig:4547`) 调用 `cow.removeSubtree(canon_ws_root, node.node_id)` 自动删净 `ro-gitdir/`（`src/cow/posix_fs.zig:778-782` 甚至可解锁 `0555`）。 |
| 2 | `NodeLock(<node_id>)` 内非阻塞刷新（`create`/`snap`/`restore` 与惰性 `env`/`exec`；失败记 `RO_GITDIR_STALE`/`RO_GITDIR_UNAVAILABLE`） | **PASS**（契约设计） | 现有 `v0.3.0` 尚未写入 `ro-gitdir`（`exec_env.zig:784-795,947-960` 调用 `prepareReadonlyEnv` 未持 `NodeLock`）。Stage 2 中 `exec` 在 `BuildSlotsLock` 之前获取并释放 `NodeLock(<node_id>)`，严格保持全序锁阶；失败仅记录告警/降级，绝不阻塞主变更，亦绝不静默回退至宿主 `repo.git_dir_path`。 |
| 3 | Linked worktree 规范 `commondir`（`git rev-parse --path-format=absolute --git-common-dir`） | **PASS**（强制要求） | 直接拷贝 linked worktree 原始 `wt_git_dir`（`.../main/.git/worktrees/wt`）会导致 **21/21** 命令全部失败（Git 不追踪链式 `commondir`）；改写为规范 `--git-common-dir`（`.../main/.git`）后 **21/21** 全部 `rc=0`，包括 `--relative-paths` worktree（原始 `.git` 为 `gitdir: ../main/.git/worktrees/wt_rel`，原始 `commondir` 为 `../..`，规范解析后为 `.../main/.git`）。 |
| 4 | 不注册进 `.git/worktrees/`；`worktree list`、`prune --dry-run` 与 `export` 保护不受影响 | **PASS** | 全量命令与宿主 switch/merge/rebase 前后，`<common>/worktrees/` 均仅含 `wt`（零 `ro-gitdir` 项）；`git worktree list --porcelain` 仅列 `main` 与 `wt`；`git worktree prune --dry-run --verbose` 为空；`src/git/export_branch.zig:162-215` 仅依赖 `worktree list --porcelain` + `.git`，完全不受影响。 |
| 5 | 常规仓 + linked worktree 下实证 Agent 命令集（跨宿主 switch/commit/merge/rebase、`0555`/`0444`、`diff.autoRefreshIndex=false`） | **PASS** | 全部 12 项必测命令（及 9 项扩展命令）在常规仓与 linked worktree、4 种宿主状态下均 `rc=0` 且锁定于 `C1`（`39a852e`）；`ro-gitdir`、外置 `index` 与宿主 `HEAD`/`index` 均零修改。 |

#### 关键实测对照（`C1=39a852e`, `C2=e5ab473`, `C3=ede18cf`）
- **宿主切换至 `host-b` (`C3`) 与处于 `MERGE_HEAD` 时**：
  - `v0.3.0`（`GIT_DIR=main/.git`）泄漏：`status -s -b` => `## host-b|MM app.txt|D  c2.txt|D  host_only.txt|?? new.txt`、`rev-parse HEAD` => `ede18cf...`、`branch --show-current` => `host-b`、`log -n 3 --oneline` => `ede18cf C3 host-b|e5ab473 C2 host advance|39a852e C1 base`、`blame app.txt` => `00000000 (Not Committed Yet ...) line1`、`cat-file -p HEAD:app.txt` => `host-b-change`；宿主 merge 期间 `status` => `On branch merge-b|All conflicts fixed but you are still merging.`。
  - `ro-gitdir`（常规仓与 linked worktree，跨基线/`C3`/`MERGE_HEAD`/`rebase-merge/`）：`status` => `Not currently on any branch.|Changes not staged for commit:...`、`status -s -b` => `## HEAD (no branch)| M app.txt|?? new.txt`、`diff` / `diff HEAD` 均相对 `C1` (`line1 / -line2 / +line2-ws`)、`log -n 3 --oneline` => `39a852e C1 base`、`rev-parse --show-toplevel` => `/private/tmp/.../nodes/{reg,wt_good}/work`、`rev-parse HEAD` => `39a852e5dea213ea3bcaffdb64687ba51f2bb8d2`、`rev-parse --abbrev-ref HEAD` => `HEAD`、`branch --show-current` => 空串、`ls-files` => `.gitignore|app.txt|bin.dat|other.txt|sub/nested.txt`、`check-ignore ignored.log` => `ignored.log`（且生效 `<common>/info/exclude`）、`blame app.txt` => `^39a852e (...) 1) line1|00000000 (Not Committed Yet ...) 2) line2-ws`、`show --stat HEAD` => `commit 39a852e5... C1 base`。扩展命令（`for-each-ref`, `show-ref`, `branch -a`, `status --porcelain=v2 --branch`, `grep line2`, `describe --always`, `cat-file -p HEAD:app.txt`）亦全部 `rc=0`（注：引号边界附加测试中 `b2f1f8e` 为该测试独立临时仓基线 commit）。
- **链式 `commondir` 失败对照（`wt_bad_chained`, `commondir=.../main/.git/worktrees/wt`）**：18/21 命令返回 `rc=128`（`fatal: not a git repository: '<ro-gitdir>'`）；3/21（`diff`, `diff --stat`, `diff HEAD`）返回 `rc=129`（`warning: Not a git repository. Use --no-index to compare two paths outside a working tree`）。
- **不可变性实证（`0555` 目录 + `0444` 文件）**：写入探测被拒；`HEAD`（`41B`, `0o444`, sha `42e8a2da2f33`）与 `commondir`（`47B`, `0o444`, sha `26d8ab0296ea`）的 mode/size/`mtime_ns`/sha 全程未变；外置 `index`（`469B`, `mtime_ns=1798346569672804951`, sha `ad832f72a531dfdc`）全程未变；基线期间宿主 `main`（`HEAD` `28d25bf82af4c0e2`, `index` `c99fa888e040e383`）与 `wt`（`HEAD` `3127d4898c25b86e`, `index` `082c22f288d1a717`）全程未变。
- **`diff.autoRefreshIndex=false` 实证（touch `bin.dat`, `GIT_OPTIONAL_LOCKS=0`）**：开启时 `index` 哈希保持 `ad832f72a531dfdc`、`mtime_ns=1798346569672804951` 不变；关闭时 `index` 被重写为 `089f9984610d4cf9`（`mtime_ns` `1798346571553118180 -> 1798346571585348686`）。

#### 关键边界条件与安全声明
1. **目录权限用 `0755`、文件用 `0444`**：以兼顾原子替换刷新（`temp + fchmod(0444) + rename`）与文件只读性。
2. **绝非 GC 根**：仅由 `ro-gitdir/HEAD` 引用的孤儿提交 `9f1a320a...` 实测会被 `git -c gc.pruneExpire=now gc --prune=now` 删除（`cat-file -e` 与 `status` 报 `rc=128` `fatal: bad object HEAD`）。GC 存活完全依赖 `refs/metafs/nodes/<id>/{base,head,branch/*,cursor,cursor-next}`。
3. **`core.worktree` 与 `extensions.worktreeConfig=true`**：`GIT_WORK_TREE=<work>` 覆盖宿主 `core.worktree`；`extensions.worktreeConfig=true` 正常执行且不继承单 worktree 的 `config.worktree`。
4. **符号链接路径规范化**：macOS `/tmp -> /private/tmp` 下 `rev-parse --git-dir` 原样回显 `GIT_DIR`，故注入前须规范化 `ro-gitdir` 路径。
5. **Fail-closed 降级**：若 `ro-gitdir` 缺失或损坏，`env`/`exec` 必须报告 `RO_GITDIR_UNAVAILABLE` 且 shim 内以 exit `126` 拒绝执行，**严禁回退宿主 `repo.git_dir_path`**。
6. **子目录 cwd 行为**：保持标准 Git pathspec 语义（`sub/` 下 `git blame app.txt` 报 `rc=128`）。
7. **安全边界不变**：仍属防误操作护栏而非 OS 沙箱（`--git-common-dir` 仍暴露宿主 common dir；`.gitattributes` `filter.*` 驱动仍在重写边界之外）。

#### Stage 2 `ro-gitdir` 代码修改清单
- `src/git/base.zig`：新增 `resolveCommonGitDir(allocator, io, git_dir, base_environ)`，优先纯 Zig 读取 `<git_dir>/commondir` 并 `realPath` 规范解析（**0 子进程**；`src/git/index_fast.zig:193-209` 已有 `<git_dir>/commondir` 读取先例），仅在缺失或解析失败时回退 `git rev-parse --path-format=absolute --git-common-dir`。
- `src/cli/git_shim.zig`：新增 `ensureRoGitDir(allocator, io, node_dir, cursor_commit_sha, common_git_dir)`（目录 `0755` + 原子 `0444` 写入 `HEAD`/`commondir`，返回 `RO_GITDIR_STALE`/`RO_GITDIR_UNAVAILABLE`）；更新 `prepareReadonlyEnv` (`:184`) 将 `METAFS_GIT_SHIM_GIT_DIR` 指向规范化 `<node_dir>/ro-gitdir`；保留 `pinned_readonly_args` (`:557-571`, 含 `-c diff.autoRefreshIndex=false`)、`GIT_*`/`METAFS_GIT_SHIM_*` 清洗 (`:682-683`) 与 `GIT_OPTIONAL_LOCKS=0` (`:721`)；`runExec` (`:629`) 校验 `ro-gitdir/{HEAD,commondir}` 否则 exit `126`。
- `src/cli/commands.zig`：**保持 `repos` 表结构不变（不新增 `common_git_dir_path` 列）**，`cmdInit` (`:1323,1447`) 不持久化 `common_git_dir_path`（不改变 `git_dir_path` 对工作树标志文件的语义）；需要时通过 `resolveCommonGitDir` 动态纯 Zig 解析。`create`/`snap`/`restore` 在 `NodeLock(<node_id>)` 内调用 `ensureRoGitDir` 并将错误写入 `effects.degradations` 而不阻塞主流程；`rm` (`:4547`) 补充断言确认 `ro-gitdir/` 被移除。
- `src/cli/exec_env.zig`：`cmdEnv` (`:784-795`) 与 `cmdExec` (`:947-960`) 在 `NodeLock(<node_id>)` 内惰性校验/刷新 `ro-gitdir`（`exec` 中严格在 `BuildSlotsLock` 之前加锁并释放），将降级透出至 `warnings`/`effects.degradations`。

---

## 7. Stage 2 实施路线图与已签字决策

### 7.1 Stage 2 实施分阶段清单（严格依赖顺序）

1. **阶段 2A — SQLite v2 (`user_version = 4`) 存储层与 `v3 -> v4` 迁移**
   - 替换 `src/store/sqlite.zig` schema 为 §2.4 冻结的 8 表 DDL（删除 `host_root`、`pruned` 墓碑、跨节点 FKs 与 `node_git_refs`；引入 `workspaces`、`snapshot_cache`、`deleted_workspaces`；移除 `op_journal.node_id` 与 `build_slot_leases.node_id` 外键）。
   - 实现 §2.5 三阶段幂等迁移（Pre-flight 静止校验 + `state.db.v3.bak` 备份 -> `pin-<seq>` 迁移至 `branch/<seq>` 且保护被活子节点引用的已删节点 commit 为 `refs/metafs/pins/migrated-*` -> 原子 `BEGIN IMMEDIATE` DDL 切换与 `foreign_key_check`）。
   - 更新 `src/core/root.zig` 状态机为 4 存活态 (`creating | ready | deleting | corrupted`)，实现 O(1) `rm` 与 `sys doctor --rebuild-cache`（§2.6）。
   - 实现 `RestoreExternal` 6 步 `cursor-next` 协议与 `sys doctor --repair` 恢复分支（§5.2.1）。

2. **阶段 2B — 寻址解析器、统一 `effects` 与 `docs/JSON_SCHEMA_V2.md`**
   - 在 `src/core/` 或 `src/cli/` 新增纯函数寻址解析器，完整实现 §3.1 EBNF、`INVALID_NAME` 词法校验、解析优先级、`sel` 语义与 `SEEDS_FLAG_REQUIRED` / `SEED_SOURCE_DELETED` 规则。
   - 新增统一 `Effects` 结构与 `JSON_SCHEMA_V2` 信封写入器（§5.3），保证 `--dry-run` 与真实执行输出完全同构的 `effects`；冻结并发布 `docs/JSON_SCHEMA_V2.md`（保留 `docs/JSON_SCHEMA_V1.md` 作历史参考）。
   - 实现四象限零副作用 `diff <range>`（`snap..snap`、`snap..tree`、`tree..snap`、`tree..tree`）。

3. **阶段 2C — `CLI v2` 与 `skills/metafs/SKILL.md` v2**
   - 更新 `src/cli/args.zig` 与分发器：落地 24 个正交命令（8 变更原语 + 7 只读 + 3 语法糖 `fork`/`try`/`status` + 6 `sys`）与 §4.2 `v1 -> v2` **硬切移除矩阵**（零 v1 别名、零 `DEPRECATED` shim、零 `METAFS_DISABLE_V1_ALIASES`，全部移除命令/旧参数硬报错 exit `2`, `CLI_V1_REMOVED`/`FORCE_FLAG_REMOVED`）。
   - 落地 6 个命名豁免（§5.1）、`--clean-ignored`、`--ack-unsafe` 限域校验与 `restore` 脏工作树硬拒绝（`DIRTY_WORKTREE`）。
   - 实现 `try` 非交互批处理信号捕获与进程组回收边界（`SIGINT`/`SIGTERM` 严格等子 PGID 退出且 `Lease` 释放后执行 auto-`restore --discard-changes`；`SIGKILL` 无法自动恢复，发射包含 `pre_snap` 的提示）。
   - 同步更新 `skills/metafs/SKILL.md` 至 `CLI v2` 与 `JSON_SCHEMA_V2` 错误码决策表（`ACTIVE_LEASE` 等）。
   - **MCP Server 明确延后至 `v1.1.0+`**（待 plugin vs MCP 方案讨论后单独立项，不随 `v1.0.0` 交付）。

4. **阶段 2D — `ro-gitdir` 落地（§6.2 清单）**
   - 按 `@git-shim-analyst` 实测清单修改 `src/git/base.zig`、`src/cli/git_shim.zig`、`src/cli/commands.zig`、`src/cli/exec_env.zig`（目录 `0755` / 文件 `0444` / 动态纯 Zig `<git_dir>/commondir` + `realPath` 与 `git rev-parse` 回退 / 不增 `repos.common_git_dir_path` 列 / fail-closed exit `126` / `exec` 中 `NodeLock` 先于 `BuildSlotsLock`）。

5. **阶段 2E — 发布前验证门禁（Verification Gates）**
   - `zig build test`：`std.testing.allocator` 0 内存泄漏；新增 `v3 -> v4` 迁移（含 `public_base_sha`/`next_seq` 回填）、4 态穷举、`cursor-next` 崩溃恢复、四象限 `diff`、`CLI v2` 硬切移除矩阵、`ro-gitdir` 常规仓 + linked worktree（含 `--relative-paths`）确定性 E2E 测试，外加 **1 轮真实 Coding Agent / 真实工作流冒烟**（同时覆盖常规仓与 `--relative-paths` linked worktree）。
   - 双端 Linux 静态交叉编译：`zig build -Dtarget=x86_64-linux-musl` 与 `zig build -Dtarget=aarch64-linux-musl` 均零错误通过。
   - `./scripts/check_tla.sh`：全部 4 个 TLA+ 规范（含 `MetaFSNodeLifecycleV2`）0 错误、无死锁、100% action 覆盖。
   - 并发压力测试：高频并发 `snap` / `create` / `restore`（含外部 `A -> B`）/ `rm` + 周期性 `git gc --prune=now` 验证零悬空对象与零死锁。
   - 性能回归基准：`50k` 文件仓库克隆/`diff`/`snap` 基准与 Linux reflink (`FICLONE` / Btrfs / XFS) 烟雾测试。

### 7.2 已签字冻结的最终决策（Authoritative Human Decisions）

| # | 决策项 | 最终签字结论 |
| --- | --- | --- |
| 1 | **MCP Server 纳入版本** | **延后至 `v1.1.0+`**（待 plugin vs MCP 讨论）。`v1.0.0` 不交付 MCP Server，仅提供单二进制与 CLI `--json`。 |
| 2 | **`try` 的信号处理与交互式 TTY 边界** | **仅支持非交互批处理**：`SIGINT`/`SIGTERM` -> 等待子 PGID 完全退出且 `Lease` 释放 -> 自动执行 `restore <ws> <pre_snap> --discard-changes`；`SIGKILL` 无法自动回滚，发射携带 `pre_snap` 的手动恢复提示。 |
| 3 | **`ro-gitdir` 真实 Agent 冒烟测试范围** | **确定性 E2E 套件 + 1 轮真实 Coding Agent 冒烟**，同时覆盖常规仓与 `--relative-paths` linked worktree。 |
| 4 | **`v1` 兼容别名策略** | **零 `v1` 别名，直接硬切 `CLI v2`**：零 `DEPRECATED` shim，不设 `METAFS_DISABLE_V1_ALIASES`。全部移除命令（`list`, `checkpoint`, `commit`, `init`, `doctor`, `gc`, `warm`, `pool`, `rollback`, `tree`）与参数（`--force`, `fork --at`, `diff --against`, `gc --purge-tombstones`, `doctor --revoke-lease`）一律硬报错 exit `2`（`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`）并附带精确 `v2` 替代提示。 |
| 5 | **`common_git_dir` 解析与 `repos` Schema** | **动态解析，不新增 `repos.common_git_dir_path` 列**：保持 `repos` 表结构不变；优先纯 Zig 读取 `<git_dir>/commondir` + `realPath`（0 子进程），回退 `git rev-parse --path-format=absolute --git-common-dir`。 |
