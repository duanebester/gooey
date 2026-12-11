//! Parser-level diagnostics for an assembled program (language.md, sections 2.2 and 8.2):
//! the catalog's validation codes for every component call the entry reaches, plus
//! `inline-reserved`, `unknown-function`, and `no-root`. Custom function calls get the
//! component codes for their literal arguments. `runtime-error` needs evaluation and is
//! not reported yet.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const catalog = @import("catalog.zig");
const expression = @import("expression.zig");

const assert = std.debug.assert;
const Node = expression.Node;

pub const Code = enum(u8) {
    unknown_component,
    missing_required,
    null_required,
    type_mismatch,
    excess_args,
    inline_reserved,
    unknown_function,
    no_root,

    /// The spec's wire name, such as `unknown-component`.
    pub fn name(self: Code) []const u8 {
        const result: []const u8 = switch (self) {
            .unknown_component => "unknown-component",
            .missing_required => "missing-required",
            .null_required => "null-required",
            .type_mismatch => "type-mismatch",
            .excess_args => "excess-args",
            .inline_reserved => "inline-reserved",
            .unknown_function => "unknown-function",
            .no_root => "no-root",
        };
        assert(result.len > 0);
        assert(std.mem.indexOfScalar(u8, result, '_') == null);
        return result;
    }
};

/// `no-root` belongs to no statement.
pub const statement_none: u32 = std.math.maxInt(u32);

pub const Diagnostic = struct { code: Code, statement: u32 };

pub const Options = struct {
    specs: []const catalog.ComponentSpec,
    /// The library's custom functions and actions, called with `@`.
    functions: []const catalog.FunctionSignature,
};

/// Built-in functions and actions (section 1.3, reserved names).
const builtins = [_][]const u8{
    "Count",  "First", "Last",  "Sum",         "Avg",     "Min",    "Max",
    "Filter", "Sort",  "Round", "Abs",         "Floor",   "Ceil",   "Each",
    "Set",    "Reset", "Run",   "ToAssistant", "OpenUrl", "Action",
};

/// Diagnostics past `out.len` are counted in `dropped`, never lost silently.
pub const List = struct {
    items: []Diagnostic,
    count: u32 = 0,
    dropped: u32 = 0,

    fn add(self: *List, code: Code, statement: u32) void {
        assert(self.count <= self.items.len);
        if (self.count == self.items.len) {
            self.dropped += 1;
            return;
        }
        self.items[self.count] = .{ .code = code, .statement = statement };
        self.count += 1;
        assert(self.count <= self.items.len);
    }

    pub fn slice(self: *const List) []const Diagnostic {
        assert(self.count <= self.items.len);
        return self.items[0..self.count];
    }
};

const Visit = struct { node: u32, value_position: bool };

pub fn collect(program: anytype, options: Options, list: *List) void {
    assert(options.specs.len > 0);
    assert(list.count == 0);
    noRoot(program, options, list);
    for (program.statementSlice(), 0..) |_, index| {
        const statement: u32 = @intCast(index);
        if (!program.isLive(statement)) continue;
        if (program.entry != null and !program.reachable.isSet(statement)) continue;
        walkStatement(program, options, statement, list);
    }
    assert(list.count <= list.items.len);
}

/// Walks one statement's tree on the program's `walk` buffer, reserved at init, so the
/// stack never lands on the native stack (CLAUDE.md section 14). Each entry packs the
/// node index with its value-position flag in the low bit.
fn walkStatement(program: anytype, options: Options, statement: u32, list: *List) void {
    assert(statement < program.statement_count);
    const stack = &program.walk;
    comptime assert(@TypeOf(program.*).node_count_max <= std.math.maxInt(u32) >> 1);
    assert(program.pool.node_count <= stack.len);
    assert(program.statement_table[statement].value < program.pool.node_count);
    stack[0] = program.statement_table[statement].value << 1;
    var count: u32 = 1;
    while (count > 0) {
        count -= 1;
        const entry = stack[count];
        const visit: Visit = .{ .node = entry >> 1, .value_position = entry & 1 == 1 };
        const node = program.nodes[visit.node];
        const children_in_value = checkNode(program, options, visit, statement, list);
        const children = directChildren(program, node);
        for (children.slice()) |child| {
            // Each node is pushed once from its single parent, so the stack holds at most
            // the node count, which the walk buffer is sized to.
            assert(count < stack.len);
            stack[count] = (child << 1) | @intFromBool(children_in_value);
            count += 1;
        }
    }
}

