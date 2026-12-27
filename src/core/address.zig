//! Pure lexical parser and validator for MetaFS v2 tree, snapshot, target, and range addresses.
//! Depends ONLY on Zig `std` (zero libc, zero filesystem/Git/SQLite I/O).
//!
//! Grammar (RFC_V2_DOMAIN_MODEL.md §3.1):
//!   tree     := host | <ws> | id:<node_id> | path:<dir>
//!   snapshot := <tree>@<sel> | pin:<name> | <sha>
//!   sel      := base | cursor | tip | ckpt-N | <git-rev>   # <git-rev> ONLY valid on host
//!   range    := <a>..<b>                                  # arbitrary tree or snapshot endpoints
//!
//! Lexical notes:
//! - `ckpt-0` is normalized to `Selector.base`.
//! - `@` is rejected inside `<sel>` and inside `<pin>` names so `<tree>@<sel>` stays unambiguous.
//! - `path:<dir>@<sel>` is rejected lexically with `error.InvalidSelector` because determining
//!   whether `<dir>` refers to `host` or an active workspace requires repository state.
//! - `parseTarget` disambiguates in order:
//!   `host` -> `pin:` -> `path:` -> `@` -> `id:` -> 7..40 lowercase hex SHA -> `<ws>`.
//!   Checking `path:` before `@` preserves real directory names containing `@`, while checking
//!   `@` before `id:` handles `id:<node_id>@<sel>`.

const std = @import("std");

pub const AddressError = error{
    InvalidName,
    InvalidSelector,
    InvalidPath,
    InvalidRange,
    InvalidRef,
};

pub const max_workspace_name_len: usize = 128;

pub const TreeRef = union(enum) {
    host,
    ws: []const u8,
    id: []const u8,
    path: []const u8,
};

pub const Selector = union(enum) {
    base,
    cursor,
    tip,
    /// Checkpoint sequence number (`>= 1`; `ckpt-0` is normalized to `.base`).
    ckpt: u64,
    /// Git revision expression; accepted ONLY when `is_host == true`.
    git_rev: []const u8,
};

pub const SnapshotRef = union(enum) {
    at: struct {
        tree: TreeRef,
        sel: Selector,
    },
    pin: []const u8,
    sha: []const u8,
};

pub const TargetRef = union(enum) {
    tree: TreeRef,
    snapshot: SnapshotRef,
};

pub const RangeRef = struct {
    from: TargetRef,
    to: TargetRef,
};

