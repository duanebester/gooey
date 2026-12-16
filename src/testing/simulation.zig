//! Bounded headless scripts. See docs/simulation.md for the resource sketch.
const std = @import("std");
const assert = std.debug.assert;
const backend = @import("test_backend.zig");
const input = @import("../input/mod.zig");
const records = @import("../core/records.zig");
const Window = @import("../core/window.zig").Window;
const Role = @import("../accessibility/types.zig").Role;

pub const Step = union(enum) {
    click: struct { x: u16, y: u16 },
    text: []const u8,
    key: input.KeyCode,
    expect: struct {
        role: Role,
        focused: ?bool = null,
        name: ?[]const u8 = null,
        value: ?[]const u8 = null,
    },
    absent: Role,
};

/// Run a Zig test against the displayed accessibility tree. Each role must be unique.
/// The seed varies virtual input timing. Expectations consume neither time nor randomness.
pub fn simulate(comptime App: type, seed: u64, comptime steps: []const Step) !void {
    comptime {
        assert(@sizeOf(Step) <= 64);
        if (App.window_count != 1) @compileError("simulation requires one window");
        if (steps.len == 0 or steps.len > 64) @compileError("simulation requires 1 to 64 steps");
        switch (steps[steps.len - 1]) {
            .expect, .absent => {},
            else => @compileError("end simulation with an expectation"),
        }
        // KeyCode.from can visit every named tag for each of the 63 input steps.
        @setEvalBranchQuota(64 * (@typeInfo(input.KeyCode).@"enum".field_names.len + 16));
        for (steps) |step| switch (step) {
            .text => |text| {
                if (text.len > App.limits.events.text_bytes_max) {
                    @compileError("simulation text exceeds events.text_bytes_max");
                }
            },
            .key => |key| {
                if (input.KeyCode.from(@backingInt(key)) == .unknown) {
                    @compileError("unknown simulation key");
                }
            },
            else => {},
        };
    }

    const app = try std.testing.allocator.create(App);
    defer std.testing.allocator.destroy(app);

    try app.initHeadless(std.testing.allocator, std.testing.io, .{
        .scale_factor = 2,
        .image_decodes = .stepped,
        .job_runs = .stepped,
    });
    defer app.deinitHeadless();

    var random = std.Random.SplitMix64.init(seed);
    var now_ns: u64 = 0;
    var index: u32 = 0;
    errdefer std.debug.print("simulate seed {d} step {d} at {d} ns\n", .{
        seed, index, now_ns,
    });
    try settle(app, now_ns);
    for (steps) |*step| {
        index += 1;
        assert(index <= 64);
        switch (step.*) {
            .expect, .absent => try check(app.window.rendered(), step),
            else => {
                try deliver(&app.window, step);
                now_ns += (1 + (random.next() & 15)) * std.time.ns_per_ms;
                try settle(app, now_ns);
            },
        }
    }
}

fn settle(app: anytype, now_ns: u64) !void {
    assert(app.guard.lifecycle == .running);
    assert(now_ns >= app.window.now_ns);
    for (0..backend.quiescence_round_max) |_| {
        app.tick(now_ns);
        if (backend.busy_reason(&app.window, now_ns) == null) return;
    }
    return error.SimulationNotIdle;
}

fn deliver(window: *Window, step: *const Step) !void {
    const queue = &window.queue;
    assert(queue.count == 0);
    assert(queue.events.len >= 2);
    switch (step.*) {
        .click => |point| {
            const mouse: input.MouseEvent = .{
                .position = .{ .x = @floatFromInt(point.x), .y = @floatFromInt(point.y) },
                .button = .left,
                .click_count = 1,
                .modifiers = .{},
            };
            queue.push(.{ .input = .{ .mouse_down = mouse } });
            queue.push(.{ .input = .{ .mouse_up = mouse } });
        },
        .key => |key| {
            const event: input.KeyEvent = .{
                .key = key,
                .modifiers = .{},
                .characters = null,
                .characters_ignoring_modifiers = null,
                .is_repeat = false,
            };
            queue.push(.{ .input = .{ .key_down = event } });
            queue.push(.{ .input = .{ .key_up = event } });
        },
        .text => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            queue.push(.{ .input = .{ .text_input = .{ .text = text } } });
        },
        .expect, .absent => unreachable,
    }
    assert(queue.count == @as(u32, if (step.* == .text) 1 else 2));
}

fn check(frame: *const records.Frame, step: *const Step) !void {
    assert(frame.frame_number > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    const role = if (step.* == .absent) step.absent else step.expect.role;
    errdefer std.debug.print("{t} {t}\n", .{ std.meta.activeTag(step.*), role });
    var match: ?*const records.A11yNode = null;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != role) continue;
        if (step.* == .absent) return error.UnexpectedRole;
        if (match != null) return error.AmbiguousRole;
        match = node;
    }
    if (step.* == .absent) return;
    const expected = &step.expect;
    const node = match orelse return error.MissingRole;
    if (expected.focused) |focused| {
        if (focused != node.state.focused) {
            std.debug.print("expected focused={}, got {}\n", .{ focused, node.state.focused });
            return error.FocusMismatch;
        }
    }
    if (expected.name) |name| {
        const actual = frame.text(node.name) orelse "";
        if (!std.mem.eql(u8, name, actual)) {
            std.debug.print("expected {d} name bytes, got {d}\n", .{ name.len, actual.len });
            return error.NameMismatch;
        }
    }
    if (expected.value) |value| {
        const actual = frame.text(node.value) orelse "";
        if (!std.mem.eql(u8, value, actual)) {
            std.debug.print("expected {d} value bytes, got {d}\n", .{ value.len, actual.len });
            return error.ValueMismatch;
        }
    }
}
