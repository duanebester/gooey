//! Seeded simulation of parse and evaluate: each seed generates an OpenUI program from a
//! grammar, then checks what the fixtures cannot, over many shapes:
//!
//! - Streaming equals batch (section 4): building random prefixes of the text, in order,
//!   with one reused program and evaluator, then the whole text, gives the same root and
//!   state as a fresh build of the whole text.
//! - Determinism: the same text gives byte-identical output on every run.
//! - Clean programs fit: a generated program never fails to build or reports a limit,
//!   because the generator's byte budget keeps it inside the test budget's program limits.
//! - Damaged input never crashes: truncation, deleted ranges, and junk bytes may fail to
//!   build or hit a limit, but every run ends in a result, and the result is deterministic.
//!
//! A failure prints its seed; set `seed_first` to it to replay one case. The generator is
//! iterative: holes in the program wait on a fixed work stack, never on the call stack.
//!
//! Resource sketch: `seed_count` seeds × (1 fresh + `cut_count_max` prefix + 1 full +
//! `mutation_count` damaged) builds, each at most `source_budget_bytes` plus one leaf per
//! pending hole, well under 16 KiB. Output buffers are `output_bytes_max` each, heap
//! allocated once by the test. The whole run takes well under a second in Debug.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const catalog = @import("catalog.zig");
const program_mod = @import("program.zig");
const diagnostics = @import("diagnostics.zig");
const evaluate = @import("evaluate.zig");

const assert = std.debug.assert;

const seed_first: u64 = 0x0_5eed;
const seed_count: u32 = 400;
const cut_count_max: u32 = 6;
const mutation_count: u32 = 4;
/// Past this many bytes every hole becomes a leaf, so a program ends near this size.
const source_budget_bytes: u32 = 4096;
/// A leaf is at most this long, and at most `work_count_max` holes are pending.
const leaf_bytes_max: u32 = 24;
const work_count_max: u32 = 512;
const source_bytes_max: u32 = source_budget_bytes + work_count_max * leaf_bytes_max;
const depth_max: u8 = 4;
/// JSON past this is compared by its prefix and an overflow flag: shared values expand
/// once per use, so a small program can describe a huge tree.
const output_bytes_max: u32 = 256 * 1024;

const Program = program_mod.Program(test_limits.program);
const Evaluator = evaluate.Evaluator(test_limits.evaluate, Program);

comptime {
    assert(source_bytes_max <= test_limits.program.source_bytes_max);
    assert(depth_max > 0);
}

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
const Metric = struct {
    pub const openui_name = "Metric";
    label: []const u8,
    value: f64,
};
const Col = struct {
    pub const openui_name = "Col";
    label: []const u8,
    data: ?catalog.List = null,
};
const Button = struct {
    pub const openui_name = "Button";
    label: []const u8,
    action: ?catalog.Action = null,
};
const specs = catalog.specsOf(&.{ Stack, Card, Text, Metric, Col, Button });
const options: evaluate.Options = .{ .specs = specs, .functions = &.{}, .actions = &.{} };

const Kind = enum(u8) { value, component, children, values };

const Work = union(enum) {
    text: []const u8,
    /// A statement name: `prefix` and `index`, such as `v3` or `$s0`.
    name: struct { prefix: []const u8, index: u8 },
    number: u16,
    hole: struct { kind: Kind, depth: u8 },
};

const strings = [_][]const u8{ "\"a\"", "\"Open\"", "\"\"", "'q\\'s'", "\"\\u00e9\"", "\"12\"" };
const operators = [_][]const u8{ " + ", " - ", " * ", " / ", " % ", " == ", " > ", " && " };
const builtins = [_][]const u8{ "@Sum(", "@Count(", "@First(", "@Max(", "@Sort(" };

/// Names each statement kind defines: `$s0..`, `v0..`, and `c0..`. References pick an
/// index up to one past the count, so some names are unresolved, and any statement may
/// reference a later one or itself, so cycles occur.
const Counts = struct { state: u8, value: u8, component: u8 };

