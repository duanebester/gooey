//! Edit-mode merge (language.md, section 7): folds a patch reply into the current program
//! by statement name and returns the merged program as text, as upstream lang-core's
//! `mergeStatements` does. Merge once the patch has finished streaming; a half-written
//! `root` would remove statements it cannot reach yet.
//!
//! - A patch statement replaces the one with its name, or is appended when the name is new.
//! - A top-level `name = null` deletes the statement, state declarations included.
//! - With a `root` statement, value statements it cannot reach are then removed. State
//!   declarations, queries, mutations, and what their arguments reach are kept: removal
//!   uses the program's orphan rule (section 2.3), which section 7 names. Upstream walks
//!   only from `root`, so it also drops an unreferenced query; this follows the spec.
//! - With no statements in the current program the patch is returned as it is, and with
//!   none in the patch the current program is, as upstream does.
//!
//! Both texts are read with sections 1.2 and 1.4, so prose around an `openui` fence and
//! comments are ignored. A statement whose value is missing an operand is not a statement
//! (section 4, rule 2), so it neither replaces nor deletes anything.
//!
//! Resource sketch, for this package's test budget: two programs (about 200 KiB each), the merged
//! text (16 KiB), and the name order (2 KiB), all reserved when the merger is created.
//! Work per merge: three program builds, and one name comparison per pair of statements,
//! at most 256 × 512 short comparisons.
const std = @import("std");
const test_limits = @import("test_limits.zig").limits;
const program_mod = @import("program.zig");

const assert = std.debug.assert;

pub const Error = program_mod.Error || error{OutputTooLarge};

pub fn Merger(comptime limits: program_mod.Limits) type {
    const Program = program_mod.Program(limits);
    return struct {
        current: Program,
        patch: Program,
        /// Merged statements in program order, each taken from `current` or `patch`.
        order: [limits.statement_count_max]Slot,
        order_count: u32,
        /// The merged text before unreachable statements are removed.
        text: [limits.source_bytes_max]u8,

        const Self = @This();
        const Source = enum(u8) { current, patch };
        const Slot = struct { source: Source, index: u32 };

        /// Large: create it on the heap during initialization and initialize it here.
        pub noinline fn initInPlace(self: *Self) void {
            self.current.initInPlace();
            self.patch.initInPlace();
            self.order_count = 0;
            assert(self.current.statement_count == 0);
            assert(self.patch.statement_count == 0);
        }

        /// Merges `patch_source` into `existing` and writes the merged program to `out`,
        /// one statement per line. Returns the written part of `out`.
        pub fn merge(
            self: *Self,
            existing: []const u8,
            patch_source: []const u8,
            out: []u8,
        ) Error![]const u8 {
            assert(out.len > 0);
            try self.current.build(existing, null);
            try self.patch.build(patch_source, null);
            if (self.current.statement_count == 0) return writeAll(&self.patch, out);
            if (self.patch.statement_count == 0) {
                if (existing.len > out.len) return error.OutputTooLarge;
                @memcpy(out[0..existing.len], existing);
                return out[0..existing.len];
            }
            self.order_count = 0;
            for (0..self.current.statement_count) |index| {
                try self.place(.{ .source = .current, .index = @intCast(index) });
            }
            for (0..self.patch.statement_count) |index| {
                const slot: Slot = .{ .source = .patch, .index = @intCast(index) };
                if (self.deletes(slot.index)) self.remove(slot) else try self.place(slot);
            }
            const merged = try self.writeOrder();
            // Reread the merged text so reachability sees the final program.
            try self.current.build(merged, null);
            const result = try writeReachable(&self.current, out);
            assert(result.len <= out.len);
            return result;
        }

        fn program(self: *const Self, source: Source) *const Program {
            return switch (source) {
                .current => &self.current,
                .patch => &self.patch,
            };
        }

        fn nameOf(self: *const Self, slot: Slot) []const u8 {
            return self.program(slot.source).nameOf(slot.index);
        }

        /// The ordinal of the slot holding `name`; the order holds each name once.
        fn find(self: *const Self, name: []const u8) ?u32 {
            assert(name.len > 0);
            assert(self.order_count <= self.order.len);
            for (self.order[0..self.order_count], 0..) |slot, ordinal| {
                if (std.mem.eql(u8, self.nameOf(slot), name)) return @intCast(ordinal);
            }
            return null;
        }

        /// Replaces the statement with the slot's name in place, or appends it, so a name
        /// keeps its first position and its last definition (section 2.4).
        fn place(self: *Self, slot: Slot) Error!void {
            const name = self.nameOf(slot);
            if (self.find(name)) |ordinal| {
                self.order[ordinal] = slot;
                return;
            }
            if (self.order_count == self.order.len) return error.StatementCapacityExhausted;
            self.order[self.order_count] = slot;
            self.order_count += 1;
            assert(self.find(name).? == self.order_count - 1);
        }

        /// Deletes the statement with the slot's name, keeping the others' order.
        fn remove(self: *Self, slot: Slot) void {
            const ordinal = self.find(self.nameOf(slot)) orelse return;
            assert(ordinal < self.order_count);
            const tail = self.order[ordinal + 1 .. self.order_count];
            std.mem.copyForwards(Slot, self.order[ordinal .. self.order_count - 1], tail);
            self.order_count -= 1;
            assert(self.find(self.nameOf(slot)) == null);
        }

        /// A top-level `name = null` in the patch.
        fn deletes(self: *const Self, index: u32) bool {
            assert(index < self.patch.statement_count);
            const value = self.patch.statement_table[index].value;
            assert(value < self.patch.pool.node_count);
            return self.patch.nodes[value].kind == .null_value;
        }

        /// Writes the ordered statements to `text`, one per line.
        fn writeOrder(self: *Self) Error![]const u8 {
            var used: u32 = 0;
            for (self.order[0..self.order_count]) |slot| {
                const source = self.program(slot.source).sourceOf(slot.index);
                used = append(&self.text, used, source) catch return error.SourceTooLarge;
            }
            assert(used <= self.text.len);
            return self.text[0..used];
        }

        fn writeAll(from: *const Program, out: []u8) Error![]const u8 {
            var used: u32 = 0;
            for (0..from.statement_count) |index| {
                used = try append(out, used, from.sourceOf(@intCast(index)));
            }
            assert(used <= out.len);
            return out[0..used];
        }

        /// With a `root` statement, keeps what the orphan rule keeps; without one, keeps all.
        fn writeReachable(from: *const Program, out: []u8) Error![]const u8 {
            if (from.entry) |entry| assert(std.mem.eql(u8, from.nameOf(entry), "root"));
            var used: u32 = 0;
            for (0..from.statement_count) |index| {
                if (from.isOrphan(@intCast(index))) continue;
                used = try append(out, used, from.sourceOf(@intCast(index)));
            }
            assert(used <= out.len);
            return out[0..used];
        }
    };
}

