//! The component catalog and argument validation (language.md, sections 8.2 and 8.4).
//! A component is a Zig struct whose field order is its positional argument order, the
//! rule OpenUI takes from Zod key order. A field is optional when it is `?T` or has a
//! default. `specsOf` turns the structs into plain tables at comptime, so validation is
//! ordinary data-driven code, compiled once.
//!
//! Validation here checks literal arguments, which parsing can judge. An argument known
//! only at run time (a reference, a `$` name, an operator, a function call) is deferred to
//! evaluation, as section 3.6 describes for custom functions.
const std = @import("std");
const lexer = @import("lexer.zig");
const expression = @import("expression.zig");
const literals = @import("literals.zig");

const assert = std.debug.assert;
const Token = lexer.Token;
const Node = expression.Node;

pub const prop_count_max: u8 = 16;
/// Enum choices compare decoded text; a longer literal cannot match any choice.
const choice_bytes_max: u32 = 64;

/// Marks a slot that takes a list of any components, like `Stack.children`.
pub const Children = struct {};
/// Marks a list of plain values, like `Col.data`.
pub const List = struct {};
/// Marks an object of plain values, like `Input.rules`.
pub const Object = struct {};
/// Marks an action slot: one `@` action or `Action([...])` (section 6.3).
pub const Action = struct {};

/// Marks a bindable prop, printed `$binding<T>`: a `$` name passed here is a two-way
/// binding (section 5.2). The bound value's type is not checked: any plain value fits.
pub const Binding = struct {};
/// Marks a prop that takes any value, a library's `z.any()`.
pub const Any = struct {};

pub const PropType = enum(u8) {
    string,
    number,
    boolean,
    choice,
    children,
    list,
    object,
    action,
    binding,
    any,
};

/// A custom function's name and positional params, checked like component props.
pub const FunctionSignature = struct {
    name: []const u8,
    params: []const PropSpec,
};

pub const PropSpec = struct {
    name: []const u8,
    type: PropType,
    required: bool,
    /// For `choice`: the enum's tag names, the allowed strings.
    choices: []const []const u8 = &.{},
};

pub const ComponentSpec = struct {
    name: []const u8,
    props: []const PropSpec,
};

/// Names a library component must not use (section 1.3, reserved names).
const reserved = [_][]const u8{ "Query", "Mutation", "Action" };

pub fn specsOf(comptime components: []const type) []const ComponentSpec {
    comptime {
        assert(components.len > 0);
        // The duplicate check compares every pair of names, O(n² × name length); a real
        // library (Slack, 42 components) needs more than the default 1,000 branches.
        @setEvalBranchQuota(10_000 + components.len * components.len * 64);
        var result: [components.len]ComponentSpec = undefined;
        for (components, 0..) |Component, index| {
            result[index] = componentSpec(Component);
            for (reserved) |name| {
                if (std.mem.eql(u8, name, result[index].name)) {
                    @compileError("openui: component name " ++ name ++ " is reserved");
                }
            }
            for (result[0..index]) |earlier| {
                if (std.mem.eql(u8, earlier.name, result[index].name)) {
                    @compileError("openui: duplicate component " ++ earlier.name);
                }
            }
        }
        const final = result;
        assert(final.len == components.len);
        return &final;
    }
}

fn componentSpec(comptime Component: type) ComponentSpec {
    const name: []const u8 = Component.openui_name;
    if (name.len == 0 or name[0] < 'A' or name[0] > 'Z') {
        @compileError("openui: component names start with an uppercase letter: " ++ name);
    }
    const props = propsOf(Component);
    assert(name.len > 0);
    assert(props.len <= prop_count_max);
    return .{ .name = name, .props = props };
}

