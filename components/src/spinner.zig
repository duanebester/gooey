const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const animation = gooey.animation;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;
const Theme = gooey.Theme;

/// An indeterminate busy indicator: a ring of dots whose bright head walks clockwise.
///
/// Resource sketch: one paint node, `spinner_dot_count` circles (at most 12 triangle fans)
/// and one retained loop state per spinner. Frames are requested only on frames that
/// build the spinner, so removing it stops the animation.
pub const Spinner = struct {
    key: []const u8,
    size: Size = .medium,
    accessible_name: []const u8 = "Loading",

    pub const Size = Theme.ControlSize;

    pub fn render(self: Spinner, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.accessible_name.len > 0);
        const metrics = cx.theme().controlMetrics(self.size);
        // The ring matches the control's text height so it can sit inside a button row.
        const extent: f32 = @floatFromInt(metrics.font_size + 2);
        assert(extent > 0);
        assert(extent < metrics.min_height);
        cx.render(ui.box(.{
            .key = Key{ .name = self.key },
            .style = .{ .width = .{ .fixed = extent }, .height = .{ .fixed = extent } },
            .a11y = .{ .role = .progressbar, .label = self.accessible_name },
        }, .{SpinnerRing{}}));
    }
};

const spinner_period_ms: u32 = 900;
const spinner_dot_count: u32 = 12;

const SpinnerRing = struct {
    pub fn render(_: SpinnerRing, cx: *Cx) void {
        const phase = animation.loop(cx, .{ .name = "spin" }, spinner_period_ms);
        assert(phase >= 0);
        assert(phase < 1);
        const head: u32 = @intFromFloat(phase * @as(f32, @floatFromInt(spinner_dot_count)));
        assert(head < spinner_dot_count);
        cx.render(ui.paint(SpinnerFrame, &spinner_frames[head], SpinnerFrame.paint, .{
            .width = .fill,
            .height = .fill,
        }));
    }
};

/// Paint runs after the build, so each head position lives in static storage.
const SpinnerFrame = struct {
    head: u32,

    fn paint(self: *const SpinnerFrame, painter: *ui.Painter) void {
        assert(self.head < spinner_dot_count);
        const bounds = painter.bounds;
        assert(bounds.width > 0);
        const color = painter.theme().text;
        const radius_ring = bounds.width * 0.38;
        const radius_dot = bounds.width * 0.09;
        const center = [2]f32{ bounds.x + bounds.width / 2, bounds.y + bounds.height / 2 };
        const count: f32 = @floatFromInt(spinner_dot_count);
        for (0..spinner_dot_count) |index| {
            const offset: u32 = @intCast(index);
            // Dots behind the head fade, so the bright end reads as motion.
            const age = (self.head + spinner_dot_count - offset) % spinner_dot_count;
            const alpha = 1 - @as(f32, @floatFromInt(age)) / count * 0.85;
            const angle = @as(f32, @floatFromInt(offset)) / count * 2 * std.math.pi;
            painter.circle(.{
                center[0] + radius_ring * @sin(angle),
                center[1] - radius_ring * @cos(angle),
            }, radius_dot, color.withAlpha(color.a * alpha));
        }
    }
};

const spinner_frames = blk: {
    var frames: [spinner_dot_count]SpinnerFrame = undefined;
    for (&frames, 0..) |*frame, index| frame.* = .{ .head = index };
    break :blk frames;
};
