//! Expression parser (language.md, sections 1.5 and 1.6). Recursion is forbidden, so this
//! is a shunting-yard parser over two fixed stacks: operands and frames. A frame is an
//! operator waiting for its right side, or an open group (parentheses, array, object,
//! call, index). Groups still open when the tokens run out are closed implicitly, which is
//! the bracket half of the streaming tail rule (section 4, rule 2). Nodes go into a
//! caller-owned pool, so parsing never allocates.
const std = @import("std");
const lexer = @import("lexer.zig");

const assert = std.debug.assert;
const Token = lexer.Token;
const TokenKind = lexer.TokenKind;

/// Open groups plus pending operators. Deeper input fails with `NestingTooDeep`.
pub const stack_depth_max: u32 = 128;
/// Marks a key node read from a token that cannot be a key: the key is `?`.
pub const key_unknown: u32 = std.math.maxInt(u32);

pub const Op = enum(u8) {
    or_or,
    and_and,
    equal,
    not_equal,
    greater,
    less,
    greater_equal,
    less_equal,
    add,
    subtract,
    multiply,
    divide,
    remainder,
    not,
    negate,
};

pub const NodeKind = enum(u8) {
    string, // a: token
    number, // a: token
    true_value,
    false_value,
    null_value,
    reference, // a: token
    state, // a: token, `$name`
    key, // a: token, or key_unknown
    unary, // op, a: operand
    binary, // op, a: left, b: right
    ternary, // a: condition, b: then, c: else
    member, // a: object, b: field token
    index, // a: object, b: index expression
    array, // a: first child in extra, b: child count
    object, // a, b: as array; children alternate key, value
    call, // a, b: as array; c: name token, a component or `@` function
};

pub const Node = struct {
    kind: NodeKind,
    op: Op = .add,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
};

pub const Error = error{
    NodeCapacityExhausted,
    ExtraCapacityExhausted,
    NestingTooDeep,
    /// An operand is missing, as in `1 +`. The statement is dropped (section 4, rule 2).
    Incomplete,
};

/// Node storage for one program. `extra` holds child lists for arrays, objects, and calls.
pub const Pool = struct {
    nodes: []Node,
    node_count: u32 = 0,
    extra: []u32,
    extra_count: u32 = 0,

    pub fn children(self: *const Pool, node: Node) []const u32 {
        assert(node.kind == .array or node.kind == .object or node.kind == .call);
        assert(node.a + node.b <= self.extra_count);
        return self.extra[node.a..][0..node.b];
    }

    fn add(self: *Pool, node: Node) Error!u32 {
        assert(self.node_count <= self.nodes.len);
        if (self.node_count == self.nodes.len) return error.NodeCapacityExhausted;
        self.nodes[self.node_count] = node;
        self.node_count += 1;
        assert(self.node_count <= self.nodes.len);
        return self.node_count - 1;
    }

    fn addChildren(self: *Pool, items: []const u32) Error!u32 {
        assert(self.extra_count <= self.extra.len);
        if (items.len > self.extra.len - self.extra_count) return error.ExtraCapacityExhausted;
        const start = self.extra_count;
        @memcpy(self.extra[start..][0..items.len], items);
        self.extra_count += @intCast(items.len);
        assert(self.extra_count <= self.extra.len);
        return start;
    }
};

const Marker = enum(u8) { unary, binary, question, colon, paren, array, object, call, index };

const Frame = struct {
    marker: Marker,
    op: Op = .add,
    /// Groups: the operand count when the group opened.
    height: u32 = 0,
    /// Calls: the name token.
    name: u32 = 0,

    fn isGroup(self: Frame) bool {
        // Groups are exactly the markers from `paren` to the last one.
        comptime assert(@backingInt(Marker.colon) + 1 == @backingInt(Marker.paren));
        comptime assert(@backingInt(Marker.index) + 1 == std.enums.values(Marker).len);
        return @backingInt(self.marker) >= @backingInt(Marker.paren);
    }

    /// Ternary frames bind loosest; unary frames bind tightest.
    fn precedence(self: Frame) u8 {
        const result: u8 = switch (self.marker) {
            .question, .colon => 1,
            .unary => 8,
            .binary => opPrecedence(self.op),
            else => unreachable,
        };
        assert(result >= 1);
        assert(result <= 8);
        return result;
    }
};