/// Positional props from a struct's fields, for components and custom function params.
pub fn propsOf(comptime T: type) []const PropSpec {
    comptime {
        const info = @typeInfo(T).@"struct";
        const count = info.field_names.len;
        if (count > prop_count_max) @compileError("openui: too many props on " ++ @typeName(T));
        var props: [count]PropSpec = undefined;
        for (info.field_names, info.field_types, info.field_attrs, 0..) |field, F, attrs, index| {
            const optional = @typeInfo(F) == .optional;
            const Base = if (optional) @typeInfo(F).optional.child else F;
            props[index] = .{
                .name = field,
                .type = propType(Base, @typeName(T)),
                .required = !optional and attrs.default_value_ptr == null,
                .choices = if (@typeInfo(Base) == .@"enum") choicesOf(Base) else &.{},
            };
        }
        const final = props;
        assert(final.len == count);
        return &final;
    }
}

fn propType(comptime T: type, comptime component: []const u8) PropType {
    assert(component.len > 0);
    if (T == []const u8) return .string;
    if (T == f64) return .number;
    if (T == bool) return .boolean;
    if (T == Children) return .children;
    if (T == List) return .list;
    if (T == Object) return .object;
    if (T == Action) return .action;
    if (T == Binding) return .binding;
    if (T == Any) return .any;
    if (@typeInfo(T) == .@"enum") return .choice;
    @compileError("openui: unsupported prop type " ++ @typeName(T) ++ " on " ++ component);
}

fn choicesOf(comptime E: type) []const []const u8 {
    const fields = @typeInfo(E).@"enum".field_names;
    var names: [fields.len][]const u8 = undefined;
    assert(fields.len > 0);
    for (fields, 0..) |field, index| names[index] = field;
    const final = names;
    assert(final.len == fields.len);
    return &final;
}

pub fn find(specs: []const ComponentSpec, name: []const u8) ?u16 {
    assert(specs.len <= std.math.maxInt(u16));
    assert(name.len > 0);
    for (specs, 0..) |spec, index| {
        if (std.mem.eql(u8, spec.name, name)) return @intCast(index);
    }
    return null;
}

pub const Code = enum(u8) {
    unknown_component,
    missing_required,
    null_required,
    type_mismatch,
    excess_args,
};

pub const Issue = struct {
    code: Code,
    statement: u32,
    component: ?u16,
    prop: ?u8,
};

/// Issues are diagnostics: a full list never changes what renders. Issues past the
/// capacity are counted in `dropped`, so a reporter can say how many it could not list.
pub const Issues = struct {
    items: []Issue,
    count: u32 = 0,
    dropped: u32 = 0,

    pub fn add(self: *Issues, issue: Issue) void {
        assert(self.count <= self.items.len);
        if (self.count == self.items.len) {
            self.dropped += 1;
            return;
        }
        self.items[self.count] = issue;
        self.count += 1;
        assert(self.count <= self.items.len);
    }

    pub fn slice(self: *const Issues) []const Issue {
        assert(self.count <= self.items.len);
        return self.items[0..self.count];
    }
};

/// What one call validates to. `component` is null when the component is dropped: it is
/// unknown, or a required prop failed. `args[i]` is the node for prop `i`, or null when
/// the prop is absent, null, or removed.
pub const Validated = struct {
    component: ?u16,
    args: [prop_count_max]?u32,
};

/// The parsed program a call belongs to.
pub const Source = struct {
    text: []const u8,
    tokens: []const Token,
    pool: *const expression.Pool,
    /// The input needed implicit closing (Appendix B `incomplete`). Required-prop and
    /// enum checks wait, since more text may still satisfy them; scalar type checks run
    /// (section 8.2, and lang-core's `ctx.partial`).
    partial: bool,
};

