//! One shared history per pair: one sequential write of at most 128 bytes per step.
//! Only a failure reads the last eight slots and formats a report, well within the
//! soak runner's 16 KiB stderr tail. No slices into reusable action storage survive.
const std = @import("std");
const assert = std.debug.assert;
const Workload = @import("vopr_workload.zig").Workload;
const invariants = @import("vopr_invariants.zig");

const recent_count_max = 8;
const action_bytes_max = 128;
pub const report_bytes_max = 4096;

/// Only these symbolic components identify a check. Never include a record position,
/// element id, formatted value, or replay coordinate in the reducer's comparison.
pub const Identity = struct {
    check: enum {
        paired,
        rebuild,
        pending_room,
        quiescence,
        events_after_tick,
        frame_regression,
        render_phase,
    },
    subject: []const u8 = "",
    field: []const u8 = "",

    pub fn eql(self: *const Identity, other: *const Identity) bool {
        return self.check == other.check and std.mem.eql(u8, self.subject, other.subject) and
            std.mem.eql(u8, self.field, other.field);
    }
};

pub const Failure = struct {
    id: Identity,
    expected: invariants.Difference.Value,
    actual: invariants.Difference.Value,
    index: ?u32 = null,
    element: ?u64 = null,
    rebuilt_frame: ?u64 = null,

    pub fn init(id: *const Identity, expected: anytype, actual: anytype) Failure {
        assert(id.field.len == 0 or id.subject.len > 0);
        return .{ .id = id.*, .expected = .of(expected), .actual = .of(actual) };
    }

    pub fn rebuild(diff: *const invariants.Difference) Failure {
        assert(diff.frame_number_before < diff.frame_number_after);
        return .{
            .id = .{ .check = .rebuild, .subject = @tagName(diff.subject), .field = diff.field },
            .expected = diff.before,
            .actual = diff.after,
            .index = if (diff.index == @import("gooey").internals.records.index_none)
                null
            else
                diff.index,
            .element = @backingInt(diff.id),
            .rebuilt_frame = diff.frame_number_after,
        };
    }
};

const Recent = struct {
    bytes: [action_bytes_max]u8,
    len: u8,
};

pub const Context = struct {
    workload: Workload,
    seed: u64,
    step: u32 = 0,
    count: u32 = 0,
    recent: [recent_count_max]Recent = undefined,

    pub fn remember(self: *Context, action: anytype) void {
        assert(self.count == self.step);
        assert(self.count < std.math.maxInt(u32));
        const slot = &self.recent[self.count % recent_count_max];
        var writer: std.Io.Writer = .fixed(&slot.bytes);
        writer.print("{f}", .{action.*}) catch {
            assert(writer.end == action_bytes_max);
            @memcpy(slot.bytes[action_bytes_max - 3 ..], "...");
        };
        slot.len = @intCast(writer.end);
        self.count += 1;
    }
};

pub const State = struct {
    now_ns: u64,
    frame: u64,
    draws: u64,
    focus: u64,
    focus_visible: bool,
    modal_hit_start: u32,
    queued: u32,
    flip_pending: bool,
};

/// Keep the first line machine-readable. Subsequent lines are for people; replace
/// control characters so payloads cannot introduce a second failure header.
pub fn format(
    buffer: *[report_bytes_max]u8,
    context: *const Context,
    state: *const State,
    failure: *const Failure,
) []const u8 {
    assert(context.count >= context.step);
    assert(context.count - context.step <= 1);
    var writer: std.Io.Writer = .fixed(buffer);
    write(&writer, context, state, failure) catch {
        assert(writer.end == buffer.len);
        @memcpy(buffer[buffer.len - 4 ..], "...\n");
    };
    return writer.buffered();
}