const Generator = struct {
    random: std.Random,
    out: *[source_bytes_max]u8,
    len: u32 = 0,
    work: [work_count_max]Work = undefined,
    work_count: u32 = 0,
    counts: Counts,

    fn init(random: std.Random, out: *[source_bytes_max]u8) Generator {
        const counts: Counts = .{
            .state = random.uintLessThan(u8, 4),
            .value = random.uintLessThan(u8, 5),
            .component = 1 + random.uintLessThan(u8, 6),
        };
        assert(counts.component > 0);
        // `generate` shuffles every statement plus `root` into a 16-slot order.
        assert(@as(u32, counts.state) + counts.value + counts.component < 16);
        return .{ .random = random, .out = out, .counts = counts };
    }

    /// Writes the whole program and returns it. Statement order is shuffled, `root`
    /// included, so references run forward and backward.
    fn generate(self: *Generator) []const u8 {
        assert(self.len == 0);
        assert(self.work_count == 0);
        const total = @as(u32, self.counts.state) + self.counts.value + self.counts.component;
        var order: [16]u8 = undefined;
        assert(total + 1 <= order.len);
        for (order[0 .. total + 1], 0..) |*slot, index| slot.* = @intCast(index);
        self.random.shuffle(u8, order[0 .. total + 1]);
        // Pushed in reverse, so statements come out in `order`.
        var index = total + 1;
        while (index > 0) {
            index -= 1;
            self.pushStatement(order[index]);
        }
        self.drain();
        assert(self.work_count == 0);
        return self.out[0..self.len];
    }

    fn pushStatement(self: *Generator, slot: u8) void {
        const states = self.counts.state;
        const values = states + self.counts.value;
        const components = values + self.counts.component;
        assert(slot <= components);
        assert(self.counts.component > 0);
        self.push(.{ .text = "\n" });
        if (slot == components) {
            self.push(.{ .hole = .{ .kind = .children, .depth = 1 } });
            self.push(.{ .text = "root = Stack(" });
            return;
        }
        const kind: Kind = if (slot < values) .value else .component;
        self.push(.{ .text = ")" });
        self.push(.{ .hole = .{ .kind = kind, .depth = 0 } });
        self.push(.{ .text = " = (" });
        if (slot < states) return self.push(.{ .name = .{ .prefix = "$s", .index = slot } });
        if (slot < values) {
            return self.push(.{ .name = .{ .prefix = "v", .index = slot - states } });
        }
        self.push(.{ .name = .{ .prefix = "c", .index = slot - values } });
    }

    fn push(self: *Generator, work: Work) void {
        // Each expansion pushes at most a dozen items and depth is capped, so the stack
        // never fills; a full stack is a generator bug.
        assert(self.work_count < work_count_max);
        self.work[self.work_count] = work;
        self.work_count += 1;
        assert(self.work_count <= work_count_max);
    }

    fn write(self: *Generator, text: []const u8) void {
        assert(text.len <= source_bytes_max);
        assert(self.len + text.len <= source_bytes_max);
        @memcpy(self.out[self.len..][0..text.len], text);
        self.len += @intCast(text.len);
    }

    /// The loop is bounded: every hole past the budget or depth becomes a leaf that
    /// pushes nothing, and below it the depth grows with every expansion.
    fn drain(self: *Generator) void {
        var steps: u32 = 0;
        while (self.work_count > 0) : (steps += 1) {
            assert(steps < work_count_max * 64);
            self.work_count -= 1;
            switch (self.work[self.work_count]) {
                .text => |text| self.write(text),
                .name => |name| {
                    var buffer: [8]u8 = undefined;
                    self.write(std.fmt.bufPrint(&buffer, "{s}{d}", .{
                        name.prefix,
                        name.index,
                    }) catch unreachable); // Proof: a prefix of at most 2 and a `u8` fit.
                },
                .number => |number| {
                    var buffer: [8]u8 = undefined;
                    // Proof for the `catch unreachable`: a `u16` is at most 5 digits.
                    self.write(std.fmt.bufPrint(&buffer, "{d}", .{number}) catch unreachable);
                },
                .hole => |hole| self.expand(hole.kind, hole.depth),
            }
        }
    }

    /// Pushes `items` so they are written in the given order.
    fn pushAll(self: *Generator, items: []const Work) void {
        assert(items.len <= 16);
        assert(self.work_count + items.len <= work_count_max);
        var index = items.len;
        while (index > 0) {
            index -= 1;
            self.push(items[index]);
        }
    }

    fn pick(self: *Generator, comptime T: type, items: []const T) T {
        assert(items.len > 0);
        assert(items.len <= std.math.maxInt(u8));
        return items[self.random.uintLessThan(usize, items.len)];
    }

    /// A reference to `prefix` names up to one past `count`, so some are unresolved.
    fn reference(self: *Generator, prefix: []const u8, count: u8) Work {
        assert(prefix.len > 0);
        assert(count < std.math.maxInt(u8));
        return .{ .name = .{ .prefix = prefix, .index = self.random.uintAtMost(u8, count) } };
    }

    fn expand(self: *Generator, kind: Kind, depth: u8) void {
        assert(depth <= depth_max);
        const leaf = depth == depth_max or self.len > source_budget_bytes;
        switch (kind) {
            .value => if (leaf) self.valueLeaf() else self.valueNode(depth + 1),
            .component => if (leaf) self.componentLeaf() else self.componentNode(depth + 1),
            .children, .values => self.list(kind, depth, leaf),
        }
    }

    fn list(self: *Generator, kind: Kind, depth: u8, leaf: bool) void {
        assert(kind == .children or kind == .values);
        assert(depth <= depth_max);
        const element: Kind = if (kind == .children) .component else .value;
        const count: u8 = if (leaf) 0 else self.random.uintAtMost(u8, 4);
        self.push(.{ .text = "]" });
        var index: u8 = 0;
        while (index < count) : (index += 1) {
            self.push(.{ .hole = .{ .kind = element, .depth = depth } });
            if (index + 1 < count) self.push(.{ .text = ", " });
        }
        self.push(.{ .text = "[" });
    }

    fn valueLeaf(self: *Generator) void {
        assert(self.work_count < work_count_max);
        switch (self.random.uintLessThan(u8, 6)) {
            0 => self.push(.{ .number = self.random.uintAtMost(u16, 999) }),
            1 => self.push(.{ .text = self.pick([]const u8, &strings) }),
            2 => self.push(.{ .text = self.pick([]const u8, &.{
                "true", "null", "-3", "1e300", "1e999", "-2.5e-7", "1e21",
            }) }),
            3 => self.push(self.reference("$s", self.counts.state)),
            else => self.push(self.reference("v", self.counts.value)),
        }
    }

    fn valueNode(self: *Generator, depth: u8) void {
        assert(depth <= depth_max);
        const value: Work = .{ .hole = .{ .kind = .value, .depth = depth } };
        const values: Work = .{ .hole = .{ .kind = .values, .depth = depth } };
        switch (self.random.uintLessThan(u8, 6)) {
            0 => self.pushAll(&.{ .{ .text = "(" }, value, .{
                .text = self.pick([]const u8, &operators),
            }, value, .{ .text = ")" } }),
            1 => self.pushAll(&.{ .{ .text = "(" }, value, .{ .text = " ? " }, value, .{
                .text = " : ",
            }, value, .{ .text = ")" } }),
            2 => self.pushAll(&.{ .{ .text = self.pick([]const u8, &builtins) }, values, .{
                .text = ")",
            } }),
            3 => self.pushAll(&.{ .{ .text = "{k: " }, value, .{ .text = ", n: " }, value, .{
                .text = "}",
            } }),
            4 => self.pushAll(&.{ values, .{ .text = self.pick([]const u8, &.{
                ".k", ".length", "[0]", "[1]",
            }) } }),
            else => self.push(values),
        }
    }

    fn componentLeaf(self: *Generator) void {
        assert(self.work_count < work_count_max);
        if (self.random.boolean()) return self.push(self.reference("c", self.counts.component));
        self.push(.{ .text = "Text(\"t\")" });
    }

    fn componentNode(self: *Generator, depth: u8) void {
        assert(depth <= depth_max);
        const value: Work = .{ .hole = .{ .kind = .value, .depth = depth } };
        const values: Work = .{ .hole = .{ .kind = .values, .depth = depth } };
        const children: Work = .{ .hole = .{ .kind = .children, .depth = depth } };
        switch (self.random.uintLessThan(u8, 7)) {
            0 => self.pushAll(&.{ .{ .text = "Stack(" }, children, .{ .text = ", \"row\")" } }),
            1 => self.pushAll(&.{ .{ .text = "Card(" }, value, .{ .text = ", " }, children, .{
                .text = ")",
            } }),
            2 => self.pushAll(&.{ .{ .text = "Text(" }, value, .{ .text = ")" } }),
            3 => self.pushAll(&.{ .{ .text = "Metric(\"m\", " }, value, .{ .text = ")" } }),
            4 => self.pushAll(&.{ .{ .text = "Col(\"c\", " }, values, .{ .text = ")" } }),
            5 => {
                const target = self.reference("$s", self.counts.state);
                self.pushAll(&.{
                    .{ .text = "Button(\"b\", Action([@Set(" },
                    target,
                    .{ .text = ", " },
                    value,
                    .{ .text = "), @ToAssistant(\"go\")]))" },
                });
            },
            else => self.pushAll(&.{ value, .{ .text = " ? " }, .{
                .hole = .{ .kind = .component, .depth = depth },
            }, .{ .text = " : " }, .{ .hole = .{ .kind = .component, .depth = depth } } }),
        }
    }
};

