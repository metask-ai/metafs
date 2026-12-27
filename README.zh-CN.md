# MetaFS

**秒级隔离工作区 + 零污染快照回滚导出 + 带资源准入与动态绑定隔离的受控执行——真实目录、无 FUSE 开销、零污染宿主仓库。**

[English](README.md) · **状态：** `v0.3.0` · macOS `aarch64` (APFS) 与 Linux `btrfs`/`xfs` (reflink) 可用 · Linux `ext4`/`overlay` 预览版 · MIT License

---

## 真正的问题：为什么在编译型仓库上并发跑 10 个 Agent 会处处踩雷

在 Python 或 TypeScript 上并发跑多个 Agent 成本很低；但在 C++、Rust、Zig 等大型编译型仓库上并发跑 8–10 个 Agent，会同时撞上五个硬问题：

1. **磁盘爆炸与冷编译税。** `git worktree` 和 `cp -R` 会完整复制每一个字节：8 个 Agent 跑在一个约 `1.6 GiB` 的单仓上，仅拷贝就要吃掉 **`13.8 GiB`** 磁盘和 **`299.96 s`**，而且每个新工作区的 `target/`、`build/` 还是空的。
2. **共享构建目录会串行或损坏，朴素克隆会产出*陈旧二进制*。** Cargo 的 `.cargo-lock` 会把并发退化成排队；CMake/Ninja manifest 相互覆盖；直接 `cp -cR` 或粗暴 `git checkout` 会留下等时间戳或未来时间戳产物，导致编译器跳过重编、输出旧二进制，甚至让 Ninja 陷入 `manifest 'build.ninja' still dirty` 死循环。
3. **无节制的并发编译会把宿主机 OOM 打爆。** 8 个 Agent 同时跑 `-j10` 就是 80 个并发编译器和链接器，RSS 峰值轻松突破 `6.8–10+ GiB`，一旦对 Agent 发 `SIGKILL`，还会留下孤儿编译进程树。
4. **FUSE / 虚拟分层文件系统拖垮编译器。** 一次编译会触发数十万次 `stat`、`open`、`readlink` 和 `mmap`。走用户态 FUSE 必须承受持续的 VFS 税，在 macOS 上还要面对内核扩展摩擦。
5. **宿主仓库被污染，且缺乏投机式分支回溯。** Agent 工作流需要“打快照 → 回溯 → 从 `ckpt-N` 分叉 → 丢弃 9 个死胡同 → 只导出赢家补丁”，同时保持开发者自己的工作区、`HEAD` 和 `git status` 纹丝不动。

## MetaFS 怎么解决（无 FUSE）

