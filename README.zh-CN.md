# MetaFS

**秒级隔离工作区 + Git 级正交快照/恢复/导出 + 带资源准入、动态绑定隔离与独立 `ro-gitdir` 的受控执行——真实目录、无 FUSE 开销、零污染宿主仓库。**

[English](README.md) · **状态：** `v1.0.0`（`CLI v2` / `JSON_SCHEMA_V2` / SQLite `v4`） · macOS `aarch64` (APFS) 与 Linux `btrfs`/`xfs` (reflink) 可用 · Linux `ext4`/`overlay` 预览版 · MIT License

---

## 真正的问题：为什么在编译型仓库上并发跑 10 个 Agent 会处处踩雷

在 Python 或 TypeScript 上并发跑多个 Agent 成本很低；但在 C++、Rust、Zig 等大型编译型仓库上并发跑 8–10 个 Agent，会同时撞上五个硬问题：

1. **磁盘爆炸与冷编译税。** `git worktree` 和 `cp -R` 会完整复制每一个字节：8 个 Agent 跑在一个约 `1.6 GiB` 的单仓上，仅拷贝就要吃掉 **`13.8 GiB`** 磁盘和 **`299.96 s`**，而且每个新工作区的 `target/`、`build/` 还是空的。
2. **共享构建目录会串行或损坏，朴素克隆会产出*陈旧二进制*。** Cargo 的 `.cargo-lock` 会把并发退化成排队；CMake/Ninja manifest 相互覆盖；直接 `cp -cR` 或粗暴 `git checkout` 会留下等时间戳或未来时间戳产物，导致编译器跳过重编、输出旧二进制，甚至让 Ninja 陷入 `manifest 'build.ninja' still dirty` 死循环。
3. **无节制的并发编译会把宿主机 OOM 打爆。** 8 个 Agent 同时跑 `-j10` 就是 80 个并发编译器和链接器，RSS 峰值轻松突破 `6.8–10+ GiB`，一旦对 Agent 发 `SIGKILL`，还会留下孤儿编译进程树。
4. **FUSE / 虚拟分层文件系统拖垮编译器。** 一次编译会触发数十万次 `stat`、`open`、`readlink` 和 `mmap`。走用户态 FUSE 必须承受持续的 VFS 税，在 macOS 上还要面对内核扩展摩擦。
5. **宿主仓库被污染，且投机式分支语义混乱。** Agent 工作流需要“打快照 → 回溯 → 从不可变提交分叉 → 钉住保留项跨删除存活 → O(1) 丢弃 9 个死胡同 → 只导出赢家补丁”，同时保持开发者自己的工作区、`HEAD` 和 `git status` 纹丝不动。

## `v1.0.0` 核心重构：五对象正交领域模型（`CLI v2`）

`v1.0.0` 是向 **`CLI v2`**（`schema_version = 2`、SQLite `PRAGMA user_version = 4`）的**硬切换**：零 `v1` 别名、零 `DEPRECATED` shim、零 `--force`，全部已移除命令与参数直接返回退出码 `2`（`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`）并给出精确替换提示。

- **5 个不可再分的一等对象**（详见 [`docs/RFC_V2_DOMAIN_MODEL.md`](docs/RFC_V2_DOMAIN_MODEL.md)）：
  1. **`Snapshot`** — 不可变 40 位小写十六进制 Git commit（仅含 Versioned 面；MetaFS 新建快照带 `MetaFS-Node`、`MetaFS-Seq`、`MetaFS-Kind` trailer；洁净 `base` 直接复用宿主/源提交 SHA）。
  2. **`Workspace`** — 可变真实工作区目录（4 态 `creating | ready | deleting | corrupted`，无伪 `host_root` 行、无 `pruned` 墓碑），持有外部 `index`、`ro-gitdir/`、`public_base_sha`、单调 `next_seq` 与派生 `Binding` 槽位。
  3. **`Root`** — 收敛在 `refs/metafs/` 下的 Git 存活根（`nodes/<id>/{base,head,branch/<seq>,cursor,cursor-next}` 与独立于工作区生命周期的用户 `pins/<name>`）。Git 是存活可达性的唯一真相源，`snapshot_cache` 可随时通过 `sys doctor --rebuild-cache` 从 Git 重建。
  4. **`Lease`** — 持久化 PID/PGID 编译槽位互锁（`pooled` 与 `--no-slot` `unpooled`），支持 Linux `/proc` 三态活性判定与嵌套 pooled `exec` 拒绝（`NESTED_POOLED_EXEC`，退出码 `3`）。
  5. **`Op`** — `op_journal` 意图日志与审计行（无 `node_id` 外键以保障 O(1) 删除后审计留存，`pid_start_time_ms` 防止 PID 复用误判）。
