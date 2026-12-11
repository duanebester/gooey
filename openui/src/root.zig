//! gooey-openui: a bounded, allocation-free OpenUI Lang 1.0 client for Gooey.
const std = @import("std");
pub const lexer = @import("lexer.zig");
pub const prepare = @import("prepare.zig");
pub const statements = @import("statements.zig");
pub const expression = @import("expression.zig");
pub const program = @import("program.zig");
pub const literals = @import("literals.zig");
pub const catalog = @import("catalog.zig");
pub const render = @import("render.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const evaluate = @import("evaluate.zig");
pub const merge = @import("merge.zig");
pub const transcript = @import("transcript.zig");
pub const reply = @import("reply.zig");
pub const prompt = @import("prompt.zig").prompt;
pub const Reply = reply.Reply;

// Goal: every core ceiling is a coherent budget for this package. Method: build each
// stage's type from the ceilings, which runs its comptime relationship checks.
test "the core openui ceilings satisfy every stage's relationships" {
    const ceiling = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui")).ceiling;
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
    _ = merge;
    _ = transcript;
    _ = reply;
    _ = @import("prompt.zig");
    _ = @import("conformance.zig");
    _ = @import("simulation.zig");
}
