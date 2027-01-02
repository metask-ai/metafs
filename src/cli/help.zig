//! Rich CLI v2 reference documentation for `metafs --help`, `metafs <cmd> --help`,
//! and `metafs help config`. Keeps常驻 SKILL.md tiny while keeping flags, schema,
//! and cold-path rules version-locked inside the binary.

const std = @import("std");
const args_mod = @import("args.zig");

fn stripUsagePrefix(comptime s: []const u8) []const u8 {
    const prefix = "usage: ";
    return if (std.mem.startsWith(u8, s, prefix)) s[prefix.len..] else s;
}

pub const root_usage =
    "metafs - Four-dimensional Git workspace, cache, resource, and trajectory orchestrator (CLI v2)\n\n" ++
    "Isolation: (Workspace & Snapshot DAG)\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_init) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.create) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.fork) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.snap) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.restore) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.export_cmd) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.rm) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.pin) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.unpin) ++ "\n\n" ++
    "Cache: (WarmDir)\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_warm) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_gc) ++ "\n\n" ++
    "Resource: (Slot, Lease & HostEnvelope)\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.exec) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.try_cmd) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.leases) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_lease_revoke) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_resources_ls) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_resources_release) ++ "\n\n" ++
    "Trajectory: (Step, Observe & Repair)\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.status) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.log) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.ls) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.show) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.diff) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.refs) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.ops) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.env) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_doctor) ++ "\n\n" ++
    "Other:\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.sys_pool_init) ++ "\n" ++
    "  " ++ stripUsagePrefix(args_mod.usage.update) ++ "\n" ++
    "  metafs help config [--json]\n" ++
    "  metafs version [--json] | metafs --version [--json]\n\n" ++
    "Addressing:\n" ++
    "  Live tree:  host | <ws> | id:<node_id>\n" ++
    "  Snapshot:   <tree>@base|cursor|tip|ckpt-N | host@<rev> | pin:<name> | <sha>\n" ++
    "  Diff range: <a>..<b>  (bare `diff <ws>` == `<ws>@base..<ws>`)\n\n" ++
    "More help:\n" ++
    "  Run `metafs help <cmd>` or `metafs <cmd> --help` for flags, behavior, and examples.\n" ++
    "  Run `metafs help config` for `.metafs.json` / `.metafs/config.json` v2 schema & cache rules.\n";

