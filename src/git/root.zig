//! External Git plumbing engine interface (DESIGN.md §5).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core` and Zig `std` (no libc).

const std = @import("std");
const core = @import("core");

pub const runner = @import("runner.zig");
pub const refs = @import("refs.zig");
pub const base = @import("base.zig");
pub const seeds = @import("seeds.zig");
pub const index_fast = @import("index_fast.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const rollback = @import("rollback.zig");
pub const export_branch = @import("export_branch.zig");

// Runner & common helpers
pub const GitEnv = runner.GitEnv;
pub const GitError = runner.GitError;
pub const RunResult = runner.RunResult;
pub const TempIndex = runner.TempIndex;
pub const zero_sha = runner.zero_sha;
pub const runExtGit = runner.runExtGit;
pub const runExtGitWithStdin = runner.runExtGitWithStdin;
pub const runGitAddAll = runner.runGitAddAll;
pub const runHostGit = runner.runHostGit;
pub const runBareGit = runner.runBareGit;
pub const runBareGitWithStdin = runner.runBareGitWithStdin;
pub const runGitInCwd = runner.runGitInCwd;
pub const formatHiddenCheckpointRef = runner.formatHiddenCheckpointRef;
pub const formatHiddenBaseRef = runner.formatHiddenBaseRef;
pub const formatHiddenHeadRef = runner.formatHiddenHeadRef;
pub const formatBranchRef = runner.formatBranchRef;
pub const formatHiddenPinRef = runner.formatHiddenPinRef;
pub const updateRefCas = runner.updateRefCas;
pub const deleteRefCas = runner.deleteRefCas;
pub const resolveTreeSha = runner.resolveTreeSha;
pub const parseShaHex = runner.parseShaHex;
pub const isZeroSha = runner.isZeroSha;
pub const copyFilePreserveMtime = runner.copyFilePreserveMtime;

// MetaFS v2 refs, trailers, revision resolution, and cache rebuild
pub const RefEntry = refs.RefEntry;
pub const CommitMeta = refs.CommitMeta;
pub const RebuiltSnapshot = refs.RebuiltSnapshot;
pub const RebuildResult = refs.RebuildResult;
pub const formatBaseRef = refs.formatBaseRef;
pub const formatHeadRef = refs.formatHeadRef;
pub const formatCursorRef = refs.formatCursorRef;
pub const formatCursorNextRef = refs.formatCursorNextRef;
pub const formatUserPinRef = refs.formatUserPinRef;
pub const freeRefEntries = refs.freeRefEntries;
pub const listMetafsRefs = refs.listMetafsRefs;
pub const readRefIfExists = refs.readRefIfExists;
pub const pinRefCas = refs.pinRefCas;
pub const unpinRefCas = refs.unpinRefCas;
pub const deleteNodeRefsAtomic = refs.deleteNodeRefsAtomic;
pub const verifyCommitReachableAndClosed = refs.verifyCommitReachableAndClosed;
pub const resolveGitRev = refs.resolveGitRev;
pub const TrailerExtras = refs.TrailerExtras;
pub const formatCommitWithTrailers = refs.formatCommitWithTrailers;
pub const formatCommitWithTrailersEx = refs.formatCommitWithTrailersEx;
pub const parseRawCommitObject = refs.parseRawCommitObject;
pub const readCommitTrailers = refs.readCommitTrailers;
pub const walkOwnedCommitsForRebuild = refs.walkOwnedCommitsForRebuild;

// Repo discovery, guarded Method B, and freezeBase
pub const RepoInfo = base.RepoInfo;
pub const MethodBEligibility = base.MethodBEligibility;
pub const FreezeBaseOptions = base.FreezeBaseOptions;
pub const FreezeBaseResult = base.FreezeBaseResult;
pub const CopyIndexFn = base.CopyIndexFn;
pub const discoverRepo = base.discoverRepo;
pub const discoverRepoRoot = base.discoverRepoRoot;
pub const resolveCommonGitDir = base.resolveCommonGitDir;
pub const readHeadSha = base.readHeadSha;
pub const detectHostMergeRebaseState = base.detectHostMergeRebaseState;
pub const detectHostDirtyState = base.detectHostDirtyState;
pub const checkMethodBEligibility = base.checkMethodBEligibility;
pub const freezeBase = base.freezeBase;
pub const freezeBaseWithOptions = base.freezeBaseWithOptions;
pub const freeStringSlice = base.freeStringSlice;
pub const listTrackedFiles = base.listTrackedFiles;
pub const listTreeFiles = base.listTreeFiles;
pub const listIgnoredDirs = base.listIgnoredDirs;
pub const SkipDirFn = base.SkipDirFn;
pub const detectNestedGitDirs = base.detectNestedGitDirs;
pub const detectNestedGitDirsFiltered = base.detectNestedGitDirsFiltered;
pub const collectIgnoredNestedGitPaths = base.collectIgnoredNestedGitPaths;
pub const freeNestedGitDirs = base.freeNestedGitDirs;

// Seed discovery
pub const max_seed_hash_bytes = seeds.max_seed_hash_bytes;
pub const default_ephemeral_patterns = seeds.default_ephemeral_patterns;
pub const SeedEntry = seeds.SeedEntry;
pub const freeSeedEntries = seeds.freeSeedEntries;
pub const matchesPathPattern = seeds.matchesPathPattern;
pub const matchesAnyPattern = seeds.matchesAnyPattern;
pub const isBuiltinReservedSeedPath = seeds.isBuiltinReservedSeedPath;
pub const scanIgnoredSeeds = seeds.scanIgnoredSeeds;

// Status, diff, tree SHA, and checkpoints
pub const DiffSummary = checkpoint.DiffSummary;
pub const DiffTier = checkpoint.DiffTier;
pub const DiffResult = checkpoint.DiffResult;
pub const DiffTreeSpec = checkpoint.DiffTreeSpec;
pub const DiffEndpoint = checkpoint.DiffEndpoint;
pub const CheckpointTier = checkpoint.CheckpointTier;
pub const CheckpointRefTarget = checkpoint.CheckpointRefTarget;
pub const CheckpointResult = checkpoint.CheckpointResult;
pub const FastStateDigest = checkpoint.FastStateDigest;
pub const discoverRepoRootWithEnv = base.discoverRepoRootWithEnv;
pub const discoverRepoWithEnv = base.discoverRepoWithEnv;
pub const currentWorkTreeSha = checkpoint.currentWorkTreeSha;
pub const computeFastStateDigest = checkpoint.computeFastStateDigest;
pub const isWorkTreeCleanAgainst = checkpoint.isWorkTreeCleanAgainst;
pub const diffWorkspace = checkpoint.diffWorkspace;
pub const diffRange = checkpoint.diffRange;
pub const createCheckpoint = checkpoint.createCheckpoint;
pub const createCheckpointAtRef = checkpoint.createCheckpointAtRef;

// Historical checkout & 4-class rollback
pub const RollbackOptions = rollback.RollbackOptions;
pub const RollbackFileAction = rollback.RollbackFileAction;
pub const RollbackFileEntry = rollback.RollbackFileEntry;
pub const RollbackReport = rollback.RollbackReport;
pub const checkoutCommitToWorkTree = rollback.checkoutCommitToWorkTree;
pub const rollbackWorkspace = rollback.rollbackWorkspace;

// Lightweight branch export
pub const ExportOptions = export_branch.ExportOptions;
pub const ExportResult = export_branch.ExportResult;
pub const exportBranch = export_branch.exportBranch;

test "formatHiddenCheckpointRef and Gate 0 git contract structs" {
    const gpa = std.testing.allocator;
    const ref = try formatHiddenCheckpointRef(gpa, "n_01j", 3);
    defer gpa.free(ref);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_01j/ckpt-3", ref);

    const env: GitEnv = .{
        .git_dir = "/repo/.git",
        .work_tree = "/ws/work",
        .index_file = "/ws/index",
    };
    try std.testing.expect(env.check_stat_minimal);

    const diff: DiffSummary = .{ .files_changed = 2 };
    try std.testing.expectEqual(@as(u64, 2), diff.files_changed);
    try std.testing.expect(!diff.has_unmerged);

    const elig: MethodBEligibility = .{};
    try std.testing.expect(!elig.eligible);
    try std.testing.expectEqual(core.HostDirtyState.clean, elig.host_dirty_state);

    const exp: ExportOptions = .{
        .onto = .head,
        .branch = "refs/heads/metafs/task-1",
        .message = "export",
    };
    try std.testing.expectEqual(core.ExportOnto.head, exp.onto);

    const rb: RollbackOptions = .{ .target_commit_sha = "0" ** 40 };
    try std.testing.expect(!rb.clean_build);
    try std.testing.expect(!rb.clean_ignored);
    try std.testing.expect(rb.artifact_max_mtime_ns == null);

    const b_ref = try formatBranchRef(gpa, "n_01j", 3);
    defer gpa.free(b_ref);
    try std.testing.expectEqualStrings("refs/metafs/nodes/n_01j/branch/3", b_ref);
}

test {
    _ = runner;
    _ = @import("tests.zig");
}