fn isLowerHex(ch: u8) bool {
    return (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
}

fn isAsciiDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn isControlOrWhitespace(ch: u8) bool {
    // Rejects NUL, C0 control chars, tab/LF/CR/space, and DEL.
    return ch <= 0x20 or ch == 0x7f;
}

/// Returns true iff `s` is an exact 40-character lowercase hexadecimal Git SHA-1.
pub fn isFullHexSha(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |ch| {
        if (!isLowerHex(ch)) return false;
    }
    return true;
}

/// Returns true iff `s` is a 7..40-character lowercase hexadecimal Git SHA prefix.
pub fn isHexShaPrefix(s: []const u8) bool {
    if (s.len < 7 or s.len > 40) return false;
    for (s) |ch| {
        if (!isLowerHex(ch)) return false;
    }
    return true;
}

/// Validates a MetaFS v2 workspace name (RFC §3.2).
/// Rejects empty or >128-byte names, reserved names (`host`, `none`, `.`, `..`),
/// any `..` substring, `@`, `:`, `/`, `\`, ASCII whitespace/control/NUL/DEL,
/// and exact 40-char lowercase hex SHAs.
pub fn validateWorkspaceName(name: []const u8) AddressError!void {
    if (name.len == 0 or name.len > max_workspace_name_len) return error.InvalidName;
    if (std.mem.eql(u8, name, "host") or
        std.mem.eql(u8, name, "none") or
        std.mem.eql(u8, name, ".") or
        std.mem.eql(u8, name, ".."))
    {
        return error.InvalidName;
    }
    if (std.mem.indexOf(u8, name, "..") != null) return error.InvalidName;
    if (isFullHexSha(name)) return error.InvalidName;

    for (name) |ch| {
        if (isControlOrWhitespace(ch)) return error.InvalidName;
        switch (ch) {
            '@', ':', '/', '\\' => return error.InvalidName,
            else => {},
        }
    }
}

/// Returns true iff `raw` is a syntactically valid workspace name (including
/// 7..39 lowercase hex strings, since only exact 40-char lowercase hex SHAs are
/// banned by `validateWorkspaceName`).
pub fn couldBeWorkspaceName(raw: []const u8) bool {
    validateWorkspaceName(raw) catch return false;
    return true;
}

/// Validates a `refs/metafs/pins/<name>` suffix using `git check-ref-format`
/// rules plus RFC §3.2 exclusions (`..`, whitespace/control/NUL, `@`, `:`, `\`).
pub fn validatePinName(name: []const u8) AddressError!void {
    if (name.len == 0) return error.InvalidName;
    if (name[0] == '/' or name[name.len - 1] == '/' or name[name.len - 1] == '.') {
        return error.InvalidName;
    }
    if (std.mem.indexOf(u8, name, "..") != null) return error.InvalidName;
    if (std.mem.indexOf(u8, name, "//") != null) return error.InvalidName;
    if (std.mem.indexOf(u8, name, "@{") != null) return error.InvalidName;

    for (name) |ch| {
        if (isControlOrWhitespace(ch)) return error.InvalidName;
        switch (ch) {
            '@', ':', '\\', '~', '^', '?', '*', '[' => return error.InvalidName,
            else => {},
        }
    }

    var it = std.mem.splitScalar(u8, name, '/');
    while (it.next()) |comp| {
        if (comp.len == 0) return error.InvalidName;
        if (comp[0] == '.') return error.InvalidName;
        if (std.mem.endsWith(u8, comp, ".lock")) return error.InvalidName;
    }
}

fn validateNodeId(raw: []const u8) AddressError!void {
    if (raw.len == 0) return error.InvalidRef;
    if (std.mem.indexOf(u8, raw, "..") != null) return error.InvalidRef;
    for (raw) |ch| {
        if (isControlOrWhitespace(ch)) return error.InvalidRef;
        switch (ch) {
            '@', ':', '/', '\\' => return error.InvalidRef,
            else => {},
        }
    }
}

fn validatePathValue(raw: []const u8) AddressError!void {
    if (raw.len == 0) return error.InvalidPath;
    for (raw) |ch| {
        if (ch < 0x20 or ch == 0x7f) return error.InvalidPath;
    }
}

fn isCkptDigits(raw: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, raw, "ckpt-")) return null;
    const digits = raw["ckpt-".len..];
    if (digits.len == 0) return null;
    for (digits) |ch| {
        if (!isAsciiDigit(ch)) return null;
    }
    return digits;
}

/// Parses a snapshot selector.
/// - When `is_host == false`: accepts `base`, `cursor`, `tip`, `ckpt-N` (with `ckpt-0` normalized to `.base`).
/// - When `is_host == true`: rejects workspace-only selectors (`base`, `cursor`, `tip`, `ckpt-N`)
///   and accepts a `<git-rev>` expression (disallowing control/whitespace, `@`, `..`, and leading `-`).
pub fn parseSelector(raw: []const u8, is_host: bool) AddressError!Selector {
    if (raw.len == 0) return error.InvalidSelector;
    for (raw) |ch| {
        if (isControlOrWhitespace(ch) or ch == '@') return error.InvalidSelector;
    }

    if (is_host) {
        if (std.mem.eql(u8, raw, "base") or
            std.mem.eql(u8, raw, "cursor") or
            std.mem.eql(u8, raw, "tip") or
            isCkptDigits(raw) != null)
        {
            return error.InvalidSelector;
        }
        if (raw[0] == '-') return error.InvalidSelector;
        if (std.mem.indexOf(u8, raw, "..") != null) return error.InvalidSelector;
        return .{ .git_rev = raw };
    }

    if (std.mem.eql(u8, raw, "base")) return .base;
    if (std.mem.eql(u8, raw, "cursor")) return .cursor;
    if (std.mem.eql(u8, raw, "tip")) return .tip;
    if (isCkptDigits(raw)) |digits| {
        const seq = std.fmt.parseUnsigned(u64, digits, 10) catch return error.InvalidSelector;
        if (seq == 0) return .base;
        return .{ .ckpt = seq };
    }
    return error.InvalidSelector;
}