- **无墓碑 O(1) `rm` + 显式 `pin` / `unpin`。** `metafs rm <ws> [--discard-unexported]` 在单把 `NodeLock` 下删除目录、原子删除节点私有 refs 并删除 `workspaces` 行，审计写入 `deleted_workspaces`（`ls --deleted` 可查），`name` 与 `slot` 立即释放。需跨工作区删除保留快照时显式执行 `metafs pin <snapshot> <name>`（纯 Git 原子 CAS、0 把 `NodeLock`、`op_id: null`）。
- **独立 `ro-gitdir` 只读 `git` 隔离。** 每个工作区维护 `<node_dir>/ro-gitdir/`（目录 `0755`，内含指向 `cursor_commit_sha` 的 detached `0444` `HEAD` 与规范 `0444` `commondir`；通过纯 Zig `resolveCommonGitDir` 动态解析，**不是** GC 根，**不注册**进 `.git/worktrees/`）。宿主切换分支、提交、merge/rebase 不会泄漏进 Agent 只读视图；`ro-gitdir` 缺失或损坏时 fail-closed 返回退出码 `126`。
- **统一 `<tree>` / `<snapshot>` / `<range>` 寻址与同构 `--dry-run` `effects`。** `create --from <tree|snapshot>` 明确区分实时树（默认自动 `snap`，或 `--no-snap-source` 拒脏 `SOURCE_DIRTY`）与不可变快照（零静默种子回退；`pin:` / `<sha>` 必传 `--seeds <tree>|none`）。`diff <range>` 覆盖全部四象限（`snap..snap`、`snap..tree`、`tree..snap`、`tree..tree`）且零 index 副作用。所有变更命令均返回结构化 `effects`，`--dry-run` 与真实执行同构。
- **形式化验证（`5/5` TLA+ 规约、`0` 错误、100% 动作覆盖）。** `specs/tla/MetaFSNodeLifecycleV2.tla`（`5,577,299` 生成状态、`825,702` 去重状态、`71/71` 顶层动作、`14/14` 不变量）在 Stage 1 捕获了 2 个真实的 `RestoreExternal` 并发竞态，已在 `v1.0.0` 中通过发布处原子可达性复核与 6 步瞬态 `cursor-next`（`A -> B`）协议彻底修复。伴随规约 `specs/tla/MetaFSGitStorage.tla`（`6,162` 生成状态、`3,201` 去重状态、`45/45` 动作、`8/8` 不变量）进一步验证了并发 `git pack-refs` / `git gc` 下双层 `files` ref 后端与松散对象扇出目录的竞态修复。

## MetaFS 怎么工作（无 FUSE）