- **内核级 CoW 真实目录。** 在 macOS APFS 上调用 `clonefileat`，在 Linux `btrfs`/`xfs` 上调用 `FICLONE`（`ext4`/`overlay` 下显式退化为 `copy_fallback`）。没有用户态 VFS 层，编译器、链接器和调试器直接跑在原生文件系统上。
- **外部 Git 索引与 O(1) 收敛隐藏引用。** 每个工作区在 `$METAFS_HOME` 中持有独立的 Git index，宿主侧引用收敛为 `refs/metafs/nodes/<node_id>/base` 加单条前进的 `head`（仅在回滚分叉时按需创建 `pin-<seq>`），并通过崩溃安全的 Fast-Delete / Fast-Rewind GC 回收（`50` 次线性快照仅需 **`2` 条 ref** 而非 `51` 条）。已通过 **`3/3` 个 TLA+ 规约**（TLC、`0` 错误 / `100%` 动作覆盖）及 **`20×20` 并发压测**（`bench/test_track3_ref_stress.py`，并发宿主 `git gc`、静默期 `git pack-refs --all && git gc --prune=now && git fsck --strict --full`、`0` 残留 ref）验证。在显式执行 `metafs commit` 前，宿主仓库的工作树、`HEAD`、索引和分支完全不受影响。
- **策略驱动的按语言缓存隔离。** 明确区分源码、被忽略的种子文件（`.env.local`、本地配置）和构建临时目录（`build/`、`cmake-build-*`、`target/`、`.zig-cache/`、`zig-out/`），避免缓存互相污染。
- **四分类 diff-only 防陈旧回滚。** 只还原有变化的受跟踪文件，保留种子文件与构建产物，把还原文件 mtime 抬高到产物之上，并把未来时间戳的构建产物（`> now + 1s`）钳制到 `now - 2s`，避免 Ninja/Cargo/Zig 漏编或因时钟偏移死循环。
- **SQLite WAL 全局编译槽位池、统一活性判定与受控运维恢复。** 通过持久化进程组（`PGID`）租约、`op_journal.pid_start_time_ms` PID 复用检测、只读 `metafs leases [--json]`、带审计告警的显式 `metafs doctor --revoke-lease <slot_id> --ack-unsafe`、嵌套 pooled `exec` 拒绝（`NESTED_POOLED_EXEC`，退出码 `3`）及 Linux `getdents64` `/proc` 僵尸首领扫描，统一管控 CPU/内存资源准入。
- **动态工作区绑定与磁盘空间下限守卫。** 可选 `.metafs.json` `"bindings"` 为每个仓库分配最小可用 `slot`（`port_base = base + slot * stride`），在 `work/` 外物化只读（`0444`）`bindings.json` / `bindings.env` 与独占 `dirs`（随 `metafs rm` 删除），对回环端口执行非阻塞探测告警，保护 `METAFS_*`/`GIT_*`/`PATH`/适配器变量，并在 `fork` 时重新分配新绑定。`min_free_disk_mb`（默认 `512`）在 `create`/`fork` 前通过 `statfs` 校验剩余空间（`DISK_SPACE_LOW`，退出码 `5`）。

*诚实边界：* `bindings` 提供的是**跨工作区唯一分配与回环探测**，**不是**内核级端口预留、OS 级安全沙箱、具名令牌或二维 CPU/RAM 池。端口被占用时 `metafs exec` 只告警不阻塞；`min_free_disk_mb` 仅在 `create`/`fork` 前置检查剩余空间，不提供运行时磁盘配额。

```text
  宿主 Git 仓库（工作树、HEAD、index、分支全程不受影响）
        │
        │  clonefileat (APFS) / FICLONE (btrfs/xfs) / copy_fallback
        ├──► $METAFS_HOME/repos/<id>/nodes/
        │       ├── agent-1/work/     (真实目录，独立 index，refs/metafs/*)
        │       ├── agent-2/work/     (fork --at ckpt-N，种子文件回溯补齐)
        │       └── agent-N/work/     (淘汰死胡同 -> rm + 单次 gc)
        │
        ├──► 语言缓存层               (ccache/sccache · 预热 Rust target/ · ZIG_GLOBAL_CACHE_DIR)
        └──► SQLite WAL 状态库        (节点谱系 · op_journal · 全局编译槽位池)
```

| 能力 | **MetaFS** | `git worktree` | 手动 `cp -cR` (APFS) | FUSE / OverlayFS |
| --- | --- | --- | --- | --- |
| 10k 文件创建耗时 | **275–318 ms P95**（CoW + Method B） | 全量 checkout + 重建索引 | 拷贝快，Git 隔离需手工 | 挂载快，但有 VFS 开销 |
| 宿主仓库隔离 | **零污染**（`refs/metafs/*` + 外部索引） | 共享 worktree/锁元数据 | 容易弄坏共享 `.git` | 存在上下层陈旧风险 |
| 从历史快照分叉（`--at ckpt-N`） | **内置**（含种子文件回溯） | 手工建分支再拷贝 | 手工 | 手工管理快照 |
| 防陈旧构建回滚 | **内置**（四分类 diff + mtime 钳制） | 粗暴 checkout | 无 | 无 |
| 编译 / 链接 I/O 路径 | **原生文件系统** | 原生文件系统 | 原生文件系统 | 用户态 VFS 税 |
| 全局编译槽位池 | **内置**（SQLite WAL + PGID 租约 + `leases` + 嵌套保护） | 无 | 无 | 无 |
| 动态绑定与磁盘守卫 | **内置**（`slot` / 端口 / `runtime/` + `min_free_disk_mb`） | 手工 | 手工 | 手工 |

