//! External Git plumbing engine interface (DESIGN.md §5).
//! Dependency rule (DESIGN.md §2.2): depends ONLY on `core` and Zig `std` (no libc).

const std = @import("std");
const core = @import("core");

// Internal implementation modules (kept private so tests/callers cannot couple to internal stages).
const runner_mod = @import("runner.zig");
const refs_mod = @import("refs.zig");
const base_mod = @import("base.zig");
const seeds_mod = @import("seeds.zig");
const index_reader = @import("index_reader.zig");
const checkpoint_mod = @import("checkpoint.zig");
const rollback_mod = @import("rollback.zig");
const export_branch_mod = @import("export_branch.zig");

// Narrow compatibility namespaces strictly limited to existing Wave 2 `src/cli/` call sites.
pub const runner = struct {
    pub const stripPathDir = runner_mod.stripPathDir;
    pub const probeWorkTreeIgnoreCase = runner_mod.probeWorkTreeIgnoreCase;
    pub const matchGlob = runner_mod.matchGlob;
    pub const runHostGitWithEnv = runner_mod.runHostGitWithEnv;
    pub const matchesAnyExcludePattern = runner_mod.matchesAnyExcludePattern;
    pub const normalizeRelPath = runner_mod.normalizeRelPath;
};

pub const refs = struct {
    pub const listMetafsRefs = refs_mod.listMetafsRefs;
    pub const walkOwnedCommitsForRebuildWithLegacy = refs_mod.walkOwnedCommitsForRebuildWithLegacy;
};

pub const rollback = struct {
    pub const verifyIndexWriteTreeMatches = rollback_mod.verifyIndexWriteTreeMatches;
};

// Runner & common helpers
pub const GitEnv = runner_mod.GitEnv;
pub const GitError = runner_mod.GitError;
pub const RunResult = runner_mod.RunResult;
pub const TempIndex = runner_mod.TempIndex;
pub const zero_sha = runner_mod.zero_sha;
pub const runExtGit = runner_mod.runExtGit;
pub const runExtGitWithStdin = runner_mod.runExtGitWithStdin;
pub const runGitAddAll = runner_mod.runGitAddAll;
pub const runHostGit = runner_mod.runHostGit;
pub const runHostGitWithEnv = runner_mod.runHostGitWithEnv;
pub const runBareGit = runner_mod.runBareGit;
pub const runBareGitWithStdin = runner_mod.runBareGitWithStdin;
pub const runGitInCwd = runner_mod.runGitInCwd;
pub const stripPathDir = runner_mod.stripPathDir;
pub const probeWorkTreeIgnoreCase = runner_mod.probeWorkTreeIgnoreCase;
pub const formatHiddenCheckpointRef = runner_mod.formatHiddenCheckpointRef;
pub const formatHiddenBaseRef = runner_mod.formatHiddenBaseRef;
pub const formatHiddenHeadRef = runner_mod.formatHiddenHeadRef;
pub const formatBranchRef = runner_mod.formatBranchRef;
pub const formatHiddenPinRef = runner_mod.formatHiddenPinRef;
pub const updateRefCas = runner_mod.updateRefCas;
pub const deleteRefCas = runner_mod.deleteRefCas;
pub const resolveTreeSha = runner_mod.resolveTreeSha;
pub const parseShaHex = runner_mod.parseShaHex;
pub const isZeroSha = runner_mod.isZeroSha;
pub const copyFilePreserveMtime = runner_mod.copyFilePreserveMtime;

// MetaFS v2 refs, trailers, revision resolution, and cache rebuild
pub const RefEntry = refs_mod.RefEntry;
pub const CommitMeta = refs_mod.CommitMeta;
pub const RebuiltSnapshot = refs_mod.RebuiltSnapshot;
pub const RebuildResult = refs_mod.RebuildResult;
pub const formatBaseRef = refs_mod.formatBaseRef;
pub const formatHeadRef = refs_mod.formatHeadRef;
pub const formatCursorRef = refs_mod.formatCursorRef;
pub const formatCursorNextRef = refs_mod.formatCursorNextRef;
pub const formatUserPinRef = refs_mod.formatUserPinRef;
pub const freeRefEntries = refs_mod.freeRefEntries;
pub const listMetafsRefs = refs_mod.listMetafsRefs;
pub const readRefIfExists = refs_mod.readRefIfExists;
pub const pinRefCas = refs_mod.pinRefCas;
pub const unpinRefCas = refs_mod.unpinRefCas;
pub const deleteNodeRefsAtomic = refs_mod.deleteNodeRefsAtomic;
pub const verifyCommitReachableAndClosed = refs_mod.verifyCommitReachableAndClosed;
pub const resolveGitRev = refs_mod.resolveGitRev;
pub const TrailerExtras = refs_mod.TrailerExtras;
pub const formatCommitWithTrailers = refs_mod.formatCommitWithTrailers;
pub const formatCommitWithTrailersEx = refs_mod.formatCommitWithTrailersEx;
pub const parseRawCommitObject = refs_mod.parseRawCommitObject;
pub const readCommitTrailers = refs_mod.readCommitTrailers;
pub const walkOwnedCommitsForRebuild = refs_mod.walkOwnedCommitsForRebuild;

