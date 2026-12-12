//! The example's pulse requests the next display frame immediately. Give the simulated
//! display a 16 ms refresh interval so a frozen clock cannot spin on that request.
//! One timer, one callback per tick at most, and constant bookkeeping per instance.
const std = @import("std");
const gooey = @import("gooey");
const example = @import("animation_example");
const vopr = @import("vopr.zig");
const Window = gooey.internals.window.Window;
const assert = std.debug.assert;
const refresh_ms = 16;
const refresh_ns = refresh_ms * std.time.ns_per_ms;

pub const App = gooey.App(example.State, render, .{
    .title = "Animation clock",
    .width = example.App.width,
    .height = example.App.height,
    .limits = example.App.limits,
});

fn render(cx: *gooey.Cx) void {
    const state = cx.state(example.State);
    state.pulse = true;
    state.increment();
    example.render(cx);

    // Pace only the example's immediate request. Leave scheduling, firing and consuming
    // the resulting timer to the real requestRenderAfter and tickMain paths.
    const window = gooey.internals.cx.windowOf(cx);
    assert(window.build_deadline_ns == cx.now());
    window.build_deadline_ns = gooey.internals.window.deadline_none;
    cx.requestRenderAfter(refresh_ms);
}

pub const AnimationModel = struct {
    deadline_ns: u64,
    callbacks: u32,
    blocked: bool,
    observed: enum { fresh, repeated, before, deferred },
    counts: Stats,

    pub const action_kinds: []const vopr.ActionKind = &.{ .wait_ns, .tick_main, .present };

    pub const Stats = struct {
        before: u32 = 0,
        exact: u32 = 0,
        after: u32 = 0,
        repeated: u32 = 0,
        deferred: u32 = 0,

        pub fn format(self: *const Stats, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("before {d}, exact {d}, after {d}, repeated {d}, deferred {d}", .{
                self.before, self.exact, self.after, self.repeated, self.deferred,
            });
        }
    };

    pub fn init(self: *AnimationModel) void {
        self.deadline_ns = 0;
        self.callbacks = 0;
        self.blocked = false;
        self.observed = .fresh;
        self.counts = .{};
    }

    pub fn stats(self: *const AnimationModel) Stats {
        return self.counts;
    }

    pub fn deadlineGap(self: *const AnimationModel, options: struct {
        now_ns: u64,
        boundary: u32,
    }) u64 {
        assert(self.deadline_ns >= refresh_ns);
        assert(options.boundary < 3);
        // Consecutive waits may revisit a boundary, but never rewind the clock.
        return (self.deadline_ns - 1 + options.boundary) -| options.now_ns;
    }

    pub fn pendingRoom(_: *const AnimationModel) u32 {
        return App.limits.events.queue_count_max;
    }

    pub fn queue(_: *AnimationModel, _: vopr.Action) void {
        unreachable;
    }

    pub fn beginDrain(self: *AnimationModel, window: *Window) void {
        assert(window.queue.count == 0);
        self.blocked = window.frame_in_flight.load(.acquire);
    }

    pub fn endDrain(self: *AnimationModel, window: *Window, published: bool) void {
        const now_ns = window.now_ns;
        const due = now_ns >= self.deadline_ns;
        assert(now_ns <= self.deadline_ns + 1);
        if (published != (due and !self.blocked)) {
            std.debug.panic("animation: {s} callback at {d} ns, deadline {d} ns, blocked {}", .{
                if (published) "early or duplicate" else "missed",
                now_ns,
                self.deadline_ns,
                self.blocked,
            });
        }
        if (published) {
            // The initial build at time zero has no timer to consume.
            if (self.callbacks > 0) {
                if (now_ns == self.deadline_ns) {
                    self.counts.exact += 1;
                } else {
                    self.counts.after += 1;
                }
            }
            self.callbacks += 1;
            self.deadline_ns = now_ns + refresh_ns;
            self.observed = .fresh;
        } else if (due) {
            // A blocked tick consumes the timer but owes exactly one later build.
            assert(self.blocked);
            assert(window.render_requested);
            assert(window.renderDeadlineNs() == null);
            if (self.observed != .deferred) self.counts.deferred += 1;
            self.observed = .deferred;
            return;
        } else if (!self.blocked) {
            // Count distinct deadlines where a spurious build could actually publish.
            if (now_ns == self.deadline_ns - 1) {
                if (self.observed != .before) self.counts.before += 1;
                self.observed = .before;
            } else if (self.observed == .fresh and self.callbacks > 1) {
                assert(now_ns == self.deadline_ns - refresh_ns);
                self.counts.repeated += 1;
                self.observed = .repeated;
            }
        }
        assert(!window.render_requested);
        assert(window.renderDeadlineNs() == self.deadline_ns);
    }

    pub fn check(self: *const AnimationModel, state: *const example.State, step: u64) void {
        if (state.count != self.callbacks) {
            std.debug.panic("animation step {d}: expected {d} callbacks, got {d}", .{
                step, self.callbacks, state.count,
            });
        }
    }

    pub fn checkQuiescent(self: *const AnimationModel, window: *Window, now_ns: u64) void {
        assert(self.deadline_ns > now_ns);
        assert(window.renderDeadlineNs() == self.deadline_ns);
    }
};

test "animation quiescence preserves a future timer and consumes it once when due" {
    const testing = std.testing;
    const V = vopr.Vopr(App, AnimationModel);

    const instance = try testing.allocator.create(V);
    defer testing.allocator.destroy(instance);

    const bytes: [64]u8 = @splat(0);
    var smith: testing.Smith = .{ .in = &bytes };
    try instance.initInPlace(testing.allocator, testing.io, &smith);
    defer instance.deinit();

    instance.perform(.{ .wait_ns = refresh_ns - 1 });
    instance.perform(.tick_main);
    instance.quiesce();
    try testing.expectEqual(refresh_ns - 1, instance.driver.now_ns);
    try testing.expectEqual(refresh_ns, instance.driver.app.window.renderDeadlineNs().?);
    try testing.expectEqual(1, instance.driver.app.state.count);

    instance.perform(.{ .wait_ns = 1 });
    instance.quiesce();
    instance.perform(.tick_main);
    try testing.expectEqual(2, instance.driver.app.state.count);
    instance.perform(.{ .wait_ns = refresh_ns + 1 });
    instance.quiesce();
    try testing.expectEqual(3, instance.driver.app.state.count);
    try testing.expectEqual(3 * refresh_ns + 1, instance.driver.app.window.renderDeadlineNs().?);
}

test "animation replay covers each deadline boundary, repeated ticks and blocked frames" {
    const testing = std.testing;
    const result = try vopr.runSeed(.animation, testing.allocator, testing.io, 1, false);
    const counts = result.stats;
    try testing.expect(counts.before >= 100);
    try testing.expect(counts.exact >= 100);
    try testing.expect(counts.after >= 100);
    try testing.expect(counts.repeated >= 100);
    try testing.expect(counts.deferred >= 100);
    try testing.expectEqual(1 + counts.exact + counts.after, result.summary.draw_count);
}
