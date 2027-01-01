//! Domain Suite 5: Coverage-Guided Stateful PRNG Model (Workspace + Lease + Markov `Step` DAG)
//! & Two-Repo `MetaFSResourcePlaneTrace.tla` Ground-Truth Delta Trace.
//!
//! Covers:
//! - Deterministic 45-step coverage-steered PRNG stateful model checking Workspace + Lease (`exec` pooled
//!   exit 0, failed pooled exit 1, unpooled `--no-slot`, `--lock`) + Markov `Step` DAG (`here.verified`
//!   content-addressed across `snap`, `fork`, `pin`, and `restore`, `here.restorable`, `origin_step_id`,
//!   `sys gc` orphan-step retention, `git gc --prune=now`, and `sys doctor --repair`) against an in-memory
//!   reference oracle + `assertGlobalInvariants` + `assertCausalTrajectory` + `core.rv.Probe` assertions.
//! - `E2E Synthesis 4`: two-repo ground-truth resource-plane delta trace test invoked by
//!   `./scripts/check_tla_trace.sh` (`zig build test-ledger-trace`).

const std = @import("std");
const core = @import("core");
const git = @import("git");
const store = @import("store");
const cli = @import("cli");
const commands = cli.commands;
const oracle = @import("oracle.zig");
const Harness = oracle.Harness;
const HostGitSnapshot = oracle.HostGitSnapshot;
const parseJsonTree = oracle.parseJsonTree;
const countRefsUnder = oracle.countRefsUnder;
const Dir = std.Io.Dir;