// Repo discovery, binary index inspection, guarded Method B, and freezeBase
pub const IndexScan = index_reader.IndexScan;
pub const inspectIndexBytes = index_reader.inspectIndexBytes;
pub const inspectIndexFile = index_reader.inspectIndexFile;
pub const RepoInfo = base_mod.RepoInfo;
pub const MethodBEligibility = base_mod.MethodBEligibility;
pub const FreezeBaseOptions = base_mod.FreezeBaseOptions;
pub const FreezeBaseResult = base_mod.FreezeBaseResult;
pub const CopyIndexFn = base_mod.CopyIndexFn;
pub const discoverRepo = base_mod.discoverRepo;
pub const discoverRepoRoot = base_mod.discoverRepoRoot;
pub const discoverRepoRootWithEnv = base_mod.discoverRepoRootWithEnv;
pub const discoverRepoWithEnv = base_mod.discoverRepoWithEnv;
pub const resolveCommonGitDir = base_mod.resolveCommonGitDir;
pub const readHeadSha = base_mod.readHeadSha;
pub const detectHostMergeRebaseState = base_mod.detectHostMergeRebaseState;
pub const detectHostDirtyState = base_mod.detectHostDirtyState;
pub const checkMethodBEligibility = base_mod.checkMethodBEligibility;
pub const freezeBase = base_mod.freezeBase;
pub const freezeBaseWithOptions = base_mod.freezeBaseWithOptions;
pub const freeStringSlice = base_mod.freeStringSlice;
pub const listTrackedFiles = base_mod.listTrackedFiles;
pub const listTreeFiles = base_mod.listTreeFiles;
pub const listIgnoredDirs = base_mod.listIgnoredDirs;
pub const SkipDirFn = base_mod.SkipDirFn;
pub const detectNestedGitDirs = base_mod.detectNestedGitDirs;
pub const detectNestedGitDirsFiltered = base_mod.detectNestedGitDirsFiltered;
pub const collectIgnoredNestedGitPaths = base_mod.collectIgnoredNestedGitPaths;
pub const freeNestedGitDirs = base_mod.freeNestedGitDirs;

// Seed discovery & pattern helpers
pub const max_seed_hash_bytes = seeds_mod.max_seed_hash_bytes;
pub const default_ephemeral_patterns = seeds_mod.default_ephemeral_patterns;
pub const SeedEntry = seeds_mod.SeedEntry;
pub const SeedsDigestOutcome = seeds_mod.SeedsDigestOutcome;
pub const emptySeedsDigestHex = seeds_mod.emptySeedsDigestHex;
pub const computeSeedsDigest = seeds_mod.computeSeedsDigest;
pub const freeSeedEntries = seeds_mod.freeSeedEntries;
pub const matchesPathPattern = seeds_mod.matchesPathPattern;
pub const matchesAnyPattern = seeds_mod.matchesAnyPattern;
pub const isBuiltinReservedSeedPath = seeds_mod.isBuiltinReservedSeedPath;
pub const scanIgnoredSeeds = seeds_mod.scanIgnoredSeeds;

// Status, diff, tree SHA, and checkpoints
pub const DiffSummary = checkpoint_mod.DiffSummary;
pub const DiffTier = checkpoint_mod.DiffTier;
pub const DiffResult = checkpoint_mod.DiffResult;
pub const DiffTreeSpec = checkpoint_mod.DiffTreeSpec;
pub const DiffEndpoint = checkpoint_mod.DiffEndpoint;
pub const CheckpointTier = checkpoint_mod.CheckpointTier;
pub const CheckpointRefTarget = checkpoint_mod.CheckpointRefTarget;
pub const CheckpointResult = checkpoint_mod.CheckpointResult;
pub const FastStateDigest = checkpoint_mod.FastStateDigest;
pub const parseDiffStatSummary = checkpoint_mod.parseDiffStatSummary;
pub const currentWorkTreeSha = checkpoint_mod.currentWorkTreeSha;
pub const computeFastStateDigest = checkpoint_mod.computeFastStateDigest;
pub const isWorkTreeCleanAgainst = checkpoint_mod.isWorkTreeCleanAgainst;
pub const diffWorkspace = checkpoint_mod.diffWorkspace;
pub const diffRange = checkpoint_mod.diffRange;
pub const createCheckpoint = checkpoint_mod.createCheckpoint;
pub const createCheckpointAtRef = checkpoint_mod.createCheckpointAtRef;

// Historical checkout & 4-class rollback
pub const RollbackOptions = rollback_mod.RollbackOptions;
pub const RollbackFileAction = rollback_mod.RollbackFileAction;
pub const RollbackFileEntry = rollback_mod.RollbackFileEntry;
pub const RollbackReport = rollback_mod.RollbackReport;
pub const checkoutCommitToWorkTree = rollback_mod.checkoutCommitToWorkTree;
pub const rollbackWorkspace = rollback_mod.rollbackWorkspace;

// Lightweight branch export & Git-native stacked-fork / 3-way merge parenting
pub const ExportOptions = export_branch_mod.ExportOptions;
pub const ExportResult = export_branch_mod.ExportResult;
pub const MergeTreeOutcome = export_branch_mod.MergeTreeOutcome;
pub const ExportParentOptions = export_branch_mod.ExportParentOptions;
pub const ExportParentResolution = export_branch_mod.ExportParentResolution;
pub const readCommitTreeSha = export_branch_mod.readCommitTreeSha;
pub const mergeTreeOntoParent = export_branch_mod.mergeTreeOntoParent;
pub const resolveExportParent = export_branch_mod.resolveExportParent;
pub const exportBranch = export_branch_mod.exportBranch;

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
    _ = runner_mod;
    _ = refs_mod;
    _ = seeds_mod;
    _ = index_reader;
    _ = rollback_mod;
    _ = @import("tests.zig");
}