/// One run's observable result: the root tree and state as JSON, and the first limit.
const Output = struct {
    bytes: []u8,
    len: u32 = 0,
    overflow: bool = false,
    limit: ?evaluate.Limit = null,

    fn eql(self: *const Output, other: *const Output) bool {
        assert(self.len <= self.bytes.len);
        assert(other.len <= other.bytes.len);
        if (self.overflow != other.overflow or self.limit != other.limit) return false;
        return std.mem.eql(u8, self.bytes[0..self.len], other.bytes[0..other.len]);
    }
};

const Machine = struct {
    program: *Program,
    evaluator: *Evaluator,

    /// Builds and evaluates `source`, or returns the build error for damaged input.
    fn run(self: *Machine, source: []const u8, out: *Output) program_mod.Error!void {
        assert(source.len <= test_limits.program.source_bytes_max);
        assert(out.bytes.len == output_bytes_max);
        try self.program.build(source, "Stack");
        var items: [128]diagnostics.Diagnostic = undefined;
        var list: diagnostics.List = .{ .items = &items };
        diagnostics.collect(self.program, .{ .specs = specs, .functions = &.{} }, &list);
        const result = self.evaluator.run(self.program, &options);
        out.* = .{ .bytes = out.bytes, .limit = result.limit };
        var writer: std.Io.Writer = .fixed(out.bytes);
        writeOutput(self.evaluator, result.root, &writer) catch {
            out.overflow = true;
        };
        out.len = @intCast(writer.end);
        assert(out.len <= output_bytes_max);
    }
};