## 实测数据（不注水）

所有数据均由 [`bench/`](bench/) 下的可复现脚本在 Apple M5（10 核、32 GiB 内存、macOS APFS）、原生 Ubuntu 22.04 `x86_64`（`6.8.0-101-generic`、8 核、31 GiB 内存、loopback `btrfs`/`xfs`）和 Docker（`linux/arm64`、`overlay`）上实测得出。

| 基准项 | 实测结果 | 对照 / 目标 | 说明 |
| --- | --- | --- | --- |
| `10k` 文件 `create`（Method B） | **274.60–317.55 ms P95** | 目标 `< 1,000 ms`（**PASS**） | `274.60 ms`（`loadavg_1m=9.03`，独立运行）；`317.55 ms`（`loadavg_1m=4.57`，与发布构建并行） |
| `10×` 并发 `10k create` | **1.61–2.13 s 总耗时**，**1.01–1.20× APFS**，**`0 SQLITE_BUSY`** | 目标 `< 1.5×` 物理占用（**PASS**） | `10/10 ok`，全部走 Method B |
| `50k` 文件 `diff --stat` / `checkpoint` | **`53.39 ms` / `84.92 ms` P95**（`17a64b7`，`loadavg_1m=9.65`） | `< 60 ms` / `< 150 ms`（视负载；仅测 macOS APFS） | 纯 Zig `index_fast` + Darwin `getattrlistbulk` + Tier 0/1/2（`0dfd679` `5/5` `tier1_inplace`）。高负载下 `diff --stat` P95 会超过 `60 ms`（`17a64b7` `load=15.05`：`63.59/98.66 ms`；同机配对复测：`0dfd679` `74.72/78.56 ms` 与 `136.19/140.23 ms` 优于 `17a64b7` `79.76/92.26 ms` 与 `136.79/166.20 ms`）。Linux `statx` 尚未测 `50k`。 |
| 大型 Zig 单仓（约 `1.6 GiB`，8 Agent） | **`6.10 s` 创建** · **`250.65 MiB` APFS** · **`4,402 MiB` 峰值 RSS** | `cp -cR`：`129.89 s`（`6,881 MiB` RSS）· `cp -R`：`299.96 s`（`13,818 MiB`） | **创建比 `cp -cR` 快 `21.3×`、比 `cp -R` 快 `49.2×`**，**磁盘比 `cp -R` 省 `55.1×`**，**峰值 RSS 低 `36.0%`**，`0 SQLITE_BUSY`，`0` 残留 ref，`0` 宿主污染 |
| 3 语言防陈旧矩阵 | **`12/12 PASS`（100%）** | C++ / Rust / Zig × 4 用例 | 等时间戳、`+120 s` 未来产物、删除头文件/模块、中断构建 |
| Linux 原生 `btrfs` / `xfs (reflink=1)` | **`12/12 PASS`**（各 `6/6`）· 顺序 `10k`：`btrfs` **`286.39 ms`**（`1.42×`）、`xfs` **`111.24 ms`**（`2.14×`） | 真 `FICLONE` + `pool init` + `10×` 并发 | `5×40 MiB` 随机块：`btrfs` `0.006×`、`xfs` `0.0038×` · `10×` 并发 `10k`：`0 SQLITE_BUSY`，`btrfs` `Data +8.85 MB`（`0.1733×`、`Metadata DUP +53.62 MB × 2`、原始 `statvfs 2.2737×`、`filefrag 20/20 shared`、`2.41 s`），`xfs` 原始 `statvfs 68.67 MB`（`1.3448× < 1.5×`，loopback 下耗时 `5.74 s`）· 详见 [RESULTS_M3_LINUX.md](bench/RESULTS_M3_LINUX.md) |
| Linux Docker（`ext4`/`overlay`） | **`12/12 PASS`**（`--init` 与非 `--init`） | `copy_fallback` 预览 | 覆盖 `pool init` 路径/权限/私有暂存校验及 `<defunct>` 僵尸首领回收 |