/// Parses a live tree reference: `host`, `id:<node_id>`, `path:<dir>`, or `<ws>`.
pub fn parseTree(raw: []const u8) AddressError!TreeRef {
    if (raw.len == 0) return error.InvalidName;
    if (std.mem.eql(u8, raw, "host")) return .host;
    if (std.mem.startsWith(u8, raw, "id:")) {
        const id = raw["id:".len..];
        try validateNodeId(id);
        return .{ .id = id };
    }
    if (std.mem.startsWith(u8, raw, "path:")) {
        const dir = raw["path:".len..];
        try validatePathValue(dir);
        return .{ .path = dir };
    }
    try validateWorkspaceName(raw);
    return .{ .ws = raw };
}

/// Parses an immutable snapshot reference: `pin:<name>`, `<tree>@<sel>`, or bare 7..40 lowercase hex SHA.
/// Splits `<tree>@<sel>` on the first `@`, rejects `path:<dir>@<sel>`, and rejects `@` inside `<sel>`.
pub fn parseSnapshot(raw: []const u8) AddressError!SnapshotRef {
    if (raw.len == 0) return error.InvalidRef;
    if (std.mem.startsWith(u8, raw, "pin:")) {
        const name = raw["pin:".len..];
        try validatePinName(name);
        return .{ .pin = name };
    }
    if (std.mem.indexOfScalar(u8, raw, '@')) |at_idx| {
        const tree_raw = raw[0..at_idx];
        const sel_raw = raw[at_idx + 1 ..];
        const tree = try parseTree(tree_raw);
        if (tree == .path) return error.InvalidSelector;
        const sel = try parseSelector(sel_raw, tree == .host);
        return .{ .at = .{ .tree = tree, .sel = sel } };
    }
    if (isHexShaPrefix(raw)) return .{ .sha = raw };
    return error.InvalidRef;
}

/// Parses a target endpoint that may be either a live `TreeRef` or an immutable `SnapshotRef`.
/// Disambiguation order: `host` -> `pin:` -> `path:` -> `@` -> `id:` -> 7..40 hex SHA -> `<ws>`.
///
/// RFC §3.2 caller obligation: 7..39 lowercase hex strings are valid workspace names,
/// but this pure parser returns `.{ .snapshot = .{ .sha = raw } }` for all `isHexShaPrefix(raw)`
/// inputs. Callers with DB access MUST check `getWorkspaceByName` BEFORE treating a
/// `.snapshot.sha` with `raw.len < 40` (i.e. `isHexShaPrefix(raw) and !isFullHexSha(raw)`)
/// as a commit SHA.
pub fn parseTarget(raw: []const u8) AddressError!TargetRef {
    if (raw.len == 0) return error.InvalidRef;
    if (std.mem.eql(u8, raw, "host")) return .{ .tree = .host };
    if (std.mem.startsWith(u8, raw, "pin:")) {
        return .{ .snapshot = try parseSnapshot(raw) };
    }
    if (std.mem.startsWith(u8, raw, "path:")) {
        return .{ .tree = try parseTree(raw) };
    }
    if (std.mem.indexOfScalar(u8, raw, '@') != null) {
        return .{ .snapshot = try parseSnapshot(raw) };
    }
    if (std.mem.startsWith(u8, raw, "id:")) {
        return .{ .tree = try parseTree(raw) };
    }
    if (isHexShaPrefix(raw)) {
        return .{ .snapshot = .{ .sha = raw } };
    }
    try validateWorkspaceName(raw);
    return .{ .tree = .{ .ws = raw } };
}

