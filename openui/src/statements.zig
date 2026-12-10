//! Statement boundaries (language.md, section 1.4) over lexed tokens. A newline ends a
//! statement only at bracket depth zero, outside an open ternary, and when the next line
//! does not start with `?`. Strings with raw newlines are single tokens already.
const std = @import("std");
const lexer = @import("lexer.zig");

const assert = std.debug.assert;
const Token = lexer.Token;

pub const Statement = struct {
    /// Index of the name token, an identifier or state name.
    name: u32,
    /// Token range of the right-hand side, exclusive end.
    value_start: u32,
    value_end: u32,
};

pub const Error = error{StatementCapacityExhausted};

pub const Split = struct {
    count: u32,
    /// Statements before this index are complete: their ending newline arrived and the
    /// next line's first token, which is not `?`, arrived too (section 4, rule 1). The
    /// rest are pending and get parsed again on every chunk.
    complete_count: u32,
};

/// Tracks what keeps a statement open across a newline (section 1.4, rules 1 and 3).
/// A ternary is open from its `?` until the first operand after its matching `:`, so
/// a newline while any ternary at depth zero is open continues the statement.
const Cursor = struct {
    depth: u32 = 0,
    /// Ternaries at depth zero whose else branch has no operand yet.
    ternary_open: u32 = 0,
    /// Of those, how many have seen their `:`.
    else_pending: u32 = 0,

    fn open(self: *const Cursor) bool {
        assert(self.else_pending <= self.ternary_open);
        return self.depth > 0 or self.ternary_open > 0;
    }

    fn step(self: *Cursor, kind: lexer.TokenKind) void {
        const depth_before = self.depth;
        defer assert(self.depth <= depth_before + 1);
        defer assert(self.else_pending <= self.ternary_open);
        switch (kind) {
            .paren_open, .bracket_open, .brace_open => {
                if (self.depth == 0) self.closeElse();
                self.depth += 1;
            },
            // A closing bracket that does not match an open one leaves the depth alone.
            .paren_close, .bracket_close, .brace_close => self.depth -|= 1,
            .question => if (self.depth == 0) {
                self.ternary_open += 1;
            },
            .colon => if (self.depth == 0 and self.else_pending < self.ternary_open) {
                self.else_pending += 1;
            },
            .identifier, .state_name, .function_name, .string, .number => {
                if (self.depth == 0) self.closeElse();
            },
            .keyword_true, .keyword_false, .keyword_null => {
                if (self.depth == 0) self.closeElse();
            },
            else => {},
        }
    }

    /// An operand after a `:` completes that ternary.
    fn closeElse(self: *Cursor) void {
        assert(self.else_pending <= self.ternary_open);
        if (self.else_pending == 0) return;
        assert(self.ternary_open > 0);
        self.else_pending -= 1;
        self.ternary_open -= 1;
    }
};

/// Splits `tokens` into statements written to `out`. Lines without the shape
/// `name = expression` are skipped without an error.
pub fn split(tokens: []const Token, out: []Statement) Error!Split {
    var result: Split = .{ .count = 0, .complete_count = 0 };
    var start: u32 = 0;
    const length: u32 = @intCast(tokens.len);
    while (start < length) {
        const boundary = findEnd(tokens, start);
        assert(boundary.end >= start);
        assert(boundary.end <= length);
        if (shaped(tokens[start..boundary.end])) {
            if (result.count == out.len) return error.StatementCapacityExhausted;
            out[result.count] = .{
                .name = start,
                .value_start = start + 2,
                .value_end = boundary.end,
            };
            result.count += 1;
            if (boundary.complete) result.complete_count = result.count;
        }
        assert(boundary.end + 1 > start);
        start = boundary.end + 1;
    }
    assert(result.complete_count <= result.count);
    return result;
}

const Boundary = struct { end: u32, complete: bool };