const Expect = enum { operand, operator, key, colon };

/// The token range of one expression. Nodes store absolute token indices, so every
/// statement of a program can share one token array.
pub const Range = struct { start: u32, end: u32 };

/// Parses one expression from `tokens[range.start..range.end]`, the right side of a
/// statement. Tokens after a complete top-level expression are ignored
/// (implementation-defined in 1.0).
pub fn parse(source: []const u8, tokens: []const Token, range: Range, pool: *Pool) Error!u32 {
    assert(range.start <= range.end);
    assert(range.end <= tokens.len);
    // Lookahead and group skipping stop at the statement's end.
    const scoped = tokens[0..range.end];
    var parser: Parser = .{ .source = source, .tokens = scoped, .pool = pool };
    var index: u32 = range.start;
    while (index < scoped.len and !parser.stopped) {
        const before = index;
        index = try parser.step(index);
        assert(index > before);
        assert(parser.frame_count <= stack_depth_max);
    }
    return parser.finish();
}

const Parser = struct {
    source: []const u8,
    tokens: []const Token,
    pool: *Pool,
    operands: [stack_depth_max]u32 = undefined,
    operand_count: u32 = 0,
    frames: [stack_depth_max]Frame = undefined,
    frame_count: u32 = 0,
    expect: Expect = .operand,
    stopped: bool = false,

    fn step(self: *Parser, index: u32) Error!u32 {
        assert(index < self.tokens.len);
        assert(!self.stopped);
        switch (self.expect) {
            .operand => return self.operand(index),
            .operator => return self.operator(index),
            .key => return self.key(index),
            .colon => {
                self.expect = .operand;
                if (self.tokens[index].kind == .colon) return index + 1;
                return self.operand(index);
            },
        }
    }

    fn operand(self: *Parser, index: u32) Error!u32 {
        assert(self.expect != .key);
        assert(index < self.tokens.len);
        const kind = self.tokens[index].kind;
        switch (kind) {
            .string => try self.leaf(.string, index),
            .number => try self.leaf(.number, index),
            .keyword_true => try self.leaf(.true_value, index),
            .keyword_false => try self.leaf(.false_value, index),
            .keyword_null => try self.leaf(.null_value, index),
            .state_name => try self.leaf(.state, index),
            .identifier, .function_name => {
                if (self.opensCall(index)) {
                    const height = self.operand_count;
                    try self.push(.{ .marker = .call, .height = height, .name = index });
                    return index + 2;
                }
                // A bare `@name` is not a call; it evaluates to null.
                try self.leaf(if (kind == .identifier) .reference else .null_value, index);
            },
            .bang => try self.push(.{ .marker = .unary, .op = .not }),
            .minus => try self.push(.{ .marker = .unary, .op = .negate }),
            .paren_open => try self.push(.{ .marker = .paren, .height = self.operand_count }),
            .bracket_open => try self.push(.{ .marker = .array, .height = self.operand_count }),
            .brace_open => {
                try self.push(.{ .marker = .object, .height = self.operand_count });
                self.expect = .key;
            },
            // An empty group, or a closer after a trailing comma.
            .paren_close, .bracket_close, .brace_close => return self.close(index),
            // Empty elements, stray operators, and newlines inside groups are skipped.
            else => {},
        }
        return index + 1;
    }

    fn operator(self: *Parser, index: u32) Error!u32 {
        // Operator position is reached only after an operand was pushed.
        assert(self.operand_count > 0);
        assert(self.expect == .operator);
        assert(index < self.tokens.len);
        const kind = self.tokens[index].kind;
        if (binaryOp(kind)) |op| {
            try self.reduceWhile(opPrecedence(op));
            try self.push(.{ .marker = .binary, .op = op });
            self.expect = .operand;
            return index + 1;
        }
        switch (kind) {
            .question => {
                try self.reduceWhile(2);
                try self.push(.{ .marker = .question });
                self.expect = .operand;
            },
            .colon => try self.ternaryColon(),
            .dot => return self.member(index),
            .bracket_open => {
                try self.push(.{ .marker = .index, .height = self.operand_count });
                self.expect = .operand;
            },
            // A member access is never callable, and `Count(x)` without `@` is the
            // reference `Count`: the arguments are lost (section 1.5).
            .paren_open => return skipGroup(self.tokens, index),
            .comma => try self.separate(),
            .paren_close, .bracket_close, .brace_close => return self.close(index),
            .newline, .equal => {},
            // Commas are optional: another operand starts the next element.
            else => {
                try self.separate();
                if (self.stopped) return index + 1;
                if (self.expect == .key) return self.key(index);
                return self.operand(index);
            },
        }
        return index + 1;
    }

    fn key(self: *Parser, index: u32) Error!u32 {
        assert(self.frame_count > 0);
        assert(self.frames[self.frame_count - 1].marker == .object);
        switch (self.tokens[index].kind) {
            .brace_close => return self.close(index),
            .comma, .newline => return index + 1,
            .identifier, .string, .number, .state_name => {
                _ = try self.pushOperand(.{ .kind = .key, .a = index });
            },
            // Any other token is read as the key `?`.
            else => _ = try self.pushOperand(.{ .kind = .key, .a = key_unknown }),
        }
        self.expect = .colon;
        return index + 1;
    }

    /// `a.field`: the field is the next token, read as a string key.
    fn member(self: *Parser, index: u32) Error!u32 {
        assert(self.operand_count > 0);
        assert(index < self.tokens.len);
        assert(self.tokens[index].kind == .dot);
        if (index + 1 == self.tokens.len) return index + 1;
        const field = index + 1;
        switch (self.tokens[field].kind) {
            .identifier, .number, .string, .state_name => {},
            .keyword_true, .keyword_false, .keyword_null => {},
            else => return index + 1,
        }
        // Postfix binds tightest, so it applies to the top operand before pending unaries.
        const object = self.operands[self.operand_count - 1];
        const node = try self.pool.add(.{ .kind = .member, .a = object, .b = field });
        self.operands[self.operand_count - 1] = node;
        return field + 1;
    }

    fn ternaryColon(self: *Parser) Error!void {
        assert(self.operand_count > 0);
        assert(self.expect == .operator);
        // Reduce finished inner ternaries and operators back to the nearest `?`.
        while (self.frame_count > 0) {
            const top = self.frames[self.frame_count - 1];
            if (top.isGroup() or top.marker == .question) break;
            try self.reduceTop();
        }
        self.expect = .operand;
        if (self.frame_count == 0) return;
        const top = &self.frames[self.frame_count - 1];
        if (top.marker == .question) top.marker = .colon;
    }

    /// Ends the current element: reduce operators down to the enclosing group.
    fn separate(self: *Parser) Error!void {
        // Reached only from operator position, where an operand is on the stack.
        assert(self.operand_count > 0);
        try self.reduceOperators();
        if (self.frame_count == 0) {
            self.stopped = true;
            return;
        }
        const group = self.frames[self.frame_count - 1];
        assert(group.isGroup());
        self.expect = if (group.marker == .object) .key else .operand;
    }

    fn close(self: *Parser, index: u32) Error!u32 {
        assert(index < self.tokens.len);
        // Every caller dispatches here on a closer token only.
        const closer = self.tokens[index].kind;
        assert(closer == .paren_close or closer == .bracket_close or closer == .brace_close);
        try self.reduceOperators();
        if (self.frame_count == 0) return index + 1;
        const group = self.frames[self.frame_count - 1].marker;
        const matches = switch (self.tokens[index].kind) {
            .paren_close => group == .paren or group == .call,
            .bracket_close => group == .array or group == .index,
            .brace_close => group == .object,
            else => unreachable,
        };
        // A closer that does not match is skipped and leaves the stack alone.
        if (matches) try self.closeTop();
        return index + 1;
    }

    fn closeTop(self: *Parser) Error!void {
        const frame = self.pop();
        assert(frame.isGroup());
        assert(self.operand_count >= frame.height);
        const items = self.operands[frame.height..self.operand_count];
        self.operand_count = frame.height;
        self.expect = .operator;
        switch (frame.marker) {
            .paren => {
                if (items.len == 0) return error.Incomplete;
                self.operand_count += 1;
            },
            .index => {
                if (items.len == 0) return error.Incomplete;
                assert(frame.height > 0);
                const object = self.operands[frame.height - 1];
                const node = try self.pool.add(.{ .kind = .index, .a = object, .b = items[0] });
                self.operands[frame.height - 1] = node;
            },
            .array, .call => {
                const start = try self.pool.addChildren(items);
                const kind: NodeKind = if (frame.marker == .call) .call else .array;
                const count: u32 = @intCast(items.len);
                const node: Node = .{ .kind = kind, .a = start, .b = count, .c = frame.name };
                _ = try self.pushOperand(node);
            },
            .object => {
                // A key with no value yet is left out.
                const pairs = items[0 .. items.len - items.len % 2];
                const start = try self.pool.addChildren(pairs);
                const count: u32 = @intCast(pairs.len);
                _ = try self.pushOperand(.{ .kind = .object, .a = start, .b = count });
            },
            else => unreachable,
        }
    }

    /// Closes every open group implicitly, then returns the expression.
    fn finish(self: *Parser) Error!u32 {
        var guard: u32 = 0;
        while (self.frame_count > 0) : (guard += 1) {
            assert(guard <= stack_depth_max);
            try self.reduceOperators();
            if (self.frame_count > 0) try self.closeTop();
        }
        assert(self.frame_count == 0);
        if (self.operand_count == 0) return error.Incomplete;
        return self.operands[0];
    }

    fn reduceWhile(self: *Parser, precedence_min: u8) Error!void {
        assert(precedence_min >= 2);
        assert(precedence_min <= 8);
        while (self.frame_count > 0) {
            const top = self.frames[self.frame_count - 1];
            if (top.isGroup()) return;
            if (top.precedence() < precedence_min) return;
            try self.reduceTop();
        }
    }

    fn reduceOperators(self: *Parser) Error!void {
        assert(self.frame_count <= stack_depth_max);
        while (self.frame_count > 0 and !self.frames[self.frame_count - 1].isGroup()) {
            try self.reduceTop();
        }
        if (self.frame_count > 0) assert(self.frames[self.frame_count - 1].isGroup());
    }

    fn reduceTop(self: *Parser) Error!void {
        const frame = self.pop();
        const needed: u32 = switch (frame.marker) {
            .unary => 1,
            .binary => 2,
            .colon => 3,
            // `a ? b` with no `:` never completes.
            .question => return error.Incomplete,
            else => unreachable,
        };
        assert(needed >= 1);
        assert(needed <= 3);
        if (self.operand_count < needed) return error.Incomplete;
        self.operand_count -= needed;
        const args = self.operands[self.operand_count..][0..needed];
        const node: Node = switch (frame.marker) {
            .unary => .{ .kind = .unary, .op = frame.op, .a = args[0] },
            .binary => .{ .kind = .binary, .op = frame.op, .a = args[0], .b = args[1] },
            .colon => .{ .kind = .ternary, .a = args[0], .b = args[1], .c = args[2] },
            else => unreachable,
        };
        _ = try self.pushOperand(node);
    }

    fn leaf(self: *Parser, kind: NodeKind, index: u32) Error!void {
        assert(@backingInt(kind) <= @backingInt(NodeKind.state));
        assert(index < self.tokens.len);
        _ = try self.pushOperand(.{ .kind = kind, .a = index });
        self.expect = .operator;
    }

    fn pushOperand(self: *Parser, node: Node) Error!u32 {
        if (self.operand_count == stack_depth_max) return error.NestingTooDeep;
        const index = try self.pool.add(node);
        self.operands[self.operand_count] = index;
        self.operand_count += 1;
        assert(self.operand_count <= stack_depth_max);
        assert(index < self.pool.node_count);
        return index;
    }

    fn push(self: *Parser, frame: Frame) Error!void {
        if (self.frame_count == stack_depth_max) return error.NestingTooDeep;
        if (frame.isGroup()) assert(frame.height == self.operand_count);
        self.frames[self.frame_count] = frame;
        self.frame_count += 1;
        assert(self.frame_count <= stack_depth_max);
    }

    fn pop(self: *Parser) Frame {
        assert(self.frame_count > 0);
        self.frame_count -= 1;
        assert(self.frame_count < stack_depth_max);
        return self.frames[self.frame_count];
    }

    /// A component name (uppercase) or `@` name directly followed by `(`.
    fn opensCall(self: *const Parser, index: u32) bool {
        assert(index < self.tokens.len);
        const token = self.tokens[index];
        assert(token.kind == .identifier or token.kind == .function_name);
        if (index + 1 == self.tokens.len) return false;
        if (self.tokens[index + 1].kind != .paren_open) return false;
        if (token.kind == .function_name) return true;
        const first = self.source[token.start];
        return first >= 'A' and first <= 'Z';
    }
};

