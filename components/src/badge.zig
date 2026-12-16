const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Theme = gooey.Theme;

/// A small, non-interactive label. Colors come from the control roles at rest, so the theme's
/// existing control contrast guarantees cover badge text.
pub const Badge = struct {
    label: []const u8,
    variant: Variant = .primary,

    pub const Variant = enum { primary, secondary, outline, danger };

    pub fn render(self: Badge, cx: *Cx) void {
        assert(self.label.len > 0);
        const theme = cx.theme();
        const role: Theme.ControlRole = switch (self.variant) {
            inline else => |variant| @field(Theme.ControlRole, @tagName(variant)),
        };
        const colors = theme.controlColors(role, .rest);
        // Badges use the small row's type and spacing, like shadcn's text-xs pill.
        const metrics = theme.controlMetrics(.small);
        assert(metrics.font_size > 0);
        assert(metrics.gap > 0);
        cx.render(ui.box(.{
            .style = .{
                .padding = .symmetric(metrics.gap * 4 / 3, metrics.gap / 3),
                .background = .{ .rgba = colors.background },
                .border = .{
                    .width = 1,
                    .color = .{ .rgba = colors.border orelse colors.background },
                },
                .corner_radius = .all(metrics.radius),
                .alignment = .center,
            },
        }, .{
            ui.text(self.label, .{
                .size = metrics.font_size -| 2,
                .weight = .medium,
                .color = .{ .rgba = colors.foreground },
            }),
        }));
    }
};