/// Parses a `<a>..<b>` diff range.
/// Rejects missing `..`, empty sides, `...` (three or more dots), and a second `..`.
pub fn parseRange(raw: []const u8) AddressError!RangeRef {
    const idx = std.mem.indexOf(u8, raw, "..") orelse return error.InvalidRange;
    const left = raw[0..idx];
    const right = raw[idx + 2 ..];
    if (left.len == 0 or right.len == 0) return error.InvalidRange;
    if (std.mem.startsWith(u8, right, ".")) return error.InvalidRange;
    if (std.mem.indexOf(u8, right, "..") != null) return error.InvalidRange;

    return .{
        .from = try parseTarget(left),
        .to = try parseTarget(right),
    };
}

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "hex SHA helpers enforce exact lowercase length bounds" {
    try std.testing.expect(isHexShaPrefix("0123456"));
    try std.testing.expect(isHexShaPrefix("0123456789abcdef0123456789abcdef01234567"));
    try std.testing.expect(!isHexShaPrefix("012345"));
    try std.testing.expect(!isHexShaPrefix("0123456789abcdef0123456789abcdef012345678"));
    try std.testing.expect(!isHexShaPrefix("012345A"));
    try std.testing.expect(!isHexShaPrefix("012345g"));

    try std.testing.expect(isFullHexSha("0123456789abcdef0123456789abcdef01234567"));
    try std.testing.expect(!isFullHexSha("0123456"));
    try std.testing.expect(!isFullHexSha("0123456789ABCDEF0123456789abcdef01234567"));
    try std.testing.expect(!isFullHexSha("0123456789abcdef0123456789abcdef012345678"));
}

test "couldBeWorkspaceName distinguishes 7..39 hex prefixes from exact 40-char SHAs" {
    try std.testing.expect(couldBeWorkspaceName("ws-a"));
    try std.testing.expect(couldBeWorkspaceName("deadbeef"));
    try std.testing.expect(couldBeWorkspaceName("0" ** 39));
    try std.testing.expect(!couldBeWorkspaceName("0" ** 40));
    try std.testing.expect(!couldBeWorkspaceName("host"));
    try std.testing.expect(!couldBeWorkspaceName("pin:foo"));
}

test "validateWorkspaceName accepts valid names and rejects reserved or malformed names" {
    try validateWorkspaceName("ws-a");
    try validateWorkspaceName("feat_1.2");
    try validateWorkspaceName("deadbeef"); // 8-char hex allowed; only exact 40-hex banned
    try validateWorkspaceName("a" ** 128);
    try validateWorkspaceName("0123456789ABCDEF0123456789abcdef01234567"); // uppercase != lowercase 40-hex

    const bad_names = [_][]const u8{
        "",
        "a" ** 129,
        "host",
        "none",
        ".",
        "..",
        "a..b",
        "..a",
        "a..",
        "ws@1",
        "ws:1",
        "ws/1",
        "ws\\1",
        "ws 1",
        "ws\t1",
        "ws\n1",
        "ws\r1",
        "ws\x001",
        "ws\x1f1",
        "ws\x7f1",
        "0123456789abcdef0123456789abcdef01234567",
    };
    for (bad_names) |bad| {
        try std.testing.expectError(error.InvalidName, validateWorkspaceName(bad));
    }
}

