//! Evaluation of an assembled program at stream end (language.md, sections 2.1 to 3.6):
//! references, `$` state, operators with JS-like coercion, member access and pluck,
//! built-in and custom functions, actions, and bindings. The result is a tree of
//! component values that the conformance runner compares with `expected.json` `root`.
//!
//! The evaluator never recurses. One explicit work stack drives a post-order walk, with
//! a separate value stack for operands, and each statement is evaluated at most once per
//! run: its value is memoized, so a value shared by many references costs one walk. A
//! reference to a statement already on the current path closes a cycle and evaluates as
//! dropped, like the unresolved reference the program reports for it (section 2.3).
//!
//! All storage is fixed and owned by the `Evaluator`. Values live in one element pool and
//! strings in one byte arena, both reset per run. Generated content must not crash the
//! app, so a run that exceeds a limit stops, renders no root, and names the limit in
//! `Result.limit`, the same degrade-and-report policy the renderer uses.
//!
//! Performance sketch, for this package's test budget:
//! - Memory: 4,096 values × 24 B = 96 KiB, 16 KiB of string bytes, 1,024 work items × 8 B,
//!   1,024 operand values × 24 B, and 24 B memo per statement: about 150 KiB, resident
//!   once, allocated before the first frame. Used ranges are zeroed on reset (rule 21).
//! - CPU: at most `step_count_max` (16,384) tasks per run, each O(1) except building a
//!   container, which copies its elements once (bounded by the value pool), an object's
//!   duplicate-key check, O(pairs²), and `@Sort`, an insertion sort capped at
//!   `sort_count_max` (256) elements, 32,640 comparisons at worst.
//! - Frequency: one run per rebuild. Callers rebuild only when new text arrives (the
//!   demo and the VOPR app compare the revealed length), never on frames in between.
//!   Memoization keeps a run linear in the program's node count plus its references.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const catalog = @import("catalog.zig");
const expression = @import("expression.zig");
const literals = @import("literals.zig");

const assert = std.debug.assert;
const Node = expression.Node;

/// The evaluator's capacities, from the app's `ResourceLimits.openui.evaluate`.
pub const Limits = std.meta.Child(@FieldType(@import("gooey").ResourceLimits, "openui")).Evaluate;

pub fn validate(comptime self: Limits) void {
    // Container lengths double for pairs; doubling must not overflow `u32`.
    assert(self.value_count_max > 0);
    assert(self.value_count_max <= std.math.maxInt(u32) / 2);
    assert(self.string_bytes_max > 0);
    assert(self.string_bytes_max <= std.math.maxInt(u32) / 2);
    assert(self.work_count_max > 0);
    assert(self.stack_count_max > 0);
    assert(self.step_count_max > 0);
    assert(self.sort_count_max <= self.value_count_max);
    assert(self.override_text_bytes_max > 0);
    assert(self.loop_depth_max > 0);
    // Every open loop holds at least its own `.each_next` task.
    assert(self.loop_depth_max <= self.work_count_max);
    // A run copies every override's text into the arena; all of them must fit.
    assert(self.state_count_max * self.override_text_bytes_max <= self.string_bytes_max);
}

/// The limit a run exceeded.
pub const Limit = enum(u8) { values, string_bytes, work, stack, steps, state, sort, loops };

pub const Tag = enum(u8) {
    null_value,
    /// Null that a children list leaves out: an unresolved or cycle-closing reference,
    /// a dropped component, an inline `Query`, or an unknown function (section 8.4).
    dropped,
    boolean, // a: 0 or 1
    number, // number
    string, // a: first byte, b: length
    array, // a: first value, b: count
    object, // a: first value, b: pair count; pairs are a key string, then a value
    component, // a: first prop, b: prop count, component: spec index
    action, // a: first value, b: step count; steps are a name string, then an args array
    binding, // a: first byte, b: length of the `$` name
};

pub const Value = struct {
    tag: Tag,
    component: u16 = 0,
    a: u32 = 0,
    b: u32 = 0,
    number: f64 = 0,
};

comptime {
    // The pools are sized in values; a larger value silently grows every budget.
    assert(@sizeOf(Value) == 24);
}

pub const null_value: Value = .{ .tag = .null_value };
pub const dropped: Value = .{ .tag = .dropped };

pub fn isNull(value: Value) bool {
    assert(@backingInt(value.tag) <= @backingInt(Tag.binding));
    const result = value.tag == .null_value or value.tag == .dropped;
    if (result) assert(!truthy(value));
    return result;
}

fn booleanValue(truth: bool) Value {
    const value: Value = .{ .tag = .boolean, .a = @intFromBool(truth) };
    assert(value.a <= 1);
    assert(truthy(value) == truth);
    return value;
}

/// Every number a value holds is finite: JSON has no NaN or infinity (section 3.1).
fn numberValue(number: f64) Value {
    assert(!std.math.isNan(number));
    assert(!std.math.isInf(number));
    return .{ .tag = .number, .number = number };
}

/// The value pool and string arena. Custom functions receive it to read arguments and
/// build results; it is not generic, so a library function needs no evaluator type.
pub const Store = struct {
    values: []Value,
    value_count: u32 = 0,
    bytes: []u8,
    byte_count: u32 = 0,
    limit: ?Limit = null,
    /// The first limit that degraded a value without stopping the run.
    degraded: ?Limit = null,

    pub fn text(self: *const Store, value: Value) []const u8 {
        assert(value.tag == .string or value.tag == .binding);
        assert(value.b <= self.byte_count);
        assert(value.a <= self.byte_count - value.b);
        return self.bytes[value.a..][0..value.b];
    }

    /// A container's values: array elements, object pairs, component props, or steps.
    pub fn span(self: *const Store, value: Value) []const Value {
        const len: u32 = switch (value.tag) {
            .array, .component => value.b,
            .object, .action => value.b * 2,
            else => unreachable,
        };
        assert(len <= self.value_count);
        assert(value.a <= self.value_count - len);
        return self.values[value.a..][0..len];
    }

    /// Records a limit that degraded one value without stopping the run; returns null.
    pub fn notice(self: *Store, limit: Limit) Value {
        assert(self.value_count <= self.values.len);
        if (self.degraded == null) self.degraded = limit;
        assert(self.degraded != null);
        return null_value;
    }

    /// Records the first limit exceeded and returns the value a failed build gives.
    pub fn fail(self: *Store, limit: Limit) Value {
        assert(self.value_count <= self.values.len);
        if (self.limit == null) self.limit = limit;
        assert(self.limit != null);
        return dropped;
    }

    pub fn reserveValues(self: *Store, count: u32) ?u32 {
        assert(self.value_count <= self.values.len);
        if (count > self.values.len - self.value_count) {
            _ = self.fail(.values);
            return null;
        }
        const start = self.value_count;
        self.value_count += count;
        assert(self.value_count <= self.values.len);
        return start;
    }

    /// Gives back the unused end of the latest reservation, zeroed for its next owner.
    pub fn shrinkValues(self: *Store, start: u32, used: u32) void {
        assert(start <= self.value_count);
        assert(used <= self.value_count - start);
        @memset(self.values[start + used .. self.value_count], null_value);
        self.value_count = start + used;
    }

    pub fn reserveBytes(self: *Store, count: u32) ?u32 {
        assert(self.byte_count <= self.bytes.len);
        if (count > self.bytes.len - self.byte_count) {
            _ = self.fail(.string_bytes);
            return null;
        }
        const start = self.byte_count;
        self.byte_count += count;
        assert(self.byte_count <= self.bytes.len);
        return start;
    }

    pub fn makeArray(self: *Store, elements: []const Value) Value {
        assert(elements.len <= std.math.maxInt(u32));
        const count: u32 = @intCast(elements.len);
        const start = self.reserveValues(count) orelse return dropped;
        @memcpy(self.values[start..][0..count], elements);
        assert(self.value_count >= start + count);
        return .{ .tag = .array, .a = start, .b = count };
    }

    pub fn copyString(self: *Store, source: []const u8) Value {
        assert(source.len <= std.math.maxInt(u32));
        const count: u32 = @intCast(source.len);
        const start = self.reserveBytes(count) orelse return dropped;
        @memcpy(self.bytes[start..][0..count], source);
        assert(self.byte_count >= start + count);
        return .{ .tag = .string, .a = start, .b = count };
    }

    /// A string's bytes, writable, for a function that builds its result in place.
    pub fn mutableText(self: *Store, value: Value) []u8 {
        assert(value.tag == .string);
        assert(value.a + value.b <= self.byte_count);
        return self.bytes[value.a..][0..value.b];
    }

    /// Decodes a string token into the arena. Decoded text never exceeds the raw token
    /// (literals.zig), so reserving the raw length always fits; the unused end is zeroed
    /// and given back.
    fn decodeString(self: *Store, raw: []const u8, unterminated: bool) Value {
        assert(raw.len >= 1);
        const count: u32 = @intCast(raw.len);
        const start = self.reserveBytes(count) orelse return dropped;
        const out = self.bytes[start..][0..count];
        const decoded = literals.decodePrefix(raw, unterminated, out);
        assert(!decoded.cut);
        const length: u32 = @intCast(decoded.text.len);
        assert(length <= count);
        @memset(out[length..], 0);
        self.byte_count = start + length;
        return .{ .tag = .string, .a = start, .b = length };
    }

    fn reset(self: *Store) void {
        assert(self.value_count <= self.values.len);
        assert(self.byte_count <= self.bytes.len);
        @memset(self.values[0..self.value_count], null_value);
        @memset(self.bytes[0..self.byte_count], 0);
        self.value_count = 0;
        self.byte_count = 0;
        self.limit = null;
        self.degraded = null;
    }
};

/// A library function called with `@`. It runs only when every required param has a
/// value of its type; otherwise the call is null (section 3.6). Function pointers are the
/// one dynamic dispatch here: the library's function set is open, and each call is O(1)
/// in dispatch cost.
pub const Function = struct {
    signature: catalog.FunctionSignature,
    call: *const fn (store: *Store, args: []const Value) Value,
};

/// Custom functions and actions a library may register; lookup is a linear scan.
pub const function_count_max: u32 = 64;

pub const Options = struct {
    specs: []const catalog.ComponentSpec,
    functions: []const Function,
    /// The library's custom actions, such as `@CopyToClipboard`; they evaluate to steps.
    actions: []const catalog.FunctionSignature,
};

/// `$` names longer than this are not kept by `@Set`.
pub const override_name_bytes_max: u32 = 64;

/// Steps one click hands the app, such as `@ToAssistant` then `@OpenUrl`. Upstream runs
/// every step in order; a model writes a few, so a ninth step is rejected, not dropped
/// silently.
pub const external_step_count_max: u8 = 8;

/// A step the app performs itself: `@ToAssistant(message, context?)`, `@OpenUrl(url)`,
/// `@Run(ref)`, or a custom action. `args` are its evaluated arguments, valid until the
/// next run.
pub const ExternalStep = struct {
    name: []const u8,
    args: []const Value,
};

pub const ActionOutcome = struct {
    /// `@Set` and `@Reset` steps that changed state; rebuild to show them.
    applied: u32 = 0,
    /// Steps that could not apply, such as a list value, a full overrides table, or an
    /// external step past `external_step_count_max`.
    rejected: u32 = 0,
    /// The steps the app performs itself, in click order. Valid until the next run.
    external_steps: [external_step_count_max]ExternalStep = undefined,
    external_count: u8 = 0,

    pub fn external(self: *const ActionOutcome) []const ExternalStep {
        assert(self.external_count <= external_step_count_max);
        return self.external_steps[0..self.external_count];
    }

    /// Records a step for the app, or rejects it once the list is full.
    pub fn addExternal(self: *ActionOutcome, step: ExternalStep) void {
        assert(step.name.len > 0);
        assert(self.external_count <= external_step_count_max);
        if (self.external_count == external_step_count_max) return countRejected(self);
        self.external_steps[self.external_count] = step;
        self.external_count += 1;
    }
};

