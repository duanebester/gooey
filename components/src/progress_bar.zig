const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const animation = gooey.animation;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;
const Theme = gooey.Theme;

/// A horizontal progress track. A `value` in 0..1 fills that fraction; `null` sweeps a
/// segment across the track until the caller knows the amount of work.
///
/// Resource sketch: two boxes and one retained loop state per bar. An indeterminate bar
/// requests a frame only on frames that build it, so a hidden bar costs nothing.
pub const ProgressBar = struct {
    key: []const u8,
    value: ?f32 = null,
    width: f32 = 240,
    size: Size = .medium,
    accessible_name: ?[]const u8 = null,

    pub const Size = Theme.ControlSize;

    pub fn render(self: ProgressBar, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(std.math.isFinite(self.width));
        assert(self.width > 0);
        if (self.accessible_name) |name| assert(name.len > 0);
        if (self.value) |value| {
            assert(std.math.isFinite(value));
            assert(value >= 0);
            assert(value <= 1);
        }
        const theme = cx.theme();
        const height = progressHeight(theme, self.size);
        const segment = if (self.value) |value|
            Segment{ .start = 0, .end = value }
        else
            sweepSegment(animation.loop(cx, .{ .name = "sweep" }, progress_sweep_ms));
        var text: [progress_value_bytes_max]u8 = undefined;
        cx.render(ui.box(.{
            .key = Key{ .name = self.key },
            .style = .{
                .width = .{ .fixed = self.width },
                .height = .{ .fixed = height },
                .direction = .row,
                .background = .{ .rgba = theme.primary.withAlpha(0.2) },
                .corner_radius = .all(height / 2),
            },
            .a11y = .{
                .role = .progressbar,
                .label = self.accessible_name,
                .value = if (self.value) |value| progressValueText(&text, value) else null,
                .range = if (self.value) |value| .{
                    .min = 0,
                    .max = 1,
                    .now = value,
                    .orientation = .horizontal,
                } else null,
            },
        }, .{
            ui.box(.{ .style = .{ .width = .{ .fixed = segment.start * self.width } } }, .{}),
            ui.box(.{ .style = .{
                .width = .{ .fixed = (segment.end - segment.start) * self.width },
                .height = .fill,
                .background = .{ .rgba = theme.primary },
                .corner_radius = .all(height / 2),
            } }, .{}),
        }));
    }
};

const progress_sweep_ms: u32 = 1_500;
const progress_segment_fraction: f32 = 0.4;
const progress_value_bytes_max: u32 = 8;

const Segment = struct { start: f32, end: f32 };

/// The segment enters from the left edge and leaves past the right, clipped to the track.
fn sweepSegment(phase: f32) Segment {
    assert(phase >= 0);
    assert(phase < 1);
    const travel = 1 + progress_segment_fraction;
    const lead = phase * travel;
    const segment: Segment = .{
        .start = std.math.clamp(lead - progress_segment_fraction, 0, 1),
        .end = std.math.clamp(lead, 0, 1),
    };
    assert(segment.start <= segment.end);
    assert(segment.end <= 1);
    return segment;
}

fn progressHeight(theme: *const Theme, size: Theme.ControlSize) f32 {
    assert(theme.font_size_base > 0);
    // Bars follow the same font scale as control rows: 4, 8 and 12 at the 16-point base.
    const scale = @as(f32, @floatFromInt(theme.font_size_base)) / 16;
    const base: f32 = switch (size) {
        .small => 4,
        .medium => 8,
        .large => 12,
    };
    const height = base * scale;
    assert(height > 0);
    assert(height < theme.controlMetrics(size).min_height);
    return height;
}

fn progressValueText(buffer: *[progress_value_bytes_max]u8, value: f32) []const u8 {
    assert(value >= 0);
    assert(value <= 1);
    const percent: u8 = @intFromFloat(@round(value * 100));
    assert(percent <= 100);
    comptime assert(std.fmt.count("{d}%", .{100}) <= progress_value_bytes_max);
    return std.fmt.bufPrint(buffer, "{d}%", .{percent}) catch unreachable;
}

// The value flows from app state to the accessibility tree as a rounded percentage,
// the text a screen reader speaks. 0.425 rounds up, catching truncation to 42%.
test "determinate progress reaches accessibility as a rounded percentage" {
    const Progress = struct {
        done: f32 = 0.425,

        fn render(cx: *Cx) void {
            const state = cx.state(@This());
            cx.render(ProgressBar{
                .key = "upload",
                .value = state.done,
                .accessible_name = "Upload",
            });
        }
    };
    const App = gooey.App(Progress, Progress.render, .{
        .title = "Progress",
        .width = 300,
        .height = 100,
        .limits = .small,
    });
    try gooey.testing.simulate(App, 5, &.{
        .{ .expect = .{ .role = .progressbar, .value = "43%" } },
    });
}