/// Reports the node's own diagnostics and returns whether its children sit in value
/// positions: direct arguments of a component call or elements of an array literal.
fn checkNode(program: anytype, options: Options, visit: Visit, statement: u32, list: *List) bool {
    assert(visit.node < program.pool.node_count);
    assert(statement < program.statement_count);
    const node = program.nodes[visit.node];
    if (node.kind == .array) return true;
    if (node.kind != .call) return false;
    const head_token = program.tokens[node.c];
    const head = program.tokenText(node.c);
    if (head_token.kind == .function_name) {
        if (isBuiltin(head)) return false;
        const signature = findFunction(head, options.functions) orelse {
            list.add(.unknown_function, statement);
            return false;
        };
        checkFunction(program, signature, visit.node, statement, list);
        return false;
    }
    const reserved = std.mem.eql(u8, head, "Query") or std.mem.eql(u8, head, "Mutation");
    if (reserved) {
        // As the whole right side these are statements; in a computed expression they are
        // null with no error (section 2.1).
        if (visit.value_position) list.add(.inline_reserved, statement);
        return false;
    }
    if (std.mem.eql(u8, head, "Action")) return false;
    var items: [catalog.prop_count_max + 2]catalog.Issue = undefined;
    var issues: catalog.Issues = .{ .items = &items };
    const source: catalog.Source = .{
        .text = program.text,
        .tokens = program.tokens[0..program.token_count],
        .pool = &program.pool,
        .partial = program.incomplete,
    };
    const result = catalog.validateCall(options.specs, source, visit.node, statement, &issues);
    for (issues.slice()) |issue| list.add(fromCatalog(issue.code), statement);
    list.dropped += issues.dropped;
    if (result.component) |component| {
        checkSlotReferences(program, options.specs[component], &result.args, statement, list);
    }
    return true;
}

/// Section 8.4: a component-only slot rejects data. The catalog sees only literals, so a
/// reference to a statement that holds data, such as `[rows, Text("n")]` with
/// `rows = [...]`, is checked here, where statements resolve. Upstream reports it too.
fn checkSlotReferences(
    program: anytype,
    spec: catalog.ComponentSpec,
    args: *const [catalog.prop_count_max]?u32,
    statement: u32,
    list: *List,
) void {
    assert(spec.props.len <= catalog.prop_count_max);
    assert(statement < program.statement_count);
    for (spec.props, 0..) |prop, index| {
        if (prop.type != .children) continue;
        const arg = args[index] orelse continue;
        const node = program.nodes[arg];
        if (node.kind != .array) continue;
        for (program.pool.children(node)) |element| {
            if (program.nodes[element].kind != .reference) continue;
            if (program.scoped.isSet(element)) continue;
            if (referencesData(program, element)) list.add(.type_mismatch, statement);
        }
    }
}

/// Whether a reference resolves, through at most `hops_max` statements, to a data
/// literal. Anything computed or unresolved is judged at run time instead.
fn referencesData(program: anytype, start: u32) bool {
    const hops_max: u32 = 16;
    assert(start < program.pool.node_count);
    var at = start;
    var hops: u32 = 0;
    while (hops < hops_max) : (hops += 1) {
        const node = program.nodes[at];
        switch (node.kind) {
            .string, .number, .true_value, .false_value, .object, .array => return true,
            .reference => {
                const target = program.lookup(program.tokenText(node.a)) orelse return false;
                assert(target < program.statement_count);
                at = program.statement_table[target].value;
            },
            else => return false,
        }
    }
    // A longer chain is a cycle or unusually deep; the evaluator drops it at run time.
    return false;
}

fn isBuiltin(name: []const u8) bool {
    assert(name.len > 0);
    assert(builtins.len > 0);
    for (builtins) |builtin| if (std.mem.eql(u8, builtin, name)) return true;
    return false;
}

fn findFunction(
    name: []const u8,
    functions: []const catalog.FunctionSignature,
) ?catalog.FunctionSignature {
    assert(name.len > 0);
    assert(functions.len <= std.math.maxInt(u16));
    for (functions) |function| {
        assert(function.name.len > 0);
        if (std.mem.eql(u8, function.name, name)) return function;
    }
    return null;
}

/// Section 3.6: a custom function's literal arguments are checked like props.
fn checkFunction(
    program: anytype,
    signature: catalog.FunctionSignature,
    call: u32,
    statement: u32,
    list: *List,
) void {
    assert(call < program.pool.node_count);
    assert(statement < program.statement_count);
    var items: [catalog.prop_count_max + 1]catalog.Issue = undefined;
    var issues: catalog.Issues = .{ .items = &items };
    const source: catalog.Source = .{
        .text = program.text,
        .tokens = program.tokens[0..program.token_count],
        .pool = &program.pool,
        .partial = program.incomplete,
    };
    catalog.validateFunction(signature, source, call, statement, &issues);
    for (issues.slice()) |issue| list.add(fromCatalog(issue.code), statement);
    list.dropped += issues.dropped;
}