const help_config =
    "Two config layers (both strictly validated; unknown keys fail closed):\n" ++
    "  1. <repo>/.metafs.json         committed, team-shared defaults\n" ++
    "  2. <repo>/.metafs/config.json  gitignored, machine-local overrides (prefer for local tuning)\n\n" ++
    "Merge semantics:\n" ++
    "  - Object sections (`paths`, `build`, `resources`, `bindings`, `slots`) deep-merge onto `.metafs.json`.\n" ++
    "  - Array fields (`exclude_dirs`, `warm_dirs`) REPLACE `.metafs.json` wholesale (do not expect append).\n\n" ++
    "Fields (version: 2):\n" ++
    "  exclude_dirs       string[]  Disposable outputs (zig-out, dist, .pytest_cache). Skipped on\n" ++
    "                               clone/diff/snap.\n" ++
    "  warm_dirs          [{ path, exclude?, max_mb? }]\n" ++
    "                               CoW-reusable build caches — e.g. Cargo `target` (`exclude: [\"debug/incremental\", \"tmp\"]`)\n" ++
    "                               and Zig `.zig-cache` (`exclude: [\"tmp\"]`, where C/object subtrees in `.zig-cache/o`\n" ++
    "                               reuse across workspace paths via CoW, ~1.4-3.9x faster on C/SQLite-heavy builds,\n" ++
    "                               even though Zig's root manifest still re-links).\n" ++
    "                               - `exclude` entries are RELATIVE TO `warm_dirs[].path`, NOT repo root.\n" ++
    "                               - Auto-excluded from clone/diff/snap (do not duplicate in `exclude_dirs`).\n" ++
    "                               - Paths cannot overlap or traverse symlinks.\n" ++
    "                               - Snapshots live under `.metafs/warm/dirs/<slug>/`; seeded on `create` and\n" ++
    "                                 pooled `exec`, auto-harvested only after clean pooled `exec` (exit 0).\n" ++
    "                               - Even if host has the dir on disk, `create --from host` starts cold (`miss`)\n" ++
    "                                 until warmed via `metafs sys warm`, `--copy-build-cache`, or clean pooled `exec`.\n" ++
    "                               - `data.warm_cache[].status == \"hit\"` confirms CoW seeding, NOT compiler reuse.\n" ++
    "  build              { mem_per_job_mb?, max_jobs_per_ws?, warm_max_mb? }\n" ++
    "                               `warm_max_mb` defaults to 4096 (0 disables warm cache pruning/eviction).\n" ++
    "  resources          { \"<name>\": <capacity> }\n" ++
    "                               Dynamic lock capacities for `exec --lock <name>[:count]` (default cap: 1).\n" ++
    "  slots              { \"<key>\": { kind: \"port\"|\"pool\"|\"template\"|\"const\", ... } }\n" ++
    "                               Per-workspace KV allocations injected as `METAFS_SLOT_<UPPER_KEY>` (freed on `rm`).\n" ++
    "                               `port` allocates 20000-29999 via `~/.metafs/resources.db`; `pool` picks from `values`;\n" ++
    "                               `template` expands `${slots.<key>}`/`${slot}`/`${namespace}`/`${ws_name}`/`${node_id}`.\n" ++
    "  bindings           { port_pool?: { base, stride }, ports?: string[], dirs?: string[],\n" ++
    "                       shared?: { \"<k>\": { path, mode?: \"ro\"|\"rw\" } }, env?: { \"<K>\": \"<tpl>\" } }\n" ++
    "                               Materialized in `$METAFS_BINDINGS_FILE` (mode 0444). External `shared` paths\n" ++
    "                               are never deleted on `rm`.\n" ++
    "  paths              { seed_include?: string[], ephemeral_exclude?: string[] }\n" ++
    "  min_free_disk_mb   integer   Default 512 (0 disables `statfs` floor check on create/fork).\n" ++
    "  git_shim           \"off\" | \"readonly\"  Default \"off\" (overridable per `exec` via --git-shim=...).\n\n" ++
    "Minimal local cache config (`.metafs/config.json`):\n" ++
    "  {\"version\":2,\"exclude_dirs\":[\"dist\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"debug/incremental\",\"tmp\"]}],\"resources\":{\"db\":1}}\n\n" ++
    "Full v2 example:\n" ++
    "  {\"version\":2,\"exclude_dirs\":[\"zig-out\",\"dist\"],\"warm_dirs\":[{\"path\":\"target\",\"exclude\":[\"debug/incremental\",\"tmp\"],\"max_mb\":2048},{\"path\":\".zig-cache\",\"exclude\":[\"tmp\"],\"max_mb\":1024}],\"build\":{\"warm_max_mb\":4096},\"resources\":{\"gpu\":2,\"db\":1},\"slots\":{\"api_port\":{\"kind\":\"port\",\"scope\":\"host\"},\"db\":{\"kind\":\"pool\",\"scope\":\"project\",\"values\":[\"pg-a\",\"pg-b\"]},\"url\":{\"kind\":\"template\",\"value\":\"http://127.0.0.1:${slots.api_port}\"}}}\n";

const help_create =
    "Creates a native CoW workspace at `<repo>/.metafs/nodes/<id>/work` (no `.git` inside `work/`).\n" ++
    "Never modifies the host working tree, index, or HEAD.\n\n" ++
    "Key flags:\n" ++
    "  --from <ref>          Source tree or snapshot (default: host). Supports host, host@<git-rev> (e.g. host@metafs/review-a),\n" ++
    "                        <ws>, <ws>@<sel>, pin:<name>, <sha>.\n" ++
    "  --seeds <tree|none>   Ignored seed files to inherit (host | <ws> | none). REQUIRED when --from is pin:<name> or <sha>\n" ++
    "                        (`host@<git-rev>` inherits host seeds automatically).\n" ++
    "  --copy-build-cache    CoW-clone ephemeral build dirs from source tree. Without `sys warm` or this flag, a declared\n" ++
    "                        `warm_dirs` path starts cold (`status: \"miss\"`) even if host already has it on disk.\n" ++
    "  --no-snap-source      Fail instead of auto-snapping a dirty source workspace.\n" ++
    "  --require-clean       Fail if the source tree mutates during the clone window.\n" ++
    "  --config <path>       Override `.metafs.json` / `.metafs/config.json` lookup for this create.\n" ++
    "  --exclude <pat>       Extra ephemeral dir exclusion pattern.\n" ++
    "  --allow-cross-fs-copy Allow full byte copy fallback if CoW reflink is unavailable.\n\n" ++
    "Notes:\n" ++
    "  Inspect `data.warm_cache[]` in `--json` output: `status: \"hit\"` confirms CoW seeding succeeded,\n" ++
    "  NOT that the compiler itself reused cached artifacts.\n\n" ++
    "Example:\n" ++
    "  metafs create fix-a --from host --json\n" ++
    "  metafs create review-a --from host@metafs/review/fix-a --json\n" ++
    "  metafs create recover --from pin:v1-anchor --seeds host --json\n";