*诚实说明：* C++ 的增量编译加速主要由 `ccache` 驱动（MetaFS 的价值在于保留工作区内 `build/` 布局以维持 direct hit）；全局编译槽位池是用部分并发墙钟时间换取更低的峰值 RSS 和防 OOM 能力（8-Agent 实测峰值 RSS 降低 `36.0%`）。

## 各语言编译缓存复用：哪些管用，哪些有限制

| 语言 | 策略 | 有效部分 | 诚实限制 |
| --- | --- | --- | --- |
| **C / C++** | `ccache` 优先，`sccache` 兜底（`build/`、`cmake-build-*` 留在工作区内） | 跨工作区路径保持高 direct hit | `sccache` 路径下会关闭 `-ffile-prefix-map` 和 `SCCACHE_DIRECT`，避免命中率跌至 0% |
| **Rust** | `metafs warm`（外部兄弟目录洁净 B0 预热）+ `fork --copy-build-cache`（剥离 `incremental/`） | 共享同一 B0 `warm_key` 的工作区直接复用已编译依赖 | 跨分支改动 `b0_tree_sha`、`Cargo.lock`、`rustc -vV`、profile、target、features 或 `RUSTFLAGS` 会导致未命中，需重新预热 |
| **Zig** | 共享 `ZIG_GLOBAL_CACHE_DIR` + 工作区内 `.zig-cache` | 复用全局包与对象缓存 | Zig `0.16.0` 的 `.zig-cache` 对绝对工作区路径敏感，跨路径仍会触发部分对象重编 |
| **其他语言** | 策略排除（`--exclude`、`.metafs.json`） | CoW 隔离、快照、分叉、回滚开箱即用 | 无特定语言的编译器缓存环境封装 |

## 可选只读 `git` Shim

Claude Code、Codex CLI、Cursor、Aider 等工具常会执行 `git status` 或 `git diff` 了解上下文，而 `work/` 默认不包含 `.git`。可按命令显式开启（`metafs exec` / `metafs env` 加 `--git-shim=readonly`），或在 `.metafs.json` 中设置 `"git_shim": "readonly"`（默认保持 `"off"`，并可用 `--git-shim=off` 覆盖仓库配置）。

- **`work/` 内零 `.git`，无环境变量泄漏。** 开启时，MetaFS 会把 `$METAFS_HOME/shims/readonly`（内含指向 `metafs` 的 multi-call `git` 符号链接）前置到 `PATH`，仅注入 `METAFS_GIT_SHIM_*` 变量，绝不向子 shell 泄漏 `GIT_DIR`、`GIT_WORK_TREE` 或 `GIT_INDEX_FILE`。在被 shim 包裹的 shell 中再次调用 `metafs` 时，内部 Git plumbing 会自动剥离 shim 目录并直连真实 `git`。
- **白名单只读查询，零污染索引与宿主 `.git`。** 启动前清空传入的 `GIT_*`、`METAFS_GIT_SHIM_*` 及分页/外部查看器变量（`PAGER`、`MANPAGER`、`BROWSER`、`LESSOPEN`、`LESSCLOSE`），校验 `cwd` 位于 `work/` 内，注入 `--no-pager`、`GIT_OPTIONAL_LOCKS=0`、只读 `-c` 覆写（`core.pager=cat`、`core.fsmonitor=false`、`core.hooksPath=/dev/null`、`gc.auto=0`、`maintenance.auto=false`）、`--no-ext-diff` + `--no-textconv`（用于 `diff`/`log`/`show`/`diff-tree`）及 `--no-textconv`（用于 `blame`），仅放行 `status`（禁 `-v`/`--verbose`）、`diff`、`log`、`show`、`diff-tree`、`rev-parse`、`rev-list`、`merge-base`、`describe`、`shortlog`、`ls-files`、`ls-tree`、`cat-file`（禁 `--textconv`/`--filters`）、`show-ref`、`for-each-ref`、`check-ignore`、`blame`、`grep` 及只读 `branch` 形式（`--show-current`、`--list`、`-a`/`-r`/`-v` 等；位置参数必须显式带 `--list`）。
- **Fail-closed 拒绝（退出码 `126`）。** 拦截所有写/变更命令（`commit`、`checkout`、`switch`、`reset`、`clean`、`push`、`pull`、`merge`、`rebase`、`stash`、`add`、`rm`、`tag`、`config`、`worktree` 等）、变更型 `branch` 用法、危险参数及其 `parse-options` 前缀缩写（任意子命令的 `--output`/`--help`、`status -v`/`--verbose`、`--ext-diff`、`--textconv`、`cat-file --t*`/`--filters`、`diff`/`grep --no-ind*`、`grep` `-O`/组合 `-*O*`/`--op*`）以及全局逃逸参数（`-C`、`--git-dir`、`--work-tree`、`-c`、`--config-env` 等），并在 `stderr` 提示改用 `metafs checkpoint`、`rollback`、`fork`、`commit`。