pub fn validateCall(
    specs: []const ComponentSpec,
    source: Source,
    call: u32,
    statement: u32,
    issues: *Issues,
) Validated {
    const node = source.pool.nodes[call];
    assert(node.kind == .call);
    assert(source.tokens[node.c].kind == .identifier);
    var result: Validated = .{ .component = null, .args = @splat(null) };
    const name_token = source.tokens[node.c];
    const name = source.text[name_token.start..name_token.end];
    const component = find(specs, name) orelse {
        issues.add(.{
            .code = .unknown_component,
            .statement = statement,
            .component = null,
            .prop = null,
        });
        return result;
    };
    const props = specs[component].props;
    assert(props.len <= prop_count_max);
    const args = source.pool.children(node);
    if (args.len > props.len) {
        issues.add(.{
            .code = .excess_args,
            .statement = statement,
            .component = component,
            .prop = null,
        });
    }
    var dropped = false;
    for (props, 0..) |prop, index| {
        const code = checkArg(prop, source, if (index < args.len) args[index] else null);
        if (code) |failure| {
            const prop_index: u8 = @intCast(index);
            issues.add(.{
                .code = failure,
                .statement = statement,
                .component = component,
                .prop = prop_index,
            });
            if (prop.required) dropped = true;
            continue;
        }
        if (index < args.len and source.pool.nodes[args[index]].kind != .null_value) {
            result.args[index] = args[index];
            if (prop.type == .children) {
                const issue: Issue = .{
                    .code = .type_mismatch,
                    .statement = statement,
                    .component = component,
                    .prop = @intCast(index),
                };
                checkSlotElements(source, args[index], issue, issues);
            }
        }
    }
    // A dropped component renders nothing, so it carries no arguments either.
    if (dropped) result.args = @splat(null) else result.component = component;
    assert(result.component == null or result.component.? == component);
    return result;
}

/// Checks a custom function call's literal arguments against its params with the
/// component codes (section 3.6). Arguments known only at run time are checked then.
pub fn validateFunction(
    signature: FunctionSignature,
    source: Source,
    call: u32,
    statement: u32,
    issues: *Issues,
) void {
    const node = source.pool.nodes[call];
    assert(node.kind == .call);
    assert(source.tokens[node.c].kind == .function_name);
    assert(signature.params.len <= prop_count_max);
    const args = source.pool.children(node);
    const base: Issue = .{
        .code = .excess_args,
        .statement = statement,
        .component = null,
        .prop = null,
    };
    if (args.len > signature.params.len) issues.add(base);
    for (signature.params, 0..) |param, index| {
        const arg: ?u32 = if (index < args.len) args[index] else null;
        const code = checkArg(param, source, arg) orelse continue;
        var issue = base;
        issue.code = code;
        issue.prop = @intCast(index);
        issues.add(issue);
    }
}

/// A slot that takes only components rejects data elements, one issue each; the
/// renderer leaves them out (section 8.4). References, calls, and `null` are kept.
fn checkSlotElements(
    source: Source,
    list: u32,
    issue: Issue,
    issues: *Issues,
) void {
    assert(issue.code == .type_mismatch);
    assert(issue.prop != null);
    assert(list < source.pool.node_count);
    const node = source.pool.nodes[list];
    if (node.kind != .array) return;
    for (source.pool.children(node)) |element| {
        const kind = source.pool.nodes[element].kind;
        const data = switch (kind) {
            .string, .number, .true_value, .false_value, .object, .array => true,
            else => false,
        };
        if (data) issues.add(issue);
    }
}

/// The issue one argument raises, if any. A missing or null optional prop is fine.
fn checkArg(prop: PropSpec, source: Source, arg: ?u32) ?Code {
    assert(prop.name.len > 0);
    if (prop.type == .choice) assert(prop.choices.len > 0);
    if (arg) |index| assert(index < source.pool.node_count);
    const strict = prop.required and !source.partial;
    const node_index = arg orelse return if (strict) .missing_required else null;
    const node = source.pool.nodes[node_index];
    if (node.kind == .null_value) return if (strict) .null_required else null;
    return switch (literalFit(prop, source, node)) {
        .fits, .deferred => null,
        .mismatch => .type_mismatch,
    };
}

const Fit = enum { fits, deferred, mismatch };

