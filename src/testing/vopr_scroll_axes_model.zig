//! A stationary capture target above a two-axis viewport. Scrolling never moves the
//! target, so a lost cancellation cannot hide behind a release missing its button.
const std = @import("std");
const gooey = @import("gooey");
const vopr = @import("vopr.zig");
const events = @import("vopr_events.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Window = gooey.internals.window.Window;
const ScrollState = gooey.internals.window.ScrollState;
const ElementId = gooey.internals.records.ElementId;
const button_id = ElementId.root.child(.{ .name = "button" });
const viewport_id = ElementId.root.child(.{ .name = "viewport" });

pub const App = gooey.App(State, render, .{
    .title = "Scroll axes",
    .width = 400,
    .height = 320,
    .limits = .small,
});

const State = struct {
    begins: u32 = 0,
    moves: u32 = 0,
    cancels: u32 = 0,
    ends: u32 = 0,
    clicks: u32 = 0,

    pub fn capture(self: *State, effects: *gooey.Effects) void {
        const drag = effects.pointerDrag().?;
        assert(drag.button == .left);
        switch (drag.phase) {
            .begin => self.begins += 1,
            .move => self.moves += 1,
            .cancel => self.cancels += 1,
            .end => self.ends += 1,
        }
    }

    pub fn activate(self: *State) void {
        self.clicks += 1;
    }
};

fn render(cx: *gooey.Cx) void {
    cx.render(ui.box(.{
        .key = .{ .name = "button" },
        .style = .{ .width = .{ .fixed = 160 }, .height = .{ .fixed = 64 } },
        .on_pointer_drag = cx.on(State.capture, .{}),
        .on_click = cx.on(State.activate, .{}),
        .a11y = .{ .role = .button, .label = "Activate" },
    }, .{}));
    cx.render(ui.box(.{
        .key = .{ .name = "viewport" },
        .style = .{
            .width = .{ .fixed = 320 },
            .height = .{ .fixed = 192 },
            .scroll = .{ .x = true, .y = true },
        },
    }, .{ui.box(.{ .style = .{
        .width = .{ .fixed = 631 },
        .height = .{ .fixed = 365 },
    } }, .{})}));
}

pub fn contact(down: bool) vopr.Action.Pointer {
    return .{
        .kind = if (down) .release else .press,
        .button = .left,
        .x = 51,
        .y = 29,
        .click_count = 1,
        .releases_held = false,
    };
}

pub const deltas = [_]events.Point{
    .{ .x = 37, .y = 0 },   .{ .x = -19, .y = 0 },
    .{ .x = 0, .y = 23 },   .{ .x = 0, .y = -41 },
    .{ .x = 67, .y = -13 }, .{ .x = -29, .y = 47 },
    .{ .x = 312, .y = 0 },  .{ .x = -312, .y = 0 },
    .{ .x = 0, .y = 174 },  .{ .x = 0, .y = -174 },
};

// One sequential pass over at most 256 entries (3 KiB) per drain, one retained lookup,
// three layout boxes, one accessible button and two scrollbars. No asset or worker work.
const pending_max = App.limits.events.queue_count_max;
const Device = enum { mouse, touch };
const Pending = union(enum) { down: Device, up: Device, cancel, wheel: events.Point };
comptime {
    assert(@sizeOf(Pending) * pending_max <= 3072);
    assert(App.limits.events.touch_count_max >= 1);
}

pub const Model = struct {
    pending: [pending_max]Pending,
    count: u32,
    owner: ?Device,
    mouse_preserved: bool,
    recovering: bool,
    offset: events.Point,
    expected: State,
    counts: Stats,

    pub const touch_as_pointer = true;
    pub const action_kinds: []const vopr.ActionKind = &.{
        .pointer, .cancel, .scroll, .tick_main, .present,
    };

    pub const Stats = struct {
        touch_cancels: u32 = 0,
        mouse_preserved: u32 = 0,
        mouse_completed: u32 = 0,
        recoveries: u32 = 0,
        horizontal: u32 = 0,
        vertical: u32 = 0,
        diagonal: u32 = 0,
        left_clamps: u32 = 0,
        right_clamps: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("mouse preserved {d}, completed {d}; ", .{
                self.mouse_preserved, self.mouse_completed,
            });
            try writer.print("{d} touch cancels, {d} recoveries; x only {d}, y only {d}, " ++
                "diagonal {d}, clamped left {d}, right {d}", .{
                self.touch_cancels, self.recoveries,  self.horizontal,   self.vertical,
                self.diagonal,      self.left_clamps, self.right_clamps,
            });
        }
    };

    pub fn init(self: *Model) void {
        self.count = 0;
        self.owner = null;
        self.mouse_preserved = false;
        self.recovering = false;
        self.offset = .{ .x = 0, .y = 0 };
        self.expected = .{};
        self.counts = .{};
    }

    pub fn stats(self: *const Model) Stats {
        assert(self.counts.recoveries <= self.counts.touch_cancels);
        assert(self.counts.mouse_completed <= self.counts.mouse_preserved);
        return self.counts;
    }

    pub fn pendingRoom(self: *const Model) u32 {
        assert(self.count <= pending_max);
        return pending_max - self.count;
    }

    pub fn queue(self: *Model, action: vopr.Action) void {
        assert(self.count < pending_max);
        if (action == .scroll) {
            const delta: events.Point = .{ .x = action.scroll.delta_x, .y = action.scroll.delta_y };
            // The queue adds adjacent wheel deltas before the router clamps either axis.
            if (self.count > 0) {
                const last = &self.pending[self.count - 1];
                if (last.* == .wheel) {
                    last.wheel.x += delta.x;
                    last.wheel.y += delta.y;
                    return;
                }
            }
            self.pending[self.count] = .{ .wheel = delta };
        } else {
            const device: Device = if (action == .drag) .mouse else .touch;
            if (action == .cancel) assert(action.cancel.kind == .touch_cancelled);
            const lowered = events.lower(&action);
            const input = lowered.slice();
            self.pending[self.count] = switch (input[input.len - 1]) {
                .down => .{ .down = device },
                .up => .{ .up = device },
                .pointer_cancelled => .cancel,
                else => unreachable,
            };
        }
        self.count += 1;
    }

    pub fn beginDrain(self: *Model, window: *Window) void {
        assert(window.phase == .idle);
        assert(window.queue.count >= self.count);
        // Credit only isolated cancels of observed captures. Mixed batches still
        // have to match every callback, including the drag before each release.
        if (self.count != 1 or self.owner == null) return;
        if (self.pending[0] != .cancel) return;
        assert(window.capture.id == button_id);
        assert(window.queue.pending()[0].input == .touch_cancelled);
        if (self.owner == .mouse) {
            assert(window.touch.mode == .idle);
            if (!self.mouse_preserved) self.counts.mouse_preserved += 1;
            self.mouse_preserved = true;
            return;
        }
        assert(window.touch.mode == .pointer);
        self.counts.touch_cancels += 1;
        self.recovering = true;
    }

    pub fn endDrain(self: *Model, window: *Window, published: bool) void {
        _ = published;
        assert(window.phase == .idle);
        for (self.pending[0..self.count]) |event| switch (event) {
            .down => |device| {
                assert(self.owner == null);
                self.owner = device;
                self.expected.begins += 1;
            },
            .up => |device| {
                assert(self.owner == device);
                self.owner = null;
                self.expected.moves += 1;
                self.expected.ends += 1;
                self.expected.clicks += 1;
                if (device == .mouse) {
                    if (self.mouse_preserved) self.counts.mouse_completed += 1;
                    self.mouse_preserved = false;
                } else {
                    if (self.recovering) self.counts.recoveries += 1;
                    self.recovering = false;
                }
            },
            .cancel => if (self.owner == .touch) {
                self.owner = null;
                self.expected.cancels += 1;
                if (self.count != 1) self.recovering = false;
            },
            .wheel => |delta| self.wheel(delta),
        };
        self.count = 0;
        assert(window.touch.count == @intFromBool(self.owner == .touch));
        const mode: @TypeOf(window.touch.mode) = if (self.owner == .touch) .pointer else .idle;
        assert(window.touch.mode == mode);
        assert(window.capture.id == if (self.owner != null) button_id else .root);
        assert((window.press_len > 0) == (self.owner != null));
        const scroll = window.retained.findConst(ScrollState, viewport_id) orelse {
            assert(window.rendered().frame_number == 0);
            return;
        };
        if (scroll.offset_x != self.offset.x or scroll.offset_y != self.offset.y) {
            std.debug.panic("vopr scroll_axes: offset ({d}, {d}), expected ({d}, {d})", .{
                scroll.offset_x, scroll.offset_y, self.offset.x, self.offset.y,
            });
        }
    }

    fn wheel(self: *Model, delta: events.Point) void {
        // Use fixture dimensions, never the implementation's limits or wheel helpers.
        const before = self.offset;
        const x = before.x + delta.x;
        const y = before.y + delta.y;
        self.offset.x = std.math.clamp(x, 0, 631 - 320);
        self.offset.y = std.math.clamp(y, 0, 365 - 192);
        // Credit only offsets visible at a drain boundary, with no intervening wheel.
        if (self.count != 1) return;
        const moved_x = self.offset.x != before.x;
        const moved_y = self.offset.y != before.y;
        if (moved_x and delta.y == 0 and before.y > 0) self.counts.horizontal += 1;
        if (moved_y and delta.x == 0 and before.x > 0) self.counts.vertical += 1;
        if (moved_x and moved_y and @abs(delta.x) != @abs(delta.y)) self.counts.diagonal += 1;
        if (moved_x and x < 0) self.counts.left_clamps += 1;
        if (moved_x and x > 311) self.counts.right_clamps += 1;
    }

    pub fn check(self: *const Model, state: *const State, step: u64) void {
        if (std.meta.eql(self.expected, state.*)) return;
        std.debug.panic("vopr scroll_axes: step {d}: callbacks {any}, expected {any}", .{
            step, state.*, self.expected,
        });
    }
};