*诚实说明与架构边界：*
- `--git-shim=readonly` 是防止 AI Agent 误操作的**护栏**，而**不是** OS 级安全沙箱：同一 UID 下若显式绕过 `PATH`，仍可直接访问真实 `git` 和宿主 `GIT_DIR`。宿主/全局 gitconfig 中预先配置的 `filter.<driver>.clean`/`.smudge` 驱动不会在 `status`/`diff`/`blame` 时动态重写（仅拦截显式的 `cat-file --filters` 与 `--textconv`）。在 `-c diff.autoRefreshIndex=false` 下，经 shim 对“仅 `touch` 未改内容”的二进制文件执行 `git diff --stat` 可能显示 `Bin N -> N bytes`（但 index 文件保持零改动）。
- 当前 shim 中的 `HEAD` 指向宿主机当前 `HEAD`；工作区专属虚拟只读 `gitdir` 计划在 `v0.2.1` 提供。
- 存在活跃工作区时，请**勿**对宿主仓库手动执行 `git gc --prune=now`。
- `metafs exec` 仅支持**非交互式命令**（不支持 `tcsetpgrp` 交互式 TTY 作业控制）。

## 平台支持矩阵

| 平台 / 文件系统 | 状态 | 工作区后端 | 说明 |
| --- | --- | --- | --- |
| macOS `aarch64` / APFS | **生产可用** | `clonefile` | 已完整通过规模压测、防陈旧矩阵、真实单仓狗粮及 E2E 1–25 |
| Linux `aarch64` / `x86_64`（`ext4` / `overlay`） | **仅预览** | `copy_fallback` | 已在 Docker（`--init` 与非 `--init`）通过 `12/12`；无块级 CoW |
| Linux `btrfs` / `xfs`（reflink） | **生产可用** | `ficlone` | 已在 Ubuntu 22.04 `x86_64`（`6.8.0-101-generic`）原生内核通过 **`12/12 PASS`**，涵盖并行遍历、`pool init`（XFS `-m reflink=1`）、防陈旧（`cpp`/`rust`）、`SIGKILL` 回收与 `10k` 压测（默认 `btrfs` `Metadata, DUP` 对 100k 小 inode 有 `2×` 物理元数据开销；`xfs` 1G loopback 下 `10×` 并发耗时 `5.74 s`；`btrfs_subvol` 与 `bcachefs` 尚未实测） |

## 安装

### 预编译发布包

从 GitHub Releases 下载对应平台压缩包（`aarch64-macos`、`x86_64-linux-musl`、`aarch64-linux-musl`）及 `SHA256SUMS.txt`：

```sh
shasum -a 256 -c SHA256SUMS.txt
tar -xzf metafs-0.3.0-<target>.tar.gz
sudo install -m 0755 metafs-0.3.0-<target>/metafs /usr/local/bin/metafs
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

## 60 秒快速上手

```sh
# 1. 在当前 Git 仓库初始化 MetaFS（默认要求同卷）
metafs init --adapters cpp,rust,zig