/// Whether a model-supplied `@Set` or `@Reset` target can name an override: a `$` and at
/// least one more byte, within the override's name storage. Anything else is rejected.
fn isStateName(name: []const u8) bool {
    if (name.len < 2) return false;
    if (name.len > override_name_bytes_max) return false;
    return name[0] == '$';
}

fn countRejected(outcome: *ActionOutcome) void {
    assert(outcome.rejected < std.math.maxInt(u32));
    outcome.rejected += 1;
    assert(outcome.rejected > 0);
}

pub const Result = struct {
    /// A component, or null when there is no root or a limit stopped the run.
    root: Value,
    limit: ?Limit,
    /// A limit that degraded one value, such as an oversized `@Sort`, while the root
    /// still rendered.
    degraded: ?Limit,
    steps: u32,
};

const Step = enum(u8) {
    enter,
    statement,
    statement_exit,
    unary,
    binary,
    logic,
    ternary,
    member,
    index,
    array,
    object,
    component,
    action_list,
    action_step,
    function,
    action_arg,
    binding_arg,
    each_start,
    each_next,
};

const Task = struct { step: Step, node: u32 };

const Mark = enum(u8) { unvisited, active, done };

/// Built-in actions evaluate to steps (section 6).
const builtin_actions = [_][]const u8{ "Set", "Reset", "Run", "ToAssistant", "OpenUrl" };

const Builtin = enum(u8) {
    count,
    first,
    last,
    sum,
    avg,
    min,
    max,
    filter,
    sort,
    round,
    abs,
    floor,
    ceil,
};

/// Built-in functions (section 3.4). `@Each` (section 3.5) is not here: its template is
/// evaluated once per element, so the evaluator runs it as its own steps.
const builtin_functions = [_]struct { name: []const u8, builtin: Builtin }{
    .{ .name = "Count", .builtin = .count }, .{ .name = "First", .builtin = .first },
    .{ .name = "Last", .builtin = .last },   .{ .name = "Sum", .builtin = .sum },
    .{ .name = "Avg", .builtin = .avg },     .{ .name = "Min", .builtin = .min },
    .{ .name = "Max", .builtin = .max },     .{ .name = "Filter", .builtin = .filter },
    .{ .name = "Sort", .builtin = .sort },   .{ .name = "Round", .builtin = .round },
    .{ .name = "Abs", .builtin = .abs },     .{ .name = "Floor", .builtin = .floor },
    .{ .name = "Ceil", .builtin = .ceil },
};

fn findBuiltin(name: []const u8) ?Builtin {
    assert(name.len > 0);
    assert(builtin_functions.len > 0);
    for (builtin_functions) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.builtin;
    }
    return null;
}

fn isAction(name: []const u8, actions: []const catalog.FunctionSignature) bool {
    assert(name.len > 0);
    assert(actions.len <= std.math.maxInt(u16));
    for (builtin_actions) |action| if (std.mem.eql(u8, action, name)) return true;
    for (actions) |action| if (std.mem.eql(u8, action.name, name)) return true;
    return false;
}

fn findFunction(name: []const u8, functions: []const Function) ?Function {
    assert(name.len > 0);
    assert(functions.len <= std.math.maxInt(u16));
    for (functions) |function| {
        if (std.mem.eql(u8, function.signature.name, name)) return function;
    }
    return null;
}