/// The index after the group that opens at `index`, or the end when it never closes.
fn skipGroup(tokens: []const Token, index: u32) u32 {
    assert(index < tokens.len);
    assert(tokens[index].kind == .paren_open);
    var depth: u32 = 0;
    var cursor = index;
    while (cursor < tokens.len) : (cursor += 1) {
        switch (tokens[cursor].kind) {
            .paren_open => depth += 1,
            .paren_close => {
                depth -= 1;
                if (depth == 0) return cursor + 1;
            },
            else => {},
        }
    }
    return @intCast(tokens.len);
}

fn binaryOp(kind: TokenKind) ?Op {
    const result: ?Op = switch (kind) {
        .or_or => .or_or,
        .and_and => .and_and,
        .equal_equal => .equal,
        .bang_equal => .not_equal,
        .greater => .greater,
        .less => .less,
        .greater_equal => .greater_equal,
        .less_equal => .less_equal,
        .plus => .add,
        .minus => .subtract,
        .star => .multiply,
        .slash => .divide,
        .percent => .remainder,
        else => null,
    };
    // Unary operators are pushed by operand position, never read as binary.
    if (result) |op| {
        assert(op != .not);
        assert(op != .negate);
    }
    return result;
}

fn opPrecedence(op: Op) u8 {
    const result: u8 = switch (op) {
        .or_or => 2,
        .and_and => 3,
        .equal, .not_equal => 4,
        .greater, .less, .greater_equal, .less_equal => 5,
        .add, .subtract => 6,
        .multiply, .divide, .remainder => 7,
        .not, .negate => 8,
    };
    // Precedence 1 is reserved for ternary frames, which bind loosest.
    assert(result >= 2);
    assert(result <= 8);
    return result;
}