- **内核级 CoW 真实目录。** 在 macOS APFS 上调用 `clonefileat`，在 Linux `btrfs`/`xfs` 上调用 `FICLONE`（`ext4`/`overlay` 下显式退化为 `copy_fallback`）。没有用户态 VFS 层，编译器、链接器和调试器直接跑在原生文件系统上。
- **外部 Git 索引与 O(1) 收敛隐藏引用。** 每个工作区在 `$METAFS_HOME` 持有独立 Git index，宿主侧引用收敛为 `refs/metafs/nodes/<node_id>/base` 加单条前进的 `head`（偏离时写 `branch/<seq>`，外部快照恢复时使用 `cursor`/`cursor-next`）。`50` 次线性快照仅占 **`2` 条 ref** 而非 `51` 条。显式执行 `metafs export` 前，宿主仓库工作树、`HEAD`、索引与分支全程零污染。
- **策略驱动的四面文件隔离。** 明确区分 Versioned（受跟踪源码）、Seed（继承的 gitignored 基线）、Local-Ignored（克隆后新增 gitignored）与 Ephemeral（`build/`、`cmake-build-*`、`target/`、`.zig-cache/`、`zig-out/`）。
- **四分类 diff-only 防陈旧 `restore`。** 存在未提交改动或未追踪文件时拒绝执行（`DIRTY_WORKTREE`，退出码 `3`），除非显式传 `--discard-changes` 或 `--snap-first`；默认保留 Seed、Local-Ignored（传 `--clean-ignored` 才删）与构建产物（传 `--clean-build` 才删）；抬高还原文件 mtime 并把未来时间戳产物（`> now + 1s`）钳制到 `now - 2s`。
- **SQLite WAL 全局编译槽位池、动态绑定与磁盘下限守卫。** 可选 `.metafs.json` `"bindings"` 分配仓库内最小可用 `slot`（`port_base = base + slot * stride`），在 `work/` 外物化只读（`0444`）`bindings.json` / `bindings.env` 与独占 `dirs`（随 `rm` 删除），非阻塞探测回环端口，保护 `METAFS_*`/`GIT_*`/`PATH`/适配器/shim 键，并在 `create`/`fork` 时重新计算。`min_free_disk_mb`（默认 `512`）在 `create`/`fork` 前通过 `statfs` 守卫空间（`DISK_SPACE_LOW`，退出码 `5`）。

```text
  宿主 Git 仓库（工作树、HEAD、index、分支全程不受影响）
        │
        │  clonefileat (APFS) / FICLONE (btrfs/xfs) / copy_fallback
        ├──► $METAFS_HOME/repos/<id>/nodes/
        │       ├── <node_id>/work/       (真实目录，零 .git)
        │       ├── <node_id>/index       (独立外部 Git index)
        │       ├── <node_id>/ro-gitdir/  (0755 目录；0444 HEAD + commondir)
        │       └── refs/metafs/          (nodes/<id>/{base,head,branch/*,cursor,cursor-next} + pins/*)
        │
        ├──► 语言缓存层                   (ccache/sccache · 预热 Rust target/ · ZIG_GLOBAL_CACHE_DIR)
        └──► SQLite WAL 状态库 v4         (workspaces · deleted_workspaces · snapshot_cache · leases · op_journal)
```

| 能力 | **MetaFS `v1.0.0`** | `git worktree` | 手动 `cp -cR` (APFS) | FUSE / OverlayFS |
| --- | --- | --- | --- | --- |
| 10k 文件创建耗时 | **398.18 / 421.73 ms** *(`v1.0.0`, P95)* | 全量 checkout + 重建索引 | 拷贝快，Git 隔离需手工 | 挂载快，但有 VFS 开销 |
| 宿主仓库隔离 | **零污染**（`refs/metafs/*` + 外部索引 + `ro-gitdir`） | 共享 worktree/锁元数据 | 容易弄坏共享 `.git` | 存在上下层陈旧风险 |
| 从快照 / pin 创建 | **内置**（`create --from <ws>@<sel> \| pin:<name>`） | 手工建分支再拷贝 | 手工 | 手工管理快照 |
| 无墓碑 O(1) 删除 | **内置**（`rm` 立即释放 `name` 与 `slot`） | `worktree remove` | 手工 | 手工 |
| 防陈旧构建恢复 | **内置**（四分类 diff + mtime 钳制 + `cursor-next`） | 粗暴 checkout | 无 | 无 |
| 编译 / 链接 I/O 路径 | **原生文件系统** | 原生文件系统 | 原生文件系统 | 用户态 VFS 税 |
| 全局编译槽位池 | **内置**（SQLite WAL + PGID 租约 + `leases` + 嵌套保护） | 无 | 无 | 无 |
| 动态绑定与磁盘守卫 | **内置**（`slot` / 端口 / `runtime/` + `min_free_disk_mb`） | 手工 | 手工 | 手工 |