const help_exec =
    "Runs `<cmd...>` inside `<ws>/work` with lifecycle-bound bindings (`METAFS_SLOT_*`, `$METAFS_BINDINGS_FILE`).\n" ++
    "Live `exec` streams child stdout/stderr directly and preserves child exit code (use `--json` only for `--dry-run` or errors).\n\n" ++
    "Key flags:\n" ++
    "  --jobs N                 Override pooled build concurrency (default caps at max(1, global_max / 2), or `build.max_jobs_per_ws`).\n" ++
    "  --no-slot                Skip pooled build slot (use for outer shells, agents, dev servers, and lightweight reads).\n" ++
    "                           NEVER bypass SLOT_TIMEOUT on heavy builds with --no-slot.\n" ++
    "  --lock <name>[:count]    Acquire dynamic resource lock(s) in deadlock-free alphabetical order (default count: 1,\n" ++
    "                           default cap: 1; raise via `resources` in config). Exports canonical `METAFS_LOCKS`.\n" ++
    "  --slot-wait-timeout S    Wait timeout for pooled build slot (default: 300s).\n" ++
    "  --lock-wait-timeout S    Wait timeout for dynamic `--lock` (default: 300s).\n" ++
    "  --git-shim=readonly|off  `readonly` attaches detached `ro-gitdir` (read-only git works; mutating git exits 126).\n\n" ++
    "Env & Cache:\n" ++
    "  Pooled `exec` sets `METAFS_BUILD_JOBS`, `CARGO_BUILD_JOBS`, `CMAKE_BUILD_PARALLEL_LEVEL`, and `MAKEFLAGS`\n" ++
    "  (opportunistic idle burst up to `global_max` when `used_pooled == 0` and static/live RAM covers `peer_reserve`;\n" ++
    "  pass `--jobs N` or live `.metafs/config.json` `build.max_jobs_per_ws` for hard ceilings).\n" ++
    "  Do NOT nest pooled `exec` when `METAFS_LEASE_MODE=pooled` (triggers `NESTED_POOLED_EXEC`).\n" ++
    "  Declared `warm_dirs` are disposable metadata-fingerprinted hints lazily seeded before pooled `exec` and\n" ++
    "  harvested non-blockingly in the background ONLY after clean pooled exit 0.\n\n" ++
    "Example:\n" ++
    "  metafs exec fix-a --git-shim=readonly --lock db -- cargo test\n" ++
    "  metafs exec fix-a --no-slot --git-shim=readonly -- claude -p \"<task>\"\n";

const help_sys_warm =
    "Populates declared `warm_dirs` under `.metafs/warm/dirs/<slug>/` by running `<cmd...>` once.\n" ++
    "Requires `warm_dirs` in `.metafs.json` or `.metafs/config.json` (see `metafs help config`).\n\n" ++
    "Modes:\n" ++
    "  default / --from host  Clones host into `.metafs/warm/.tmp-stage-<pid>-<seq>/{work,ro-gitdir,index}` and runs\n" ++
    "                         under the read-only `git` shim (read-only `git rev-parse` works; host is never modified).\n" ++
    "  <ws> / --from <ws>     Runs inside existing workspace `<ws>` under `--git-shim=readonly`, then harvests.\n\n" ++
    "Flags:\n" ++
    "  --jobs N, --no-slot, --lock <name>[:count], --lock-wait-timeout S  Same semantics as `metafs exec`.\n" ++
    "  --json                 Redirects child stdout to stderr so stdout stays a single-line JSON envelope.\n\n" ++
    "Example:\n" ++
    "  metafs sys warm --from host --json -- cargo test --no-run\n";

const help_export =
    "Writes a workspace or snapshot's net diff as one clean commit onto a host branch without touching\n" ++
    "the host working tree, index, or HEAD (works on detached HEAD too).\n\n" ++
    "Key flags:\n" ++
    "  --branch metafs/<name>   Target branch (default namespace guard; override with --allow-branch-namespace).\n" ++
    "  -m <msg>                 Commit message.\n" ++
    "  --onto head|base         Live `export <ws>` anchors at `public_base_sha` for clean sibling merges.\n" ++
    "                           Exporting an immutable/pinned snapshot defaults to `--onto head` (full tree);\n" ++
    "                           pass `--onto base` for delta only.\n" ++
    "  --overwrite-ref          Replace an existing target branch ref.\n\n" ++
    "Example:\n" ++
    "  metafs export fix-a --branch metafs/fix-a -m \"fix: approach A\" --json\n" ++
    "  git cherry-pick metafs/fix-a\n";