fn opText(op: Op) []const u8 {
    const result: []const u8 = switch (op) {
        .or_or => "||",
        .and_and => "&&",
        .equal => "==",
        .not_equal => "!=",
        .greater => ">",
        .less => "<",
        .greater_equal => ">=",
        .less_equal => "<=",
        .add => "+",
        .subtract => "-",
        .multiply => "*",
        .divide => "/",
        .remainder => "%",
        .not => "!",
        .negate => "neg",
    };
    assert(result.len >= 1);
    assert(result.len <= 3);
    return result;
}

/// Writes a node as an s-expression, for tests and diagnostics. An explicit work stack
/// replaces recursion: each item is a node still to write or literal text.
pub fn writeTree(
    source: []const u8,
    tokens: []const Token,
    pool: *const Pool,
    root: u32,
    out: []u8,
) error{NoSpaceLeft}![]const u8 {
    assert(root < pool.node_count);
    var stack: [tree_stack_max]TreeItem = undefined;
    var count: u32 = 1;
    stack[0] = .{ .node = root };
    var writer = std.Io.Writer.fixed(out);
    while (count > 0) {
        count -= 1;
        const item = stack[count];
        const id = switch (item) {
            .text => |literal| {
                writer.writeAll(literal) catch return error.NoSpaceLeft;
                continue;
            },
            .node => |id| id,
        };
        assert(id < pool.node_count);
        const node = pool.nodes[id];
        if (node.kind == .array or node.kind == .object or node.kind == .call) {
            const name = if (node.kind == .call) text(source, tokens[node.c]) else "";
            try writeContainer(&writer, pool, node, name, &stack, &count);
            continue;
        }
        const parts = treeParts(source, tokens, node);
        if (parts.count == 0) {
            writer.writeAll(parts.head) catch return error.NoSpaceLeft;
            continue;
        }
        writer.print("({s} ", .{parts.head}) catch return error.NoSpaceLeft;
        if (count + 1 + parts.count > stack.len) return error.NoSpaceLeft;
        stack[count] = .{ .text = ")" };
        count += 1;
        var p = parts.count;
        while (p > 0) {
            p -= 1;
            stack[count] = parts.items[p];
            count += 1;
        }
    }
    assert(count == 0);
    return writer.buffered();
}