## 实测数据（不注水）

下表基线数据由 [`bench/`](bench/) 下可复现脚本在 Apple M5（10 核、32 GiB 内存、macOS APFS）、原生 Ubuntu 22.04 `x86_64`（`6.8.0-101-generic`、8 核、31 GiB 内存、loopback `btrfs`/`xfs`）及 Docker（`linux/arm64`、`overlay`）上测得。完整的 `v1.0.0` 验证报告见 **[RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)**（[原始 JSON](bench/results_v1_0_0_50k.json)），覆盖 `19/19` 步骤 / `255/255` Zig 测试、报告时的 `4/4` TLA+ 规约（现连同 `MetaFSGitStorage.tla` 为 `5/5`，见 [`COVERAGE_MATRIX.md`](specs/tla/COVERAGE_MATRIX.md)）、Track 3 压测、`50k`/`10k` 规模基准与 `ro-gitdir` 烟测（`v1.0.0` 基准行基于未提交工作树的基线 HEAD `952055361d61`）。

| 基准项 | 实测结果 | 对照 / 目标 | 说明 |
| --- | --- | --- | --- |
| `10k` 文件 `create --from host` | **`398.18 ms` 中位 / `421.73 ms` P95**（`v1.0.0`，`load=11.16`） | 目标 `< 1,000 ms`（**PASS**） | `rm` 后、`sys gc` 前 `0` 残留 ref（[RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)）；`v0.2.0` 基线为 `274.60–317.55 ms` P95 |
| `10×` 并发 `10k create` | **`1,688.79 ms` 总耗时**，**`10/10 ok`**，**`0 SQLITE_BUSY`**（`v1.0.0`） | 目标 `< 1.5×` 物理占用（**PASS**） | `sys gc` 前 `0` 残留 ref（APFS 增量受后台回收噪声干扰；`v0.2.0`：`1.61–2.13 s`、`1.01–1.20×` APFS） |
| `50k` 文件 `diff --stat` / `snap` | **`46.96 / 50.77 ms`** · **`104.55 / 115.84 ms`** P95（`v1.0.0`，`load=11.17 -> 7.48`） | `< 60 ms` / `< 150 ms`（**PASS**；仅测 macOS APFS） | `restore`：`1,788.16 / 1,950.84 ms`（`5/5` 回滚，较 `v0.2.0` 快 `42.6% / 47.5%`）。此前 Stage 2（`load=8.30`）：`58.89/66.14 ms` 与 `127.85/138.80 ms`。Linux `statx` 尚未测 `50k`。 |
| 大型 Zig 单仓（约 `1.6 GiB`，8 Agent） | **`6.10 s` 创建** · **`250.65 MiB` APFS** · **`4,402 MiB` 峰值 RSS** | `cp -cR`：`129.89 s`（`6,881 MiB` RSS）· `cp -R`：`299.96 s`（`13,818 MiB`） | `v0.2.0` 基线：**创建比 `cp -cR` 快 `21.3×`、比 `cp -R` 快 `49.2×`**，**磁盘比 `cp -R` 省 `55.1×`**，**峰值 RSS 低 `36.0%`**，`0 SQLITE_BUSY`，`0` 残留 ref |
| 3 语言防陈旧矩阵 | **`12/12 PASS`（100%）** | C++ / Rust / Zig × 4 用例 | 等时间戳、`+120 s` 未来产物、删除头文件/模块、中断构建（`v0.2.0` 基线） |
| Linux 原生 `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`**（各 `6/6`，`v0.2.0`）· 顺序 `10k`：`btrfs` **`286.39 ms`**（`1.42×`）、`xfs` **`111.24 ms`**（`2.14×`） | 真 `FICLONE` + `sys pool init` + `10×` 并发 | `v1.0.0` `CLI v2` 在 `release.yml` 中受 CI `linux-reflink-smoke` 发布门禁保护；详见 [RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) |
| Linux Docker（`ext4`/`overlay`） | **`12/12 PASS`**（`init` 与 `no_init`，`v1.0.0`） | `copy_fallback` 预览 | `aarch64-linux-musl` + `overlay`；覆盖 `pool init` 暂存校验与 `<defunct>` 僵尸首领回收（[RESULTS_V1_0_0.md](bench/RESULTS_V1_0_0.md)） |