# 2. 创建隔离工作区（Rust 项目可选执行洁净 B0 预热）
metafs create agent-1 --json
metafs warm agent-1 --offline --dry-run    # 可选，仅 Rust 项目

# 3. 在全局编译槽位与缓存环境变量管控下执行构建
metafs exec agent-1 -- cmake --build build

# 4. 打快照、从历史分叉、回滚且不清空构建缓存
metafs checkpoint agent-1 -m "baseline fix"
metafs fork agent-1 agent-2 --at ckpt-1
metafs rollback agent-1 --to base

# 5. 只把赢家导出到分支，淘汰死胡同并回收引用与缓存
metafs commit agent-1 --branch metafs/agent-1 -m "feat: winner"
metafs rm agent-2 --force
metafs rm agent-1
metafs gc --purge-tombstones --purge-warm-cache
```

## 已知限制与路线图

- **`50k` 适用边界与回滚耗时：** `50k` 性能目标（`diff --stat` P95 `< 60 ms`、`checkpoint` P95 `< 150 ms`）仅在 **macOS APFS（`getattrlistbulk`）** 上实测验证；Linux `statx` 路径**尚未**进行 `50k` 压测。在 macOS `17a64b7`（`loadavg_1m=9.65`）下，`50k diff --stat` P95 为 `53.39 ms`、`checkpoint` P95 为 `84.92 ms`；高负载下 `diff --stat` P95 会超过 `60 ms`（`17a64b7` `load=15.05`：`63.59 ms`；`0dfd679` `loadavg 5.52/13.54/19.31`：`78.71 ms`，同机配对复测 `78.56 ms` 优于 `17a64b7` `92.26 ms`，`5/5` 命中 `tier1_inplace`；详见 [bench/RESULTS_M3_SCALE.md](bench/RESULTS_M3_SCALE.md)）。`50k rollback --to base` 视负载约 `1.8–3.1 s`。
- **Zig `0.16.0` 跨路径 `.zig-cache`：** 不同绝对路径工作区之间仍会触发部分对象重编。
- **后续路线图：**
  - 支持 `metafs create --ref <branch|tag|sha>` 直接从任意 Git 引用创建工作区。
  - 补充 `bcachefs` / `btrfs_subvol` 原生内核验证，并降低 `xfs` 在 loopback 下的 `10×` 并发 `10k` 元数据竞争开销。
  - 扩展更多语言适配器（Go、Python/Node 原生扩展），继续优化 `50k` 回滚耗时并补测 Linux `50k` 基准。

## 文档与许可

- [skills/metafs/SKILL.md](skills/metafs/SKILL.md) — 运行时 AI Agent 决策契约（动态绑定覆盖优先级、四面文件纪律、`--no-slot` 与 pooled `exec` 分工、错误码恢复表）
- [DESIGN.md](DESIGN.md) — 架构设计、CoW 存储引擎、SQLite WAL 模式、Git plumbing 不变量与 §9.2 验收指标
- [docs/JSON_SCHEMA_V1.md](docs/JSON_SCHEMA_V1.md) — 冻结的 v1 `--json` 响应信封、退出码与全部命令字段
- [CHANGELOG.md](CHANGELOG.md) — 版本变更记录
- [CONTRIBUTING.md](CONTRIBUTING.md) — Zig `0.16.0` 开发环境、模块依赖 DAG 与 PR 检查清单
- [SECURITY.md](SECURITY.md) — 安全边界与漏洞披露流程
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — 内置 SQLite `3.55.0` 版权声明与校验和
- [`bench/`](bench/) — 可复现压测脚本、原始 JSON 数据集与报告（[规模基准](bench/RESULTS_M3_SCALE.md)、[Linux Docker 验证](bench/RESULTS_M3_LINUX.md)）
- [LICENSE](LICENSE) — MIT License