/// Appends one statement, after a newline unless it is the first.
fn append(out: []u8, used: u32, statement: []const u8) error{OutputTooLarge}!u32 {
    assert(used <= out.len);
    assert(statement.len > 0);
    const separator: u32 = @intFromBool(used > 0);
    if (out.len - used < separator + statement.len) return error.OutputTooLarge;
    if (separator == 1) out[used] = '\n';
    const start = used + separator;
    @memcpy(out[start..][0..statement.len], statement);
    return start + @as(u32, @intCast(statement.len));
}

const TestMerger = Merger(test_limits.program);

fn testMerge(merger: *TestMerger, existing: []const u8, patch: []const u8) ![]const u8 {
    const out = struct {
        var buffer: [512]u8 = undefined;
    };
    return merger.merge(existing, patch, &out.buffer);
}

// Goal: removal follows the orphan rule, not a walk from `root` alone. Method: `q` is a
// query nothing references, and its argument reaches `arg`; both survive, while `gone`,
// which only the deleted `old` referenced, is removed. The patch's prose is ignored.
test "merge keeps queries and their arguments, removes newly unreachable values" {
    const merger = try std.testing.allocator.create(TestMerger);
    defer std.testing.allocator.destroy(merger);

    merger.initInPlace();
    const existing =
        \\root = Stack([old])
        \\old = Card("x", [gone])
        \\gone = Text("g")
        \\q = Query("tool", {id: arg}, [])
        \\arg = "7"
    ;
    const patch = "Done.\n```openui\nroot = Stack([Text(\"n\")])\nold = null\n```\n";
    const merged = try testMerge(merger, existing, patch);
    const want = "root = Stack([Text(\"n\")])\nq = Query(\"tool\", {id: arg}, [])\narg = \"7\"";
    try std.testing.expectEqualStrings(want, merged);
}

// Goal: the edges upstream special-cases, and the output bound. Method: an empty current
// program returns the patch, an empty patch returns the current text, and a buffer one
// byte short of the merged text fails with `OutputTooLarge` instead of truncating.
test "merge edges: empty sides and an output one byte short" {
    const merger = try std.testing.allocator.create(TestMerger);
    defer std.testing.allocator.destroy(merger);

    merger.initInPlace();
    const patch_only = try testMerge(merger, "", "a = 1\nb = null");
    try std.testing.expectEqualStrings("a = 1\nb = null", patch_only);
    const current_only = try testMerge(merger, "a = 1 // kept", "Hi");
    try std.testing.expectEqualStrings("a = 1 // kept", current_only);
    const existing = "root = Stack([a])\na = Text(\"A\")";
    const patch = "a = Text(\"A2\")";
    const want = "root = Stack([a])\na = Text(\"A2\")";
    var exact: [want.len]u8 = undefined;
    try std.testing.expectEqualStrings(want, try merger.merge(existing, patch, &exact));
    var short: [want.len - 1]u8 = undefined;
    const over = merger.merge(existing, patch, &short);
    try std.testing.expectError(error.OutputTooLarge, over);
}