fn writeOutput(evaluator: *const Evaluator, root: evaluate.Value, writer: *std.Io.Writer) !void {
    assert(root.tag == .component or root.tag == .null_value);
    assert(evaluator.stateNames().len == evaluator.stateValues().len);
    try evaluate.writeJson(&evaluator.store, specs, root, writer);
    for (evaluator.stateNames(), evaluator.stateValues()) |name, value| {
        try writer.print("\n{s}=", .{name});
        try evaluate.writeJson(&evaluator.store, specs, value, writer);
    }
}

/// Damages a copy of `source`: cuts it, deletes a range, or writes junk bytes.
fn damage(random: std.Random, source: []const u8, out: *[source_bytes_max]u8) []const u8 {
    assert(source.len > 0);
    assert(source.len <= out.len);
    @memcpy(out[0..source.len], source);
    var len = source.len;
    const at = random.uintLessThan(usize, len);
    switch (random.uintLessThan(u8, 3)) {
        0 => len = at,
        1 => {
            const end = @min(len, at + 1 + random.uintLessThan(usize, 16));
            std.mem.copyForwards(u8, out[at..], out[end..len]);
            len -= end - at;
        },
        else => {
            const junk = "\"'([{}])$@?:=\n\\";
            for (out[at..@min(len, at + 4)]) |*byte| byte.* = junk[random.uintLessThan(u8, 16)];
        },
    }
    assert(len <= source.len);
    return out[0..len];
}

