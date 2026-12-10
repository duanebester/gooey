//! gooey-openui: a bounded, allocation-free OpenUI Lang 1.0 client for Gooey.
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
    _ = @import("conformance.zig");
    _ = @import("simulation.zig");
}
