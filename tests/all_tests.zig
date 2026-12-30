//! Conformance test root: aggregates the shared-vector suite and the
//! malformed / roundtrip / API scenarios required by ARCHITECTURE §7.

test {
    _ = @import("vectors_tests.zig");
    _ = @import("roundtrip_tests.zig");
    _ = @import("canonical_nan_tests.zig");
    _ = @import("malformed_tests.zig");
    _ = @import("utf8_chunk_tests.zig");
    _ = @import("chunk_lifetime_tests.zig");
    _ = @import("array_growth_tests.zig");
    _ = @import("float_run_tests.zig");
    _ = @import("receiver_cap_tests.zig");
    _ = @import("limit_terminal_tests.zig");
    _ = @import("no_allocation_tests.zig");
    _ = @import("sequence_growth_tests.zig");
    _ = @import("schema_bound_tests.zig");
    _ = @import("header_limits_tests.zig");
    _ = @import("header_limits_nested_tests.zig");
    _ = @import("boolean_tolerant_tests.zig");
    _ = @import("fixlen_array_kind_tests.zig");
    _ = @import("sequence_skip_tests.zig");
    _ = @import("api_tests.zig");
    _ = @import("readme_generated_example.zig");
    _ = @import("readme_tests.zig");
    _ = @import("devcontainer_tests.zig");
    _ = @import("bench_spec_tests.zig");
}
