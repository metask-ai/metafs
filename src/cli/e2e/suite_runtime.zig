//! Modular E2E suite: git shim/barrier, exec/leases, and bindings/slots/concurrency.
test {
    _ = @import("git_shim_test.zig");
    _ = @import("exec_lease_test.zig");
    _ = @import("bindings_slots_test.zig");
}