fn fromCatalog(code: catalog.Code) Code {
    const result: Code = switch (code) {
        .unknown_component => .unknown_component,
        .missing_required => .missing_required,
        .null_required => .null_required,
        .type_mismatch => .type_mismatch,
        .excess_args => .excess_args,
    };
    // The catalog codes are a prefix of these, in the same order.
    assert(@backingInt(result) == @backingInt(code));
    return result;
}

const Children = struct {
    buffer: [3]u32 = undefined,
    list: []const u32 = &.{},
    fn slice(self: *const Children) []const u32 {
        return self.list;
    }
};

fn directChildren(program: anytype, node: Node) Children {
    var children: Children = .{};
    switch (node.kind) {
        .array, .object, .call => children.list = program.pool.children(node),
        .unary, .member => {
            children.buffer[0] = node.a;
            children.list = children.buffer[0..1];
        },
        .binary, .index => {
            children.buffer = .{ node.a, node.b, 0 };
            children.list = children.buffer[0..2];
        },
        .ternary => {
            children.buffer = .{ node.a, node.b, node.c };
            children.list = children.buffer[0..3];
        },
        else => {},
    }
    assert(children.list.len <= program.pool.node_count);
    return children;
}

/// Section 2.2: `no-root` when there is no entry, when the entry is the fallback (a
/// warning), or when `root` does not give a component.
fn noRoot(program: anytype, options: Options, list: *List) void {
    assert(options.specs.len > 0);
    assert(list.count <= list.items.len);
    // No statement at all is an empty result, not an error, as in lang-core and the
    // Swift client.
    if (program.statement_count == 0) return;
    const entry = program.entry orelse {
        list.add(.no_root, statement_none);
        return;
    };
    if (program.entry_fallback) {
        list.add(.no_root, statement_none);
        return;
    }
    if (!givesComponent(program, options, program.statement_table[entry].value)) {
        // The `root` statement is the entry but gives no component: the error is its own.
        list.add(.no_root, entry);
    }
}

/// Whether a value can give a component without evaluation: a known component call, a
/// reference to one, or a ternary with such a branch.
fn givesComponent(program: anytype, options: Options, start: u32) bool {
    const hops_max: u32 = 16;
    var stack: [hops_max]u32 = undefined;
    assert(start < program.pool.node_count);
    stack[0] = start;
    var count: u32 = 1;
    var steps: u32 = 0;
    while (count > 0 and steps < hops_max) : (steps += 1) {
        count -= 1;
        const node = program.nodes[stack[count]];
        switch (node.kind) {
            .call => {
                const head = program.tokenText(node.c);
                if (catalog.find(options.specs, head) != null) return true;
            },
            .reference => {
                const target = program.lookup(program.tokenText(node.a)) orelse continue;
                assert(target < program.statement_count);
                assert(count < hops_max);
                stack[count] = program.statement_table[target].value;
                count += 1;
            },
            .ternary => if (count + 2 <= hops_max) {
                stack[count] = node.b;
                stack[count + 1] = node.c;
                count += 2;
            },
            else => {},
        }
    }
    return false;
}

// Goal: section 8.4 for data reached through a name. Method: `rows` holds a list, so
// `[rows]` in a children slot is one mismatch; a reference to a component and
// an `@Each` result, which is known only at run time, raise none, as upstream.
test "a reference to data in a children slot is a type mismatch" {
    const Text = struct {
        pub const openui_name = "Text";
        text: []const u8,
    };
    const Card = struct {
        pub const openui_name = "Card";
        title: []const u8,
        children: ?catalog.Children = null,
    };
    const specs = comptime catalog.specsOf(&.{ Text, Card });
    const Program = @import("program.zig").Program(test_limits.program);
    const program = try std.testing.allocator.create(Program);
    defer std.testing.allocator.destroy(program);

    program.initInPlace();
    const cases = [_]struct { source: []const u8, mismatches: u32 }{
        .{ .source = "rows = [Text(\"a\")]\nroot = Card(\"x\", [rows])\n", .mismatches = 1 },
        .{ .source = "row = Text(\"a\")\nroot = Card(\"x\", [row])\n", .mismatches = 0 },
        .{ .source = "root = Card(\"x\", [@Each([\"a\"], \"t\", Text(t))])\n", .mismatches = 0 },
    };
    for (cases) |case| {
        try program.build(case.source, null);
        var items: [8]Diagnostic = undefined;
        var list: List = .{ .items = &items };
        collect(program, .{ .specs = specs, .functions = &.{} }, &list);
        var mismatches: u32 = 0;
        for (list.slice()) |item| mismatches += @intFromBool(item.code == .type_mismatch);
        try std.testing.expectEqual(case.mismatches, mismatches);
        try std.testing.expectEqual(case.mismatches, list.count);
    }
}