fn literalFit(prop: PropSpec, source: Source, node: Node) Fit {
    assert(node.kind != .null_value);
    assert(node.kind != .key);
    if (prop.type == .any) return .fits;
    if (prop.type == .binding) return bindingFit(node);
    return switch (node.kind) {
        .string => switch (prop.type) {
            .string, .binding => .fits,
            .choice => choiceFit(prop, source, node),
            else => .mismatch,
        },
        .number => if (prop.type == .number) .fits else .mismatch,
        .true_value, .false_value => if (prop.type == .boolean) .fits else .mismatch,
        // A list prop needs `[...]`, even for one item (section 8.4).
        // A plain list of actions in an action slot is data the component receives as it
        // is, not an error (section 6.3).
        .array => switch (prop.type) {
            .children, .list, .action => .fits,
            else => .mismatch,
        },
        .object => if (prop.type == .object) .fits else .mismatch,
        .call => callFit(prop, source, node),
        else => .deferred,
    };
}

/// An `@` call is a function or an action, judged at run time. `Action([...])` without
/// `@` is the one call form allowed without it (section 1.5).
fn callFit(prop: PropSpec, source: Source, node: Node) Fit {
    assert(node.kind == .call);
    assert(node.c < source.tokens.len);
    const token = source.tokens[node.c];
    if (token.kind == .function_name) return .deferred;
    const head = source.text[token.start..token.end];
    if (prop.type == .action and std.mem.eql(u8, head, "Action")) return .fits;
    return .mismatch;
}

/// A binding slot takes a `$` name or any plain literal, never a component.
fn bindingFit(node: Node) Fit {
    assert(node.kind != .null_value);
    assert(node.kind != .key);
    return switch (node.kind) {
        .string, .number, .true_value, .false_value, .array, .object => .fits,
        else => .deferred,
    };
}

fn choiceFit(prop: PropSpec, source: Source, node: Node) Fit {
    assert(prop.type == .choice);
    assert(prop.choices.len > 0);
    assert(node.kind == .string);
    if (source.partial) return .deferred;
    const token = source.tokens[node.a];
    const raw = source.text[token.start..token.end];
    var buffer: [choice_bytes_max]u8 = undefined;
    const text = literals.decodeString(raw, token.unterminated, &buffer) catch return .mismatch;
    for (prop.choices) |choice| {
        if (std.mem.eql(u8, choice, text)) return .fits;
    }
    return .mismatch;
}

const Stack = struct {
    pub const openui_name = "Stack";
    children: Children,
    direction: ?enum { row, column } = null,
};
const Card = struct {
    pub const openui_name = "Card";
    title: []const u8,
    children: ?Children = null,
};
const Text = struct {
    pub const openui_name = "Text";
    text: []const u8,
    variant: ?enum { body, heading } = null,
};
const Tag = struct {
    pub const openui_name = "Tag";
    text: []const u8,
    color: ?enum { gray, green, red } = null,
};
const Metric = struct {
    pub const openui_name = "Metric";
    label: []const u8,
    value: f64,
};
const test_specs = specsOf(&.{ Stack, Card, Text, Tag, Metric });

const Expect = struct {
    kept: bool,
    codes: []const Code = &.{},
    /// Props with an argument after validation, by name.
    args: []const []const u8 = &.{},
};

fn expectCall(source_text: []const u8, expected: Expect) !void {
    assert(source_text.len > 0);
    assert(expected.codes.len <= 8);
    var tokens: [64]Token = undefined;
    const lexed = try lexer.lex(source_text, &tokens);
    var nodes: [64]Node = undefined;
    var extra: [64]u32 = undefined;
    var pool: expression.Pool = .{ .nodes = &nodes, .extra = &extra };
    const range: expression.Range = .{ .start = 0, .end = lexed.count };
    const root = try expression.parse(source_text, &tokens, range, &pool);
    var items: [8]Issue = undefined;
    var issues: Issues = .{ .items = &items };
    const source: Source = .{
        .text = source_text,
        .tokens = tokens[0..lexed.count],
        .pool = &pool,
        .partial = false,
    };
    const result = validateCall(test_specs, source, root, 0, &issues);
    try std.testing.expectEqual(expected.kept, result.component != null);
    try std.testing.expectEqual(expected.codes.len, issues.count);
    for (expected.codes, issues.slice()) |code, issue| {
        try std.testing.expectEqual(code, issue.code);
    }
    var kept: u32 = 0;
    const props = if (result.component) |index| test_specs[index].props else &.{};
    for (result.args, 0..) |arg, index| {
        if (arg == null) continue;
        try std.testing.expect(kept < expected.args.len);
        try std.testing.expectEqualStrings(expected.args[kept], props[index].name);
        kept += 1;
    }
    try std.testing.expectEqual(expected.args.len, kept);
}