pub fn Evaluator(comptime limits: Limits, comptime P: type) type {
    comptime validate(limits);
    const statement_max = P.statement_count_max;
    return struct {
        values: [limits.value_count_max]Value,
        bytes: [limits.string_bytes_max]u8,
        work: [limits.work_count_max]Task,
        stack: [limits.stack_count_max]Value,
        memo: [statement_max]Value,
        marks: [statement_max]Mark,
        state_names: [limits.state_count_max][]const u8,
        state_values: [limits.state_count_max]Value,
        /// Open `@Each` loops, innermost last.
        loops: [limits.loop_depth_max]Loop,
        loop_count: u32,
        /// Values the user set with `@Set`, kept across runs and applied over the
        /// defaults (section 5.1). Storage is inline, so no run can invalidate it.
        overrides: [limits.state_count_max]Override,
        override_count: u32,
        store: Store,
        program: ?*const P,
        options: Options,
        work_count: u32,
        stack_count: u32,
        step_count: u32,
        state_count: u32,

        const Self = @This();
        /// One open `@Each`: its list, the next element to bind, and the bound element.
        const Loop = struct {
            call: u32,
            name: []const u8,
            list: Value,
            position: u32,
            element: Value,
        };

        /// Large: create it on the heap during initialization and initialize it here.
        pub noinline fn initInPlace(self: *Self) void {
            self.store = .{ .values = &self.values, .bytes = &self.bytes };
            self.loop_count = 0;
            self.program = null;
            self.options = .{ .specs = &.{}, .functions = &.{}, .actions = &.{} };
            self.work_count = 0;
            self.stack_count = 0;
            self.step_count = 0;
            self.state_count = 0;
            self.override_count = 0;
            assert(self.store.values.len == limits.value_count_max);
            assert(self.store.bytes.len == limits.string_bytes_max);
        }

        /// Evaluates `root` and the state defaults. Values stay valid until the next run.
        pub fn run(self: *Self, program: *const P, options: Options) Result {
            assert(options.specs.len > 0);
            assert(program.statement_count <= statement_max);
            assert(options.functions.len <= function_count_max);
            assert(options.actions.len <= function_count_max);
            self.reset(program, options);
            self.declareState();
            // A value cached while defaults were still being declared may have read a `$`
            // name declared later as null; the root pass starts with an empty cache.
            @memset(self.marks[0..program.statement_count], .unvisited);
            @memset(self.memo[0..program.statement_count], null_value);
            var root = null_value;
            if (program.entry) |entry| {
                if (self.store.limit == null) {
                    const value = self.evaluate(.{ .step = .statement, .node = entry });
                    if (value.tag == .component) root = value;
                }
            }
            if (self.store.limit != null) root = null_value;
            assert(root.tag == .component or root.tag == .null_value);
            return .{
                .root = root,
                .limit = self.store.limit,
                .degraded = self.store.degraded,
                .steps = self.step_count,
            };
        }

        pub fn stateNames(self: *const Self) []const []const u8 {
            assert(self.state_count <= limits.state_count_max);
            assert(self.work_count == 0);
            return self.state_names[0..self.state_count];
        }

        pub fn stateValues(self: *const Self) []const Value {
            assert(self.state_count <= limits.state_count_max);
            assert(self.stack_count == 0);
            return self.state_values[0..self.state_count];
        }

        fn reset(self: *Self, program: *const P, options: Options) void {
            assert(self.work_count == 0);
            assert(self.stack_count == 0);
            self.store.reset();
            self.program = program;
            self.options = options;
            self.step_count = 0;
            self.state_count = 0;
            self.loop_count = 0;
            @memset(self.marks[0..program.statement_count], .unvisited);
            @memset(self.memo[0..program.statement_count], null_value);
        }

        fn prog(self: *const Self) *const P {
            assert(self.program != null);
            assert(self.options.specs.len > 0);
            return self.program.?;
        }

        /// The live state declarations, in order, each from its evaluated default.
        fn declareState(self: *Self) void {
            const program = self.prog();
            assert(self.state_count == 0);
            for (program.statementSlice(), 0..) |statement, index| {
                if (statement.kind != .state) continue;
                if (!program.isLive(@intCast(index))) continue;
                const value = self.evaluate(.{ .step = .enter, .node = statement.value });
                if (self.store.limit != null) return;
                self.writeState(program.nameOf(@intCast(index)), value);
            }
            self.declareMentioned();
            self.applyOverrides();
            assert(self.state_count <= limits.state_count_max);
        }

        const Override = struct {
            name: [override_name_bytes_max]u8,
            name_len: u8,
            /// A scalar; a string's bytes are `text[0..value.b]`.
            value: Value,
            text: [limits.override_text_bytes_max]u8,

            fn nameSlice(self: *const Override) []const u8 {
                assert(self.name_len > 1);
                assert(self.name[0] == '$');
                return self.name[0..self.name_len];
            }
        };

        fn applyOverrides(self: *Self) void {
            assert(self.override_count <= limits.state_count_max);
            assert(self.work_count == 0);
            for (self.overrides[0..self.override_count]) |*override| {
                if (self.store.limit != null) return;
                var value = override.value;
                if (value.tag == .string) value = self.store.copyString(override.text[0..value.b]);
                self.writeState(override.nameSlice(), value);
            }
        }

        fn findOverride(self: *const Self, name: []const u8) ?u32 {
            assert(name.len > 0);
            assert(self.override_count <= limits.state_count_max);
            for (self.overrides[0..self.override_count], 0..) |*override, index| {
                if (std.mem.eql(u8, override.nameSlice(), name)) return @intCast(index);
            }
            return null;
        }

        /// Forgets every user-set value, as a fresh conversation would.
        pub fn clearOverrides(self: *Self) void {
            assert(self.override_count <= limits.state_count_max);
            @memset(std.mem.sliceAsBytes(self.overrides[0..self.override_count]), 0);
            self.override_count = 0;
        }

        /// Runs a button's evaluated action: `@Set` and `@Reset` change the overrides,
        /// which the next `run` applies, and every other step (`@ToAssistant`,
        /// `@OpenUrl`, `@Run`, or a custom action) is returned in order for the app.
        /// `action` must come from the latest run; the store is valid until the next.
        pub fn runAction(self: *Self, action: Value) ActionOutcome {
            assert(self.work_count == 0);
            assert(self.override_count <= limits.state_count_max);
            var outcome: ActionOutcome = .{};
            const lists: []const Value = switch (action.tag) {
                .action => (&action)[0..1],
                .array => self.store.span(action),
                else => &.{},
            };
            // An array may name one action many times, so the outcome is bounded by the
            // steps visited, not by the store: each step counts at most once per target.
            var visited_count: u64 = 0;
            for (lists) |list| {
                if (list.tag != .action) continue;
                const steps = self.store.span(list);
                var pair: u32 = 0;
                while (pair < list.b) : (pair += 1) {
                    const args = steps[pair * 2 + 1];
                    visited_count += if (args.tag == .array) @max(1, args.b) else 1;
                    self.runStep(steps[pair * 2], args, &outcome);
                }
            }
            assert(outcome.applied + outcome.rejected + outcome.external_count <= visited_count);
            return outcome;
        }

        fn runStep(self: *Self, name: Value, args: Value, outcome: *ActionOutcome) void {
            assert(name.tag == .string or name.tag == .dropped);
            assert(args.tag == .array or args.tag == .dropped);
            if (name.tag != .string or args.tag != .array) return;
            const step = self.store.text(name);
            const values = self.store.span(args);
            if (std.mem.eql(u8, step, "Set")) {
                if (values.len < 2) return countRejected(outcome);
                return self.setOverride(values[0], values[1], outcome);
            }
            if (std.mem.eql(u8, step, "Reset")) {
                for (values) |target| self.resetOverride(target, outcome);
                return;
            }
            outcome.addExternal(.{ .name = step, .args = values });
        }

        /// Keeps a scalar for a `$` name. Lists and objects are not kept: their values
        /// would need storage proportional to their size, so the step is rejected.
        fn setOverride(self: *Self, target: Value, value: Value, outcome: *ActionOutcome) void {
            assert(self.override_count <= limits.state_count_max);
            if (target.tag != .string) return countRejected(outcome);
            const name = self.store.text(target);
            if (!isStateName(name)) return countRejected(outcome);
            const scalar = switch (value.tag) {
                .null_value, .dropped, .boolean, .number, .string => true,
                else => false,
            };
            if (!scalar) return countRejected(outcome);
            if (value.tag == .string and value.b > limits.override_text_bytes_max) {
                return countRejected(outcome);
            }
            const index = self.findOverride(name) orelse blk: {
                if (self.override_count == limits.state_count_max) {
                    return countRejected(outcome);
                }
                self.override_count += 1;
                break :blk self.override_count - 1;
            };
            const override = &self.overrides[index];
            @memset(&override.name, 0);
            @memset(&override.text, 0);
            @memcpy(override.name[0..name.len], name);
            override.name_len = @intCast(name.len);
            override.value = if (value.tag == .dropped) null_value else value;
            if (value.tag == .string) {
                @memcpy(override.text[0..value.b], self.store.text(value));
                override.value.a = 0;
            }
            outcome.applied += 1;
            assert(self.override_count <= limits.state_count_max);
        }

        fn resetOverride(self: *Self, target: Value, outcome: *ActionOutcome) void {
            assert(self.override_count <= limits.state_count_max);
            if (target.tag != .string) return countRejected(outcome);
            if (!isStateName(self.store.text(target))) return countRejected(outcome);
            const index = self.findOverride(self.store.text(target)) orelse return;
            // Swap-remove; order does not matter, each name appears once.
            self.override_count -= 1;
            self.overrides[index] = self.overrides[self.override_count];
            @memset(std.mem.asBytes(&self.overrides[self.override_count]), 0);
            outcome.applied += 1;
            assert(self.findOverride(self.store.text(target)) == null);
        }

        /// Every `$` name the program mentions is declared, null when it has no default,
        /// whether or not evaluation reaches it, as a batch parse does (section 5.1).
        fn declareMentioned(self: *Self) void {
            const program = self.prog();
            assert(program.pool.node_count <= program.nodes.len);
            assert(self.work_count == 0);
            assert(self.stack_count == 0);
            for (program.nodes[0..program.pool.node_count]) |node| {
                if (self.store.limit != null) return;
                if (node.kind != .state) continue;
                _ = self.readState(program.tokenText(node.a));
            }
        }

        fn findState(self: *const Self, name: []const u8) ?u32 {
            assert(name.len > 1);
            assert(name[0] == '$');
            for (self.state_names[0..self.state_count], 0..) |known, index| {
                if (std.mem.eql(u8, known, name)) return @intCast(index);
            }
            return null;
        }

        fn writeState(self: *Self, name: []const u8, value: Value) void {
            assert(name.len > 1);
            if (self.findState(name)) |index| {
                self.state_values[index] = value;
                return;
            }
            if (self.state_count == limits.state_count_max) {
                _ = self.store.fail(.state);
                return;
            }
            self.state_names[self.state_count] = name;
            self.state_values[self.state_count] = value;
            self.state_count += 1;
            assert(self.state_count <= limits.state_count_max);
        }

        /// Reading an undeclared `$` name declares it as null (section 5.1).
        fn readState(self: *Self, name: []const u8) Value {
            assert(name.len > 1);
            assert(name[0] == '$');
            if (self.findState(name)) |index| return self.state_values[index];
            self.writeState(name, null_value);
            return null_value;
        }

        /// Runs the walk from one task to its single value. The loop bound is the run's
        /// step budget; every task does O(1) work besides building one container.
        fn evaluate(self: *Self, first: Task) Value {
            assert(self.work_count == 0);
            assert(self.stack_count == 0);
            self.push(first);
            while (self.work_count > 0) {
                if (self.store.limit != null) break;
                if (self.step_count == limits.step_count_max) {
                    _ = self.store.fail(.steps);
                    break;
                }
                self.step_count += 1;
                self.work_count -= 1;
                self.runTask(self.work[self.work_count]);
            }
            if (self.store.limit != null) {
                self.work_count = 0;
                self.stack_count = 0;
                self.loop_count = 0;
                return dropped;
            }
            // Every loop closes before the walk that opened it ends.
            assert(self.loop_count == 0);
            assert(self.stack_count == 1);
            self.stack_count = 0;
            return self.stack[0];
        }

        fn push(self: *Self, task: Task) void {
            assert(self.work_count <= limits.work_count_max);
            if (self.work_count == limits.work_count_max) {
                _ = self.store.fail(.work);
                return;
            }
            self.work[self.work_count] = task;
            self.work_count += 1;
            assert(self.work_count <= limits.work_count_max);
        }

        fn pushValue(self: *Self, value: Value) void {
            assert(self.stack_count <= limits.stack_count_max);
            if (self.stack_count == limits.stack_count_max) {
                _ = self.store.fail(.stack);
                return;
            }
            self.stack[self.stack_count] = value;
            self.stack_count += 1;
            assert(self.stack_count <= limits.stack_count_max);
        }

        fn pop(self: *Self) Value {
            assert(self.stack_count > 0);
            assert(self.stack_count <= limits.stack_count_max);
            self.stack_count -= 1;
            return self.stack[self.stack_count];
        }

        /// The top `count` operands, in push order. Valid until the next push.
        fn popMany(self: *Self, count: usize) []const Value {
            assert(count <= self.stack_count);
            assert(self.stack_count <= limits.stack_count_max);
            const start = self.stack_count - @as(u32, @intCast(count));
            self.stack_count = start;
            return self.stack[start..][0..count];
        }

        fn pushChildren(self: *Self, children: []const u32, step: Step) void {
            assert(children.len <= self.prog().pool.node_count);
            assert(step == .enter or step == .action_arg);
            var index = children.len;
            while (index > 0) {
                index -= 1;
                self.push(.{ .step = step, .node = children[index] });
            }
        }

        fn runTask(self: *Self, task: Task) void {
            assert(task.node < self.prog().pool.node_count or task.step == .statement or
                task.step == .statement_exit);
            assert(self.store.limit == null);
            switch (task.step) {
                .enter => self.enter(task.node),
                .statement => self.enterStatement(task.node),
                .statement_exit => self.exitStatement(task.node),
                .unary => self.exitUnary(task.node),
                .binary => self.exitBinary(task.node),
                .logic => self.exitLogic(task.node),
                .ternary => self.exitTernary(task.node),
                .member => self.exitMember(task.node),
                .index => self.exitIndex(),
                .array => self.exitArray(task.node),
                .object => self.exitObject(task.node),
                .component => self.exitComponent(task.node),
                .action_list => self.exitActionList(),
                .action_step => self.exitActionStep(task.node),
                .function => self.exitFunction(task.node),
                .action_arg => self.enterActionArg(task.node),
                .binding_arg => self.enterBindingArg(task.node),
                .each_start => self.startEach(task.node),
                .each_next => self.nextEach(task.node),
            }
        }

        fn enter(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.pool.node_count);
            assert(self.store.limit == null);
            const node = program.nodes[index];
            switch (node.kind) {
                .string => self.pushValue(self.stringToken(node.a)),
                .number => {
                    // `1e999` decodes to infinity; values are always finite (3.1).
                    const number = finite(literals.decodeNumber(program.tokenText(node.a)));
                    self.pushValue(numberValue(number));
                },
                .true_value => self.pushValue(booleanValue(true)),
                .false_value => self.pushValue(booleanValue(false)),
                .null_value => self.pushValue(null_value),
                .reference => if (program.scoped.isSet(index)) {
                    self.pushValue(self.loopElement(program.tokenText(node.a)));
                } else {
                    self.enterReference(node.a);
                },
                .state => self.pushValue(self.readState(program.tokenText(node.a))),
                // Keys belong to their object, which reads them itself; a stray key from
                // malformed input is null rather than a crash.
                .key => self.pushValue(dropped),
                .unary => self.enterThen(.unary, index, &.{node.a}),
                .binary => if (node.op == .and_and or node.op == .or_or) {
                    self.enterThen(.logic, index, &.{node.a});
                } else {
                    self.enterThen(.binary, index, &.{ node.a, node.b });
                },
                .ternary => self.enterThen(.ternary, index, &.{node.a}),
                .member => self.enterThen(.member, index, &.{node.a}),
                .index => self.enterThen(.index, index, &.{ node.a, node.b }),
                .array => self.enterThen(.array, index, program.pool.children(node)),
                .object => self.enterObject(index),
                .call => self.enterCall(index),
            }
        }

        /// Schedules `exit` after the operands, which run first and in order.
        fn enterThen(self: *Self, exit: Step, index: u32, operands: []const u32) void {
            assert(exit != .enter);
            assert(index < self.prog().pool.node_count);
            self.push(.{ .step = exit, .node = index });
            self.pushChildren(operands, .enter);
        }

        fn stringToken(self: *Self, token_index: u32) Value {
            const program = self.prog();
            assert(token_index < program.token_count);
            const token = program.tokens[token_index];
            assert(token.kind == .string);
            return self.store.decodeString(program.tokenText(token_index), token.unterminated);
        }

        fn isUnresolved(self: *const Self, token: u32) bool {
            const program = self.prog();
            assert(token < program.token_count);
            assert(self.store.limit == null);
            for (program.unresolvedSlice()) |unresolved| if (unresolved == token) return true;
            return false;
        }

        fn enterReference(self: *Self, token: u32) void {
            const program = self.prog();
            assert(token < program.token_count);
            assert(program.tokens[token].kind == .identifier);
            if (self.isUnresolved(token)) return self.pushValue(dropped);
            const target = program.lookup(program.tokenText(token)) orelse {
                return self.pushValue(dropped);
            };
            self.enterStatement(target);
        }

        /// A query reads its defaults and a mutation its idle result at stream end
        /// (Appendix B). A statement on the current path closes a cycle: dropped.
        fn enterStatement(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.statement_count);
            switch (self.marks[index]) {
                .done => return self.pushValue(self.memo[index]),
                .active => return self.pushValue(dropped),
                .unvisited => {},
            }
            const statement = program.statement_table[index];
            if (statement.kind == .mutation) {
                self.memo[index] = self.mutationIdle();
                self.marks[index] = .done;
                return self.pushValue(self.memo[index]);
            }
            self.marks[index] = .active;
            self.push(.{ .step = .statement_exit, .node = index });
            if (statement.kind != .query) {
                return self.push(.{ .step = .enter, .node = statement.value });
            }
            const call = program.nodes[statement.value];
            assert(call.kind == .call);
            const args = program.pool.children(call);
            if (args.len >= 3) {
                self.push(.{ .step = .enter, .node = args[2] });
            } else {
                self.pushValue(null_value);
            }
        }

        fn exitStatement(self: *Self, index: u32) void {
            assert(index < self.prog().statement_count);
            assert(self.marks[index] == .active);
            assert(self.stack_count > 0);
            self.memo[index] = self.stack[self.stack_count - 1];
            self.marks[index] = .done;
        }

        fn mutationIdle(self: *Self) Value {
            assert(self.store.limit == null);
            const start = self.store.reserveValues(6) orelse return dropped;
            const pairs = self.store.values[start..][0..6];
            pairs[0] = self.store.copyString("status");
            pairs[1] = self.store.copyString("idle");
            pairs[2] = self.store.copyString("data");
            pairs[3] = null_value;
            pairs[4] = self.store.copyString("error");
            pairs[5] = null_value;
            assert(self.store.value_count >= start + 6);
            return .{ .tag = .object, .a = start, .b = 3 };
        }

        /// Only values are operands; keys are read from the node at exit.
        fn enterObject(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.pool.node_count);
            const children = program.pool.children(program.nodes[index]);
            assert(program.nodes[index].kind == .object);
            assert(children.len <= program.pool.node_count);
            const pair_count = @divFloor(children.len, 2);
            self.push(.{ .step = .object, .node = index });
            var pair = pair_count;
            while (pair > 0) {
                pair -= 1;
                self.push(.{ .step = .enter, .node = children[pair * 2 + 1] });
            }
        }

        fn enterCall(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.pool.node_count);
            const node = program.nodes[index];
            assert(node.kind == .call);
            assert(node.c < program.token_count);
            const head = program.tokenText(node.c);
            const args = program.pool.children(node);
            if (program.tokens[node.c].kind == .function_name) {
                return self.enterFunctionCall(index, head, args);
            }
            if (std.mem.eql(u8, head, "Action")) {
                self.push(.{ .step = .action_list, .node = index });
                if (args.len > 0) self.push(.{ .step = .enter, .node = args[0] });
                if (args.len == 0) self.pushValue(null_value);
                return;
            }
            // Inline in an expression these are null with no error (section 2.1).
            const reserved = std.mem.eql(u8, head, "Query") or std.mem.eql(u8, head, "Mutation");
            if (reserved) return self.pushValue(dropped);
            if (catalog.find(self.options.specs, head) == null) return self.pushValue(dropped);
            self.enterComponent(index);
        }

        fn enterFunctionCall(self: *Self, index: u32, head: []const u8, args: []const u32) void {
            assert(head.len > 0);
            assert(index < self.prog().pool.node_count);
            if (isAction(head, self.options.actions)) {
                self.push(.{ .step = .action_step, .node = index });
                return self.pushChildren(args, .action_arg);
            }
            if (std.mem.eql(u8, head, "Each")) return self.enterEach(index, args);
            const known = findBuiltin(head) != null or
                findFunction(head, self.options.functions) != null;
            if (!known) return self.pushValue(dropped);
            self.enterThen(.function, index, args);
        }

        /// An action's `$` arguments name the state they change, and a query or mutation
        /// reference names its statement; the step carries the name (section 6.1).
        fn enterActionArg(self: *Self, index: u32) void {
            const program = self.prog();
            const node = program.nodes[index];
            assert(index < program.pool.node_count);
            assert(self.store.limit == null);
            if (node.kind == .state) {
                // Naming a `$` variable declares it, as reading it does (section 5.1).
                _ = self.readState(program.tokenText(node.a));
                return self.pushValue(self.store.copyString(program.tokenText(node.a)));
            }
            // A loop variable shadows a query or mutation of its name (section 3.5).
            if (node.kind == .reference and !program.scoped.isSet(index)) {
                const name = program.tokenText(node.a);
                if (program.lookup(name)) |target| {
                    const kind = program.statement_table[target].kind;
                    if (kind == .query or kind == .mutation) {
                        return self.pushValue(self.store.copyString(name));
                    }
                }
            }
            self.enter(index);
        }

        /// `@Each(array, name, template)`: the array first, then the template once per
        /// element. Missing arguments, a name that is not a bare name or string, or a
        /// non-array give `[]` (section 3.5), as upstream does.
        fn enterEach(self: *Self, index: u32, args: []const u32) void {
            assert(index < self.prog().pool.node_count);
            assert(args.len <= self.prog().pool.node_count);
            if (self.prog().loopName(index) == null) {
                return self.pushValue(self.store.makeArray(&.{}));
            }
            assert(args.len >= 3);
            self.push(.{ .step = .each_start, .node = index });
            self.push(.{ .step = .enter, .node = args[0] });
        }

        /// The array is on the stack: open the loop and bind its first element.
        fn startEach(self: *Self, index: u32) void {
            const list = self.pop();
            if (list.tag != .array) return self.pushValue(self.store.makeArray(&.{}));
            assert(self.loop_count <= limits.loop_depth_max);
            if (self.loop_count == limits.loop_depth_max) {
                _ = self.store.fail(.loops);
                return;
            }
            self.loops[self.loop_count] = .{
                .call = index,
                .name = self.prog().loopName(index).?,
                .list = list,
                .position = 0,
                .element = null_value,
            };
            self.loop_count += 1;
            assert(self.loop_count <= limits.loop_depth_max);
            self.nextEach(index);
        }

        /// Each template result stays on the stack; after the last, they become the array.
        /// The element is bound before its template runs, so an action in the template
        /// captures its own element (section 3.5).
        fn nextEach(self: *Self, index: u32) void {
            assert(self.loop_count > 0);
            const loop = &self.loops[self.loop_count - 1];
            assert(loop.call == index);
            assert(loop.position <= loop.list.b);
            if (loop.position < loop.list.b) {
                loop.element = self.store.span(loop.list)[loop.position];
                loop.position += 1;
                const args = self.prog().pool.children(self.prog().nodes[index]);
                self.push(.{ .step = .each_next, .node = index });
                self.push(.{ .step = .enter, .node = args[2] });
                return;
            }
            const results = self.popMany(loop.list.b);
            self.loop_count -= 1;
            self.pushValue(self.store.makeArray(results));
        }

        /// The innermost open loop's element for `name`, so an inner loop of the same name
        /// shadows the outer one. Program marks a name scoped only inside its template.
        fn loopElement(self: *const Self, name: []const u8) Value {
            assert(name.len > 0);
            assert(self.loop_count <= limits.loop_depth_max);
            var depth = self.loop_count;
            while (depth > 0) {
                depth -= 1;
                const loop = self.loops[depth];
                if (std.mem.eql(u8, loop.name, name)) return loop.element;
            }
            // A template runs only inside its open loop, so the name is always found.
            unreachable;
        }

        fn enterBindingArg(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.pool.node_count);
            const node = program.nodes[index];
            assert(node.kind == .state);
            const name = program.tokenText(node.a);
            _ = self.readState(name);
            var value = self.store.copyString(name);
            if (value.tag == .string) value.tag = .binding;
            self.pushValue(value);
        }

        /// Validation is pure, so enter and exit each run it rather than store it.
        fn validated(self: *const Self, index: u32) catalog.Validated {
            const program = self.prog();
            assert(program.nodes[index].kind == .call);
            var items: [catalog.prop_count_max + 2]catalog.Issue = undefined;
            var issues: catalog.Issues = .{ .items = &items };
            const source: catalog.Source = .{
                .text = program.text,
                .tokens = program.tokens[0..program.token_count],
                .pool = &program.pool,
                .partial = program.incomplete,
            };
            const result = catalog.validateCall(self.options.specs, source, index, 0, &issues);
            assert(issues.count <= items.len);
            return result;
        }

        fn enterComponent(self: *Self, index: u32) void {
            const result = self.validated(index);
            const component = result.component orelse return self.pushValue(dropped);
            assert(component < self.options.specs.len);
            const props = self.options.specs[component].props;
            assert(props.len <= catalog.prop_count_max);
            self.push(.{ .step = .component, .node = index });
            var prop = props.len;
            while (prop > 0) {
                prop -= 1;
                const arg = result.args[prop] orelse continue;
                const bound = props[prop].type == .binding and
                    self.prog().nodes[arg].kind == .state;
                self.push(.{ .step = if (bound) .binding_arg else .enter, .node = arg });
            }
        }

        fn exitUnary(self: *Self, index: u32) void {
            const node = self.prog().nodes[index];
            assert(node.kind == .unary);
            assert(node.op == .not or node.op == .negate);
            const operand = self.pop();
            if (node.op == .not) {
                self.pushValue(booleanValue(!truthy(operand)));
            } else {
                self.pushValue(numberValue(-toNumber(&self.store, operand)));
            }
        }

        fn exitBinary(self: *Self, index: u32) void {
            const node = self.prog().nodes[index];
            assert(node.kind == .binary);
            assert(node.op != .and_and and node.op != .or_or);
            const right = self.pop();
            const left = self.pop();
            self.pushValue(binary(&self.store, node.op, left, right));
        }

        /// `&&` and `||` return the deciding operand and skip the other (section 3.2).
        fn exitLogic(self: *Self, index: u32) void {
            const node = self.prog().nodes[index];
            assert(node.kind == .binary);
            assert(self.stack_count > 0);
            const left = self.stack[self.stack_count - 1];
            const decided = if (node.op == .or_or) truthy(left) else !truthy(left);
            if (decided) return;
            _ = self.pop();
            self.push(.{ .step = .enter, .node = node.b });
        }

        fn exitTernary(self: *Self, index: u32) void {
            const node = self.prog().nodes[index];
            assert(node.kind == .ternary);
            const condition = self.pop();
            self.push(.{ .step = .enter, .node = if (truthy(condition)) node.b else node.c });
            assert(self.work_count > 0 or self.store.limit != null);
        }

        fn exitMember(self: *Self, index: u32) void {
            const program = self.prog();
            const node = program.nodes[index];
            assert(node.kind == .member);
            assert(self.stack_count > 0);
            const object = self.pop();
            self.pushValue(member(&self.store, object, program.tokenText(node.b)));
        }

        fn exitIndex(self: *Self) void {
            assert(self.stack_count >= 2);
            assert(self.store.limit == null);
            const key = self.pop();
            const object = self.pop();
            self.pushValue(indexValue(&self.store, object, key));
        }

        fn exitArray(self: *Self, index: u32) void {
            const program = self.prog();
            assert(index < program.pool.node_count);
            const node = program.nodes[index];
            assert(node.kind == .array);
            const elements = self.popMany(program.pool.children(node).len);
            self.pushValue(self.store.makeArray(elements));
        }

        /// Later duplicate keys replace earlier ones, as in a JS object literal.
        fn exitObject(self: *Self, index: u32) void {
            const program = self.prog();
            assert(program.nodes[index].kind == .object);
            const children = program.pool.children(program.nodes[index]);
            const pair_count: u32 = @intCast(@divFloor(children.len, 2));
            const values = self.popMany(pair_count);
            const start = self.store.reserveValues(pair_count * 2) orelse {
                return self.pushValue(dropped);
            };
            var used: u32 = 0;
            for (values, 0..) |value, pair| {
                const key = self.objectKey(children[pair * 2]) orelse continue;
                if (key.tag != .string) return self.pushValue(dropped);
                const slot = findKey(&self.store, start, used, self.store.text(key));
                const target = slot orelse used;
                self.store.values[start + target * 2] = key;
                self.store.values[start + target * 2 + 1] = value;
                if (slot == null) used += 1;
            }
            assert(used <= pair_count);
            self.store.shrinkValues(start, used * 2);
            self.pushValue(.{ .tag = .object, .a = start, .b = used });
        }

        /// A key's text: a name, a decoded string, a number's digits, or a `$` name
        /// without its `$` (section 1.4). Null for a key the parser could not read.
        fn objectKey(self: *Self, index: u32) ?Value {
            const program = self.prog();
            assert(index < program.pool.node_count);
            const node = program.nodes[index];
            // Damaged input can leave a value in a key slot; it is unreadable, like an
            // unknown key, so the pair is skipped rather than trusted.
            if (node.kind != .key) return null;
            if (node.a == expression.key_unknown) return null;
            const token = program.tokens[node.a];
            const raw = program.tokenText(node.a);
            return switch (token.kind) {
                .string => self.stringToken(node.a),
                .state_name => self.store.copyString(raw[1..]),
                else => self.store.copyString(raw),
            };
        }

        fn exitComponent(self: *Self, index: u32) void {
            const result = self.validated(index);
            const component = result.component.?;
            assert(component < self.options.specs.len);
            const props = self.options.specs[component].props;
            assert(props.len <= catalog.prop_count_max);
            var present: u32 = 0;
            for (result.args[0..props.len]) |arg| present += @intFromBool(arg != null);
            const args = self.popMany(present);
            const start = self.store.reserveValues(@intCast(props.len)) orelse {
                return self.pushValue(dropped);
            };
            var next: u32 = 0;
            var keep = true;
            for (props, 0..) |prop, slot| {
                var value = null_value;
                if (result.args[slot] != null) {
                    value = self.propValue(prop, args[next]);
                    next += 1;
                }
                self.store.values[start + slot] = value;
                // A required prop without a valid value drops the component (8.4).
                // While partial, more text may still fill it, so the component stays.
                if (prop.required and isNull(value) and !self.prog().incomplete) keep = false;
            }
            assert(next == present);
            if (!keep) return self.pushValue(dropped);
            const count: u32 = @intCast(props.len);
            self.pushValue(.{ .tag = .component, .component = component, .a = start, .b = count });
        }

        /// A value of the wrong type is left out, like a literal of the wrong type.
        fn propValue(self: *Self, prop: catalog.PropSpec, value: Value) Value {
            assert(prop.name.len > 0);
            assert(self.store.limit == null);
            if (isNull(value)) return null_value;
            if (prop.type == .children) return self.childrenValue(value);
            return if (fits(&self.store, prop, value)) value else null_value;
        }

        /// A children list keeps components and plain nulls, and leaves out data and
        /// dropped values (section 8.4).
        fn childrenValue(self: *Self, value: Value) Value {
            assert(!isNull(value));
            if (value.tag != .array) return null_value;
            const elements = self.store.span(value);
            const start = self.store.reserveValues(value.b) orelse return dropped;
            var used: u32 = 0;
            for (elements) |element| {
                if (element.tag != .component and element.tag != .null_value) continue;
                self.store.values[start + used] = element;
                used += 1;
            }
            assert(used <= value.b);
            self.store.shrinkValues(start, used);
            return .{ .tag = .array, .a = start, .b = used };
        }

        /// `Action([...])` joins the steps of its actions; other elements are skipped.
        fn exitActionList(self: *Self) void {
            assert(self.stack_count > 0);
            const list = self.pop();
            var step_count: u32 = 0;
            const elements: []const Value = switch (list.tag) {
                .array => self.store.span(list),
                .action => (&list)[0..1],
                else => &.{},
            };
            for (elements) |element| {
                if (element.tag == .action) step_count += element.b;
            }
            const start = self.store.reserveValues(step_count * 2) orelse {
                return self.pushValue(dropped);
            };
            var next = start;
            for (elements) |element| {
                if (element.tag != .action) continue;
                const steps = self.store.span(element);
                @memcpy(self.store.values[next..][0..steps.len], steps);
                next += @intCast(steps.len);
            }
            assert(next == start + step_count * 2);
            self.pushValue(.{ .tag = .action, .a = start, .b = step_count });
        }

        fn exitActionStep(self: *Self, index: u32) void {
            const program = self.prog();
            const node = program.nodes[index];
            assert(node.kind == .call);
            const args = self.store.makeArray(self.popMany(program.pool.children(node).len));
            const name = self.store.copyString(program.tokenText(node.c));
            const start = self.store.reserveValues(2) orelse return self.pushValue(dropped);
            self.store.values[start] = name;
            self.store.values[start + 1] = args;
            assert(self.store.values[start].tag == .string or self.store.limit != null);
            self.pushValue(.{ .tag = .action, .a = start, .b = 1 });
        }

        fn exitFunction(self: *Self, index: u32) void {
            const program = self.prog();
            const node = program.nodes[index];
            assert(node.kind == .call);
            const head = program.tokenText(node.c);
            assert(head.len > 0);
            const args = self.popMany(program.pool.children(node).len);
            const result = if (findBuiltin(head)) |builtin|
                callBuiltin(&self.store, builtin, args, limits.sort_count_max)
            else
                callCustom(&self.store, findFunction(head, self.options.functions).?, args);
            self.pushValue(result);
        }
    };
}

