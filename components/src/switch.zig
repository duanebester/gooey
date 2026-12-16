const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;

pub const Switch = struct {
    checked: bool,
    on_click: ?Handler = null,
    key: ?Key = null,
    label: ?[]const u8 = null,
    disabled: bool = false,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    const track_width: f32 = 40;
    const track_height: f32 = 22;
    const thumb_inset: f32 = 2;
    const thumb_size: f32 = track_height - thumb_inset * 2;

    comptime {
        assert(thumb_size > 0);
        assert(track_width > thumb_size * 2);
    }

    pub fn render(self: Switch, cx: *Cx) void {
        assert(self.accessible_name != null or self.label != null);
        if (self.label) |label| assert(label.len > 0);
        const theme = cx.theme();
        const interactive = !self.disabled and self.on_click != null;
        const hovered = if (self.key) |key| interactive and cx.hovered(cx.id(key)) else false;
        const off_color = theme.muted.withAlpha(0.5);
        const track_color = if (self.checked) theme.primary else off_color;
        const track_fill = if (hovered) track_color.withAlpha(0.85) else track_color;
        cx.render(ui.box(.{
            .key = self.key,
            .style = .{
                .direction = .row,
                .gap = 10,
                .alignment = .center_cross,
                .corner_radius = .all(track_height / 2),
                .cursor = if (interactive) .pointer else null,
                .opacity = if (self.disabled) 0.5 else 1,
            },
            .focusable = interactive,
            .on_click = if (interactive) self.on_click else null,
            .a11y = .{
                .role = .switch_,
                .label = self.accessible_name orelse self.label,
                .description = self.accessible_description,
                .checked = self.checked,
                .disabled = self.disabled,
            },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = track_width },
                .height = .{ .fixed = track_height },
                .padding = .all(thumb_inset),
                .background = .{ .rgba = track_fill },
                .corner_radius = .all(track_height / 2),
                .direction = .row,
                .alignment = .{ .main = if (self.checked) .end else .start, .cross = .center },
            } }, .{
                ui.box(.{ .style = .{
                    .width = .{ .fixed = thumb_size },
                    .height = .{ .fixed = thumb_size },
                    .background = .{ .rgba = theme.on_primary },
                    .corner_radius = .all(thumb_size / 2),
                    .shadow = .{ .blur = 3, .offset_y = 1 },
                } }, .{}),
            }),
            if (self.label) |label| ui.text(label, .{
                .size = theme.font_size_base,
                .color = .text,
            }) else null,
        }));
    }
};