test "a cancelled finger lifting during the next capture cannot activate or end it" {
    const V = vopr.Vopr(App, Model);

    const instance = try std.testing.allocator.create(V);
    defer std.testing.allocator.destroy(instance);

    const bytes: [64]u8 = @splat(0);
    var smith: std.testing.Smith = .{ .in = &bytes };
    try instance.initInPlace(std.testing.allocator, std.testing.io, &smith);
    defer instance.deinit();

    const press = contact(false);
    instance.perform(.{ .pointer = press });
    instance.quiesce();
    const old_id = instance.finger.?;
    instance.perform(.{ .cancel = .{ .kind = .touch_cancelled, .key_held = null } });
    instance.quiesce();
    try std.testing.expect(instance.finger == null);
    const state = &instance.driver.app.state;
    try std.testing.expectEqual(1, state.cancels);
    try std.testing.expectEqual(0, state.clicks);

    instance.perform(.{ .pointer = press });
    instance.quiesce();
    try std.testing.expect(instance.finger.? != old_id);
    instance.driver.deliver(.{ .touch_up = .{
        .id = old_id,
        .position = .{ .x = press.x, .y = press.y },
        .time_ns = instance.driver.now_ns,
    } });
    instance.quiesce();
    try std.testing.expectEqual(0, state.clicks);
    try std.testing.expectEqual(0, state.ends);
    instance.perform(.{ .pointer = contact(true) });
    instance.quiesce();
    try std.testing.expectEqual(1, state.clicks);
    try std.testing.expectEqual(1, instance.model.stats().recoveries);
}