test "validatePinName enforces check-ref-format and RFC exclusions" {
    try validatePinName("my-save");
    try validatePinName("release/v1.0");
    try validatePinName("agent_1/step-2");

    const bad_pins = [_][]const u8{
        "",
        "/lead",
        "trail/",
        "trail.",
        "a..b",
        "a//b",
        "a@{b}",
        ".hidden",
        "dir/.hidden",
        "foo.lock",
        "dir/foo.lock",
        "a@b",
        "a:b",
        "a\\b",
        "a~1",
        "a^1",
        "a?b",
        "a*b",
        "a[b",
        "a b",
        "a\x00b",
        "a\nb",
        "a\x7fb",
    };
    for (bad_pins) |bad| {
        try std.testing.expectError(error.InvalidName, validatePinName(bad));
    }
}

test "parseSelector enforces host vs workspace rules and normalizes ckpt-0 to base" {
    try std.testing.expectEqual(Selector.base, try parseSelector("base", false));
    try std.testing.expectEqual(Selector.cursor, try parseSelector("cursor", false));
    try std.testing.expectEqual(Selector.tip, try parseSelector("tip", false));
    try std.testing.expectEqual(Selector.base, try parseSelector("ckpt-0", false));
    try std.testing.expectEqual(Selector{ .ckpt = 12 }, try parseSelector("ckpt-12", false));

    try std.testing.expectError(error.InvalidSelector, parseSelector("", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("ckpt-", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("ckpt--1", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("ckpt-1a", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("ckpt-99999999999999999999999999", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("HEAD", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("main", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("base@extra", false));
    try std.testing.expectError(error.InvalidSelector, parseSelector("base\x00", false));

    const rev = try parseSelector("HEAD~2", true);
    try std.testing.expectEqualStrings("HEAD~2", rev.git_rev);
    try std.testing.expectEqualStrings("refs/heads/main", (try parseSelector("refs/heads/main", true)).git_rev);
    try std.testing.expectError(error.InvalidSelector, parseSelector("base", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("cursor", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("tip", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("ckpt-1", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("-v", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("a..b", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("HEAD@1", true));
    try std.testing.expectError(error.InvalidSelector, parseSelector("HEAD\n", true));
}

test "parseTree, parseSnapshot, and parseTarget disambiguate all address forms" {
    try std.testing.expectEqual(TreeRef.host, try parseTree("host"));
    try std.testing.expectEqualStrings("ws-a", (try parseTree("ws-a")).ws);
    try std.testing.expectEqualStrings("ws_0123456789abcdef", (try parseTree("id:ws_0123456789abcdef")).id);
    try std.testing.expectEqualStrings("/tmp/my repo", (try parseTree("path:/tmp/my repo")).path);
    try std.testing.expectError(error.InvalidName, parseTree(""));
    try std.testing.expectError(error.InvalidRef, parseTree("id:"));
    try std.testing.expectError(error.InvalidRef, parseTree("id:a/b"));
    try std.testing.expectError(error.InvalidPath, parseTree("path:"));
    try std.testing.expectError(error.InvalidPath, parseTree("path:/tmp/a\x00b"));
    try std.testing.expectError(error.InvalidName, parseTree("none"));

    const s_pin = try parseSnapshot("pin:rel/v1");
    try std.testing.expectEqualStrings("rel/v1", s_pin.pin);
    const s_sha = try parseSnapshot("deadbee");
    try std.testing.expectEqualStrings("deadbee", s_sha.sha);
    const s_ws = try parseSnapshot("ws-a@ckpt-3");
    try std.testing.expectEqualStrings("ws-a", s_ws.at.tree.ws);
    try std.testing.expectEqual(Selector{ .ckpt = 3 }, s_ws.at.sel);
    const s_id = try parseSnapshot("id:ws_0123456789abcdef@ckpt-0");
    try std.testing.expectEqualStrings("ws_0123456789abcdef", s_id.at.tree.id);
    try std.testing.expectEqual(Selector.base, s_id.at.sel);
    const s_host = try parseSnapshot("host@HEAD");
    try std.testing.expectEqual(TreeRef.host, s_host.at.tree);
    try std.testing.expectEqualStrings("HEAD", s_host.at.sel.git_rev);

    try std.testing.expectError(error.InvalidRef, parseSnapshot(""));
    try std.testing.expectError(error.InvalidRef, parseSnapshot("ws-a"));
    try std.testing.expectError(error.InvalidName, parseSnapshot("pin:"));
    try std.testing.expectError(error.InvalidName, parseSnapshot("pin:bad@name"));
    try std.testing.expectError(error.InvalidSelector, parseSnapshot("path:/tmp/a@base"));
    try std.testing.expectError(error.InvalidSelector, parseSnapshot("ws-a@HEAD"));
    try std.testing.expectError(error.InvalidSelector, parseSnapshot("host@base"));
    try std.testing.expectError(error.InvalidSelector, parseSnapshot("ws-a@base@extra"));
    try std.testing.expectError(error.InvalidSelector, parseSnapshot("ws-a@"));
    try std.testing.expectError(error.InvalidName, parseSnapshot("@base"));

    // parseTarget full disambiguation order
    try std.testing.expectEqual(TreeRef.host, (try parseTarget("host")).tree);
    try std.testing.expectEqualStrings("v1", (try parseTarget("pin:v1")).snapshot.pin);
    try std.testing.expectEqualStrings("/tmp/foo@bar", (try parseTarget("path:/tmp/foo@bar")).tree.path);
    try std.testing.expectEqualStrings("ws_1", (try parseTarget("id:ws_1@cursor")).snapshot.at.tree.id);
    try std.testing.expectEqual(Selector.cursor, (try parseTarget("id:ws_1@cursor")).snapshot.at.sel);
    try std.testing.expectEqualStrings("ws_1", (try parseTarget("id:ws_1")).tree.id);
    try std.testing.expectEqualStrings("0123456", (try parseTarget("0123456")).snapshot.sha);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", (try parseTarget("0123456789abcdef0123456789abcdef01234567")).snapshot.sha);
    try std.testing.expectEqualStrings("ws-a", (try parseTarget("ws-a")).tree.ws);
    try std.testing.expectError(error.InvalidRef, parseTarget(""));
    try std.testing.expectError(error.InvalidName, parseTarget("none"));
}

test "parseRange handles four quadrants and rejects malformed delimiters" {
    const r1 = try parseRange("ws-a@base..ws-a@ckpt-2");
    try std.testing.expectEqual(Selector.base, r1.from.snapshot.at.sel);
    try std.testing.expectEqual(Selector{ .ckpt = 2 }, r1.to.snapshot.at.sel);

    const r2 = try parseRange("host@main..ws-b");
    try std.testing.expectEqualStrings("main", r2.from.snapshot.at.sel.git_rev);
    try std.testing.expectEqualStrings("ws-b", r2.to.tree.ws);

    const r3 = try parseRange("ws-a..pin:v1");
    try std.testing.expectEqualStrings("ws-a", r3.from.tree.ws);
    try std.testing.expectEqualStrings("v1", r3.to.snapshot.pin);

    const r4 = try parseRange("host..path:/tmp/other");
    try std.testing.expectEqual(TreeRef.host, r4.from.tree);
    try std.testing.expectEqualStrings("/tmp/other", r4.to.tree.path);

    const bad_ranges = [_][]const u8{
        "",
        "ws-a",
        "..ws-a",
        "ws-a..",
        "..",
        "ws-a...ws-b",
        "ws-a....ws-b",
        "ws-a...",
        "ws-a..ws-b..ws-c",
        "ws-a..host@base",
    };
    for (bad_ranges) |bad| {
        const expected = if (std.mem.eql(u8, bad, "ws-a..host@base")) error.InvalidSelector else error.InvalidRange;
        try std.testing.expectError(expected, parseRange(bad));
    }
}