/// JS truthiness (section 3.1).
pub fn truthy(value: Value) bool {
    // Booleans are built only by `booleanValue`, so `a` is exactly 0 or 1.
    if (value.tag == .boolean) assert(value.a <= 1);
    return switch (value.tag) {
        .null_value, .dropped => false,
        .boolean => value.a != 0,
        .number => value.number != 0 and !std.math.isNan(value.number),
        .string => value.b > 0,
        else => true,
    };
}

/// `toNumber` (section 3.1): text that is not a number, and any non-finite result, is 0,
/// because JSON has no NaN or infinity.
pub fn toNumber(store: *const Store, value: Value) f64 {
    const number: f64 = switch (value.tag) {
        .null_value, .dropped => 0,
        .boolean => @floatFromInt(value.a),
        .number => value.number,
        .string => parseNumber(store.text(value)) orelse 0,
        else => 0,
    };
    const result = finite(number);
    assert(!std.math.isNan(result));
    assert(!std.math.isInf(result));
    return result;
}

fn finite(number: f64) f64 {
    if (std.math.isNan(number)) return 0;
    if (std.math.isInf(number)) return 0;
    assert(!std.math.isNan(number));
    assert(!std.math.isInf(number));
    return number;
}

/// JS `Number(text)` for decimal text: optional sign, digits with an optional fraction,
/// and an optional exponent, after trimming whitespace; empty text is 0. Zig's
/// `parseFloat` also takes `1_0`, `inf`, `nan`, and hex floats, which JS rejects, so the
/// grammar is checked first. `Infinity` and hex integers are not numbers here.
fn parseNumber(text: []const u8) ?f64 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r");
    assert(trimmed.len <= text.len);
    if (trimmed.len == 0) return 0;
    if (!isDecimal(trimmed)) return null;
    const number = std.fmt.parseFloat(f64, trimmed) catch return null;
    assert(!std.math.isNan(number));
    return number;
}

