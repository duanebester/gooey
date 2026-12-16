const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;

pub const checkmark_path = "M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41z";

pub const Checkbox = struct {
    checked: bool,
    on_click: ?Handler = null,
    key: ?Key = null,
    size: f32 = 18,
    label: ?[]const u8 = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: Checkbox, cx: *Cx) void {
        assert(self.size > 0);
        const theme = cx.theme();
        const mark_size = self.size * 0.7;
        cx.render(ui.box(.{
            .key = self.key,
            .style = .{ .direction = .row, .gap = 8, .alignment = .center_cross },
            .focusable = self.on_click != null,
            .on_click = self.on_click,
            .a11y = .{
                .role = .checkbox,
                .label = self.accessible_name orelse self.label,
                .description = self.accessible_description,
                .checked = self.checked,
            },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = self.size },
                .height = .{ .fixed = self.size },
                .background = if (self.checked) .primary else .surface,
                .border = .{ .width = 1, .color = .border },
                .corner_radius = .all(theme.radius_sm),
                .alignment = .center,
            } }, .{
                if (self.checked) ui.paint(Checkmark, &checkmark, Checkmark.paint, .{
                    .width = .{ .fixed = mark_size },
                    .height = .{ .fixed = mark_size },
                }) else null,
            }),
            if (self.label) |label| ui.text(label, .{
                .size = theme.font_size_base,
                .color = .text,
            }) else null,
        }));
    }

    const Checkmark = struct {
        path: []const u8,

        fn paint(self: *const Checkmark, painter: *ui.Painter) void {
            painter.svg(self.path, painter.bounds, .{ .fill = painter.theme().on_primary });
        }
    };

    const checkmark = Checkmark{ .path = checkmark_path };
};
