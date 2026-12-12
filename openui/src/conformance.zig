//! Checks a subset of OpenUI 1.0 level 1 (openui/fixtures/1.0, MIT, thesysdev/openui).
//! For 53 programs compare `errors` by code and statement, `unresolved` and `orphans`
//! as sets, `incomplete`, the evaluated `root` and, when supplied, initial `state`.
//! Streaming cases also check completed statement counts and evaluate each prefix.
//! Both stream end and a fresh batch build must match the same expected result.
//!
//! Five editing cases and one validation case are inventory only. No interaction replay,
//! `errorObjects` comparison or tree serialization round trip is performed.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const catalog = @import("catalog.zig");
const program_mod = @import("program.zig");
const diagnostics = @import("diagnostics.zig");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;
const Value = std.json.Value;

/// The fixtures' library.json, as structs. Field order is the schema's key order.
const Stack = struct {
    pub const openui_name = "Stack";
    children: catalog.Children,
    direction: ?enum { row, column } = null,
};
const Card = struct {
    pub const openui_name = "Card";
    title: []const u8,
    children: ?catalog.Children = null,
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
const Button = struct {
    pub const openui_name = "Button";
    label: []const u8,
    action: ?catalog.Action = null,
    variant: ?enum { primary, secondary } = null,
    share: ?catalog.Action = null,
};
const Form = struct {
    pub const openui_name = "Form";
    name: []const u8,
    children: catalog.Children,
};
const Input = struct {
    pub const openui_name = "Input";
    name: []const u8,
    placeholder: ?[]const u8 = null,
    value: ?catalog.Binding = null,
    rules: ?catalog.Object = null,
};
const Select = struct {
    pub const openui_name = "Select";
    name: []const u8,
    items: catalog.Children,
    value: ?catalog.Binding = null,
};
const SelectItem = struct {
    pub const openui_name = "SelectItem";
    value: []const u8,
    label: []const u8,
};
const Table = struct {
    pub const openui_name = "Table";
    columns: catalog.Children,
};
const Col = struct {
    pub const openui_name = "Col";
    label: []const u8,
    data: ?catalog.List = null,
};

const specs = catalog.specsOf(&.{
    Stack, Card, Text, Tag, Metric, Button, Form, Input, Select, SelectItem, Table, Col,
});
const TextParams = struct { text: []const u8 };
const functions = [_]catalog.FunctionSignature{
    .{ .name = "Upper", .params = catalog.propsOf(TextParams) },
    .{ .name = "CopyToClipboard", .params = catalog.propsOf(TextParams) },
};
const Program = program_mod.Program(test_limits.program);
const Evaluator = evaluate.Evaluator(test_limits.evaluate, Program);

fn upper(store: *evaluate.Store, args: []const evaluate.Value) evaluate.Value {
    assert(args.len == 1);
    assert(args[0].tag == .string);
    const result = store.copyString(store.text(args[0]));
    if (result.tag != .string) return result;
    const bytes = store.mutableText(result);
    for (bytes) |*byte| byte.* = std.ascii.toUpper(byte.*);
    return result;
}

const evaluate_options: evaluate.Options = .{
    .specs = specs,
    .functions = &.{.{ .signature = functions[0], .call = &upper }},
    .actions = functions[1..],
};

const fixtures_path = "openui/fixtures/1.0";
const Case = struct {
    name: []const u8,
    kind: enum { program, interactions, unsupported_editing, unsupported_validation } = .program,
    completed_counts: []const u32 = &.{},
};

const Area = struct { name: []const u8, cases: []const Case };
const areas = [_]Area{
    .{ .name = "actions", .cases = &.{
        .{ .name = "001-several-actions", .kind = .interactions },
        .{ .name = "002-one-action", .kind = .interactions },
        .{ .name = "003-event-context-any-value", .kind = .interactions },
        .{ .name = "004-event-form-state-per-action", .kind = .interactions },
        .{ .name = "006-query-rerun-on-state", .kind = .interactions },
        .{ .name = "007-mutation-run", .kind = .interactions },
        .{ .name = "008-tool-not-found-stops-plan", .kind = .interactions },
        .{ .name = "009-custom-action", .kind = .interactions },
        .{ .name = "010-one-action-by-reference", .kind = .interactions },
        .{ .name = "011-action-list-is-data" },
    } },
    .{ .name = "editing", .cases = &.{
        .{ .name = "001-replace-and-add", .kind = .unsupported_editing },
        .{ .name = "002-delete-and-gc", .kind = .unsupported_editing },
        .{ .name = "003-state-delete", .kind = .unsupported_editing },
        .{ .name = "005-fenced-patch", .kind = .unsupported_editing },
        .{ .name = "006-no-root-statement-no-gc", .kind = .unsupported_editing },
    } },
    .{ .name = "entry", .cases = &.{
        .{ .name = "001-root-statement" },
        .{ .name = "002-first-calls-root-component" },
        .{ .name = "003-root-component-later" },
        .{ .name = "004-root-not-a-component" },
        .{ .name = "005-first-is-state-declaration" },
        .{ .name = "006-ternary-root-multiline" },
        .{ .name = "007-no-root-component-call" },
    } },
    .{ .name = "errors", .cases = &.{
        .{ .name = "001-unknown-component-dropped" },
        .{ .name = "002-unknown-function-null" },
        .{ .name = "003-no-root-unresolved-root" },
        .{ .name = "005-shape-missing-required-metric" },
        .{ .name = "006-null-required-dropped" },
        .{ .name = "007-type-mismatch-enum" },
        .{ .name = "008-type-mismatch-bare-list" },
        .{ .name = "009-excess-args-dropped" },
        .{ .name = "010-inline-reserved-array" },
        .{ .name = "012-validate-array-elements" },
        .{ .name = "013-validate-component-slot-data" },
        .{ .name = "014-function-literal-args" },
    } },
    .{ .name = "evaluation", .cases = &.{
        .{ .name = "001-kind-classify" },
        .{ .name = "003-ref-cycle" },
        .{ .name = "004-duplicate-later-wins" },
        .{ .name = "005-op-coerce-values" },
        .{ .name = "006-member-pluck-and-null" },
        .{ .name = "008-builtin-sort-locale" },
        .{ .name = "010-function-registered" },
        .{ .name = "011-function-null-required-arg" },
        .{ .name = "012-kind-query-dollar-name" },
    } },
    .{ .name = "grammar", .cases = &.{
        .{ .name = "003-fence-multiple-joined" },
        .{ .name = "004-comment-strip" },
        .{ .name = "005-lex-escapes" },
        .{ .name = "006-lex-minus-and-skip" },
        .{ .name = "008-expr-precedence-and-keys" },
        .{ .name = "009-member-digits-field" },
        .{ .name = "010-roundtrip-tree" },
    } },
    .{ .name = "state", .cases = &.{
        .{ .name = "001-store-auto-declare" },
        .{ .name = "002-binding-two-way", .kind = .interactions },
        .{ .name = "003-form-scope", .kind = .interactions },
        .{ .name = "004-form-page-level", .kind = .interactions },
        .{ .name = "005-validation-rules", .kind = .unsupported_validation },
    } },
    .{
        .name = "streaming",
        .cases = &.{
            // A newline needs a following token. The open metric also waits for tickets.
            .{ .name = "001-worked-example", .completed_counts = &.{ 1, 2, 3, 4 } },
            .{ .name = "003-multiline-ternary-across-chunks", .completed_counts = &.{ 2, 2, 2 } },
            .{ .name = "005-fence-arrives-late", .completed_counts = &.{ 0, 0, 0 } },
            .{ .name = "006-truncated-string-escape", .completed_counts = &.{ 1, 1 } },
        },
    },
};

test "OpenUI 1.0 conformance fixtures, program subset" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const program = try gpa.create(Program);
    defer gpa.destroy(program);

    const evaluator = try gpa.create(Evaluator);
    defer gpa.destroy(evaluator);

    var root = try std.Io.Dir.cwd().openDir(io, fixtures_path, .{ .iterate = true });
    defer root.close(io);

    try check_inventory(root, io, &areas);
    for (areas) |area| {
        errdefer std.debug.print("conformance area: {s}\n", .{area.name});

        var dir = try root.openDir(io, area.name, .{ .iterate = true });
        defer dir.close(io);

        try check_inventory(dir, io, area.cases);
        for (area.cases) |*case| {
            errdefer std.debug.print("conformance case: {s}\n", .{case.name});

            var fixture = try dir.openDir(io, case.name, .{});
            defer fixture.close(io);

            try run_case(fixture, io, program, evaluator, case);
        }
    }
}

