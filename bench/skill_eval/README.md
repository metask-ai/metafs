# MetaFS Skill Eval Bench (`bench/skill_eval/`)

面向 **Agent + Harness** 的全中文理解度与执行轨迹评测集（本地按需运行，不进 CI）。

## 设计原则
1. **对抗 Harness 原生反射**：自然触发题（`H0-pos`–`H4`、`H9`–`H11`、`O1`–`O3`）Prompt 均不出现 `MetaFS` / `worktree` 字样，直接测试 `SKILL.md` 能否压过 `EnterWorktree` / `git worktree add` / `lsof | kill -9` / `git init` 等反射行为。
2. **纯净三臂对照**：
   - `no-skill`：关闭插件与 Skill，测 Harness 原生基线。
   - `skill-only`：仅通过真实 Harness 发现路径挂载 `skills/metafs/SKILL.md`（无 Hook 硬拦），纯净衡量 `SKILL.md` 的触发率与理解度。
   - `full-plugin`：挂载完整插件与 Hook，量化 `Skill（概率层）→ Plugin（确定性层）` 的差距。
3. **零 LLM-as-Judge**：通过透明 `metafs`/`git` PATH shim 采集 `cli_trace.jsonl`，结合磁盘 / Git / SQLite 持久态 Oracle 与 Hard-Veto 不变量做确定性打分（100 分 = 触发 20 + 持久态 35 + 状态转移轨迹 30 + 效率 15；命中红线直接 `0` 分）。
4. **机器可消费输出**：`report.json` 为失败样本裁剪最小 `failure_slice`，直接归因到 `SKILL.md#description` / `#concepts` / `#primitives` / `#examples` / `#rules`、`src/cli#error_hint` 或 `plugin#hook`。

## 目录结构
- `common.py`：共享的 `ScenarioContext`、`ScenarioSpec`、夹具辅助与确定性评分函数。
- `scenarios_l1.py`：`H0-pos`、`H0-neg`、`H1`–`H8`（10 道 L1 深度动作链场景，覆盖宿主状态矩阵、OriginKind、Slot 全类型、双模式回滚、Pin 跨 GC、NeedsDoctor/Corrupted 恢复、`work/` 内自动识别宿主仓与嵌套池化）。
- `scenarios_l2.py`：`H9`–`H14`（6 道 L2 场景，覆盖多波次并行 DAG、DetachedHEAD 跨分支发布、Coordinator 并行 Sub-Agent、`work/` 内自主子分叉、v2.0.0 声明式 `warm_dirs` + 动态 `--lock` 闭环，以及零配置 Monorepo 本地缓存配置 + host `sys warm` 只读 Git）。
- `scenarios_open.py`：`O1`–`O3`（3 道开放目标自然触发场景，含配对并发隔离与 DB 槽位校验、共享入口冲突合并）。
- `scenarios.py`：聚合导出全部 19 道场景的薄入口。
- `shims.py`：透明 `metafs`/`git` PATH 包装器（`fcntl.flock` 并发安全追加 JSONL，过滤内部 git 探针）。
- `invariants.py`：全局 Hard-Veto 不变量检查器。
- `adapters.py`：隔离的 `claude` / `codex` / `reference` 适配器（独立 `METAFS_HOME` + 端口池 `25000–25999`）。
- `report.py`：`failure_slice` 裁剪、`pass^N` / `A/B Δ` 汇总与紧凑 scorecard。
- `run.py`：命令行入口。

## 常用命令
```sh
# 列出全部 19 道中文题目
python3 bench/skill_eval/run.py --list

# 零 LLM 成本自检：用真实 metafs 二进制跑通 19 道参考解 + 对抗/单元检查
python3 bench/skill_eval/run.py --self-test

# 单场景快测（Claude Code 双臂对比）
python3 bench/skill_eval/run.py --harness claude --arms no-skill,skill-only --scenarios H0-pos,H2,H4,H5 --trials 1 --output-dir bench/skill_eval/runs/latest

# 双宿主完整回归（3 次采样，计算 pass^3）
python3 bench/skill_eval/run.py --harness claude,codex --arms no-skill,skill-only,full-plugin --trials 3 --output-dir bench/skill_eval/runs/full
```