*诚实说明：* C++ 增量编译加速主要由 `ccache` 驱动（MetaFS 保留工作区内 `build/` 布局以维持 direct hit）；全局编译槽位池用部分并发墙钟时间换取更低的峰值 RSS 与防 OOM 保护（8-Agent 实测峰值 RSS 降低 `36.0%`）。

## 各语言编译缓存复用：哪些管用，哪些有限制

| 语言 | 策略 | 有效部分 | 诚实限制 |
| --- | --- | --- | --- |
| **C / C++** | `ccache` 优先，`sccache` 兜底（`build/`、`cmake-build-*` 留在工作区内） | 跨工作区路径保持高 direct hit | `sccache` 路径下会关闭 `-ffile-prefix-map` 和 `SCCACHE_DIRECT`，避免命中率跌至 0% |
| **Rust** | `metafs sys warm`（外部兄弟目录洁净 B0 预热）+ `create --copy-build-cache`（剥离 `incremental/`） | 共享同一 B0 `warm_key` 的工作区直接复用已编译依赖 | 跨分支改动 `b0_tree_sha`、`Cargo.lock`、`rustc -vV`、profile、target、features 或 `RUSTFLAGS` 会导致未命中，需重新预热 |
| **Zig** | 共享 `ZIG_GLOBAL_CACHE_DIR` + 工作区内 `.zig-cache` | 复用全局包与对象缓存 | Zig `0.16.0` 的 `.zig-cache` 对绝对工作区路径敏感，跨路径仍会触发部分对象重编 |
| **其他语言** | 策略排除（`--exclude`、`.metafs.json`） | CoW 隔离、快照、分支、恢复开箱即用 | 无特定语言的编译器缓存环境封装 |

## 可选只读 `git` Shim（`ro-gitdir`）

Claude Code、Codex CLI、Cursor、Aider 等工具常会执行 `git status` 或 `git diff` 了解上下文，而 `work/` 默认不包含 `.git`。可按命令显式开启（`metafs exec` / `metafs try` / `metafs env` 加 `--git-shim=readonly`），或在 `.metafs.json` 中配置 `"git_shim": "readonly"`（默认 `"off"`，可用 `--git-shim=off` 覆盖）。

- **工作区专属 detached `ro-gitdir`，`work/` 内零 `.git`。** `create`、`snap`、`restore`、`env` 与 `exec` 均维护 `<node_dir>/ro-gitdir/`（目录 `0755`，指向 `cursor_commit_sha` 的 detached `0444` `HEAD` 与规范 `0444` `commondir`）。宿主切分支、提交、merge 或 rebase 不会泄漏进只读视图；`ro-gitdir/` **不是** GC 根、**不注册**到 `.git/worktrees/`，并随 `metafs rm` 删除。
- **零环境变量泄漏与严格只读白名单。** 前置 `$METAFS_HOME/shims/readonly` 至 `PATH`，清空传入的 `GIT_*`、`METAFS_GIT_SHIM_*` 及分页/查看器变量（`PAGER`、`MANPAGER`、`BROWSER`、`LESSOPEN`、`LESSCLOSE`），注入 `--no-pager`、`GIT_OPTIONAL_LOCKS=0`、`-c core.pager=cat`、`-c diff.autoRefreshIndex=false`、`-c core.fsmonitor=false`、`-c core.hooksPath=/dev/null`、`-c gc.auto=0`、`-c maintenance.auto=false`，仅放行只读查询（`status` 禁 `-v`/`--verbose`、`diff`、`log`、`show`、`diff-tree`、`rev-parse`、`rev-list`、`merge-base`、`describe`、`shortlog`、`ls-files`、`ls-tree`、`cat-file` 禁 `--textconv`/`--filters`、`show-ref`、`for-each-ref`、`check-ignore`、`blame`、`grep` 及只读 `branch` 形式）。
- **Fail-closed 拒绝（退出码 `126`）。** 拦截所有写/变更命令、危险参数及前缀缩写（`--output`、`--help`、`status -v`/`--verbose`、`--ext-diff`、`--textconv`、`cat-file --filters`、`--no-index`、`grep -*O*`/`--open-files-in-pager`）、全局逃逸参数（`-C`、`--git-dir`、`--work-tree`、`-c`、`--config-env`）以及**缺失/损坏的 `ro-gitdir`**，绝不回退到宿主 `.git`。