/// The index of the newline that ends the statement starting at `start`, or the token
/// count when the input ends first, which leaves the statement pending.
fn findEnd(tokens: []const Token, start: u32) Boundary {
    assert(start < tokens.len);
    assert(tokens.len <= std.math.maxInt(u32));
    var cursor: Cursor = .{};
    var index = start;
    while (index < tokens.len) : (index += 1) {
        const kind = tokens[index].kind;
        if (kind == .newline and !cursor.open()) {
            const next = nextToken(tokens, index + 1) orelse {
                return .{ .end = index, .complete = false };
            };
            if (tokens[next].kind != .question) return .{ .end = index, .complete = true };
        }
        cursor.step(kind);
    }
    return .{ .end = @intCast(tokens.len), .complete = false };
}

fn nextToken(tokens: []const Token, start: u32) ?u32 {
    assert(start <= tokens.len);
    assert(start > 0);
    var index = start;
    while (index < tokens.len) : (index += 1) {
        if (tokens[index].kind != .newline) return index;
    }
    return null;
}

fn shaped(range: []const Token) bool {
    if (range.len < 2) return false;
    // The lexer never emits an empty token range.
    assert(range[0].start < range[0].end);
    assert(range[1].start < range[1].end);
    const name = range[0].kind == .identifier or range[0].kind == .state_name;
    return name and range[1].kind == .equal;
}

fn splitSource(source: []const u8, statements: []Statement) !Split {
    var tokens: [128]Token = undefined;
    const lexed = try lexer.lex(source, &tokens);
    assert(lexed.count <= tokens.len);
    const result = try split(tokens[0..lexed.count], statements);
    assert(result.complete_count <= result.count);
    return result;
}

// Goal: entry/006 and streaming/003. A ternary whose `?` and `:` start new lines stays
// one statement, and so does a branch left empty at a line end.
// Goal: entry/006. A ternary stays open after its then branch until the else branch has an
// operand, even when `:` starts its own line.
test "a ternary stays open until its else branch has an operand" {
    var statements: [8]Statement = undefined;
    const source = "r = $d\n  ? a\n  : b\nn = $x ? (\n 1) : [\n 2]\nw = a ? b ? c : d : e\nz = 1";
    const result = try splitSource(source, &statements);
    try std.testing.expectEqual(@as(u32, 4), result.count);
    try std.testing.expectEqual(@as(u32, 3), result.complete_count);
}

test "multi-line ternaries stay one statement" {
    var statements: [8]Statement = undefined;
    const source = "$d = false\nr = $d\n  ? a\n  : b\nx = c ?\n  y : z\nw = 1\n";
    const result = try splitSource(source, &statements);
    try std.testing.expectEqual(@as(u32, 4), result.count);
    try std.testing.expectEqual(@as(u32, 3), result.complete_count);
}

test "newlines inside brackets continue; lines without `name =` are skipped" {
    var statements: [8]Statement = undefined;
    const source = "Here you go\nroot = Stack([\n  a,\n  b\n])\na == 1\nb = 2";
    const result = try splitSource(source, &statements);
    try std.testing.expectEqual(@as(u32, 2), result.count);
    try std.testing.expectEqual(@as(u32, 1), result.complete_count);
}

// Goal: a statement's newline alone does not complete it while streaming, because the
// next line could still start with `?`.
test "a statement completes only once the next line's first token arrives" {
    var statements: [4]Statement = undefined;
    const waiting = try splitSource("s = $n > 0\n", &statements);
    try std.testing.expectEqual(@as(u32, 1), waiting.count);
    try std.testing.expectEqual(@as(u32, 0), waiting.complete_count);
    const continued = try splitSource("s = $n > 0\n  ? \"a\"\n", &statements);
    try std.testing.expectEqual(@as(u32, 1), continued.count);
    try std.testing.expectEqual(@as(u32, 0), continued.complete_count);
}

test "statements fill the slice exactly and fail one past it" {
    var statements: [2]Statement = undefined;
    _ = try splitSource("a = 1\nb = 2", &statements);
    const over = splitSource("a = 1\nb = 2\nc = 3", &statements);
    try std.testing.expectError(error.StatementCapacityExhausted, over);
}