/// A non-container node's head text and its operands, in writing order.
const TreeParts = struct { head: []const u8, items: [5]TreeItem, count: u32 };

fn treeParts(source: []const u8, tokens: []const Token, node: Node) TreeParts {
    assert(node.kind != .array and node.kind != .object);
    assert(node.kind != .call);
    var parts: TreeParts = .{ .head = "", .items = undefined, .count = 0 };
    switch (node.kind) {
        .string, .number, .reference, .state => parts.head = text(source, tokens[node.a]),
        .true_value => parts.head = "true",
        .false_value => parts.head = "false",
        .null_value => parts.head = "null",
        .key => parts.head = if (node.a == key_unknown) "?" else text(source, tokens[node.a]),
        .unary => {
            parts.head = opText(node.op);
            parts.items[0] = .{ .node = node.a };
            parts.count = 1;
        },
        .binary, .index => {
            parts.head = if (node.kind == .binary) opText(node.op) else "[]";
            parts.items[0..3].* = .{ .{ .node = node.a }, .{ .text = " " }, .{ .node = node.b } };
            parts.count = 3;
        },
        .ternary => {
            parts.head = "?";
            parts.items = .{
                .{ .node = node.a }, .{ .text = " " },    .{ .node = node.b },
                .{ .text = " " },    .{ .node = node.c },
            };
            parts.count = 5;
        },
        .member => {
            parts.head = ".";
            const field = text(source, tokens[node.b]);
            parts.items[0..3].* = .{ .{ .node = node.a }, .{ .text = " " }, .{ .text = field } };
            parts.count = 3;
        },
        .array, .object, .call => unreachable,
    }
    assert(parts.count <= parts.items.len);
    return parts;
}