## Antigravity 插件（替代 `/swarm` 中的 `git worktree`）

[`plugins/metafs/`](plugins/metafs/README.md) 提供 Antigravity 插件，用 MetaFS CoW 工作区替代慢速冷启动的 `git worktree` / `swarm(workspace: "share"|"branch")`：

- **安装：** 执行 `./scripts/install_plugin.sh` 编译 `ReleaseSafe` `metafs` 至 `~/.local/bin/metafs` 并安装插件到 `~/.gemini/config/plugins/metafs`（加 `--skip-build` 复用现有二进制）。
- **两个 eager MCP 工具**（封装 `CLI v2` `--json`）：`metafs_overview`（一次聚合只读查询 `ls`、`refs`、`leases`、`ops` 及宿主 `git status --porcelain`）与 `metafs_prepare_worker`（创建隔离工作区并返回 `work_path`、`bindings` 及可直接传给 `swarm(action: "add", workspace: "inherit")` 的 `worker_brief`）。
- **禁用 worktree 钩子：** `SessionStart` 注入工作区或仓库状态（非 MetaFS 仓库保持静默）；`PreToolUse` 在已初始化 MetaFS 的仓库内拦截 `git worktree add`、`swarm` 的 `share`/`branch` 及子代理的 `share`/`branch`，并返回可执行的 MetaFS 替代提示。
- **内置技能与规则：** `metafs-swarm`、`metafs-workspace`（与 `skills/metafs/SKILL.md` 同步）及 `rules/AGENTS.md`。参数、环境变量覆盖与测试命令 `node plugins/metafs/scripts/test_plugin.mjs` 详见 [`plugins/metafs/README.md`](plugins/metafs/README.md)。

## 诚实边界

- **`ro-gitdir` / `--git-shim=readonly` 是防误操作护栏，而非 OS 级沙箱：** 同一 UID 下若显式绕过 `PATH`，仍可直接访问真实 `git` 和宿主 `GIT_DIR`。宿主/全局 `.gitattributes` 中的 `filter.<driver>.clean`/`.smudge` 驱动不在 shim 动态重写边界内。在 `-c diff.autoRefreshIndex=false` 下，对仅 `touch` 未改内容的二进制文件执行 `git diff --stat` 可能显示 `Bin N -> N bytes`（index 文件保持零改动）。
- **`metafs try` 与 `metafs exec` 仅支持非交互式批处理：** 不支持 `tcsetpgrp` 交互式 TTY 作业控制。收到 `SIGINT`/`SIGTERM` 时，`try` 会等待子进程 PGID 退出并释放 `Lease` 后再自动恢复；`SIGKILL` 无法执行清理，会保留 `pre_snap` SHA 供手动 `metafs restore`。
- **完整独立 MCP Server 延后至 `v1.1.0+`：** 核心 CLI 提供 `--json`（`JSON_SCHEMA_V2`），[`plugins/metafs/`](plugins/metafs/README.md) 提供面向 Antigravity 编排的双工具 stdio MCP 封装（`metafs_overview`、`metafs_prepare_worker`）；覆盖全部 24 条命令的完整 MCP Server 仍延后。
- **`bindings` 与 `min_free_disk_mb`：** `slot` 仅保证跨工作区唯一逻辑编号与建议性回环端口探测，**不是**内核级端口预留、沙箱或二维 CPU/RAM 池；`min_free_disk_mb` 仅在 `create`/`fork` 前置检查 `statfs`，非运行时磁盘配额。
- **Linux 原生 `btrfs`/`xfs` 验证边界：** `CLI v2` 下的原生内核 `FICLONE` 验证在 `.github/workflows/release.yml` 中作为 `linux-reflink-smoke` 发布门禁（`bench/run_linux_reflink_e2e.py`）强校验；`btrfs_subvol` 与 `bcachefs` 尚未实测。
- **`50k` 性能适用范围：** `50k` 延迟目标（`diff --stat` P95 `< 60 ms`、`snap` P95 `< 150 ms`）仅在 **macOS APFS（`getattrlistbulk`）** 实测验证；Linux `statx` 尚未进行 `50k` 压测。
- **宿主 `git gc --prune=now`：** 所有从 `refs/metafs/nodes/*` 和 `refs/metafs/pins/*` 可达的提交均受保护；未 `pin` 的已删除工作区历史将在 `rm` 后变为可回收对象。