fn isDecimal(text: []const u8) bool {
    assert(text.len > 0);
    var index: usize = 0;
    if (text[0] == '+' or text[0] == '-') index = 1;
    const whole = digitsEnd(text, index);
    var digits = whole - index;
    index = whole;
    if (index < text.len and text[index] == '.') {
        const fraction = digitsEnd(text, index + 1);
        digits += fraction - index - 1;
        index = fraction;
    }
    if (digits == 0) return false;
    if (index < text.len and (text[index] == 'e' or text[index] == 'E')) {
        index += 1;
        if (index < text.len and (text[index] == '+' or text[index] == '-')) index += 1;
        const exponent = digitsEnd(text, index);
        if (exponent == index) return false;
        index = exponent;
    }
    assert(index <= text.len);
    return index == text.len;
}

fn digitsEnd(text: []const u8, start: usize) usize {
    assert(start <= text.len);
    var index = start;
    while (index < text.len and std.ascii.isDigit(text[index])) index += 1;
    assert(index >= start);
    return index;
}

/// The value as text for `+` joining: null is "" (section 3.2).
fn toText(store: *Store, value: Value) Value {
    var buffer: [number_text_bytes_max]u8 = undefined;
    const text: []const u8 = switch (value.tag) {
        .string => return value,
        .null_value, .dropped => "",
        .boolean => if (value.a != 0) "true" else "false",
        .number => formatNumber(value.number, &buffer),
        else => "",
    };
    assert(text.len <= buffer.len);
    const result = store.copyString(text);
    assert(result.tag == .string or result.tag == .dropped);
    return result;
}

/// Bytes `formatNumber` writes at most.
pub const number_text_bytes_max: u32 = 64;

/// A finite number as text, in plain decimal like JS between 1e-6 and 1e21 and in
/// exponent form outside it. Plain decimal of 1e300 is 301 digits, so the switch is what
/// bounds the output: below 1e21 there are at most 21 integer digits and 17 significant
/// fraction digits after at most 6 zeros, and exponent form is at most 24 bytes.
pub fn formatNumber(number: f64, buffer: *[number_text_bytes_max]u8) []const u8 {
    assert(!std.math.isNan(number));
    assert(!std.math.isInf(number));
    const magnitude = @abs(number);
    const plain = magnitude == 0 or (magnitude >= 1e-6 and magnitude < 1e21);
    // Proof for both `catch unreachable`s: the bounds above fit 64 bytes with a sign.
    const text = if (plain)
        std.fmt.bufPrint(buffer, "{d}", .{number}) catch unreachable
    else
        std.fmt.bufPrint(buffer, "{e}", .{number}) catch unreachable;
    assert(text.len > 0);
    return text;
}

fn concat(store: *Store, left: Value, right: Value) Value {
    const a = toText(store, left);
    const b = toText(store, right);
    if (a.tag != .string or b.tag != .string) return dropped;
    const start = store.reserveBytes(a.b + b.b) orelse return dropped;
    // Both parts were in the arena before this reservation, so the copies never overlap
    // their own destination's later bytes.
    assert(store.byte_count == start + a.b + b.b);
    assert(b.a + b.b <= start);
    std.mem.copyForwards(u8, store.bytes[start..][0..a.b], store.text(a));
    std.mem.copyForwards(u8, store.bytes[start + a.b ..][0..b.b], store.text(b));
    return .{ .tag = .string, .a = start, .b = a.b + b.b };
}

/// Loose equality (section 3.2): null equals only null; mixed kinds compare as numbers.
fn looseEqual(store: *const Store, left: Value, right: Value) bool {
    if (isNull(left) or isNull(right)) return isNull(left) and isNull(right);
    assert(!isNull(left));
    assert(!isNull(right));
    if (left.tag == .string and right.tag == .string) {
        return std.mem.eql(u8, store.text(left), store.text(right));
    }
    const plain = left.tag == .string or left.tag == .number or left.tag == .boolean;
    const plain_right = right.tag == .string or right.tag == .number or right.tag == .boolean;
    if (plain and plain_right) return toNumber(store, left) == toNumber(store, right);
    return left.tag == right.tag and left.a == right.a and left.b == right.b;
}

fn compare(store: *const Store, left: Value, right: Value) std.math.Order {
    if (left.tag == .string and right.tag == .string) {
        return std.mem.order(u8, store.text(left), store.text(right));
    }
    // `order` is undefined for NaN; `toNumber` never returns it.
    const x = toNumber(store, left);
    const y = toNumber(store, right);
    assert(!std.math.isNan(x));
    assert(!std.math.isNan(y));
    return std.math.order(x, y);
}

pub fn binary(store: *Store, op: expression.Op, left: Value, right: Value) Value {
    assert(op != .and_and and op != .or_or);
    assert(op != .not and op != .negate);
    const x = toNumber(store, left);
    const y = toNumber(store, right);
    return switch (op) {
        .add => if (left.tag == .string or right.tag == .string)
            concat(store, left, right)
        else
            numberValue(finite(x + y)),
        .subtract => numberValue(finite(x - y)),
        .multiply => numberValue(finite(x * y)),
        .divide => numberValue(if (y == 0) 0 else finite(x / y)),
        .remainder => numberValue(if (y == 0) 0 else finite(@rem(x, y))),
        .equal => booleanValue(looseEqual(store, left, right)),
        .not_equal => booleanValue(!looseEqual(store, left, right)),
        .greater => booleanValue(compare(store, left, right) == .gt),
        .less => booleanValue(compare(store, left, right) == .lt),
        .greater_equal => booleanValue(compare(store, left, right) != .lt),
        .less_equal => booleanValue(compare(store, left, right) != .gt),
        else => unreachable,
    };
}

/// The pair slot holding `key` among the first `used` pairs at `start`.
fn findKey(store: *const Store, start: u32, used: u32, key: []const u8) ?u32 {
    assert(start <= store.value_count);
    assert(used * 2 <= store.value_count - start);
    var pair: u32 = 0;
    while (pair < used) : (pair += 1) {
        if (std.mem.eql(u8, store.text(store.values[start + pair * 2]), key)) return pair;
    }
    return null;
}

fn field(store: *const Store, object: Value, key: []const u8) Value {
    assert(object.tag == .object);
    const slot = findKey(store, object.a, object.b, key) orelse return null_value;
    assert(slot < object.b);
    return store.values[object.a + slot * 2 + 1];
}

/// Member access (section 3.3): an object's field, an array's `length`, or a pluck of
/// the field from every element. Anything else is null.
pub fn member(store: *Store, object: Value, name: []const u8) Value {
    assert(name.len > 0);
    switch (object.tag) {
        .object => return field(store, object, name),
        .string => {
            if (!std.mem.eql(u8, name, "length")) return null_value;
            return numberValue(@floatFromInt(object.b));
        },
        .array => {},
        else => return null_value,
    }
    if (std.mem.eql(u8, name, "length")) return numberValue(@floatFromInt(object.b));
    const start = store.reserveValues(object.b) orelse return dropped;
    // The source array predates this reservation, so reads never see written slots.
    assert(object.a + object.b <= start);
    for (0..object.b) |offset| {
        const element = store.values[object.a + offset];
        store.values[start + offset] = switch (element.tag) {
            .object => field(store, element, name),
            .array => elementAt(store, element, std.fmt.parseInt(u32, name, 10) catch null),
            else => null_value,
        };
    }
    return .{ .tag = .array, .a = start, .b = object.b };
}

fn elementAt(store: *const Store, array: Value, position: ?u32) Value {
    assert(array.tag == .array);
    const index = position orelse return null_value;
    if (index < array.b) {
        assert(array.a + index < store.value_count);
        return store.values[array.a + index];
    }
    return null_value;
}