const tree_stack_max: u32 = 256;
const TreeItem = union(enum) { node: u32, text: []const u8 };

/// Writes a container's opening and pushes its children, separators, and closer.
fn writeContainer(
    writer: *std.Io.Writer,
    pool: *const Pool,
    node: Node,
    name: []const u8,
    stack: *[tree_stack_max]TreeItem,
    count: *u32,
) error{NoSpaceLeft}!void {
    assert(node.kind == .array or node.kind == .object or node.kind == .call);
    const open: []const u8 = switch (node.kind) {
        .array => "[",
        .object => "{",
        else => "(",
    };
    writer.writeAll(open) catch return error.NoSpaceLeft;
    writer.writeAll(name) catch return error.NoSpaceLeft;
    const close: []const u8 = switch (node.kind) {
        .array => "]",
        .object => "}",
        else => ")",
    };
    const kids = pool.children(node);
    if (count.* + 1 + kids.len * 2 > stack.len) return error.NoSpaceLeft;
    stack[count.*] = .{ .text = close };
    count.* += 1;
    var k = kids.len;
    while (k > 0) {
        k -= 1;
        stack[count.*] = .{ .node = kids[k] };
        const separator = if (node.kind == .call or k > 0) " " else "";
        stack[count.* + 1] = .{ .text = separator };
        count.* += 2;
    }
    assert(count.* <= stack.len);
}

fn text(source: []const u8, token: Token) []const u8 {
    assert(token.start <= token.end);
    assert(token.end <= source.len);
    return source[token.start..token.end];
}

const TestPool = struct {
    nodes: [256]Node = undefined,
    extra: [256]u32 = undefined,
};

fn expectTree(source: []const u8, expected: []const u8) !void {
    var tokens: [256]Token = undefined;
    const lexed = try lexer.lex(source, &tokens);
    assert(lexed.count <= tokens.len);
    var storage: TestPool = .{};
    var pool: Pool = .{ .nodes = &storage.nodes, .extra = &storage.extra };
    const root = try parse(source, &tokens, .{ .start = 0, .end = lexed.count }, &pool);
    assert(root < pool.node_count);
    var out: [1024]u8 = undefined;
    const written = try writeTree(source, tokens[0..lexed.count], &pool, root, &out);
    try std.testing.expectEqualStrings(expected, written);
}

fn parseSource(source: []const u8, pool: *Pool) Error!u32 {
    var tokens: [512]Token = undefined;
    // Every token spans at least one byte, so lexing cannot exhaust the slice.
    assert(source.len <= tokens.len);
    const lexed = lexer.lex(source, &tokens) catch unreachable;
    assert(lexed.count <= source.len);
    return parse(source, &tokens, .{ .start = 0, .end = lexed.count }, pool);
}