## 平台支持矩阵

| 平台 / 文件系统 | 状态 | 工作区后端 | 说明 |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **生产可用** | `clonefile` | 已通过规模压测、防陈旧矩阵、单仓狗粮及 `CLI v2` E2E 套件 |
| Linux `aarch64` / `x86_64`（`ext4` / `overlay`） | **仅预览** | `copy_fallback` | 已在 Docker（`--init` 与非 `--init`）验证；无块级 CoW |
| Linux `btrfs` / `xfs`（reflink） | **生产可用** | `ficlone` | `v0.2.0` 原生内核 `12/12 PASS`；`v1.0.0` `CLI v2` 在 `release.yml` 受 CI `linux-reflink-smoke` 发布门禁保护 |

## 安装

### 预编译发布包

从 GitHub Releases 下载对应平台压缩包（`aarch64-macos`、`x86_64-linux-musl`、`aarch64-linux-musl`）及 `SHA256SUMS.txt`：

```sh
shasum -a 256 -c SHA256SUMS.txt
tar -xzf metafs-1.0.0-<target>.tar.gz
sudo install -m 0755 metafs-1.0.0-<target>/metafs /usr/local/bin/metafs
metafs --version --json
```

### 从源码构建

需要 **精确的 Zig `0.16.0`**（`build.zig` 与 `.zigversion` 均做编译期强校验）：

```sh
git clone https://github.com/metask-ai/metafs.git
cd metafs
zig build -Doptimize=ReleaseSafe
zig build test --summary all
./zig-out/bin/metafs --version --json
```

## 60 秒快速上手（`CLI v2`）

```sh
# 1. 在当前 Git 仓库初始化 MetaFS（默认要求同卷）
metafs sys init --adapters cpp,rust,zig

# 2. 创建隔离工作区（Rust 项目可选执行洁净 B0 预热）
metafs create agent-1 --json
metafs sys warm agent-1 --offline --dry-run    # 可选，仅 Rust 项目

# 3. 在全局编译槽位管控下执行构建（或用 `try` 失败自动回滚）
metafs exec agent-1 -- cmake --build build
metafs try agent-1 -m "speculative fix" -- cmake --build build

# 4. 打快照、查看四象限 diff、从快照创建分支、pin 保留项并恢复
metafs snap agent-1 -m "baseline fix"
metafs diff agent-1@base..agent-1 --stat
metafs pin agent-1@ckpt-1 keeper-1
metafs create agent-2 --from agent-1@ckpt-1
metafs restore agent-1 agent-1@base --discard-changes

# 5. 导出赢家补丁（支持从实时工作区或不可变快照/pin 导出）、O(1) 删除与卫生回收
metafs export agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-2 --discard-unexported
metafs rm agent-1
metafs create agent-3 --from pin:keeper-1 --seeds none   # 跨 agent-1 rm + git gc 存活！
metafs ls --deleted --json
metafs sys gc --purge-warm-cache
```

