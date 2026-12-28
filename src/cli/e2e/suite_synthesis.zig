//! Modular E2E suite: cross-feature synthesis, failpoint crash recovery, and stateful model test.
test {
    _ = @import("invariants_and_model_test.zig");
}