// Goal: grammar/008 precedence. Each case has an answer that differs under a wrong
// associativity or a wrong precedence order.
test "operators follow the spec's precedence and associativity" {
    try expectTree("1 + 2 * 3 - 4 / 2", "(- (+ 1 (* 2 3)) (/ 4 2))");
    try expectTree("10 - 2 - 3", "(- (- 10 2) 3)");
    try expectTree("1 || 2 && 0", "(|| 1 (&& 2 0))");
    try expectTree("2 > 1 == true", "(== (> 2 1) true)");
    try expectTree("!!\"x\" && \"ok\"", "(&& (! (! \"x\")) \"ok\")");
    try expectTree("-a.b * -3", "(* (neg (. a b)) -3)");
    try expectTree("(1 + 2) * 3", "(* (+ 1 2) 3)");
}

test "ternaries are right-associative and nest in either branch" {
    try expectTree("a ? b : c ? d : e", "(? a b (? c d e))");
    try expectTree("a ? b ? c : d : e", "(? a (? b c d) e)");
    try expectTree("$n > 0 ? \"some\" : \"none\"", "(? (> $n 0) \"some\" \"none\")");
}

// Goal: grammar/008. Commas between elements are optional and trailing commas ignored.
test "calls, arrays, and optional commas" {
    try expectTree(
        "Stack([Table([c, o]) Text(\"end\"),])",
        "(Stack [(Table [c o]) (Text \"end\")])",
    );
    try expectTree("@Count(@Filter(t.rows, \"s\"))", "(Count (Filter (. t rows) \"s\"))");
    try expectTree("Stack([])", "(Stack [])");
}

test "object keys take names, strings, numbers, and dollar names" {
    try expectTree(
        "{name: \"x\", \"q k\": 1, 2: \"two\" $s: 3, Card: 4}",
        "{name \"x\" \"q k\" 1 2 \"two\" $s 3 Card 4}",
    );
}

// Goal: grammar/009. Indexing chains, and a number after `.` is a field name.
test "member access and indexing chain" {
    try expectTree("m[1][0]", "([] ([] m 1) 0)");
    try expectTree("o.0", "(. o 0)");
}

// Goal: section 1.5. A lowercase name or a member access is never callable, so its
// arguments are lost. `Count(x)`, uppercase, parses as a call here; validation, which
// knows the catalog, turns a builtin name called without `@` into the reference.
test "a call without @ on a lowercase or member name loses its arguments" {
    try expectTree("count(x)", "count");
    try expectTree("[foo.bar(x), y]", "[(. foo bar) y]");
}

// Goal: section 4, rule 2. Open groups close implicitly at the end of the tokens, so a
// streamed tail such as `Stack([open` is the call with one element.
test "groups still open at the end close implicitly" {
    try expectTree("Stack([open", "(Stack [open])");
    try expectTree("Card(\"T\", {a: 1, b", "(Card \"T\" {a 1})");
    try expectTree("Stack([a]))]", "(Stack [a])");
}

test "a missing operand makes the expression incomplete" {
    var storage: TestPool = .{};
    var pool: Pool = .{ .nodes = &storage.nodes, .extra = &storage.extra };
    try std.testing.expectError(error.Incomplete, parseSource("1 +", &pool));
    try std.testing.expectError(error.Incomplete, parseSource("a ? b", &pool));
    try std.testing.expectError(error.Incomplete, parseSource("()", &pool));
}

// Goal: capacity exhaustion fails fast. `[1, 2]` takes exactly three nodes.
test "the node pool fills exactly and fails one past it" {
    var nodes: [3]Node = undefined;
    var extra: [8]u32 = undefined;
    var pool: Pool = .{ .nodes = &nodes, .extra = &extra };
    _ = try parseSource("[1, 2]", &pool);
    pool = .{ .nodes = &nodes, .extra = &extra };
    try std.testing.expectError(error.NodeCapacityExhausted, parseSource("[1, 2, 3]", &pool));
}

test "nesting past stack_depth_max fails fast" {
    var storage: TestPool = .{};
    var pool: Pool = .{ .nodes = &storage.nodes, .extra = &storage.extra };
    const deep: [stack_depth_max + 1]u8 = @splat('[');
    try std.testing.expectError(error.NestingTooDeep, parseSource(&deep, &pool));
    const fits: [stack_depth_max]u8 = @splat('[');
    _ = try parseSource(&fits, &pool);
}