/// Every directory must have a classification, even when a replacement keeps the count.
fn check_inventory(dir: std.Io.Dir, io: std.Io, expected: anytype) !void {
    assert(expected.len > 0);
    var count: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        for (expected) |item| {
            if (std.mem.eql(u8, item.name, entry.name)) break;
        } else {
            std.debug.print("unclassified fixture directory: {s}\n", .{entry.name});
            return error.UnclassifiedFixture;
        }
        count += 1;
        assert(count <= expected.len);
    }
    try std.testing.expectEqual(expected.len, count);
}

fn run_case(
    dir: std.Io.Dir,
    io: std.Io,
    program: *Program,
    evaluator: *Evaluator,
    case: *const Case,
) !void {
    assert(case.name.len > 0);
    switch (case.kind) {
        .unsupported_validation => return dir.access(io, "validation.json", .{}),
        .unsupported_editing => {
            try dir.access(io, "input.oui", .{});
            try dir.access(io, "patch.oui", .{});
            return dir.access(io, "expected.json", .{});
        },
        .interactions => try dir.access(io, "interactions.json", .{}),
        .program => {},
    }

    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    const arena = arena_state.allocator();
    const limit: std.Io.Limit = .limited(test_limits.program.source_bytes_max);
    const expected_text = try dir.readFileAlloc(io, "expected.json", arena, limit);
    const expected = try std.json.parseFromSliceLeaky(Value, arena, expected_text, .{});
    assert(expected == .object);
    const source = if (case.completed_counts.len > 0) source: {
        const text = try dir.readFileAlloc(io, "chunks.json", arena, limit);
        const chunks = try std.json.parseFromSliceLeaky([]const []const u8, arena, text, .{});
        try std.testing.expectEqual(case.completed_counts.len, chunks.len);
        const joined = try std.mem.concat(arena, u8, chunks);
        assert(joined.len <= test_limits.program.source_bytes_max);
        program.initInPlace();
        evaluator.initInPlace();
        var end: usize = 0;
        for (chunks, case.completed_counts) |chunk, count| {
            end += chunk.len;
            try program.buildCompleted(joined[0..end], "Stack");
            try std.testing.expectEqual(count, program.statement_count);
            try std.testing.expect(!program.incomplete);
            try std.testing.expect(evaluator.run(program, &evaluate_options).limit == null);
        }
        try program.build(joined[0..end], "Stack");
        try check_result(arena, program, evaluator, case.name, &expected);
        break :source joined;
    } else try dir.readFileAlloc(io, "input.oui", arena, limit);

    program.initInPlace();
    evaluator.initInPlace();
    try program.build(source, "Stack");
    try check_result(arena, program, evaluator, case.name, &expected);
}