pub fn indexValue(store: *Store, object: Value, key: Value) Value {
    switch (object.tag) {
        .array => {
            if (key.tag != .number) return null_value;
            if (key.number < 0 or key.number != @floor(key.number)) return null_value;
            if (key.number >= @as(f64, @floatFromInt(object.b))) return null_value;
            const position: u32 = @intFromFloat(key.number);
            assert(position < object.b);
            return store.values[object.a + position];
        },
        .object => {
            assert(object.a + object.b * 2 <= store.value_count);
            if (key.tag != .string and key.tag != .number) return null_value;
            const text = toText(store, key);
            if (text.tag != .string) return dropped;
            return field(store, object, store.text(text));
        },
        else => return null_value,
    }
}

/// Whether an evaluated value has the prop's type.
pub fn fits(store: *const Store, prop: catalog.PropSpec, value: Value) bool {
    assert(!isNull(value));
    return switch (prop.type) {
        .string => value.tag == .string,
        .binding => value.tag != .component and value.tag != .action,
        .any => true,
        .number => value.tag == .number,
        .boolean => value.tag == .boolean,
        .choice => value.tag == .string and choiceIndex(prop, store.text(value)) != null,
        .children, .list => value.tag == .array,
        .object => value.tag == .object,
        .action => value.tag == .action or value.tag == .array,
    };
}

fn choiceIndex(prop: catalog.PropSpec, text: []const u8) ?usize {
    assert(prop.type == .choice);
    for (prop.choices, 0..) |choice, index| if (std.mem.eql(u8, choice, text)) return index;
    return null;
}

fn callCustom(store: *Store, function: Function, args: []const Value) Value {
    const params = function.signature.params;
    assert(params.len <= catalog.prop_count_max);
    for (params, 0..) |param, index| {
        const present = index < args.len and !isNull(args[index]);
        if (!present) {
            if (param.required) return null_value;
            continue;
        }
        if (!fits(store, param, args[index])) return null_value;
    }
    assert(function.signature.name.len > 0);
    return function.call(store, args[0..@min(args.len, params.len)]);
}

fn argAt(args: []const Value, index: usize) Value {
    assert(index < 8);
    return if (index < args.len) args[index] else null_value;
}

fn callBuiltin(store: *Store, builtin: Builtin, args: []const Value, sort_max: u32) Value {
    assert(sort_max <= store.values.len);
    assert(store.value_count <= store.values.len);
    const first = argAt(args, 0);
    return switch (builtin) {
        .count => numberValue(if (first.tag == .array) @floatFromInt(first.b) else 0),
        .first => if (first.tag == .array and first.b > 0) store.values[first.a] else null_value,
        .last => if (first.tag == .array and first.b > 0)
            store.values[first.a + first.b - 1]
        else
            null_value,
        .sum, .avg, .min, .max => aggregate(store, builtin, first),
        .round => numberValue(finite(@round(toNumber(store, first)))),
        .abs => numberValue(@abs(toNumber(store, first))),
        .floor => numberValue(finite(@floor(toNumber(store, first)))),
        .ceil => numberValue(finite(@ceil(toNumber(store, first)))),
        .filter => filter(store, first, argAt(args, 1), argAt(args, 2), argAt(args, 3)),
        .sort => sort(store, first, argAt(args, 1), argAt(args, 2), sort_max),
    };
}

fn aggregate(store: *const Store, builtin: Builtin, list: Value) Value {
    assert(builtin == .sum or builtin == .avg or builtin == .min or builtin == .max);
    if (list.tag != .array) return null_value;
    if (list.b == 0) return if (builtin == .sum) numberValue(0) else null_value;
    var total: f64 = 0;
    var low = std.math.inf(f64);
    var high = -std.math.inf(f64);
    for (store.span(list)) |element| {
        const number = toNumber(store, element);
        total += number;
        low = @min(low, number);
        high = @max(high, number);
    }
    assert(low <= high);
    const count: f64 = @floatFromInt(list.b);
    return numberValue(finite(switch (builtin) {
        .sum => total,
        .avg => total / count,
        .min => low,
        .max => high,
        else => unreachable,
    }));
}

/// The element's sort or filter key: the element itself, or its field.
fn keyOf(store: *const Store, element: Value, name: Value) Value {
    if (name.tag != .string or name.b == 0) return element;
    if (element.tag != .object) return null_value;
    return field(store, element, store.text(name));
}

fn filter(store: *Store, list: Value, name: Value, op: Value, wanted: Value) Value {
    if (list.tag != .array) return null_value;
    const operator = if (op.tag == .string) store.text(op) else "==";
    const start = store.reserveValues(list.b) orelse return dropped;
    assert(list.a + list.b <= start);
    var used: u32 = 0;
    for (0..list.b) |offset| {
        const element = store.values[list.a + offset];
        const key = keyOf(store, element, name);
        const keep = if (std.mem.eql(u8, operator, "!="))
            !looseEqual(store, key, wanted)
        else if (std.mem.eql(u8, operator, ">"))
            compare(store, key, wanted) == .gt
        else if (std.mem.eql(u8, operator, "<"))
            compare(store, key, wanted) == .lt
        else if (std.mem.eql(u8, operator, ">="))
            compare(store, key, wanted) != .lt
        else if (std.mem.eql(u8, operator, "<="))
            compare(store, key, wanted) != .gt
        else
            looseEqual(store, key, wanted);
        if (!keep) continue;
        store.values[start + used] = element;
        used += 1;
    }
    assert(used <= list.b);
    store.shrinkValues(start, used);
    return .{ .tag = .array, .a = start, .b = used };
}

/// Stable insertion sort on a copy, capped at `sort_max` elements (section 3.4).
fn sort(store: *Store, list: Value, name: Value, direction: Value, sort_max: u32) Value {
    if (list.tag != .array) return list;
    // Too long to sort within budget: this call is null and the limit is noted, but the
    // run goes on, so one oversized list cannot blank the whole UI.
    if (list.b > sort_max) return store.notice(.sort);
    assert(list.b <= sort_max);
    const descending = direction.tag == .string and std.mem.eql(u8, store.text(direction), "desc");
    const start = store.reserveValues(list.b) orelse return dropped;
    assert(list.a + list.b <= start);
    const items = store.values[start..][0..list.b];
    @memcpy(items, store.values[list.a..][0..list.b]);
    var index: u32 = 1;
    while (index < items.len) : (index += 1) {
        const item = items[index];
        var hole = index;
        while (hole > 0) : (hole -= 1) {
            const before = keyOf(store, items[hole - 1], name);
            var order = sortOrder(store, before, keyOf(store, item, name));
            if (descending) order = order.invert();
            if (order != .gt) break;
            items[hole] = items[hole - 1];
        }
        items[hole] = item;
    }
    assert(store.value_count >= start + list.b);
    return .{ .tag = .array, .a = start, .b = list.b };
}

/// Numbers and numeric strings compare as numbers; other text by locale collation;
/// null sorts as "".
fn sortOrder(store: *const Store, left: Value, right: Value) std.math.Order {
    const a = if (isNull(left)) "" else if (left.tag == .string) store.text(left) else null;
    const b = if (isNull(right)) "" else if (right.tag == .string) store.text(right) else null;
    if (a == null or b == null) {
        return std.math.order(toNumber(store, left), toNumber(store, right));
    }
    const x = parseNumber(a.?);
    const y = parseNumber(b.?);
    if (x != null and y != null and a.?.len > 0 and b.?.len > 0) return std.math.order(x.?, y.?);
    return collate(a.?, b.?);
}

/// An approximation of root locale collation: compare base letters (case and common
/// Latin-1 accents folded) first, then lowercase before uppercase, then bytes.
fn collate(a: []const u8, b: []const u8) std.math.Order {
    var buffer_a: [256]u8 = undefined;
    var buffer_b: [256]u8 = undefined;
    const base_a = fold(a, &buffer_a);
    const base_b = fold(b, &buffer_b);
    assert(base_a.len <= a.len);
    assert(base_b.len <= b.len);
    const base = std.mem.order(u8, base_a, base_b);
    if (base != .eq) return base;
    // Accents next, unaccented first: compare case-folded bytes in forward order, where
    // ASCII `e` sorts below the UTF-8 lead byte of `é`.
    const accent = orderLower(a, b);
    if (accent != .eq) return accent;
    // Case last, lowercase first: ASCII uppercase is below lowercase, so reverse.
    return std.mem.order(u8, b, a);
}

fn orderLower(a: []const u8, b: []const u8) std.math.Order {
    assert(a.len <= std.math.maxInt(u32));
    assert(b.len <= std.math.maxInt(u32));
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        const order = std.math.order(std.ascii.toLower(x), std.ascii.toLower(y));
        if (order != .eq) return order;
    }
    return std.math.order(a.len, b.len);
}

fn fold(text: []const u8, out: *[256]u8) []const u8 {
    var length: usize = 0;
    var index: usize = 0;
    while (index < text.len and length < out.len) {
        var byte = std.ascii.toLower(text[index]);
        index += 1;
        // Two-byte UTF-8 for U+00C0..U+00FF folds to its base letter.
        if (byte == 0xC3 and index < text.len) {
            byte = latinBase(text[index] | 0x20);
            index += 1;
        }
        out[length] = byte;
        length += 1;
    }
    // Each output byte consumes at least one input byte.
    assert(length <= index);
    assert(index <= text.len);
    return out[0..length];
}

fn latinBase(second: u8) u8 {
    // The caller lowercases the continuation byte by setting bit 0x20.
    assert(second & 0x20 != 0);
    return switch (second) {
        0xA0...0xA6 => 'a',
        0xA7 => 'c',
        0xA8...0xAB => 'e',
        0xAC...0xAF => 'i',
        0xB1 => 'n',
        0xB2...0xB6, 0xB8 => 'o',
        0xB9...0xBC => 'u',
        0xBD, 0xBF => 'y',
        else => second,
    };
}

const Emit = union(enum) { value: Value, raw: []const u8, text: []const u8 };
pub const write_stack_max: u32 = 1024;

/// Writes a value as the fixtures' tree JSON (Appendix B): a component is
/// `{type, props}` without null props, an action `{actions:[{action, args}]}`, and a
/// binding `{"$binding": name}`. Iterative, with a fixed stack of `write_stack_max`.
pub fn writeJson(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    root: Value,
    writer: *std.Io.Writer,
) !void {
    // Components index `specs`, so a writer without the catalog cannot name them.
    assert(specs.len > 0);
    var stack: [write_stack_max]Emit = undefined;
    stack[0] = .{ .value = root };
    var count: u32 = 1;
    while (count > 0) {
        count -= 1;
        switch (stack[count]) {
            .raw => |raw| try writer.writeAll(raw),
            .text => |text| try writeString(writer, text),
            .value => |value| count = try writeValue(store, specs, value, writer, &stack, count),
        }
    }
    assert(count == 0);
}

fn pushEmit(stack: *[write_stack_max]Emit, count: *u32, item: Emit) !void {
    assert(count.* <= write_stack_max);
    if (count.* == write_stack_max) return error.WriteStackExhausted;
    stack[count.*] = item;
    count.* += 1;
    assert(count.* <= write_stack_max);
}

