//! Runs the OpenUI 1.0 conformance fixtures (openui/fixtures/1.0, MIT, vendored from
//! thesysdev/openui) at level 1 for what this client implements without evaluation:
//! `errors` as a multiset of code and statement, `unresolved` and `orphans` as sets, and
//! `incomplete`, and the evaluated `root` tree and `state` as JSON, structurally.
//!
//! Streaming cases are checked as a batch parse of the joined chunks. The client rebuilds
//! from the whole text on every chunk and keeps no per-statement cache, so its streamed
//! result is that batch parse by construction (section 4, "streaming equals parsing").
//!
//! Every case must pass unless `known_failures` lists it with a reason. A listed case that
//! passes fails the run too, so the list always matches the implementation.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const catalog = @import("catalog.zig");
const program_mod = @import("program.zig");
const diagnostics = @import("diagnostics.zig");
const evaluate = @import("evaluate.zig");
const merge = @import("merge.zig");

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
const Merger = merge.Merger(test_limits.program);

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
/// Areas this client can check at level 1. An `editing` case merges `patch.oui` into
/// `input.oui` first and checks the merged program.
const areas = [_][]const u8{
    "entry", "errors", "evaluation", "grammar", "streaming", "state", "actions", "editing",
};

const KnownFailure = struct { case: []const u8, reason: []const u8 };
const known_failures = [_]KnownFailure{};

const Outcome = enum { pass, fail };

test "OpenUI 1.0 conformance fixtures, level 1" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const program = try gpa.create(Program);
    defer gpa.destroy(program);
    program.initInPlace();
    const evaluator = try gpa.create(Evaluator);
    defer gpa.destroy(evaluator);
    evaluator.initInPlace();
    var run_count: u32 = 0;
    var unexpected: u32 = 0;
    for (areas) |area| {
        const area_path = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ fixtures_path, area });
        defer gpa.free(area_path);
        var dir = try std.Io.Dir.cwd().openDir(io, area_path, .{ .iterate = true });
        defer dir.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            const case = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ area, entry.name });
            defer gpa.free(case);
            // Validation-rule cases hold no program, only `validation.json`.
            const outcome = runCase(gpa, io, program, evaluator, case) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            run_count += 1;
            if (!expectedOutcome(case, outcome)) unexpected += 1;
        }
    }
    try std.testing.expect(run_count >= 40);
    try std.testing.expectEqual(@as(u32, 0), unexpected);
}

/// Reports a mismatch between the outcome and the known-failure list.
fn expectedOutcome(case: []const u8, outcome: Outcome) bool {
    assert(case.len > 0);
    assert(std.mem.indexOfScalar(u8, case, '/') != null);
    for (known_failures) |known| {
        if (!std.mem.eql(u8, known.case, case)) continue;
        if (outcome == .fail) return true;
        std.debug.print("conformance: {s} passes; remove it from known_failures\n", .{case});
        return false;
    }
    if (outcome == .pass) return true;
    std.debug.print("conformance: {s} fails\n", .{case});
    return false;
}

fn runCase(
    gpa: std.mem.Allocator,
    io: std.Io,
    program: *Program,
    evaluator: *Evaluator,
    case: []const u8,
) !Outcome {
    assert(case.len > 0);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ fixtures_path, case });
    const source = try readSource(arena, io, base);
    const expected_path = try std.fmt.allocPrint(arena, "{s}/expected.json", .{base});
    const expected_text = try std.Io.Dir.cwd().readFileAlloc(io, expected_path, arena, .unlimited);
    const expected = try std.json.parseFromSliceLeaky(Value, arena, expected_text, .{});
    assert(expected == .object);
    try program.build(source, "Stack");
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
    failures += @intFromBool(!statementsMatch(program, expected.object.get("statements")));
    const result = evaluator.run(program, evaluate_options);
    assert(result.limit == null);
    var out: std.Io.Writer.Allocating = .init(arena);
    try evaluate.writeJson(&evaluator.store, specs, result.root, &out.writer);
    const actual = try std.json.parseFromSliceLeaky(Value, arena, out.written(), .{});
    const root_ok = jsonEqual(actual, expected.object.get("root") orelse .null);
    failures += @intFromBool(!root_ok);
    const state_ok = try stateMatch(arena, evaluator, expected.object.get("state"));
    failures += @intFromBool(!state_ok);
    if (failures > 0) {
        report(program, &list, case);
        if (!root_ok) std.debug.print("  root: {s}\n", .{out.written()});
        if (!state_ok) std.debug.print("  state differs\n", .{});
    }
    return if (failures == 0) .pass else .fail;
}

fn readSource(arena: std.mem.Allocator, io: std.Io, base: []const u8) ![]const u8 {
    assert(base.len > fixtures_path.len);
    assert(std.mem.startsWith(u8, base, fixtures_path));
    const cwd = std.Io.Dir.cwd();
    const input = try std.fmt.allocPrint(arena, "{s}/input.oui", .{base});
    if (cwd.readFileAlloc(io, input, arena, .unlimited)) |text| {
        return mergePatch(arena, io, base, text);
    } else |_| {}
    const chunks_path = try std.fmt.allocPrint(arena, "{s}/chunks.json", .{base});
    const chunks_text = try cwd.readFileAlloc(io, chunks_path, arena, .unlimited);
    const chunks = try std.json.parseFromSliceLeaky([]const []const u8, arena, chunks_text, .{});
    return std.mem.concat(arena, u8, chunks);
}

/// An editing case's merged program: `patch.oui` merged into `input`. Other cases have
/// no patch and return `input` unchanged.
fn mergePatch(
    arena: std.mem.Allocator,
    io: std.Io,
    base: []const u8,
    input: []const u8,
) ![]const u8 {
    assert(base.len > fixtures_path.len);
    const patch_path = try std.fmt.allocPrint(arena, "{s}/patch.oui", .{base});
    const cwd = std.Io.Dir.cwd();
    const patch = cwd.readFileAlloc(io, patch_path, arena, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return input,
        else => return err,
    };
    const merger = try arena.create(Merger);
    merger.initInPlace();
    const out = try arena.alloc(u8, test_limits.program.source_bytes_max);
    const merged = try merger.merge(input, patch, out);
    assert(merged.len <= out.len);
    return merged;
}

/// The program's statement names in order, against `expected.statements` when present.
fn statementsMatch(program: *const Program, expected: ?Value) bool {
    const wanted = expected orelse return true;
    assert(wanted == .array);
    if (wanted.array.items.len != program.statement_count) return false;
    for (wanted.array.items, 0..) |item, index| {
        assert(item == .string);
        if (!std.mem.eql(u8, program.nameOf(@intCast(index)), item.string)) return false;
    }
    return true;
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