fn check_result(
    arena: std.mem.Allocator,
    program: *Program,
    evaluator: *Evaluator,
    case: []const u8,
    expected: *const Value,
) !void {
    var items: [128]diagnostics.Diagnostic = undefined;
    var list: diagnostics.List = .{ .items = &items };
    diagnostics.collect(program, .{ .specs = specs, .functions = &functions }, &list);
    assert(list.dropped == 0);
    assert(list.count <= items.len);
    var failures: u32 = 0;
    failures += @intFromBool(!errorsMatch(program, &list, expected.object.get("errors").?));
    failures += @intFromBool(!unresolvedMatch(program, expected.object.get("unresolved").?));
    failures += @intFromBool(!orphansMatch(program, expected.object.get("orphans").?));
    const incomplete = expected.object.get("incomplete").?.bool;
    failures += @intFromBool(incomplete != program.incomplete);
    const result = evaluator.run(program, &evaluate_options);
    try std.testing.expect(result.limit == null);
    var out: std.Io.Writer.Allocating = .init(arena);
    try evaluate.writeJson(&evaluator.store, specs, result.root, &out.writer);
    const actual = try std.json.parseFromSliceLeaky(Value, arena, out.written(), .{});
    const root_ok = jsonEqual(actual, expected.object.get("root") orelse return error.MissingRoot);
    failures += @intFromBool(!root_ok);
    const state_ok = try stateMatch(arena, evaluator, expected.object.get("state"));
    failures += @intFromBool(!state_ok);
    if (failures > 0) {
        report(program, &list, case);
        if (!root_ok) std.debug.print("  root: {s}\n", .{out.written()});
        if (!state_ok) std.debug.print("  state differs\n", .{});
        return error.ConformanceMismatch;
    }
}

/// A multiset match; an expected entry without `statementId` matches any statement.
fn errorsMatch(program: *const Program, list: *const diagnostics.List, expected: Value) bool {
    assert(expected == .array);
    var used: std.StaticBitSet(128) = .empty;
    assert(list.count <= used.capacity());
    const wanted = expected.array.items;
    if (wanted.len != list.count) return false;
    for (wanted) |item| {
        const code = item.object.get("code").?.string;
        const statement = if (item.object.get("statementId")) |id| id.string else null;
        var found = false;
        for (list.slice(), 0..) |actual, index| {
            if (used.isSet(index)) continue;
            if (!std.mem.eql(u8, actual.code.name(), code)) continue;
            if (statement) |name| {
                if (actual.statement == diagnostics.statement_none) continue;
                if (!std.mem.eql(u8, program.nameOf(actual.statement), name)) continue;
            }
            used.set(index);
            found = true;
            break;
        }
        if (!found) return false;
    }
    return true;
}

