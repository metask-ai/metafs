//! Unified single-link E2E test suite wiring the dual black-box oracle (`oracle.zig`)
//! and 6 orthogonal domain suites into one binary.

comptime {
    _ = @import("oracle.zig");
    _ = @import("lineage_and_export_test.zig");
    _ = @import("cache_and_resource_test.zig");
    _ = @import("fault_and_doctor_test.zig");
    _ = @import("shim_and_contracts_test.zig");
    _ = @import("model_and_trace_test.zig");
    _ = @import("verification_oracle_test.zig");
}
