const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Color = ui.Color;

pub fn Modal(comptime Child: type) type {
    return struct {
        key: []const u8,
        open: bool,
        child: Child,
        on_close: ?Handler = null,
        close_on_backdrop: bool = true,
        backdrop: Color = Color.rgba(0, 0, 0, 0.5),
        content_max_width: ?f32 = 500,
        content_padding: f32 = 24,
        content_background: ?Color = null,
        content_corner_radius: ?f32 = null,
        content_shadow: ?ui.Shadow = .{
            .blur = 24,
            .offset_y = 8,
            .color = .{ .rgba = Color.rgba(0, 0, 0, 0.25) },
        },
        accessible_name: ?[]const u8 = null,
        accessible_description: ?[]const u8 = null,
        /// `.alertdialog` marks a dialog that interrupts to ask for a decision.
        role: ui.Role = .dialog,

        const Self = @This();

        pub fn render(self: Self, cx: *Cx) void {
            assert(self.key.len > 0);
            if (self.close_on_backdrop) assert(self.on_close != null);
            assert(self.role == .dialog or self.role == .alertdialog);
            if (!self.open) return;
            const theme = cx.theme();
            const background = self.content_background orelse theme.surface;
            cx.render(ui.box(.{
                .key = .{ .name = self.key },
                .layer = .{ .kind = .modal, .anchor = .{ .window = .{} }, .clip = .escape },
                .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .background = .{ .rgba = self.backdrop },
                    .alignment = .center,
                },
                .a11y = .{
                    .role = self.role,
                    .label = self.accessible_name orelse self.key,
                    .description = self.accessible_description,
                },
            }, .{ui.box(.{
                .key = .{ .name = "panel" },
                .style = .{
                    .width_max = self.content_max_width,
                    .padding = .all(self.content_padding),
                    .background = .{ .rgba = background },
                    .corner_radius = .all(self.content_corner_radius orelse theme.radius_lg),
                    .shadow = self.content_shadow,
                },
                .on_click_outside = if (self.close_on_backdrop) self.on_close else null,
            }, .{self.child})}));
        }
    };
}