test "E2E Synthesis 3: coverage-guided stateful PRNG model across Workspace + Lease + Markov Step DAG" {
    const gpa = std.testing.allocator;
    const rv_before = core.rv.snapshot();

    var h = try Harness.init(gpa);
    defer h.deinit();

    try h.writeFile(h.repo_root, "my file.txt", "space-ok\n");
    try h.writeFile(h.repo_root, "build/keep.txt", "tracked-ok\n");
    {
        var r1 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "add", "-f", "my file.txt", "build/keep.txt" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{
            "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "stateful model fixture",
        }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
    }

    var repo_id: []u8 = undefined;
    {
        const r = try h.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        repo_id = try gpa.dupe(u8, j.value.object.get("data").?.object.get("repo_id").?.string);
    }
    defer gpa.free(repo_id);

    try h.writeFile(
        h.repo_root,
        ".metafs/config.json",
        "{\"version\":2,\"exclude_dirs\":[\"local-out\"],\"resources\":{\"db\":2}}",
    );

    var baseline = try HostGitSnapshot.capture(gpa, h.io, h.repo_root, &h.env_map);
    defer baseline.deinit(gpa);

    const ModelSnap = struct {
        seq: i64,
        content: []u8,
    };
    const ModelWs = struct {
        name: [:0]u8,
        node_id: []u8,
        work_path: []u8,
        src_content: []u8,
        last_snapped_content: []u8,
        origin_is_host: bool,
        has_host_seeds: bool,
        has_untracked_scratch: bool,
        dirty_verified: bool,
        snaps: std.ArrayList(ModelSnap),

        fn isClean(self: *const @This()) bool {
            return std.mem.eql(u8, self.src_content, self.last_snapped_content) and !self.has_untracked_scratch;
        }

        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            a.free(self.name);
            a.free(self.node_id);
            a.free(self.work_path);
            a.free(self.src_content);
            a.free(self.last_snapped_content);
            for (self.snaps.items) |s| a.free(s.content);
            self.snaps.deinit(a);
        }
    };
    const ModelPin = struct {
        name: [:0]u8,
        owner_node_id: []u8,
        seq: i64,
        src_content: []u8,

        fn deinit(self: *@This(), a: std.mem.Allocator) void {
            a.free(self.name);
            a.free(self.owner_node_id);
            a.free(self.src_content);
        }
    };

    var workspaces: std.ArrayList(ModelWs) = .empty;
    defer {
        for (workspaces.items) |*w| w.deinit(gpa);
        workspaces.deinit(gpa);
    }
    var pins: std.ArrayList(ModelPin) = .empty;
    defer {
        for (pins.items) |*p| p.deinit(gpa);
        pins.deinit(gpa);
    }
    // Repo-wide content-addressed set of `src.txt` contents whose clean Git tree SHA has been verified
    // (either via clean pooled `exec` exit 0 or via `dirty` green pooled `exec` followed by `snap`!).
    var verified_clean_seeded: std.StringHashMap(void) = .init(gpa);
    defer {
        var vit = verified_clean_seeded.keyIterator();
        while (vit.next()) |k| gpa.free(k.*);
        verified_clean_seeded.deinit();
    }
    var verified_clean_unseeded: std.StringHashMap(void) = .init(gpa);
    defer {
        var vit = verified_clean_unseeded.keyIterator();
        while (vit.next()) |k| gpa.free(k.*);
        verified_clean_unseeded.deinit();
    }
    const markCleanContentVerified = struct {
        fn call(seeded_map: *std.StringHashMap(void), unseeded_map: *std.StringHashMap(void), has_seeds: bool, a: std.mem.Allocator, content: []const u8) !void {
            const map = if (has_seeds) seeded_map else unseeded_map;
            if (map.contains(content)) return;
            const dup = try a.dupe(u8, content);
            errdefer a.free(dup);
            try map.put(dup, {});
        }
    }.call;
    const isCleanContentVerified = struct {
        fn call(seeded_map: *const std.StringHashMap(void), unseeded_map: *const std.StringHashMap(void), has_seeds: bool, content: []const u8) bool {
            return if (has_seeds) seeded_map.contains(content) else unseeded_map.contains(content);
        }
    }.call;

    var prng = std.Random.DefaultPrng.init(0x5EED_2027_CAFE_BEEF);
    const rng = prng.random();
    var ws_counter: usize = 0;
    var pin_counter: usize = 0;

    var step: usize = 0;
    while (step < 20) : (step += 1) {
        var mutated_metafs = true;
        var touched_ws_idx: ?usize = null;
        var verify_touched_now = false;

        // Lightweight coverage-guided steering toward rare protocol branches:
        const unhit_bridge = core.rv.count(.step_snap_verified_bridge) == rv_before[@intFromEnum(core.rv.Probe.step_snap_verified_bridge)];
        const unhit_pin_create = pins.items.len > 0 and
            core.rv.count(.create_from_pin_or_snap) == rv_before[@intFromEnum(core.rv.Probe.create_from_pin_or_snap)];
        const unhit_unpooled = workspaces.items.len > 0 and
            core.rv.count(.slot_acquire_unpooled) == rv_before[@intFromEnum(core.rv.Probe.slot_acquire_unpooled)];
        const unhit_export = workspaces.items.len > 0 and
            core.rv.count(.export_workspace) == rv_before[@intFromEnum(core.rv.Probe.export_workspace)];
        const unhit_internal_restore = workspaces.items.len > 0 and
            core.rv.count(.restore_internal) == rv_before[@intFromEnum(core.rv.Probe.restore_internal)];
        const unhit_ext_promote_flag = core.rv.count(.restore_external_cursor_next_promote) == rv_before[@intFromEnum(core.rv.Probe.restore_external_cursor_next_promote)];

        var dirty_verified_idx: ?usize = null;
        var dirty_unverified_idx: ?usize = null;
        for (workspaces.items, 0..) |w, wi| {
            if (!w.isClean()) {
                if (w.dirty_verified and dirty_verified_idx == null) dirty_verified_idx = wi;
                if (!w.dirty_verified and dirty_unverified_idx == null) dirty_unverified_idx = wi;
            }
        }
        const need_autosnap = dirty_unverified_idx != null and workspaces.items.len < 4 and
            core.rv.count(.create_from_ws_auto_snap) == rv_before[@intFromEnum(core.rv.Probe.create_from_ws_auto_snap)];

        // Find a workspace `ext_ws_idx` that has >= 2 genuinely external `seq > 0` pins from other workspaces!
        var ext_ws_idx: ?usize = null;
        var ext_pin_a: usize = 0;
        var ext_pin_b: usize = 0;
        var seq_gt0_pins: usize = 0;
        for (pins.items) |p| {
            if (p.seq > 0) seq_gt0_pins += 1;
        }
        if (unhit_ext_promote_flag and seq_gt0_pins >= 2) {
            for (workspaces.items, 0..) |w, wi| {
                if (!w.origin_is_host) continue;
                var found: usize = 0;
                for (pins.items, 0..) |p, pi| {
                    if (p.seq > 0 and !std.mem.eql(u8, p.owner_node_id, w.node_id)) {
                        if (found == 0) {
                            ext_pin_a = pi;
                            found = 1;
                        } else if (!std.mem.eql(u8, p.src_content, pins.items[ext_pin_a].src_content)) {
                            ext_pin_b = pi;
                            found = 2;
                            break;
                        }
                    }
                }
                if (found == 2) {
                    ext_ws_idx = wi;
                    break;
                }
            }
        }
        const need_fresh_host_for_ext = unhit_ext_promote_flag and seq_gt0_pins >= 2 and ext_ws_idx == null and workspaces.items.len < 4;

        // Steer creation of `seq > 0` pins if we don't yet have 2 distinct `seq > 0` pins!
        var unpinned_snap_ws: ?usize = null;
        var unpinned_snap_idx: usize = 0;
        if (unhit_ext_promote_flag and seq_gt0_pins < 2 and pins.items.len < 4) {
            outer: for (workspaces.items, 0..) |w, wi| {
                for (w.snaps.items, 0..) |ms, si| {
                    if (ms.seq > 0) {
                        var already = false;
                        for (pins.items) |p| {
                            if (std.mem.eql(u8, p.src_content, ms.content)) already = true;
                        }
                        if (!already) {
                            unpinned_snap_ws = wi;
                            unpinned_snap_idx = si;
                            break :outer;
                        }
                    }
                }
            }
        }

        const choice = rng.intRangeLessThan(usize, 0, 100);

        if (workspaces.items.len == 0 or need_autosnap or need_fresh_host_for_ext or
            (unhit_pin_create and workspaces.items.len < 4) or (choice < 18 and workspaces.items.len < 4))
        {
            // Action 1: Create from host, live workspace (clean or dirty auto-snap), or pin.
            ws_counter += 1;
            const name = try std.fmt.allocPrintSentinel(gpa, "mws-{d}", .{ws_counter}, 0);
            errdefer gpa.free(name);

            const from_mode: usize = if (need_fresh_host_for_ext)
                0
            else if (need_autosnap)
                1
            else if (unhit_pin_create)
                2
            else if (workspaces.items.len > 0 and pins.items.len > 0)
                rng.intRangeLessThan(usize, 0, 3)
            else if (workspaces.items.len > 0)
                rng.intRangeLessThan(usize, 0, 2)
            else
                0;

            var src_content_owned: []u8 = undefined;
            var has_host_seeds = true;
            var res: Harness.CliResult = undefined;
            if (from_mode == 0) {
                src_content_owned = try gpa.dupe(u8, "v0\n");
                res = try h.runCli(&.{ "metafs", "create", name, "--json" });
            } else if (from_mode == 1) {
                verify_touched_now = true;
                const sidx = if (need_autosnap) dirty_unverified_idx.? else rng.intRangeLessThan(usize, 0, workspaces.items.len);
                const src_ws = &workspaces.items[sidx];
                has_host_seeds = src_ws.has_host_seeds;
                if (src_ws.has_untracked_scratch) {
                    const sp = try Dir.path.join(gpa, &.{ src_ws.work_path, "scratch.tmp" });
                    defer gpa.free(sp);
                    Dir.cwd().deleteFile(h.io, sp) catch {};
                    src_ws.has_untracked_scratch = false;
                    src_ws.dirty_verified = false;
                }
                src_content_owned = try gpa.dupe(u8, src_ws.src_content);
                const prev_dirty = !src_ws.isClean();
                const was_dirty_verified = src_ws.dirty_verified;
                res = try h.runCli(&.{ "metafs", "create", name, "--from", src_ws.name, "--json" });
                if (res.code == .ok and prev_dirty) {
                    var j = try parseJsonTree(gpa, res.stdout);
                    defer j.deinit();
                    for (j.value.object.get("effects").?.object.get("snapshots_created").?.array.items) |sc| {
                        if (std.mem.eql(u8, sc.object.get("reason").?.string, "auto_snap_source")) {
                            const seq_i = sc.object.get("seq").?.integer;
                            try src_ws.snaps.append(gpa, .{ .seq = seq_i, .content = try gpa.dupe(u8, src_ws.src_content) });
                            gpa.free(src_ws.last_snapped_content);
                            src_ws.last_snapped_content = try gpa.dupe(u8, src_ws.src_content);
                            if (was_dirty_verified) {
                                try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, src_ws.has_host_seeds, gpa, src_ws.src_content);
                            }
                            src_ws.dirty_verified = false;
                        }
                    }
                }
            } else {
                const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
                const pin = pins.items[pidx];
                src_content_owned = try gpa.dupe(u8, pin.src_content);
                const from_z = try std.fmt.allocPrintSentinel(gpa, "pin:{s}", .{pin.name}, 0);
                defer gpa.free(from_z);
                const seed_arg: [:0]const u8 = if (rng.boolean()) "host" else "none";
                has_host_seeds = std.mem.eql(u8, seed_arg, "host");
                res = try h.runCli(&.{ "metafs", "create", name, "--from", from_z, "--seeds", seed_arg, "--json" });
            }
            defer res.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, res.code);
            var j = try parseJsonTree(gpa, res.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            var snaps: std.ArrayList(ModelSnap) = .empty;
            errdefer {
                for (snaps.items) |s| gpa.free(s.content);
                snaps.deinit(gpa);
            }
            try snaps.append(gpa, .{ .seq = 0, .content = try gpa.dupe(u8, src_content_owned) });
            try workspaces.append(gpa, .{
                .name = name,
                .node_id = try gpa.dupe(u8, d.get("node_id").?.string),
                .work_path = try gpa.dupe(u8, d.get("work_path").?.string),
                .src_content = src_content_owned,
                .last_snapped_content = try gpa.dupe(u8, src_content_owned),
                .origin_is_host = (from_mode == 0),
                .has_host_seeds = has_host_seeds,
                .has_untracked_scratch = false,
                .dirty_verified = false,
                .snaps = snaps,
            });
            touched_ws_idx = workspaces.items.len - 1;
        } else if (ext_ws_idx) |ewi| {
            // Coverage-steered: back-to-back genuinely external pin restores (`ext_pin_a` -> `ext_pin_b`).
            touched_ws_idx = ewi;
            verify_touched_now = true;
            const ws = &workspaces.items[ewi];
            for ([_]usize{ ext_pin_a, ext_pin_b }) |p_i| {
                const target_z = try std.fmt.allocPrintSentinel(gpa, "pin:{s}", .{pins.items[p_i].name}, 0);
                defer gpa.free(target_z);
                const r = try h.runCli(&.{ "metafs", "restore", ws.name, target_z, "--discard-changes", "--json" });
                defer r.deinit(gpa);
                try std.testing.expectEqual(core.ExitCode.ok, r.code);
            }
            const next_src = try gpa.dupe(u8, pins.items[ext_pin_b].src_content);
            const next_snap = try gpa.dupe(u8, pins.items[ext_pin_b].src_content);
            gpa.free(ws.src_content);
            gpa.free(ws.last_snapped_content);
            ws.src_content = next_src;
            ws.last_snapped_content = next_snap;
            ws.has_untracked_scratch = false;
            ws.dirty_verified = false;
        } else if (unpinned_snap_ws) |pwi| {
            // Coverage-steered: pin a `seq > 0` snapshot so external cursor restore has real foreign targets.
            touched_ws_idx = pwi;
            const ws = &workspaces.items[pwi];
            const ms = ws.snaps.items[unpinned_snap_idx];
            const sel_z = try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-{d}", .{ ws.name, ms.seq }, 0);
            defer gpa.free(sel_z);
            pin_counter += 1;
            const pname = try std.fmt.allocPrintSentinel(gpa, "mpin-{d}", .{pin_counter}, 0);
            errdefer gpa.free(pname);
            const r = try h.runCli(&.{ "metafs", "pin", sel_z, pname, "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            try pins.append(gpa, .{
                .name = pname,
                .owner_node_id = try gpa.dupe(u8, ws.node_id),
                .seq = ms.seq,
                .src_content = try gpa.dupe(u8, ms.content),
            });
        } else if (unhit_bridge and dirty_verified_idx != null) {
            touched_ws_idx = dirty_verified_idx.?;
            verify_touched_now = true;
            const ws = &workspaces.items[dirty_verified_idx.?];
            const r = try h.runCli(&.{ "metafs", "snap", ws.name, "-m", "steered-bridge", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            if (!d.get("unchanged").?.bool) {
                try ws.snaps.append(gpa, .{ .seq = d.get("seq").?.integer, .content = try gpa.dupe(u8, ws.src_content) });
                gpa.free(ws.last_snapped_content);
                ws.last_snapped_content = try gpa.dupe(u8, ws.src_content);
                try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, gpa, ws.src_content);
                ws.dirty_verified = false;
            }
        } else if (unhit_bridge and dirty_unverified_idx != null) {
            touched_ws_idx = dirty_unverified_idx.?;
            const ws = &workspaces.items[dirty_unverified_idx.?];
            const r = try h.runCli(&.{
                "metafs", "exec", ws.name, "--jobs", "1", "--", "sh", "-c", "mkdir -p local-out && printf x > local-out/a.o",
            });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            ws.dirty_verified = !ws.isClean();
            if (ws.isClean()) try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, gpa, ws.src_content);
        } else if (unhit_unpooled) {
            touched_ws_idx = 0;
            const ws = &workspaces.items[0];
            const r = try h.assertZeroPhantomStepCmd(ws.name, &.{ "metafs", "exec", ws.name, "--no-slot", "--", "true" });
            r.deinit(gpa);
        } else if (unhit_export) {
            touched_ws_idx = 0;
            const ws = &workspaces.items[0];
            const br_z = try std.fmt.allocPrintSentinel(gpa, "metafs/steered-exp-{d}", .{step}, 0);
            defer gpa.free(br_z);
            const r = try h.runCli(&.{ "metafs", "export", ws.name, "--branch", br_z, "-m", "steered-exp", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        } else if (unhit_internal_restore) {
            touched_ws_idx = 0;
            const ws = &workspaces.items[0];
            const target_z = try std.fmt.allocPrintSentinel(gpa, "{s}@base", .{ws.name}, 0);
            defer gpa.free(target_z);
            const r = try h.runCli(&.{ "metafs", "restore", ws.name, target_z, "--discard-changes", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            const base_c = ws.snaps.items[0].content;
            const next_src = try gpa.dupe(u8, base_c);
            const next_snap = try gpa.dupe(u8, base_c);
            gpa.free(ws.src_content);
            gpa.free(ws.last_snapped_content);
            ws.src_content = next_src;
            ws.last_snapped_content = next_snap;
            ws.has_untracked_scratch = false;
            ws.dirty_verified = false;
        } else if (choice < 36) {
            mutated_metafs = false;
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            const next_txt = try std.fmt.allocPrint(gpa, "step-{d}-ws-{s}\n", .{ step, ws.name });
            try h.writeFile(ws.work_path, "src.txt", next_txt);
            gpa.free(ws.src_content);
            ws.src_content = next_txt;
            ws.dirty_verified = false;
        } else if (choice < 52) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            if (rng.intRangeLessThan(u8, 0, 4) < 3) {
                const r = try h.runCli(&.{
                    "metafs", "exec", ws.name, "--jobs", "1", "--", "sh", "-c", "mkdir -p local-out && printf ok > local-out/b.o",
                });
                defer r.deinit(gpa);
                try std.testing.expectEqual(core.ExitCode.ok, r.code);
                if (ws.isClean()) {
                    try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, gpa, ws.src_content);
                } else {
                    ws.dirty_verified = true;
                }
            } else {
                const rc = try h.runCliCode(&.{ "metafs", "exec", ws.name, "--jobs", "1", "--lock", "db", "--", "sh", "-c", "exit 7" });
                defer rc.deinit(gpa);
                try std.testing.expectEqual(@as(u8, 7), rc.code);
            }
        } else if (choice < 68) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            const msg_z = try std.fmt.allocPrintSentinel(gpa, "msnap-{d}", .{step}, 0);
            defer gpa.free(msg_z);
            const was_dirty_verified = ws.dirty_verified;
            const r = try h.runCli(&.{ "metafs", "snap", ws.name, "-m", msg_z, "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            if (!d.get("unchanged").?.bool) {
                try ws.snaps.append(gpa, .{ .seq = d.get("seq").?.integer, .content = try gpa.dupe(u8, ws.src_content) });
                gpa.free(ws.last_snapped_content);
                ws.last_snapped_content = try gpa.dupe(u8, ws.src_content);
                if (was_dirty_verified) {
                    try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, gpa, ws.src_content);
                }
                ws.dirty_verified = false;
                ws.has_untracked_scratch = false;
            }
        } else if (choice < 80) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            var target_z: [:0]u8 = undefined;
            var expected_content: []const u8 = undefined;
            if (pins.items.len > 0 and rng.boolean()) {
                const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
                target_z = try std.fmt.allocPrintSentinel(gpa, "pin:{s}", .{pins.items[pidx].name}, 0);
                expected_content = pins.items[pidx].src_content;
            } else {
                const sidx = rng.intRangeLessThan(usize, 0, ws.snaps.items.len);
                const ms = ws.snaps.items[sidx];
                target_z = if (ms.seq == 0)
                    try std.fmt.allocPrintSentinel(gpa, "{s}@base", .{ws.name}, 0)
                else
                    try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-{d}", .{ ws.name, ms.seq }, 0);
                expected_content = ms.content;
            }
            defer gpa.free(target_z);
            const use_snap_first = rng.boolean();
            const flag_z: [:0]const u8 = if (use_snap_first) "--snap-first" else "--discard-changes";
            const was_dirty_verified = ws.dirty_verified;
            const r = try h.runCli(&.{ "metafs", "restore", ws.name, target_z, flag_z, "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var j = try parseJsonTree(gpa, r.stdout);
            defer j.deinit();
            const d = j.value.object.get("data").?.object;
            if (use_snap_first) {
                if (d.get("pre_snap_seq")) |ps| {
                    if (ps == .integer and ps.integer > 0) {
                        try ws.snaps.append(gpa, .{ .seq = ps.integer, .content = try gpa.dupe(u8, ws.src_content) });
                        if (was_dirty_verified) {
                            try markCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, gpa, ws.src_content);
                        }
                    }
                }
            }
            const next_src = try gpa.dupe(u8, expected_content);
            const next_snap = try gpa.dupe(u8, expected_content);
            gpa.free(ws.src_content);
            gpa.free(ws.last_snapped_content);
            ws.src_content = next_src;
            ws.last_snapped_content = next_snap;
            ws.has_untracked_scratch = false;
            ws.dirty_verified = false;
        } else if (choice < 86 and pins.items.len < 4) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            const sidx = rng.intRangeLessThan(usize, 0, ws.snaps.items.len);
            const ms = ws.snaps.items[sidx];
            const sel_z = if (ms.seq == 0)
                try std.fmt.allocPrintSentinel(gpa, "{s}@base", .{ws.name}, 0)
            else
                try std.fmt.allocPrintSentinel(gpa, "{s}@ckpt-{d}", .{ ws.name, ms.seq }, 0);
            defer gpa.free(sel_z);
            pin_counter += 1;
            const pname = try std.fmt.allocPrintSentinel(gpa, "mpin-{d}", .{pin_counter}, 0);
            errdefer gpa.free(pname);
            const r = try h.runCli(&.{ "metafs", "pin", sel_z, pname, "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            try pins.append(gpa, .{
                .name = pname,
                .owner_node_id = try gpa.dupe(u8, ws.node_id),
                .seq = ms.seq,
                .src_content = try gpa.dupe(u8, ms.content),
            });
        } else if (choice < 89 and pins.items.len > 0) {
            const pidx = rng.intRangeLessThan(usize, 0, pins.items.len);
            const r = try h.runCli(&.{ "metafs", "unpin", pins.items[pidx].name, "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var removed = pins.orderedRemove(pidx);
            removed.deinit(gpa);
        } else if (choice < 93) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            touched_ws_idx = idx;
            const ws = &workspaces.items[idx];
            const br_z = try std.fmt.allocPrintSentinel(gpa, "metafs/model-{d}", .{step}, 0);
            defer gpa.free(br_z);
            const r = try h.runCli(&.{ "metafs", "export", ws.name, "--branch", br_z, "-m", "model-exp", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
        } else if (choice < 97 and workspaces.items.len > 1) {
            const idx = rng.intRangeLessThan(usize, 0, workspaces.items.len);
            const r = try h.runCli(&.{ "metafs", "rm", workspaces.items[idx].name, "--discard-unexported", "--json" });
            defer r.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, r.code);
            var removed = workspaces.orderedRemove(idx);
            removed.deinit(gpa);

            const rgc = try h.runCli(&.{ "metafs", "sys", "gc", "--json" });
            defer rgc.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, rgc.code);
        } else {
            var gcr = try git.runGitInCwd(gpa, h.io, h.repo_root, &.{ "gc", "--prune=now" }, false);
            defer gcr.deinit(gpa);
            try std.testing.expectEqual(@as(u8, 0), gcr.exit_code);
            const rd = try h.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
            defer rd.deinit(gpa);
            try std.testing.expectEqual(core.ExitCode.ok, rd.code);
        }

        // Fast zero-subprocess filesystem content oracle on all workspaces every step,
        // plus black-box causal trajectory oracle on milestone/sampled steps and full-repo global invariants!
        for (workspaces.items) |ws| {
            const got = try h.readFile(ws.work_path, "src.txt");
            defer gpa.free(got);
            try std.testing.expectEqualStrings(ws.src_content, got);
            try std.testing.expect(h.fileExists(ws.work_path, "my file.txt"));
            try std.testing.expect(h.fileExists(ws.work_path, "build/keep.txt"));
        }
        if (verify_touched_now or step % 4 == 3) {
            if (touched_ws_idx) |ti| {
                if (ti < workspaces.items.len) {
                    const ws = workspaces.items[ti];
                    const clean = ws.isClean();
                    const expected_verified = if (clean)
                        isCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, ws.src_content)
                    else
                        ws.dirty_verified;
                    try h.assertCausalTrajectory(ws.name, .{
                        .expect_restorable = clean,
                        .expect_verified = expected_verified,
                    });
                }
            }
        }
        if (mutated_metafs and (step == 10 or step == 19)) {
            for (workspaces.items) |ws| {
                const clean = ws.isClean();
                const expected_verified = if (clean)
                    isCleanContentVerified(&verified_clean_seeded, &verified_clean_unseeded, ws.has_host_seeds, ws.src_content)
                else
                    ws.dirty_verified;
                try h.assertCausalTrajectory(ws.name, .{
                    .expect_restorable = clean,
                    .expect_verified = expected_verified,
                });
            }
            try h.assertGlobalInvariants(baseline, .{
                .expect_zero_leases = true,
                .run_fsck = false,
                .repo_id = repo_id,
            });
        }
    }

    // Teardown all remaining workspaces & pins -> 0 `refs/metafs/*` & strict `git fsck`.
    while (workspaces.items.len > 0) {
        var ws = workspaces.pop().?;
        defer ws.deinit(gpa);
        const r = try h.runCli(&.{ "metafs", "rm", ws.name, "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    while (pins.items.len > 0) {
        var p = pins.pop().?;
        defer p.deinit(gpa);
        const r = try h.runCli(&.{ "metafs", "unpin", p.name, "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    const git_dir = try Dir.path.join(gpa, &.{ h.repo_root, ".git" });
    defer gpa.free(git_dir);
    try std.testing.expectEqual(@as(usize, 0), try countRefsUnder(gpa, h.io, git_dir, "refs/metafs", &h.env_map));
    try h.assertGlobalInvariants(baseline, .{ .expect_zero_leases = true, .run_fsck = true, .repo_id = repo_id });

    try core.rv.expectAllHitSince(rv_before, &.{
        .create_from_host,
        .create_from_ws_auto_snap,
        .create_from_pin_or_snap,
        .snap_linear_advance,
        .restore_internal,
        .restore_external_direct_cursor,
        .restore_external_cursor_next_promote,
        .pin_create_or_overwrite,
        .unpin_delete,
        .export_workspace,
        .rm_complete_o1,
        .slot_acquire_pooled,
        .slot_acquire_unpooled,
        .step_snap_verified_bridge,
        .step_lineage_cross_fork,
    });
}

test "E2E Synthesis 4: two-repo MetaFSResourceLedger ground-truth delta trace (all 12 TLA+ actions)" {
    const gpa = std.testing.allocator;
    defer commands.test_failpoint = .none;
    defer store.ledger_trace.test_trace_path = null;

    var h1 = try Harness.init(gpa);
    defer h1.deinit();
    var h2 = try Harness.init(gpa);
    defer h2.deinit();
    try h2.env_map.put("METAFS_HOME", h1.metafs_home);
    try h2.env_map.put("HOME", h1.metafs_home);

    const local_trace_path = try Dir.path.join(gpa, &.{ h1.metafs_home, "ledger_trace_local.jsonl" });
    defer gpa.free(local_trace_path);
    const trace_path: []const u8 = if (std.c.getenv("METAFS_LEDGER_TRACE")) |env_p| blk: {
        const s = std.mem.span(env_p);
        break :blk if (s.len > 0) s else local_trace_path;
    } else blk: {
        store.ledger_trace.test_trace_path = local_trace_path;
        break :blk local_trace_path;
    };

    const cfg_json =
        \\{
        \\  "version": 2,
        \\  "bindings": { "port_pool": { "base": 29400, "stride": 8 }, "ports": ["api"] },
        \\  "slots": { "db": { "kind": "pool", "scope": "project", "values": ["db-1", "db-2"] } }
        \\}
    ;
    var repo1_id: []u8 = undefined;
    var repo2_id: []u8 = undefined;
    for ([_]*Harness{ &h1, &h2 }, 0..) |hh, ridx| {
        try hh.writeFile(hh.repo_root, ".metafs.json", cfg_json);
        var r1 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "add", ".metafs.json" }, false);
        defer r1.deinit(gpa);
        var r2 = try git.runGitInCwd(gpa, hh.io, hh.repo_root, &.{ "-c", "user.name=Test", "-c", "user.email=test@localhost", "commit", "-m", "ledger trace cfg" }, false);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(u8, 0), r2.exit_code);
        const ri = try hh.runCli(&.{ "metafs", "sys", "init", "--json" });
        defer ri.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, ri.code);
        var ji = try parseJsonTree(gpa, ri.stdout);
        defer ji.deinit();
        const rid = try gpa.dupe(u8, ji.value.object.get("data").?.object.get("repo_id").?.string);
        if (ridx == 0) repo1_id = rid else repo2_id = rid;
    }
    defer gpa.free(repo1_id);
    defer gpa.free(repo2_id);

    const db1_plain = try h1.projectDbPath(gpa);
    defer gpa.free(db1_plain);
    const db1_z = try gpa.dupeZ(u8, db1_plain);
    defer gpa.free(db1_z);
    var db1 = try store.Db.openFile(db1_z);
    defer db1.close();

    const db2_plain = try h2.projectDbPath(gpa);
    defer gpa.free(db2_plain);
    const db2_z = try gpa.dupeZ(u8, db2_plain);
    defer gpa.free(db2_z);
    var db2 = try store.Db.openFile(db2_z);
    defer db2.close();

    const rdb_plain = try h1.resourcesDbPath(gpa);
    defer gpa.free(rdb_plain);
    const rdb_z = try gpa.dupeZ(u8, rdb_plain);
    defer gpa.free(rdb_z);
    var rdb = try store.Db.openFile(rdb_z);
    defer rdb.close();

    // 1. h1 create w1 (CreateStep1_Begin, CreateStep2_ClaimHost, CreateStep3_Ready)
    var w1_port: i64 = 0;
    {
        const r = try h1.runCli(&.{ "metafs", "create", "w1", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        w1_port = j.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("api").?.object.get("value").?.integer;
    }

    // 2. h2 create w2 (distinct host port)
    var w2_port: i64 = 0;
    {
        const r = try h2.runCli(&.{ "metafs", "create", "w2", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        w2_port = j.value.object.get("data").?.object.get("bindings").?.object.get("ports").?.object.get("api").?.object.get("value").?.integer;
    }
    try std.testing.expect(w1_port != w2_port);

    // 3. h1 real pooled `metafs exec` (ExecAcquireLease + ExecReleaseLease)
    {
        const r = try h1.runCli(&.{ "metafs", "exec", "w1", "--jobs", "1", "--", "true" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 4. h1 rm w1 (RmStep1_Begin, RmStep2_ReleaseHost, RmStep3_Commit)
    {
        const r = try h1.runCli(&.{ "metafs", "rm", "w1", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }

    // 5. h2 rm w2 crashes after deleting -> CrashPendingRm + DoctorRepairRm
    commands.test_failpoint = .rm_after_deleting_committed;
    {
        const r = try h2.runCli(&.{ "metafs", "rm", "w2", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    try db2.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h2.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }

    // 6. h1 create w3 crashes after base_frozen -> CrashPendingCreate + DoctorRepairCreate
    commands.test_failpoint = .create_after_base_frozen;
    {
        const r = try h1.runCli(&.{ "metafs", "create", "w3", "--json" });
        defer r.deinit(gpa);
        try std.testing.expect(r.code != .ok);
    }
    try db1.exec("UPDATE op_journal SET pid = 999999999 WHERE status = 'pending';");
    {
        const r = try h1.runCli(&.{ "metafs", "sys", "doctor", "--repair", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
        var j = try parseJsonTree(gpa, r.stdout);
        defer j.deinit();
        try std.testing.expect(j.value.object.get("data").?.object.get("healthy").?.bool);
    }

    // 7. Cleanup corrupted w3 and verify all ledgers quiescent via CLI & trace NDJSON.
    {
        const r = try h1.runCli(&.{ "metafs", "rm", "w3", "--discard-unexported", "--json" });
        defer r.deinit(gpa);
        try std.testing.expectEqual(core.ExitCode.ok, r.code);
    }
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM host_resource_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try rdb.queryInt("SELECT COUNT(*) FROM build_slot_leases;"));
    try std.testing.expectEqual(@as(i64, 0), try db1.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));
    try std.testing.expectEqual(@as(i64, 0), try db2.queryInt("SELECT COUNT(*) FROM project_slot_allocations;"));

    const trace_bytes = try Dir.cwd().readFileAlloc(h1.io, trace_path, gpa, .limited(256 * 1024));
    defer gpa.free(trace_bytes);

    const expected_events = [_][]const u8{
        "\"event\":\"CreateStep1_Begin\"",
        "\"event\":\"CreateStep2_ClaimHost\"",
        "\"event\":\"CreateStep3_Ready\"",
        "\"event\":\"ExecAcquireLease\"",
        "\"event\":\"ExecReleaseLease\"",
        "\"event\":\"RmStep1_Begin\"",
        "\"event\":\"RmStep2_ReleaseHost\"",
        "\"event\":\"RmStep3_Commit\"",
        "\"event\":\"CrashPendingCreate\"",
        "\"event\":\"CrashPendingRm\"",
        "\"event\":\"DoctorRepairCreate\"",
        "\"event\":\"DoctorRepairRm\"",
    };
    for (expected_events) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, trace_bytes, needle) != null);
    }
    // Privacy invariant: lease-only trace lines carry zero `repo_id` or `node_id`.
    var line_it = std.mem.tokenizeScalar(u8, trace_bytes, '\n');
    while (line_it.next()) |line| {
        if (std.mem.indexOf(u8, line, "\"ExecAcquireLease\"") != null or
            std.mem.indexOf(u8, line, "\"ExecReleaseLease\"") != null)
        {
            try std.testing.expect(std.mem.indexOf(u8, line, "repo_id") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, "node_id") == null);
            try std.testing.expect(std.mem.indexOf(u8, line, repo1_id) == null);
            try std.testing.expect(std.mem.indexOf(u8, line, repo2_id) == null);
        }
    }
}