const help_restore =
    "Restores Versioned (tracked + non-ignored untracked) files in `<ws>` to `<snapshot>` (gitignored seeds,\n" ++
    "local-ignored files, and live slot/port bindings survive restore).\n" ++
    "Refuses on the workspace currently hosting an active `exec` session (`ACTIVE_LEASE`).\n\n" ++
    "Key flags:\n" ++
    "  --snap-first       Snapshot current changes before restoring (safe default choice).\n" ++
    "  --discard-changes  Discard unsnapped tracked and untracked changes.\n" ++
    "  --clean-ignored    Also remove post-clone ignored files.\n" ++
    "  --clean-build      Also wipe ephemeral build dirs (`warm_dirs` + `exclude_dirs`) in-place; next pooled `exec` re-seeds.\n";

const help_snap =
    "Creates an immutable Git commit snapshot of tracked and non-ignored untracked files under `refs/metafs/nodes/<id>/*`.\n" ++
    "Gitignored seeds and ephemeral build dirs are skipped.\n" ++
    "Example: metafs snap fix-a -m \"passing tests\" --json\n";

const help_rm =
    "Deletes `<ws>`, releases its slots/bindings, and drops node roots while leaving pinned snapshots intact.\n" ++
    "Refuses when unexported work exists unless `--discard-unexported` is passed; protected by `ACTIVE_LEASE`.\n";

const help_pin =
    "Pins `<snapshot>` (e.g. `<ws>@cursor`, `<ws>@ckpt-1`, or `<sha>`) under `refs/metafs/pins/<name>` so it survives `rm` and `git gc`.\n" ++
    "Note: `pin` does not mark `<ws>` exported; pass `--discard-unexported` to `rm` when parking an unexported workspace.\n" ++
    "Pass `--overwrite-ref` to retarget an existing pin name.\n";

const help_unpin =
    "Removes `refs/metafs/pins/<name>` so unreachable snapshots can be reclaimed by `git gc`.\n";

const help_diff =
    "Shows diff across `<a>..<b>` without touching host or workspace indexes. Bare `diff <ws>` == `<ws>@base..<ws>`.\n" ++
    "Pass `--stat` for a compact file summary.\n";

const help_status =
    "Shows workspace state, base/cursor SHAs, dirty summary, Markov state digest (`verified_commands`, `failed_at_digest`,\n" ++
    "`cost_priors`, scoped by `--git-shim=readonly|off`), assigned ports/slots, active build lease, and warnings.\n";

const help_log =
    "Shows reverse-chronological causal Step history for `<ws>` (active or deleted before GC), walking parent workspace\n" ++
    "`origin_step_id` lineage across forks with per-step state digests, `zero_progress_retry` detection, warm-seed outcomes,\n" ++
    "and wait/run/CPU/RSS cost telemetry.\n" ++
    "Pass `--limit <1..500>` (default: 20) and `--json` for structured step receipts.\n";

const help_ls =
    "Lists active MetaFS workspaces and their `work_path`, slot, and export freshness (`--deleted` adds audit rows).\n";

const help_show =
    "Inspects a workspace (`target_kind: \"workspace\"`) or snapshot commit (`target_kind: \"snapshot\"`) with roots/trailers.\n";

const help_refs =
    "Lists live Git `refs/metafs/*` roots (`--node <ws>` filters by workspace, `--pins` shows pins only).\n";

const help_leases =
    "Lists active pooled build slot leases and dynamic `--lock` resource locks across global and repo-local ledgers.\n" ++
    "Use `alive_status` before revoking anything; never run `lsof | kill -9`.\n";

const help_ops =
    "Lists pending / `needs_doctor` journaled operations (`--all` includes committed/aborted, `--node <ws>` filters).\n";

const help_env =
    "Prints effective environment variables (`METAFS_*`, `METAFS_SLOT_*`, build concurrency vars) for `<ws>`.\n" ++
    "Supports `--format dotenv|sh|json`, `--jobs N`, and `--git-shim=readonly|off`.\n";

const help_fork =
    "Sugar strictly isomorphic to `metafs create <new> --from <src> [flags]`.\n";

const help_try =
    "Batch sugar: snapshot `<ws>` -> run `exec` -> auto-restore tracked state afterward.\n";

