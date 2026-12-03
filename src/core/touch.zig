//! Touch tracking, pinch recognition, and fling physics for the router.
//!
//! Resource sketch: one `Tracker` per window holds `ResourceLimits.events.touch_count_max`
//! touches (16 bytes each, at most `touch_count_ceiling` = 16, so 256 bytes), allocated at
//! window initialization. Each touch event does O(touch_count_max) work to find its touch.
//! A fling is one slot per window: each tick advances it in O(1) and rebuilds one frame,
//! and it reaches rest within `fling_duration_ms_max`, so a fling costs at most
//! `fling_frame_count_max` frames.

const std = @import("std");
const id_mod = @import("id.zig");
const limits_mod = @import("limits.zig");

const assert = std.debug.assert;

const ElementId = id_mod.ElementId;

/// A finger the router tracks, in window points.
pub const Touch = struct {
    id: i32,
    x: f32,
    y: f32,
    time_ns: u64,
};

/// What the touches on the window are doing.
pub const Mode = enum {
    /// No finger is down.
    idle,
    /// One finger acts as the left mouse button: press, drag, and release.
    pointer,
    /// One finger drags a scroll box's content.
    scroll,
    /// Two fingers pinch and pan.
    gesture,
    /// The interaction ended while fingers stay down; they do nothing until all lift.
    spent,
};

/// A finger's motion beyond this distance from where it went down scrolls instead of
/// clicking. Fingers jitter more than a mouse, so it is wider than `click_slop_px`.
pub const scroll_slop_px: f32 = 8;

/// Velocity, in points per second, at which a fling stops.
pub const fling_rest_px_s: f32 = 10;
/// The fastest fling, in points per second; faster finger motion is clamped to it.
pub const fling_velocity_px_s_max: f32 = 8_000;
/// A fling keeps this share of its velocity each second (iOS's normal deceleration keeps
/// 0.998 per millisecond, about 0.135 per second).
pub const fling_retain_per_s: f32 = 0.135;
/// The interval between fling frames.
pub const fling_frame_ns: u64 = 8 * std.time.ns_per_ms;
/// A finger held still this long before lifting flings nothing.
pub const fling_hold_ns_max: u64 = 50 * std.time.ns_per_ms;
/// The weight of the newest finger velocity sample against the running estimate.
pub const velocity_sample_weight: f32 = 0.6;

/// The longest a fling can run: from the fastest velocity down to rest.
pub const fling_duration_ms_max: u32 = flingDurationMs(fling_velocity_px_s_max);
/// The most frames one fling builds, one per `fling_frame_ns` plus the frame it stops in.
pub const fling_frame_count_max: u32 = @intCast(
    @divFloor(@as(u64, fling_duration_ms_max) * std.time.ns_per_ms, fling_frame_ns) + 2,
);

/// Two fingers closer than this give no reliable scale; a pinch step between them is 1.
pub const pinch_distance_px_min: f32 = 1;

fn flingDurationMs(velocity: f32) u32 {
    const decay_per_s = -@log(fling_retain_per_s);
    const seconds = @log(velocity / fling_rest_px_s) / decay_per_s;
    return @intFromFloat(@ceil(seconds * 1000));
}

comptime {
    assert(fling_retain_per_s > 0);
    assert(fling_retain_per_s < 1);
    assert(fling_rest_px_s < fling_velocity_px_s_max);
    assert(fling_duration_ms_max > 0);
    assert(fling_duration_ms_max <= 5_000);
    assert(scroll_slop_px > 0);
    assert(velocity_sample_weight > 0);
    assert(velocity_sample_weight <= 1);
}

/// The scroll box a finger drags, and the content's velocity in offset points per second.
pub const Scroll = struct {
    id: ElementId,
    velocity_x: f32,
    velocity_y: f32,

    pub const none: Scroll = .{ .id = .root, .velocity_x = 0, .velocity_y = 0 };
};

/// The two fingers of a pinch and their midpoint and spread at the last step.
pub const Pinch = struct {
    ids: [2]i32,
    focal_x: f32,
    focal_y: f32,
    distance: f32,
    target: ElementId,

    pub const none: Pinch = .{
        .ids = .{ 0, 0 },
        .focal_x = 0,
        .focal_y = 0,
        .distance = 0,
        .target = .root,
    };
};

/// A scroll box coasting after a touch scroll, in offset points per second.
pub const Fling = struct {
    id: ElementId,
    velocity_x: f32,
    velocity_y: f32,
    last_ns: u64,

    pub const none: Fling = .{ .id = .root, .velocity_x = 0, .velocity_y = 0, .last_ns = 0 };

    pub fn active(self: *const Fling) bool {
        if (self.id == .root) assert(self.velocity_x == 0);
        if (self.id == .root) assert(self.velocity_y == 0);
        return self.id != .root;
    }
};

