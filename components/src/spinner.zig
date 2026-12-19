const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;
const Theme = gooey.Theme;

/// An indeterminate busy indicator: a ring of dots whose bright head walks clockwise.
///
/// Resource sketch: one paint node and `spinner_dot_count` pulsed circles (12 triangle
/// meshes). A redrawing host animates them from the last packed frame; other hosts
/// rebuild at display rate while a spinner is shown. Removing it stops the animation.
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
        cx.render(ui.paint(SpinnerFrame, &spinner_frame, SpinnerFrame.paint, .{
            .width = .fill,
            .height = .fill,
        }));
    }
};

/// Dot `index` is brightest when the head reaches it, then dims one step per twelfth of
/// the period: its pulse lags the head's by `index / 12` of a cycle. The renderer
/// evaluates the pulses, so hosts that redraw (macOS, web) animate the spinner without
/// rebuilding the UI.
const SpinnerFrame = struct {
    fn paint(_: *const SpinnerFrame, painter: *ui.Painter) void {
        const bounds = painter.bounds;
        assert(bounds.width > 0);
        assert(bounds.height > 0);
        const color = painter.theme().text;
        const radius_ring = bounds.width * 0.38;
        const radius_dot = bounds.width * 0.09;
        const center = [2]f32{ bounds.x + bounds.width / 2, bounds.y + bounds.height / 2 };
        const count: f32 = @floatFromInt(spinner_dot_count);
        for (0..spinner_dot_count) |index| {
            const offset: f32 = @floatFromInt(index);
            const angle = offset / count * 2 * std.math.pi;
            painter.circlePulse(.{
                center[0] + radius_ring * @sin(angle),
                center[1] - radius_ring * @cos(angle),
            }, radius_dot, color, .{
                .period_ms = spinner_period_ms,
                .phase = -offset / count,
                .depth = spinner_fade_depth,
                .steps = spinner_dot_count,
            });
        }
    }
};

const spinner_fade_depth: f32 = 0.85;
const spinner_frame: SpinnerFrame = .{};
