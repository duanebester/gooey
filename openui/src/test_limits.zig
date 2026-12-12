//! The budget this package's own tests, conformance run, and simulation build against.
//! Not exported: apps choose their own values (see the "Resource limits" section of the
//! package README). Small on purpose, so boundary tests reach every limit quickly.
const ResourceLimits = @import("gooey").ResourceLimits;
const GenUILimits = @import("std").meta.Child(@FieldType(ResourceLimits, "openui"));

pub const limits: GenUILimits = .{
    .program = .{
        .source_bytes_max = 16 * 1024,
        .token_count_max = 4096,
        .statement_count_max = 256,
        .node_count_max = 4096,
        .extra_count_max = 4096,
        .unresolved_count_max = 64,
    },
    .evaluate = .{
        .value_count_max = 4096,
        .string_bytes_max = 16 * 1024,
        .work_count_max = 1024,
        .stack_count_max = 1024,
        .step_count_max = 16 * 1024,
        .state_count_max = 64,
        .sort_count_max = 256,
        .override_text_bytes_max = 256,
        .loop_depth_max = 8,
    },
    .render = .{
        .box_depth_max = 32,
        .visit_count_max = 256,
        .stack_count_max = 1024,
        .push_count_max = 4096,
        .text_bytes_max = 256,
        .text_bytes_frame_max = 3072,
        .element_count_frame_max = 384,
    },
};