test "specsOf reads positional order, requiredness, and choices from structs" {
    const stack = test_specs[0];
    try std.testing.expectEqualStrings("Stack", stack.name);
    try std.testing.expectEqualStrings("children", stack.props[0].name);
    try std.testing.expect(stack.props[0].required);
    try std.testing.expectEqual(PropType.choice, stack.props[1].type);
    try std.testing.expect(!stack.props[1].required);
    try std.testing.expectEqualStrings("column", stack.props[1].choices[1]);
    try std.testing.expectEqual(PropType.number, test_specs[4].props[1].type);
}

// Goal: errors/001, 005, 006. An unknown component, a missing required prop, and a null
// required prop each drop the component.
test "unknown components and failed required props drop the component" {
    try expectCall("Chart([1, 2])", .{ .kept = false, .codes = &.{.unknown_component} });
    try expectCall("Metric(\"Revenue\")", .{ .kept = false, .codes = &.{.missing_required} });
    try expectCall("Text(null)", .{ .kept = false, .codes = &.{.null_required} });
}

// Goal: errors/007, 008, 009. A bad optional prop is removed and the component renders;
// extra arguments are dropped.
test "a bad optional prop is removed and excess arguments dropped" {
    try expectCall("Tag(\"x\", \"purple\")", .{
        .kept = true,
        .codes = &.{.type_mismatch},
        .args = &.{"text"},
    });
    try expectCall("Card(\"T\", Text(\"a\"))", .{
        .kept = true,
        .codes = &.{.type_mismatch},
        .args = &.{"title"},
    });
    try expectCall("Text(\"a\", \"body\", \"extra\")", .{
        .kept = true,
        .codes = &.{.excess_args},
        .args = &.{ "text", "variant" },
    });
}

// Goal: errors/013. Data in a component-only slot is one mismatch per element, and the
// component still renders.
test "data elements in a children slot each raise a type mismatch" {
    try expectCall("Card(\"T\", [Text(\"b\"), 5, \"x\", null, ref])", .{
        .kept = true,
        .codes = &.{ .type_mismatch, .type_mismatch },
        .args = &.{ "title", "children" },
    });
}

test "valid literals fit and run-time arguments are deferred" {
    try expectCall("Stack([a], \"row\")", .{ .kept = true, .args = &.{ "children", "direction" } });
    try expectCall("Metric(label, @Count(rows))", .{
        .kept = true,
        .args = &.{ "label", "value" },
    });
    try expectCall("Text(\"a\", null)", .{ .kept = true, .args = &.{"text"} });
    try expectCall("Metric(\"n\", \"5\")", .{ .kept = false, .codes = &.{.type_mismatch} });
}

test "issues fill their list exactly and count one past it as dropped" {
    var items: [1]Issue = undefined;
    var issues: Issues = .{ .items = &items };
    const issue: Issue = .{ .code = .excess_args, .statement = 0, .component = null, .prop = null };
    issues.add(issue);
    try std.testing.expectEqual(@as(u32, 0), issues.dropped);
    issues.add(issue);
    try std.testing.expectEqual(@as(u32, 1), issues.count);
    try std.testing.expectEqual(@as(u32, 1), issues.dropped);
}