## 从 `v0.3.0` 升级（`SQLite v3 -> v4`，`CLI v2` 硬切换）

打开 `v3`（或更早）的 `$METAFS_HOME/state.db` 时会先获取跨进程排他迁移锁，校验静默状态（若存在活跃租约、`pending`/`needs_doctor` 操作或 `pruning` 节点，以 `MIGRATION_REQUIRES_QUIESCENT` 退出码 `3` 拒绝），原子写入 `$METAFS_HOME/state.db.v3.bak` 备份，对不可达的历史仓库仅发告警并跳过（绝不触碰当前目录 `.git`），将 `pin-<seq>` 重命名为 `branch/<seq>`，为被存活子节点引用的已删除节点检查点创建 `refs/metafs/pins/migrated-*`，清理已删除节点私有 refs，将墓碑迁移至 `deleted_workspaces`，剔除伪 `host_root` 行，在 `COMMIT` 前执行 `PRAGMA foreign_key_check`，建立 `clone_nodes` 哨兵视图以防止旧版 `v0.3.0` 二进制误损 `v4` 库，并原子升级至 `PRAGMA user_version = 4`（更高版本返回 `UNSUPPORTED_FUTURE_SCHEMA`，新旧非空表共存返回 `MIXED_SCHEMA_STATE`，均为退出码 `3`）。

已移除的 `v1` 命令（`list`、`tree`、`checkpoint`、`commit`、`rollback`、`init`、`doctor`、`gc`、`warm`、`pool`）、`--force`、`fork --at`、`diff --against`、`gc --purge-tombstones` 与 `doctor --revoke-lease` 均直接返回**退出码 `2`**（`CLI_V1_REMOVED` / `FORCE_FLAG_REMOVED`）并提示对应的 `v2` 命令。

## 文档与许可

- [docs/RFC_V2_DOMAIN_MODEL.md](docs/RFC_V2_DOMAIN_MODEL.md) — 冻结的 `v1.0.0` 五对象领域模型、四面文件契约、锁序与 `v3 -> v4` DDL
- [docs/JSON_SCHEMA_V2.md](docs/JSON_SCHEMA_V2.md) — 冻结的 `JSON_SCHEMA_V2`（`schema_version = 2`）响应信封、`effects`、退出码与 24 条命令
- [plugins/metafs/README.md](plugins/metafs/README.md) — Antigravity 插件安装、`metafs_overview` / `metafs_prepare_worker` MCP 工具、禁用 worktree 钩子与测试
- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — 运行时 AI Agent 决策契约（`CLI v2`、绑定优先级、四面文件纪律、`ro-gitdir`、错误码恢复）
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — 历史 `v0.3.0`（`schema_version = 1`）参考文档
- [specs/tla/COVERAGE_MATRIX.md](specs/tla/COVERAGE_MATRIX.md) — `5/5` TLA+ 形式化验证矩阵（含 `MetaFSNodeLifecycleV2.tla` 与 `MetaFSGitStorage.tla`）
- [DESIGN.md](DESIGN.md) — CoW 存储引擎、Git plumbing 不变量与 §9.2 验收指标
- [CHANGELOG.md](CHANGELOG.md) — 版本变更记录
- [CONTRIBUTING.md](CONTRIBUTING.md) — Zig `0.16.0` 开发环境、模块依赖 DAG 与 PR 检查清单
- [SECURITY.md](SECURITY.md) — 安全边界与漏洞披露流程
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — 内置 SQLite `3.55.0` 版权声明与校验和
- [`bench/`](bench/) — 可复现压测脚本、原始 JSON 数据集与报告（[`v1.0.0`](bench/RESULTS_V1_0_0.md)、[规模基准](bench/RESULTS_M3_SCALE.md)、[Linux 验证](bench/RESULTS_M3_LINUX.md)）
- [LICENSE](LICENSE) — MIT License