test "seeded programs: streaming equals batch, determinism, and damaged input" {
    const gpa = std.testing.allocator;
    const program = try gpa.create(Program);
    defer gpa.destroy(program);

    const evaluator = try gpa.create(Evaluator);
    defer gpa.destroy(evaluator);

    const buffers = try gpa.alloc(u8, output_bytes_max * 2);
    defer gpa.free(buffers);

    const sources = try gpa.create([2][source_bytes_max]u8);
    defer gpa.destroy(sources);

    program.initInPlace();
    evaluator.initInPlace();
    var machine: Machine = .{ .program = program, .evaluator = evaluator };
    var batch: Output = .{ .bytes = buffers[0..output_bytes_max] };
    var other: Output = .{ .bytes = buffers[output_bytes_max..] };
    var component_roots: u32 = 0;
    var seed = seed_first;
    while (seed < seed_first + seed_count) : (seed += 1) {
        errdefer std.debug.print("openui simulation: failing seed 0x{x}\n", .{seed});
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var generator = Generator.init(random, &sources[0]);
        const source = generator.generate();
        try machine.run(source, &batch);
        try std.testing.expectEqual(@as(?evaluate.Limit, null), batch.limit);
        component_roots += @intFromBool(std.mem.startsWith(u8, batch.bytes[0..batch.len], "{"));
        try streamThenCompare(&machine, random, source, &batch, &other);
        for (0..mutation_count) |_| {
            const damaged = damage(random, source, &sources[1]);
            machine.run(damaged, &batch) catch continue;
            try machine.run(damaged, &other);
            try std.testing.expect(batch.eql(&other));
        }
    }
    // Most generated roots are Stacks; a generator that only made null roots would pass
    // every other check vacuously.
    try std.testing.expect(component_roots * 2 > seed_count);
}

/// Builds prefixes at sorted random cuts on the reused machine, then the whole text,
/// which must match the fresh batch result byte for byte.
fn streamThenCompare(
    machine: *Machine,
    random: std.Random,
    source: []const u8,
    batch: *const Output,
    other: *Output,
) !void {
    assert(source.len > 0);
    assert(batch.len <= output_bytes_max);
    var cuts: [cut_count_max]usize = undefined;
    const count = random.uintAtMost(u32, cut_count_max);
    for (cuts[0..count]) |*cut| cut.* = random.uintAtMost(usize, source.len);
    std.mem.sort(usize, cuts[0..count], {}, std.sort.asc(usize));
    for (cuts[0..count]) |cut| try machine.run(source[0..cut], other);
    try machine.run(source, other);
    if (!batch.eql(other)) {
        std.debug.print("openui simulation: streamed result differs for:\n{s}\n", .{source});
        return error.StreamingDiffers;
    }
}
