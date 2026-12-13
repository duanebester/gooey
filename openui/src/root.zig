//! gooey-openui: a bounded, allocation-free OpenUI Lang 1.0 client for Gooey.
const std = @import("std");
const lexer = @import("lexer.zig");
const prepare = @import("prepare.zig");
const statements = @import("statements.zig");
const expression = @import("expression.zig");
const program = @import("program.zig");
const literals = @import("literals.zig");
const catalog = @import("catalog.zig");
const render = @import("render.zig");
const diagnostics = @import("diagnostics.zig");
const evaluate = @import("evaluate.zig");
const reply = @import("reply.zig");
pub const Status = reply.Status;
pub const Limits = @import("limits.zig").GenUILimits;
pub const Stats = render.Stats;
pub const Limit = evaluate.Limit;
pub const Action = evaluate.ExternalStep;

/// One application budget specializes both Gooey's shared pools and the owned reply.
pub fn Budget(comptime core: @import("gooey").ResourceLimits, comptime package: Limits) type {
    const combined = comptime core.with_demand(package.demand());
    return struct {
        pub const limits = combined;
        pub const openui = package;
        pub const Reply = reply.Reply(package);
    };
}

/// VOPR builds a separate reference tree. These stages are not application API.
pub const internals = struct {
    pub const Reply = reply.Reply;
    pub const evaluate = @import("evaluate.zig");
    pub const program = @import("program.zig");
    pub const render = @import("render.zig");
};

test "the package ceilings fit core and satisfy every stage's relationships" {
    const maximum = Budget(.ceiling, .ceiling);
    const ceiling = maximum.openui;
    try std.testing.expect(maximum.limits.check() == null);
    var shallow = maximum.limits;
    shallow.build.box_depth_max -= 1;
    try std.testing.expectEqualStrings("box_depth_max", shallow.check().?.field);
    const Program = program.Program(ceiling.program);
    _ = evaluate.Evaluator(ceiling.evaluate, Program);
    render.validate(ceiling.render);
    try std.testing.expect(Program.statement_count_max == ceiling.program.statement_count_max);
}

// Fill all eight pools with a host and one reply. Their depth overlaps, their counts add,
// and core's text fields already consume nine handlers each. Probe each floor independently.
test "combined demand fits exactly and detects one extra unit in each pool" {
    const core = @import("gooey").ResourceLimits.standard;
    const host = comptime core.with_demand(.{
        .box_depth = core.build.box_depth_max,
        .elements = core.build.element_count_frame_max - 1032,
        .accessible_elements = core.a11y.element_count_max - 1032,
        .keys = core.build.key_count_frame_max - 512,
        .hit_records = core.records.hit_record_count_frame_max - 512,
        .handlers = core.records.handler_count_frame_max - core.textFieldHandlerCount() - 512,
        .text_bytes = core.build.text_bytes_frame_max - 6144,
        .glyphs = 2048,
    });
    const exact = Budget(host, .chat).limits;
    try std.testing.expect(exact.check() == null);
    inline for (.{
        .{ "box_depth", "box_depth_max" },
        .{ "elements", "element_count_frame_max" },
        .{ "accessible_elements", "element_count_max" },
        .{ "keys", "key_count_frame_max" },
        .{ "hit_records", "hit_record_count_frame_max" },
        .{ "handlers", "handler_count_frame_max" },
        .{ "text_bytes", "text_bytes_frame_max" },
        .{ "glyphs", "glyph_count_frame_max" },
    }) |field| {
        var trial = exact;
        @field(trial.demand, field[0]) += 1;
        const failure = trial.check() orelse return error.MissingDemand;
        try std.testing.expectEqualStrings(field[1], failure.field);
        try std.testing.expectEqual(failure.value + 1, failure.bound);
    }
}

test {
    _ = lexer;
    _ = prepare;
    _ = statements;
    _ = expression;
    _ = program;
    _ = literals;
    _ = catalog;
    _ = render;
    _ = diagnostics;
    _ = reply;
    _ = @import("conformance.zig");
    _ = @import("simulation.zig");
}