/// One step of a pinch: the change since the previous step.
pub const PinchStep = struct {
    focal_x: f32,
    focal_y: f32,
    distance: f32,
    scale: f32,
    pan_x: f32,
    pan_y: f32,
};

pub const Tracker = struct {
    touches: []Touch,
    count: u32,
    mode: Mode,
    /// The finger that acts as the pointer or drags the scroll, in `.pointer` and `.scroll`.
    primary: i32,
    start_x: f32,
    start_y: f32,
    scroll: Scroll,
    pinch: Pinch,
    fling: Fling,
    /// The box a trackpad zoom and pan gesture began over, until it ends.
    trackpad_target: ElementId,

    /// The fingers a pinch reads: the first two down.
    pub const pinch_touch_count: u32 = 2;

    comptime {
        assert(pinch_touch_count == limits_mod.touch_count_gesture_min);
    }

    pub fn initInPlace(self: *Tracker, gpa: std.mem.Allocator, count_max: u32) !void {
        assert(count_max >= limits_mod.touch_count_gesture_min);
        assert(count_max <= limits_mod.touch_count_ceiling);
        self.touches = try gpa.alloc(Touch, count_max);
        self.reset();
        assert(self.touches.len == count_max);
    }

    pub fn deinit(self: *Tracker, gpa: std.mem.Allocator) void {
        @memset(std.mem.sliceAsBytes(self.touches), 0);
        gpa.free(self.touches);
    }

    /// Forgets every finger, gesture, and fling, as a reopened window must.
    pub fn reset(self: *Tracker) void {
        @memset(std.mem.sliceAsBytes(self.touches), 0);
        self.count = 0;
        self.clearFingers();
        self.fling = Fling.none;
        self.trackpad_target = .root;
        assert(!self.fling.active());
    }

    /// Forgets every finger and what they were doing, as a cancelled touch sequence must.
    /// The vacated slots are zeroed so no stale finger is read back.
    pub fn clearFingers(self: *Tracker) void {
        assert(self.count <= self.touches.len);
        @memset(std.mem.sliceAsBytes(self.touches[0..self.count]), 0);
        self.count = 0;
        self.mode = .idle;
        self.primary = 0;
        self.start_x = 0;
        self.start_y = 0;
        self.scroll = Scroll.none;
        self.pinch = Pinch.none;
        assert(self.find(0) == null);
    }

    pub fn find(self: *const Tracker, id: i32) ?u32 {
        assert(self.count <= self.touches.len);
        for (self.touches[0..self.count], 0..) |*touch, index| {
            if (touch.id == id) return @intCast(index);
        }
        return null;
    }

    /// Tracks a new finger. A finger past `touch_count_max` is a capacity error.
    pub fn add(self: *Tracker, touch: Touch, frame_number: u64) void {
        assert(self.find(touch.id) == null);
        assert(self.count <= self.touches.len);
        if (self.count == self.touches.len) {
            std.debug.panic("touch pool 'ResourceLimits.events.touch_count_max' exhausted: " ++
                "capacity {d}, {d} in use, 1 requested (touch id {d}, frame {d})", .{
                self.touches.len,
                self.count,
                touch.id,
                frame_number,
            });
        }
        self.touches[self.count] = touch;
        self.count += 1;
        assert(self.find(touch.id).? == self.count - 1);
    }

    /// Stops tracking a finger, keeping the others in the order they went down.
    pub fn remove(self: *Tracker, index: u32) void {
        assert(index < self.count);
        const tail = self.touches[index + 1 .. self.count];
        std.mem.copyForwards(Touch, self.touches[index .. self.count - 1], tail);
        self.count -= 1;
        self.touches[self.count] = std.mem.zeroes(Touch);
        assert(self.count < self.touches.len);
    }

    pub fn pinchPoints(self: *const Tracker) [2]Touch {
        assert(self.mode == .gesture);
        const first = self.find(self.pinch.ids[0]).?;
        const second = self.find(self.pinch.ids[1]).?;
        assert(first != second);
        return .{ self.touches[first], self.touches[second] };
    }
};

/// The pinch step from the last midpoint and spread to two fingers' current points.
pub fn pinchStep(previous: *const Pinch, a: Touch, b: Touch) PinchStep {
    assert(previous.distance >= 0);
    const focal_x = (a.x + b.x) / 2;
    const focal_y = (a.y + b.y) / 2;
    const distance = std.math.hypot(b.x - a.x, b.y - a.y);
    const measurable = previous.distance >= pinch_distance_px_min and
        distance >= pinch_distance_px_min;
    const scale = if (measurable) distance / previous.distance else 1;
    assert(scale > 0);
    assert(std.math.isFinite(scale));
    return .{
        .focal_x = focal_x,
        .focal_y = focal_y,
        .distance = distance,
        .scale = scale,
        .pan_x = focal_x - previous.focal_x,
        .pan_y = focal_y - previous.focal_y,
    };
}

