//! Modular E2E suite: doctor, git safety, and v2 primitives/env checks.
test {
    _ = @import("doctor_test.zig");
    _ = @import("git_safety_test.zig");
    _ = @import("toolchain_test.zig");
}
