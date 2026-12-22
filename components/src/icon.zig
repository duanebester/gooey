const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;

/// Lucide draws on a 24-unit grid with 2-unit strokes; icons scale that grid to their size.
pub const icon_stroke_width: f32 = 2;
pub const icon_size_max: f32 = 256;

/// Paints a static SVG body, such as a `Lucide` constant, in a theme color.
/// Paint runs after the build, so the path must be static; paint data points at its first byte
/// and the sentinel recovers the length. Nothing is copied or allocated.
pub const Icon = struct {
    path: [:0]const u8,
    size: f32 = 16,
    color: ui.ColorToken = .text,
    /// Null marks the icon decorative; a name exposes it as an image.
    accessible_name: ?[]const u8 = null,

    pub fn render(self: Icon, cx: *Cx) void {
        assert(self.path.len > 0);
        assert(std.math.isFinite(self.size));
        assert(self.size > 0);
        assert(self.size <= icon_size_max);
        // Paint data holds only the path, so a color with a payload, literal or the app's own,
        // cannot reach paint without per-frame storage. Icons use the theme's own tokens.
        assert(self.color != .rgba);
        assert(self.color != .app_color);
        if (self.accessible_name) |name| assert(name.len > 0);
        const style: ui.Style = .{
            .width = .{ .fixed = self.size },
            .height = .{ .fixed = self.size },
        };
        const icon = switch (self.color) {
            .rgba, .app_color => unreachable,
            inline else => |_, tag| ui.paint(u8, &self.path[0], paintToken(tag), style),
        };
        if (self.accessible_name) |name| {
            cx.render(ui.box(.{ .a11y = .{ .role = .img, .label = name } }, .{icon}));
        } else {
            cx.render(icon);
        }
    }
};

pub const PaintFn = fn (first: *const u8, painter: *ui.Painter) void;

/// Strokes the sentinel-terminated path that starts at `first` across the painter bounds.
pub fn strokeIcon(first: *const u8, painter: *ui.Painter, color: gooey.Color) void {
    const path = std.mem.span(@as([*:0]const u8, @ptrCast(first)));
    assert(path.len > 0);
    assert(painter.bounds.width >= 0);
    assert(painter.bounds.height >= 0);
    painter.svg(path, painter.bounds, .{
        .fill = null,
        .stroke = color,
        .stroke_width = icon_stroke_width,
    });
}

fn paintToken(comptime tag: std.meta.Tag(ui.ColorToken)) PaintFn {
    comptime assert(tag != .rgba);
    comptime assert(tag != .app_color);
    return struct {
        fn paint(first: *const u8, painter: *ui.Painter) void {
            const color = @field(painter.theme(), @tagName(tag));
            strokeIcon(first, painter, color);
        }
    }.paint;
}
