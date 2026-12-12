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
pub const Reply = reply.Reply;
pub const Status = reply.Status;
pub const Limits = @import("gooey").ResourceLimits.OpenUI;
pub const Stats = render.Stats;
pub const Limit = evaluate.Limit;
pub const Action = evaluate.ExternalStep;

/// VOPR builds a separate reference tree. These stages are not application API.
pub const internals = struct {
    pub const evaluate = @import("evaluate.zig");
    pub const program = @import("program.zig");
    pub const render = @import("render.zig");
};

// Goal: every core ceiling is a coherent budget for this package. Method: build each
// stage's type from the ceilings, which runs its comptime relationship checks.
test "the core openui ceilings satisfy every stage's relationships" {
    const ceiling = Limits.ceiling;
    const Program = program.Program(ceiling.program);
    _ = evaluate.Evaluator(ceiling.evaluate, Program);
    render.validate(ceiling.render);
    try std.testing.expect(Program.statement_count_max == ceiling.program.statement_count_max);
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