const help_sys =
    "Operations subcommands: init, doctor, gc, pool init, warm, lease revoke, resources ls/release.\n" ++
    "Run `metafs sys <subcmd> --help` for details, or `metafs help config` for v2 config schema.\n";

const help_sys_init =
    "Initializes MetaFS locally under `<repo>/.metafs/` once per Git repo (requires >=1 commit).\n" ++
    "Never modifies tracked files or creates a root `.metafs.json`.\n" ++
    "Pass `--exclude <pat>` for repo default excludes or `--ws-root <path>` to place workspace storage elsewhere.\n";

const help_sys_doctor =
    "Audits SQLite state, Git refs, warm caches, temp staging dirs, and zombie leases/locks.\n" ++
    "Pass `--repair` to recover crashed ops and reclaim dead-PID leases/locks; `--rebuild-cache` refreshes index cache.\n";

const help_sys_gc =
    "Removes stale temp files and prunes old op journal rows.\n" ++
    "Pass `--purge-warm-cache` to delete `.metafs/warm/dirs/*` (skips live-PID `.tmp-*`/`.tmp-stage-*` entries).\n";

const help_sys_pool_init =
    "Creates a dedicated loopback CoW filesystem pool image (Linux btrfs/xfs) when host FS lacks reflink.\n";

const help_sys_lease_revoke =
    "Force-revokes a build slot `<slot_id>` or dynamic lock `lock:<lock_id>`. Requires `--ack-unsafe`; may race with live PIDs.\n";

const help_sys_resources =
    "Inspects or releases host-global port/slot allocations in `~/.metafs/resources.db`.\n";

const help_sys_resources_ls =
    "Lists host-global port/slot allocations keyed by opaque `owner_token`.\n";

const help_sys_resources_release =
    "Releases orphan host-global allocations belonging to `<owner_token>`.\n";

const help_update =
    "Checks SHA-256 and updates the `metafs` binary, standalone skill, and installed AGY/Claude/Codex plugins.\n" ++
    "Flags: `--check` (status only), `--version <ver>` (pin release), `--binary-only`, `--dry-run`, `--json`.\n";

pub fn detailsForTopic(topic: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, topic, "config")) return help_config;
    if (std.mem.eql(u8, topic, "create")) return help_create;
    if (std.mem.eql(u8, topic, "exec")) return help_exec;
    if (std.mem.eql(u8, topic, "sys warm")) return help_sys_warm;
    if (std.mem.eql(u8, topic, "export")) return help_export;
    if (std.mem.eql(u8, topic, "restore")) return help_restore;
    if (std.mem.eql(u8, topic, "snap")) return help_snap;
    if (std.mem.eql(u8, topic, "rm")) return help_rm;
    if (std.mem.eql(u8, topic, "pin")) return help_pin;
    if (std.mem.eql(u8, topic, "unpin")) return help_unpin;
    if (std.mem.eql(u8, topic, "diff")) return help_diff;
    if (std.mem.eql(u8, topic, "status")) return help_status;
    if (std.mem.eql(u8, topic, "log")) return help_log;
    if (std.mem.eql(u8, topic, "ls")) return help_ls;
    if (std.mem.eql(u8, topic, "show")) return help_show;
    if (std.mem.eql(u8, topic, "refs")) return help_refs;
    if (std.mem.eql(u8, topic, "leases")) return help_leases;
    if (std.mem.eql(u8, topic, "ops")) return help_ops;
    if (std.mem.eql(u8, topic, "env")) return help_env;
    if (std.mem.eql(u8, topic, "fork")) return help_fork;
    if (std.mem.eql(u8, topic, "try")) return help_try;
    if (std.mem.eql(u8, topic, "sys")) return help_sys;
    if (std.mem.eql(u8, topic, "sys init")) return help_sys_init;
    if (std.mem.eql(u8, topic, "sys doctor")) return help_sys_doctor;
    if (std.mem.eql(u8, topic, "sys gc")) return help_sys_gc;
    if (std.mem.eql(u8, topic, "sys pool") or std.mem.eql(u8, topic, "sys pool init")) return help_sys_pool_init;
    if (std.mem.eql(u8, topic, "sys lease") or std.mem.eql(u8, topic, "sys lease revoke")) return help_sys_lease_revoke;
    if (std.mem.eql(u8, topic, "sys resources")) return help_sys_resources;
    if (std.mem.eql(u8, topic, "sys resources ls")) return help_sys_resources_ls;
    if (std.mem.eql(u8, topic, "sys resources release")) return help_sys_resources_release;
    if (std.mem.eql(u8, topic, "update")) return help_update;
    return null;
}