/// Writes scalars and schedules a container's parts in reverse; returns the new count.
fn writeValue(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    value: Value,
    writer: *std.Io.Writer,
    stack: *[write_stack_max]Emit,
    start_count: u32,
) !u32 {
    // The caller popped this value, so its slot is free.
    assert(start_count < write_stack_max);
    var count = start_count;
    switch (value.tag) {
        .null_value, .dropped => try writer.writeAll("null"),
        .boolean => try writer.writeAll(if (value.a != 0) "true" else "false"),
        .number => {
            var buffer: [number_text_bytes_max]u8 = undefined;
            try writer.writeAll(formatNumber(value.number, &buffer));
        },
        .string => try writeString(writer, store.text(value)),
        .binding => {
            try writer.writeAll("{\"$binding\":");
            try writeString(writer, store.text(value));
            try writer.writeAll("}");
        },
        .array => {
            const items = store.span(value);
            try pushEmit(stack, &count, .{ .raw = "]" });
            var index = items.len;
            while (index > 0) {
                index -= 1;
                try pushEmit(stack, &count, .{ .value = items[index] });
                if (index > 0) try pushEmit(stack, &count, .{ .raw = "," });
            }
            try writer.writeAll("[");
        },
        .object => try schedulePairs(store, value, writer, stack, &count, "{", "}"),
        .action => try schedulePairs(store, value, writer, stack, &count, "{\"actions\":[", "]}"),
        .component => try scheduleComponent(store, specs, value, writer, stack, &count),
    }
    assert(count <= write_stack_max);
    return count;
}

fn schedulePairs(
    store: *const Store,
    value: Value,
    writer: *std.Io.Writer,
    stack: *[write_stack_max]Emit,
    count: *u32,
    open: []const u8,
    close: []const u8,
) !void {
    assert(value.tag == .object or value.tag == .action);
    const pairs = store.span(value);
    assert(pairs.len == @as(usize, value.b) * 2);
    const steps = value.tag == .action;
    try pushEmit(stack, count, .{ .raw = close });
    var pair = value.b;
    while (pair > 0) {
        pair -= 1;
        if (steps) try pushEmit(stack, count, .{ .raw = "}" });
        try pushEmit(stack, count, .{ .value = pairs[pair * 2 + 1] });
        if (steps) try pushEmit(stack, count, .{ .raw = ",\"args\":" });
        try pushEmit(stack, count, .{ .raw = if (steps) "" else ":" });
        try pushEmit(stack, count, .{ .text = store.text(pairs[pair * 2]) });
        if (steps) try pushEmit(stack, count, .{ .raw = "{\"action\":" });
        if (pair > 0) try pushEmit(stack, count, .{ .raw = "," });
    }
    try writer.writeAll(open);
}

fn scheduleComponent(
    store: *const Store,
    specs: []const catalog.ComponentSpec,
    value: Value,
    writer: *std.Io.Writer,
    stack: *[write_stack_max]Emit,
    count: *u32,
) !void {
    assert(value.tag == .component);
    assert(value.component < specs.len);
    const spec = specs[value.component];
    const props = store.span(value);
    try pushEmit(stack, count, .{ .raw = "}}" });
    var index = props.len;
    var later = false;
    while (index > 0) {
        index -= 1;
        if (isNull(props[index])) continue;
        if (later) try pushEmit(stack, count, .{ .raw = "," });
        try pushEmit(stack, count, .{ .value = props[index] });
        try pushEmit(stack, count, .{ .raw = ":" });
        try pushEmit(stack, count, .{ .text = spec.props[index].name });
        later = true;
    }
    // Pushed in reverse, so each comma pops before the prop it follows.
    try writer.writeAll("{\"type\":");
    try writeString(writer, spec.name);
    try writer.writeAll(",\"props\":{");
}

fn writeString(writer: *std.Io.Writer, text: []const u8) !void {
    try writer.writeAll("\"");
    for (text) |byte| {
        switch (byte) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            0...0x1F => try writer.print("\\u{x:0>4}", .{byte}),
            else => try writer.writeByte(byte),
        }
    }
    try writer.writeAll("\"");
}

const program_mod = @import("program.zig");
const TestProgram = program_mod.Program(test_limits.program);
const TestText = struct {
    pub const openui_name = "Text";
    text: []const u8,
};
const TestCol = struct {
    pub const openui_name = "Col";
    label: []const u8,
    data: ?catalog.List = null,
};
const test_specs = catalog.specsOf(&.{ TestText, TestCol });
const test_options: Options = .{ .specs = test_specs, .functions = &.{}, .actions = &.{} };

fn testLimits(overrides: struct {
    step_count_max: u32 = 4096,
    state_count_max: u32 = 8,
    sort_count_max: u32 = 16,
    work_count_max: u32 = 128,
    stack_count_max: u32 = 128,
    loop_depth_max: u32 = 2,
}) Limits {
    const limits: Limits = .{
        .value_count_max = 256,
        .string_bytes_max = 1024,
        .work_count_max = overrides.work_count_max,
        .stack_count_max = overrides.stack_count_max,
        .step_count_max = overrides.step_count_max,
        .state_count_max = overrides.state_count_max,
        .sort_count_max = overrides.sort_count_max,
        .override_text_bytes_max = 8,
        .loop_depth_max = overrides.loop_depth_max,
    };
    assert(limits.sort_count_max <= limits.value_count_max);
    assert(limits.work_count_max > 0);
    return limits;
}

/// Builds `source` and evaluates it with `limits`; the heap holds both large values.
fn runTest(comptime limits: Limits, source: []const u8) !Result {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);

    const evaluator = try gpa.create(Evaluator(limits, TestProgram));
    defer gpa.destroy(evaluator);

    program.initInPlace();
    evaluator.initInPlace();
    try program.build(source, null);
    return evaluator.run(program, test_options);
}

test "the value pool and string arena fill exactly and fail one past" {
    // Reserve the whole pool in two steps, then one more value: the reservation fails,
    // names `values`, and leaves the count where it was.
    var values: [4]Value = undefined;
    var bytes: [3]u8 = undefined;
    var store: Store = .{ .values = &values, .bytes = &bytes };
    try std.testing.expectEqual(@as(?u32, 0), store.reserveValues(3));
    try std.testing.expectEqual(@as(?u32, 3), store.reserveValues(1));
    try std.testing.expectEqual(@as(?u32, null), store.reserveValues(1));
    try std.testing.expectEqual(@as(u32, 4), store.value_count);
    try std.testing.expectEqual(@as(?Limit, .values), store.limit);
    store.reset();
    try std.testing.expectEqual(Tag.string, store.copyString("abc").tag);
    try std.testing.expectEqual(Tag.dropped, store.copyString("d").tag);
    try std.testing.expectEqual(@as(u32, 3), store.byte_count);
    try std.testing.expectEqual(@as(?Limit, .string_bytes), store.limit);
}

test "the step budget fits a run exactly and fails one step short" {
    // Measure the run's steps with room to spare, then rerun with exactly that budget
    // (renders) and one fewer (no root, `steps` named).
    const source = "root = Text(\"a\" + 1 + \"b\")\n";
    const measured = try runTest(comptime testLimits(.{}), source);
    try std.testing.expectEqual(Tag.component, measured.root.tag);
    // Statement, call, outer `+`, inner `+`, "a", 1, inner exit, "b", outer exit,
    // component exit, statement exit.
    try std.testing.expectEqual(@as(u32, 11), measured.steps);
    const exact = try runTest(comptime testLimits(.{ .step_count_max = 11 }), source);
    try std.testing.expectEqual(Tag.component, exact.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), exact.limit);
    const short = try runTest(comptime testLimits(.{ .step_count_max = 10 }), source);
    try std.testing.expectEqual(Tag.null_value, short.root.tag);
    try std.testing.expectEqual(@as(?Limit, .steps), short.limit);
}

test "state names fill exactly and fail one past, mentioned names included" {
    // Two declared names fill a store of two; a third name, only mentioned, is one past.
    const limits = comptime testLimits(.{ .state_count_max = 2 });
    const full = try runTest(limits, "$a = 1\n$b = 2\nroot = Text(\"x\")\n");
    try std.testing.expectEqual(Tag.component, full.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), full.limit);
    const over = try runTest(limits, "$a = 1\n$b = 2\nroot = Text(\"x\" + $c)\n");
    try std.testing.expectEqual(Tag.null_value, over.root.tag);
    try std.testing.expectEqual(@as(?Limit, .state), over.limit);
}

test "@Sort takes exactly sort_count_max elements and degrades one past" {
    const limits = comptime testLimits(.{ .sort_count_max = 3 });
    const full = try runTest(limits, "root = Col(\"s\", @Sort([3, 1, 2], \"\"))\n");
    try std.testing.expectEqual(Tag.component, full.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), full.limit);
    const over = try runTest(limits, "root = Col(\"s\", @Sort([4, 3, 1, 2], \"\"))\n");
    try std.testing.expectEqual(Tag.component, over.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), over.limit);
    try std.testing.expectEqual(@as(?Limit, .sort), over.degraded);
}

test "a reused evaluator gives the same tree after a failed run" {
    // Pooled storage is reset between runs: a run that hit a limit must not leak values
    // or state into the next one.
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);

    const limits = comptime testLimits(.{ .state_count_max = 1 });
    const evaluator = try gpa.create(Evaluator(limits, TestProgram));
    defer gpa.destroy(evaluator);

    program.initInPlace();
    evaluator.initInPlace();
    var first: [128]u8 = undefined;
    var second: [128]u8 = undefined;
    const outputs = [_]*[128]u8{ &first, &second };
    var lengths: [2]usize = undefined;
    for (outputs, 0..) |out, index| {
        try program.build("$a = 1\n$b = 2\nroot = Text(\"x\")\n", null);
        const failed = evaluator.run(program, test_options);
        try std.testing.expectEqual(@as(?Limit, .state), failed.limit);
        try program.build("root = Text(\"x\" + 1)\n", null);
        const result = evaluator.run(program, test_options);
        var writer: std.Io.Writer = .fixed(out);
        try writeJson(&evaluator.store, test_specs, result.root, &writer);
        lengths[index] = writer.end;
        try std.testing.expectEqual(@as(usize, 0), evaluator.stateNames().len);
    }
    try std.testing.expectEqualStrings(first[0..lengths[0]], second[0..lengths[1]]);
    try std.testing.expectEqualStrings(
        "{\"type\":\"Text\",\"props\":{\"text\":\"x1\"}}",
        first[0..lengths[0]],
    );
}

/// Peaks for `Col("s", [1, 2, 3, 4])`, derived by hand from the walk's push order.
/// Work: the call leaves statement exit, component exit, then data and label entries (4);
/// the array entry replaces data with array exit and four elements: 7 pending tasks.
/// Operands: "s", then four elements wait for the array exit: 5 values.
const peak_source = "root = Col(\"s\", [1, 2, 3, 4])\n";

test "the work stack holds the walk's peak exactly and fails one past" {
    const exact = try runTest(comptime testLimits(.{ .work_count_max = 7 }), peak_source);
    try std.testing.expectEqual(Tag.component, exact.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), exact.limit);
    const short = try runTest(comptime testLimits(.{ .work_count_max = 6 }), peak_source);
    try std.testing.expectEqual(Tag.null_value, short.root.tag);
    try std.testing.expectEqual(@as(?Limit, .work), short.limit);
}

test "the operand stack holds the walk's peak exactly and fails one past" {
    const exact = try runTest(comptime testLimits(.{ .stack_count_max = 5 }), peak_source);
    try std.testing.expectEqual(Tag.component, exact.root.tag);
    try std.testing.expectEqual(@as(?Limit, null), exact.limit);
    const short = try runTest(comptime testLimits(.{ .stack_count_max = 4 }), peak_source);
    try std.testing.expectEqual(Tag.null_value, short.root.tag);
    try std.testing.expectEqual(@as(?Limit, .stack), short.limit);
}

/// Evaluates `source` with roomy limits and returns the root as JSON in `out`.
fn rootJson(source: []const u8, out: []u8) ![]const u8 {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);

    const evaluator = try gpa.create(Evaluator(test_limits.evaluate, TestProgram));
    defer gpa.destroy(evaluator);

    program.initInPlace();
    evaluator.initInPlace();
    try program.build(source, null);
    const result = evaluator.run(program, test_options);
    try std.testing.expectEqual(@as(?Limit, null), result.limit);
    var writer: std.Io.Writer = .fixed(out);
    try writeJson(&evaluator.store, test_specs, result.root, &writer);
    return writer.buffered();
}

