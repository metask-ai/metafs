//! Modular E2E suite: doctor, git safety, and fast adapters/env checks.
test {
    _ = @import("doctor_test.zig");
    _ = @import("git_safety_test.zig");
    _ = @import("toolchain_test.zig");
}