fn write(
    writer: *std.Io.Writer,
    context: *const Context,
    state: *const State,
    failure: *const Failure,
) !void {
    const id = &failure.id;
    try writer.print("vopr-failure-v1 id={t}", .{id.check});
    if (id.subject.len > 0) try writer.print(".{s}", .{id.subject});
    if (id.field.len > 0) try writer.print(".{s}", .{id.field});
    try writer.print(" workload={t} seed={d} step={d} now_ns={d}\n", .{
        context.workload, context.seed, context.step, state.now_ns,
    });
    try writer.print("  frame={d} draws={d} focus={x} focus_visible={} modal_hit_start={d}" ++
        " queued={d} flip_pending={}", .{
        state.frame,  state.draws,        state.focus, state.focus_visible, state.modal_hit_start,
        state.queued, state.flip_pending,
    });
    if (failure.rebuilt_frame) |frame| try writer.print(" rebuilt_frame={d}", .{frame});
    if (failure.index) |index| try writer.print(" index={d}", .{index});
    if (failure.element) |element| try writer.print(" element={x}", .{element});
    try writer.writeAll("\n  expected: ");
    try write_line(writer, failure.expected.slice());
    try writer.writeAll("  actual: ");
    try write_line(writer, failure.actual.slice());
    try writer.writeAll("  recent:\n");
    for (context.count -| recent_count_max..context.count) |index| {
        const slot = &context.recent[index % recent_count_max];
        assert(slot.len <= slot.bytes.len);
        try writer.print("    {d}: ", .{index});
        try write_line(writer, slot.bytes[0..slot.len]);
    }
}

fn write_line(writer: *std.Io.Writer, bytes: []const u8) !void {
    assert(bytes.len <= report_bytes_max);
    for (bytes) |byte| try writer.writeByte(if (std.ascii.isControl(byte)) '?' else byte);
    try writer.writeByte('\n');
}

// Reuse one input buffer past the history boundary. A retained slice would show the
// last text in every slot, and a raw newline could forge a second header.
test "the failure header is stable and recent actions are bounded owned snapshots" {
    const testing = std.testing;
    const Action = @import("vopr.zig").Action;
    const failure: Failure = .init(&.{ .check = .paired, .subject = "draw_count" }, 11, 12);
    const state: State = .{
        .now_ns = 123,
        .frame = 10,
        .draws = 11,
        .focus = 0xab,
        .focus_visible = true,
        .modal_hit_start = 3,
        .queued = 1,
        .flip_pending = false,
    };
    var buffer: [report_bytes_max]u8 = undefined;
    var context: Context = .{ .workload = .todo, .seed = 1 };
    const empty = format(&buffer, &context, &state, &failure);
    try testing.expect(std.mem.startsWith(
        u8,
        empty,
        "vopr-failure-v1 id=paired.draw_count workload=todo seed=1 step=0 now_ns=123\n",
    ));
    try testing.expect(std.mem.endsWith(u8, empty, "  expected: 11\n  actual: 12\n  recent:\n"));
    var text = "0\n".*;
    const action: Action = .{ .text = &text };
    for (0..recent_count_max) |index| {
        context.step = @intCast(index);
        text[0] = '0' + @as(u8, @intCast(index));
        context.remember(&action);
    }
    const full = format(&buffer, &context, &state, &failure);
    try testing.expect(std.mem.containsAtLeast(u8, full, 1, "    0: text \"0?\"\n"));
    try testing.expect(std.mem.endsWith(u8, full, "    7: text \"7?\"\n"));
    context.seed = 42;
    context.step += 1;
    const payload: [action_bytes_max + 1]u8 = @splat('x');
    const long: Action = .{ .text = &payload };
    context.remember(&long);
    const wrapped = format(&buffer, &context, &state, &failure);
    try testing.expect(std.mem.startsWith(
        u8,
        wrapped,
        "vopr-failure-v1 id=paired.draw_count workload=todo seed=42 step=8 now_ns=123\n",
    ));
    try testing.expect(std.mem.containsAtLeast(u8, wrapped, 1, "frame=10 draws=11 focus=ab"));
    try testing.expect(std.mem.containsAtLeast(u8, wrapped, 1, "recent:\n    1: text \"1?\""));
    try testing.expectEqual(recent_count_max, std.mem.count(u8, wrapped, ": text "));
    try testing.expect(std.mem.endsWith(u8, wrapped, "...\n"));
}
