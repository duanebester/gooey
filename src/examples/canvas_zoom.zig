//! Pinch-to-zoom canvas and a momentum scroll view.
//!
//! Pinch on the trackpad over the canvas: it zooms about the pointer, so the grid cell
//! under the fingers stays under them. Scroll the list beside it with two fingers and
//! lift: macOS momentum keeps it moving. On a touch screen, two fingers pinch and pan the
//! canvas and one finger flings the list.

const std = @import("std");
const builtin = @import("builtin");
const gooey = @import("gooey");

const assert = std.debug.assert;

const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;

pub const zoom_min: f32 = 0.1;
pub const zoom_max: f32 = 20;
const grid_cell_px: f32 = 40;
const grid_line_count_max: u32 = 400;
const row_count: u32 = 200;

pub const State = struct {
    zoom: f32 = 1,
    /// Where content point (0, 0) is drawn, in window points.
    origin_x: f32 = 0,
    origin_y: f32 = 0,
    gesture_count: u32 = 0,

    /// Applies one gesture step about its focal point, keeping the content under it.
    pub fn gesture(self: *State, effects: *Effects) void {
        const step = effects.gestureStep().?;
        assert(step.scale > 0);
        if (step.kind == .smart_zoom) {
            self.* = .{ .gesture_count = self.gesture_count + 1 };
            return;
        }
        const zoom = std.math.clamp(self.zoom * step.scale, zoom_min, zoom_max);
        const scale = zoom / self.zoom;
        const anchor_x = step.focal_x - step.pan_x;
        const anchor_y = step.focal_y - step.pan_y;
        self.origin_x = step.focal_x - (anchor_x - self.origin_x) * scale;
        self.origin_y = step.focal_y - (anchor_y - self.origin_y) * scale;
        self.zoom = zoom;
        self.gesture_count += 1;
        assert(self.zoom >= zoom_min);
        assert(self.zoom <= zoom_max);
    }
};

pub const App = gooey.App(State, render, .{
    .title = "Canvas Zoom",
    .width = 900,
    .height = 600,
    // A phone needs a framebuffer for its 3x screen in both orientations.
    .limits = if (builtin.os.tag == .ios) .iphone_standard else .small,
});

pub const main = App.main;

pub fn render(cx: *Cx) void {
    const s = cx.state(State);
    var buffer: [96]u8 = undefined;
    const readout = std.fmt.bufPrint(&buffer, "scale {d:.3}  offset ({d:.1}, {d:.1})  steps {d}", .{
        s.zoom,
        s.origin_x,
        s.origin_y,
        s.gesture_count,
    }) catch unreachable;
    var list: ui.Style = .{ .width = .{ .fixed = 260 }, .height = .{ .grow = 1 } };
    list.scroll = .{};
    list.background = .surface;
    cx.render(ui.box(.{ .style = .{
        .direction = .row,
        .width = .{ .grow = 1 },
        .height = .{ .grow = 1 },
        .padding = cx.safeArea(),
    } }, .{
        ui.box(.{ .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .gap = 4 } }, .{
            ui.text(readout, .{ .size = 15, .color = .text }),
            ui.box(.{
                .key = .{ .name = "canvas" },
                .style = .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 }, .clip = .clip },
                .on_gesture = cx.on(State.gesture, .{}),
            }, .{
                ui.paint(State, s, paintGrid, .{ .width = .{ .grow = 1 }, .height = .{ .grow = 1 } }),
            }),
        }),
        ui.box(.{ .key = .{ .name = "list" }, .style = list }, .{Rows{}}),
    }));
}

const Rows = struct {
    pub fn render(_: Rows, cx: *Cx) void {
        var index: u32 = 0;
        while (index < row_count) : (index += 1) {
            var buffer: [32]u8 = undefined;
            const label = std.fmt.bufPrint(&buffer, "Row {d}", .{index}) catch unreachable;
            cx.render(ui.box(.{
                .key = .{ .index = index },
                .style = .{ .height = .{ .fixed = 32 }, .padding = .all(8) },
            }, .{ui.text(label, .{ .size = 14, .color = .text })}));
        }
    }
};

/// Draws grid lines every `grid_cell_px` content points and a marker square at the
/// content origin, both under the zoom and origin. Lines are bounded by
/// `grid_line_count_max` per axis; past it (zoomed far out) the grid is skipped.
fn paintGrid(s: *const State, painter: *ui.Painter) void {
    const bounds = painter.bounds;
    assert(s.zoom > 0);
    painter.fill(bounds, ui.Color.rgb(0.97, 0.97, 0.99));
    const step = grid_cell_px * s.zoom;
    const line_color = ui.Color.rgb(0.8, 0.82, 0.88);
    if (bounds.width / step < grid_line_count_max and bounds.height / step < grid_line_count_max) {
        var x = bounds.x + @mod(s.origin_x - bounds.x, step);
        while (x < bounds.x + bounds.width) : (x += step) {
            painter.line(.{ x, bounds.y }, .{ x, bounds.y + bounds.height }, 1, line_color);
        }
        var y = bounds.y + @mod(s.origin_y - bounds.y, step);
        while (y < bounds.y + bounds.height) : (y += step) {
            painter.line(.{ bounds.x, y }, .{ bounds.x + bounds.width, y }, 1, line_color);
        }
    }
    const shapes = [_][3]f32{ .{ 2, 2, 0 }, .{ 6, 3, 1 }, .{ 4, 7, 2 } };
    const colors = [_]ui.Color{ .rgb(0.9, 0.3, 0.3), .rgb(0.3, 0.6, 0.9), .rgb(0.3, 0.75, 0.4) };
    for (shapes) |shape| {
        const center = [2]f32{
            s.origin_x + shape[0] * step,
            s.origin_y + shape[1] * step,
        };
        painter.circle(center, step * 0.8, colors[@intFromFloat(shape[2])]);
    }
}