// Goal: review findings 1-2. Plain decimal of 1e300 is 301 digits and once overflowed a
// 64-byte buffer; 1e999 decodes to infinity. Both must give bounded, finite text.
test "huge and infinite numbers format without crashing" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"type\":\"Text\",\"props\":{\"text\":\"x1e300\"}}",
        try rootJson("root = Text(\"x\" + 1e300)\n", &out),
    );
    try std.testing.expectEqualStrings(
        "{\"type\":\"Text\",\"props\":{\"text\":\"x0\"}}",
        try rootJson("root = Text(\"x\" + 1e999)\n", &out),
    );
    // Just below the switch to exponent form, plain decimal: 21 digits.
    try std.testing.expectEqualStrings(
        "{\"type\":\"Text\",\"props\":{\"text\":\"x100000000000000000000\"}}",
        try rootJson("root = Text(\"x\" + 1e20)\n", &out),
    );
}

// Goal: review finding 3. A state default that reads `x` before `$a` is declared must
// not freeze `x` as null for the root pass.
test "a value read by an early state default sees later state" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"type\":\"Text\",\"props\":{\"text\":\"v5\"}}",
        try rootJson("$b = x\nx = $a\n$a = 5\nroot = Text(\"v\" + x)\n", &out),
    );
}

// Goal: review finding 4. Base letters first, then unaccented before accented, then
// lowercase before uppercase.
test "collation orders accents and case after base letters" {
    try std.testing.expectEqual(std.math.Order.lt, collate("e", "\u{e9}"));
    try std.testing.expectEqual(std.math.Order.lt, collate("\u{e9}", "f"));
    try std.testing.expectEqual(std.math.Order.lt, collate("b", "B"));
    try std.testing.expectEqual(std.math.Order.lt, collate("B", "c"));
}

// Goal: review nit. Zig's parser accepts forms JS's `Number` rejects; coercion must not.
test "string to number coercion follows JS decimal grammar" {
    for ([_][]const u8{ "1_0", "inf", "nan", "0x1p3", "1e", ".", "-", "1.2.3" }) |text| {
        try std.testing.expectEqual(@as(?f64, null), parseNumber(text));
    }
    try std.testing.expectEqual(@as(?f64, 0), parseNumber("  "));
    try std.testing.expectEqual(@as(?f64, 12), parseNumber(" 12 "));
    try std.testing.expectEqual(@as(?f64, 0.5), parseNumber(".5"));
    try std.testing.expectEqual(@as(?f64, 5), parseNumber("5."));
    try std.testing.expectEqual(@as(?f64, -2.5e-3), parseNumber("-2.5e-3"));
}

// Goal: a `@Set` survives the rebuild that follows it, and `@Reset` restores the default;
// the first external step is reported. Method: run, act on the root Button's action, run
// again, and read the header text.
test "button actions set and reset state across runs" {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);

    const evaluator = try gpa.create(Evaluator(test_limits.evaluate, TestProgram));
    defer gpa.destroy(evaluator);

    program.initInPlace();
    evaluator.initInPlace();
    const source =
        \\$n = 1
        \\root = Text("n" + $n)
        \\go = Action([@Set($n, $n + 1), @ToAssistant("bumped")])
        \\undo = Action([@Reset($n)])
        \\
    ;
    try program.build(source, null);
    var steps: [2]Value = undefined;
    for ([_][]const u8{ "go", "go", "undo" }, [_][]const u8{ "n2", "n3", "n1" }, 0..) |
        name,
        text,
        round,
    | {
        _ = evaluator.run(program, test_options);
        const index = program.lookup(name).?;
        const action = evaluator.evaluate(.{ .step = .statement, .node = index });
        steps[round % 2] = action;
        const outcome = evaluator.runAction(action);
        try std.testing.expectEqual(@as(u32, 1), outcome.applied);
        if (round < 2) {
            try std.testing.expectEqual(@as(usize, 1), outcome.external().len);
            const step = outcome.external()[0];
            try std.testing.expectEqualStrings("ToAssistant", step.name);
            try std.testing.expectEqualStrings("bumped", evaluator.store.text(step.args[0]));
        } else {
            try std.testing.expectEqual(@as(usize, 0), outcome.external().len);
        }
        const result = evaluator.run(program, test_options);
        const props = evaluator.store.span(result.root);
        try std.testing.expectEqualStrings(text, evaluator.store.text(props[0]));
    }
}

// Goal: a model-written `@Set` or `@Reset` target that is not a `$` name is rejected, not
// stored. Method: each bad target is clicked, then the program runs again; a stored "ab"
// override used to trip the `$` assertion on that run, and `@Reset("")` on the click.
test "@Set and @Reset reject targets that are not $ names" {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);
    const evaluator = try gpa.create(Evaluator(test_limits.evaluate, TestProgram));
    defer gpa.destroy(evaluator);
    program.initInPlace();
    evaluator.initInPlace();
    const source =
        \\$n = 1
        \\root = Text("n" + $n)
        \\bad = Action([@Set("ab", 1), @Set("$", 2), @Reset(""), @Reset("n"), @Set($n, 5)])
        \\
    ;
    try program.build(source, null);
    _ = evaluator.run(program, test_options);
    const index = program.lookup("bad").?;
    const action = evaluator.evaluate(.{ .step = .statement, .node = index });
    const outcome = evaluator.runAction(action);
    try std.testing.expectEqual(@as(u32, 1), outcome.applied);
    try std.testing.expectEqual(@as(u32, 4), outcome.rejected);
    try std.testing.expectEqual(@as(u32, 1), evaluator.override_count);
    const result = evaluator.run(program, test_options);
    const props = evaluator.store.span(result.root);
    try std.testing.expectEqualStrings("n5", evaluator.store.text(props[0]));
}

// Goal: an action array that repeats one action is run once per element without breaking
// the outcome's bound. Method: twelve copies of a twelve-step action of bad targets give
// 144 rejections, far more than the run's values; the old bound asserted on the store.
test "an action array repeating one action counts every step it visits" {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);
    const evaluator = try gpa.create(Evaluator(test_limits.evaluate, TestProgram));
    defer gpa.destroy(evaluator);
    program.initInPlace();
    evaluator.initInPlace();
    const source =
        \\root = Text("x")
        \\a = Action([@Reset(1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1)])
        \\many = [a, a, a, a, a, a, a, a, a, a, a, a]
        \\
    ;
    try program.build(source, null);
    _ = evaluator.run(program, test_options);
    const index = program.lookup("many").?;
    const action = evaluator.evaluate(.{ .step = .statement, .node = index });
    try std.testing.expectEqual(Tag.array, action.tag);
    try std.testing.expect(evaluator.store.value_count < 144);
    const outcome = evaluator.runAction(action);
    try std.testing.expectEqual(@as(u32, 0), outcome.applied);
    try std.testing.expectEqual(@as(u32, 144), outcome.rejected);
}

// Goal: one click reports at most `external_step_count_max` steps, and the step past it is
// rejected, not dropped silently. Method: an action of exactly the limit reports every
// step in order with its argument; one more step reports the same list and one rejection.
test "an action fills the external step limit exactly and rejects one past" {
    const gpa = std.testing.allocator;
    const program = try gpa.create(TestProgram);
    defer gpa.destroy(program);
    const evaluator = try gpa.create(Evaluator(test_limits.evaluate, TestProgram));
    defer gpa.destroy(evaluator);
    program.initInPlace();
    evaluator.initInPlace();
    const source = comptime blk: {
        var steps: []const u8 = "@OpenUrl(\"0\")";
        for (1..external_step_count_max) |index| {
            steps = steps ++ ", @OpenUrl(\"" ++ [1]u8{'0' + index} ++ "\")";
        }
        const over = steps ++ ", @OpenUrl(\"8\")";
        break :blk "root = Text(\"x\")\nfull = Action([" ++ steps ++ "])\n" ++
            "over = Action([" ++ over ++ "])\n";
    };
    comptime assert(external_step_count_max == 8);
    try program.build(source, null);
    for ([_][]const u8{ "full", "over" }, [_]u32{ 0, 1 }) |name, rejected| {
        _ = evaluator.run(program, test_options);
        const action = evaluator.evaluate(.{ .step = .statement, .node = program.lookup(name).? });
        const outcome = evaluator.runAction(action);
        try std.testing.expectEqual(rejected, outcome.rejected);
        try std.testing.expectEqual(@as(usize, external_step_count_max), outcome.external().len);
        for (outcome.external(), 0..) |step, index| {
            const digit = [1]u8{@intCast('0' + index)};
            try std.testing.expectEqualStrings("OpenUrl", step.name);
            try std.testing.expectEqualStrings(&digit, evaluator.store.text(step.args[0]));
        }
    }
}

// Goal: `@Each` binds each element in turn (section 3.5). Method: the loop name shadows a
// statement `n = 99`, so a wrong scope gives 990; a nested loop of the same name shadows
// the outer one, while a differently named inner loop still sees the outer element; a
// loop over rows plucks a field, and its variable is not reported unresolved.
test "@Each binds each element, shadows statements, and nests" {
    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "{\"type\":\"Col\",\"props\":{\"label\":\"x\",\"data\":[10,20]}}",
        try rootJson("n = 99\nroot = Col(\"x\", @Each([1, 2], n, n * 10))\n", &out),
    );
    try std.testing.expectEqualStrings(
        "{\"type\":\"Col\",\"props\":{\"label\":\"x\",\"data\":[[10],[10]]}}",
        try rootJson("root = Col(\"x\", @Each([1, 2], \"t\", @Each([10], \"t\", t)))\n", &out),
    );
    try std.testing.expectEqualStrings(
        "{\"type\":\"Col\",\"props\":{\"label\":\"x\",\"data\":[[11],[12]]}}",
        try rootJson("root = Col(\"x\", @Each([1, 2], \"t\", @Each([10], \"u\", t + u)))\n", &out),
    );
    const rows = "root = Col(\"x\", @Each(rows, \"r\", r.v))\nrows = [{v: 1}, {v: 2}]\n";
    try std.testing.expectEqualStrings(
        "{\"type\":\"Col\",\"props\":{\"label\":\"x\",\"data\":[1,2]}}",
        try rootJson(rows, &out),
    );
    const program = try std.testing.allocator.create(TestProgram);
    defer std.testing.allocator.destroy(program);
    program.initInPlace();
    try program.build(rows, null);
    try std.testing.expectEqual(@as(u32, 0), program.unresolved_count);
}

// Goal: the cases upstream maps to `[]`. Method: a non-array, a missing template, and a
// name that is a number each give an empty list rather than null or a crash.
test "@Each gives [] for a non-array, a missing template, or a bad name" {
    var out: [256]u8 = undefined;
    const sources = [_][]const u8{
        "root = Col(\"x\", @Each(5, \"t\", t))\n",
        "root = Col(\"x\", @Each([1], \"t\"))\n",
        "root = Col(\"x\", @Each([1], 3, 1))\n",
    };
    for (sources) |source| {
        try std.testing.expectEqualStrings(
            "{\"type\":\"Col\",\"props\":{\"label\":\"x\",\"data\":[]}}",
            try rootJson(source, &out),
        );
    }
}

// Goal: loop depth is bounded and fails fast. Method: `loop_depth_max = 2` fits two
// nested loops exactly and stops the run with `.loops` at a third.
test "@Each nesting fills loop_depth_max exactly and fails one past" {
    const limits = comptime testLimits(.{ .loop_depth_max = 2 });
    const two = "root = Col(\"x\", @Each([1], \"a\", @Each([2], \"b\", a + b)))\n";
    const exact = try runTest(limits, two);
    try std.testing.expectEqual(@as(?Limit, null), exact.limit);
    try std.testing.expectEqual(Tag.component, exact.root.tag);
    const three = "root = Col(\"x\", @Each([1], \"a\", @Each([2], \"b\", " ++
        "@Each([3], \"c\", a + b + c))))\n";
    const over = try runTest(limits, three);
    try std.testing.expectEqual(@as(?Limit, .loops), over.limit);
    try std.testing.expectEqual(Tag.null_value, over.root.tag);
}