fn unresolvedMatch(program: *const Program, expected: Value) bool {
    assert(expected == .array);
    const wanted = expected.array.items;
    if (wanted.len != program.unresolved_count) return false;
    for (wanted) |item| {
        assert(item == .string);
        var found = false;
        for (program.unresolvedSlice()) |token| {
            found = found or std.mem.eql(u8, program.tokenText(token), item.string);
        }
        if (!found) return false;
    }
    return true;
}

fn orphansMatch(program: *const Program, expected: Value) bool {
    assert(expected == .array);
    const wanted = expected.array.items;
    var orphan_count: u32 = 0;
    for (0..program.statement_count) |index| {
        orphan_count += @intFromBool(program.isOrphan(@intCast(index)));
    }
    assert(orphan_count <= program.statement_count);
    if (wanted.len != orphan_count) return false;
    for (wanted) |item| {
        const index = program.lookup(item.string) orelse return false;
        if (!program.isOrphan(index)) return false;
    }
    return true;
}

fn report(program: *const Program, list: *const diagnostics.List, case: []const u8) void {
    assert(case.len > 0);
    assert(list.count <= list.items.len);
    std.debug.print("conformance {s}: incomplete={} errors:", .{ case, program.incomplete });
    for (list.slice()) |item| {
        const name = if (item.statement == diagnostics.statement_none)
            "-"
        else
            program.nameOf(item.statement);
        std.debug.print(" {s}@{s}", .{ item.code.name(), name });
    }
    std.debug.print(" unresolved:", .{});
    for (program.unresolvedSlice()) |token| std.debug.print(" {s}", .{program.tokenText(token)});
    std.debug.print("\n", .{});
}

/// The state store against `expected.state`; a case without one checks nothing.
fn stateMatch(arena: std.mem.Allocator, evaluator: *const Evaluator, expected: ?Value) !bool {
    const wanted = expected orelse return true;
    assert(wanted == .object);
    const names = evaluator.stateNames();
    assert(names.len == evaluator.stateValues().len);
    if (names.len != wanted.object.count()) return false;
    for (names, evaluator.stateValues()) |name, value| {
        const want = wanted.object.get(name) orelse return false;
        var out: std.Io.Writer.Allocating = .init(arena);
        try evaluate.writeJson(&evaluator.store, specs, value, &out.writer);
        const actual = try std.json.parseFromSliceLeaky(Value, arena, out.written(), .{});
        if (!jsonEqual(actual, want)) return false;
    }
    return true;
}

/// Structural JSON equality with an explicit stack: numbers compare as f64, and object
/// keys in any order.
fn jsonEqual(left: Value, right: Value) bool {
    const Pair = struct { a: Value, b: Value };
    const pair_count_max: u32 = 4096;
    var stack: [pair_count_max]Pair = undefined;
    stack[0] = .{ .a = left, .b = right };
    var count: u32 = 1;
    while (count > 0) {
        count -= 1;
        const pair = stack[count];
        const x = number(pair.a);
        const y = number(pair.b);
        if (x != null or y != null) {
            if (x == null or y == null or x.? != y.?) return false;
            continue;
        }
        if (std.meta.activeTag(pair.a) != std.meta.activeTag(pair.b)) return false;
        switch (pair.a) {
            .null => {},
            .bool => |value| if (value != pair.b.bool) return false,
            .string => |value| if (!std.mem.eql(u8, value, pair.b.string)) return false,
            .array => |items| {
                if (items.items.len != pair.b.array.items.len) return false;
                for (items.items, pair.b.array.items) |a, b| {
                    assert(count < pair_count_max);
                    stack[count] = .{ .a = a, .b = b };
                    count += 1;
                }
            },
            .object => |map| {
                if (map.count() != pair.b.object.count()) return false;
                var iterator = map.iterator();
                while (iterator.next()) |entry| {
                    const other = pair.b.object.get(entry.key_ptr.*) orelse return false;
                    assert(count < pair_count_max);
                    stack[count] = .{ .a = entry.value_ptr.*, .b = other };
                    count += 1;
                }
            },
            else => unreachable,
        }
    }
    return true;
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |integer| @floatFromInt(integer),
        .float => |float| float,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}
