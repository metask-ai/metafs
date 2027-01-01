//! Modular E2E suite: lifecycle, schema guards, and JSON/pool contracts.
test {
    _ = @import("lifecycle_test.zig");
    _ = @import("contracts_test.zig");
    _ = @import("step_transparency_test.zig");
}