/// Blends a finger's newest motion into its running velocity estimate.
pub fn blendVelocity(velocity: f32, distance: f32, elapsed_ns: u64) f32 {
    assert(std.math.isFinite(velocity));
    assert(std.math.isFinite(distance));
    if (elapsed_ns == 0) return velocity;
    const seconds = @as(f32, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const sample = distance / seconds;
    const blended = sample * velocity_sample_weight + velocity * (1 - velocity_sample_weight);
    const clamped = std.math.clamp(blended, -fling_velocity_px_s_max, fling_velocity_px_s_max);
    assert(@abs(clamped) <= fling_velocity_px_s_max);
    return clamped;
}

pub const FlingStep = struct { distance: f32, velocity: f32 };

/// Advances one axis of a fling by `elapsed_ns` of exponential decay, integrated exactly
/// so a slow tick travels as far as many fast ones.
pub fn flingStep(velocity: f32, elapsed_ns: u64) FlingStep {
    assert(@abs(velocity) <= fling_velocity_px_s_max);
    const decay_per_s = -@log(fling_retain_per_s);
    const seconds = @as(f32, @floatFromInt(elapsed_ns)) / std.time.ns_per_s;
    const retained = @exp(-decay_per_s * seconds);
    assert(seconds >= 0);
    assert(retained <= 1);
    const after = velocity * retained;
    const distance = velocity * (1 - retained) / decay_per_s;
    if (@abs(after) < fling_rest_px_s) return .{ .distance = distance, .velocity = 0 };
    return .{ .distance = distance, .velocity = after };
}

test "pinchStep scales by the spread ratio about an off-centre midpoint" {
    // Fingers at asymmetric points so a midpoint taken from one finger, or a scale taken
    // from one axis, gives a different answer than the true midpoint and Euclidean spread.
    const previous: Pinch = .{
        .ids = .{ 1, 2 },
        .focal_x = 130,
        .focal_y = 220,
        .distance = 100,
        .target = .root,
    };
    const a: Touch = .{ .id = 1, .x = 40, .y = 200, .time_ns = 0 };
    const b: Touch = .{ .id = 2, .x = 160, .y = 360, .time_ns = 0 };
    const step = pinchStep(&previous, a, b);
    try std.testing.expectEqual(@as(f32, 100), step.focal_x);
    try std.testing.expectEqual(@as(f32, 280), step.focal_y);
    try std.testing.expectApproxEqAbs(@as(f32, 200), step.distance, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 2), step.scale, 0.0001);
    try std.testing.expectEqual(@as(f32, -30), step.pan_x);
    try std.testing.expectEqual(@as(f32, 60), step.pan_y);

    const together: Touch = .{ .id = 2, .x = 40.5, .y = 200, .time_ns = 0 };
    try std.testing.expectEqual(@as(f32, 1), pinchStep(&previous, a, together).scale);
}

test "a fling from the fastest velocity reaches rest within fling_frame_count_max frames" {
    var velocity: f32 = fling_velocity_px_s_max;
    var travelled: f32 = 0;
    var frames: u32 = 0;
    while (velocity != 0) : (frames += 1) {
        assert(frames < fling_frame_count_max);
        const step = flingStep(velocity, fling_frame_ns);
        try std.testing.expect(@abs(step.velocity) < @abs(velocity));
        travelled += step.distance;
        velocity = step.velocity;
    }
    try std.testing.expect(frames <= fling_frame_count_max);
    try std.testing.expect(frames * fling_frame_ns >= (fling_duration_ms_max - 20) * 1_000_000);
    // The integral of v0 * e^(-kt) to rest is about v0 / k.
    const decay_per_s = -@log(fling_retain_per_s);
    try std.testing.expectApproxEqRel(fling_velocity_px_s_max / decay_per_s, travelled, 0.01);
}

test "one slow fling tick travels as far as the fast ticks it replaces" {
    const one = flingStep(-4_000, 4 * fling_frame_ns);
    var velocity: f32 = -4_000;
    var travelled: f32 = 0;
    for (0..4) |_| {
        const step = flingStep(velocity, fling_frame_ns);
        travelled += step.distance;
        velocity = step.velocity;
    }
    try std.testing.expectApproxEqRel(one.distance, travelled, 0.0001);
    try std.testing.expectApproxEqRel(one.velocity, velocity, 0.0001);
    try std.testing.expect(one.distance < 0);
}

test "blendVelocity ignores zero-time samples and clamps to the fling ceiling" {
    try std.testing.expectEqual(@as(f32, 300), blendVelocity(300, 50, 0));
    const fast = blendVelocity(0, 1_000, std.time.ns_per_ms);
    try std.testing.expectEqual(fling_velocity_px_s_max, fast);
    const sample = blendVelocity(100, 10, 10 * std.time.ns_per_ms);
    try std.testing.expectApproxEqAbs(@as(f32, 640), sample, 0.01);
}
