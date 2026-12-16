const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Theme = gooey.Theme;

/// A bordered status panel: optional Lucide icon, title and description.
/// Warning and danger alerts take the `alert` role; default and success take `status`.
pub const Alert = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    variant: Variant = .default,
    /// A static Lucide path, such as `Alert.icon_path(Lucide.circle_alert)`. Paint runs
    /// after the build, so the slice itself must live in static storage.
    icon: ?*const []const u8 = null,
    /// When set, the description is the live value and screen readers speak it when it
    /// changes in place. Off by default so a redrawn alert stays quiet. A freshly shown
    /// alert is never spoken by the tree; announce it with `Effects.announce` from the
    /// handler that showed it.
    live: bool = false,

    pub const Variant = Theme.AlertTone;

    pub fn icon_path(comptime path: []const u8) *const []const u8 {
        comptime assert(path.len > 0);
        return &struct {
            const slice: []const u8 = path;
        }.slice;
    }

    pub fn render(self: Alert, cx: *Cx) void {
        if (self.title) |title| assert(title.len > 0);
        if (self.description) |description| assert(description.len > 0);
        assert(self.title != null or self.description != null);
        if (self.icon) |icon| assert(icon.len > 0);
        const theme = cx.theme();
        const colors = theme.alertColors(self.variant);
        const size_body = theme.font_size_base;
        assert(size_body > 2);
        cx.render(ui.box(.{
            .style = .{
                .width = .fill,
                .padding = .symmetric(16, 12),
                .gap = 12,
                .direction = .row,
                .background = .{ .rgba = colors.background },
                .border = .{ .width = 1, .color = .{ .rgba = colors.border } },
                .corner_radius = .all(theme.radius_md),
            },
            .a11y = self.a11y(),
        }, .{
            if (self.icon) |icon| alertIcon(self.variant, icon, size_body) else null,
            ui.box(.{ .style = .{ .width = .fill, .gap = 4 } }, .{
                if (self.title) |title| ui.text(title, .{
                    .size = size_body,
                    .weight = .semibold,
                    .color = .{ .rgba = colors.foreground },
                    .wrap = .words,
                }) else null,
                if (self.description) |description| ui.text(description, .{
                    .size = size_body - 2,
                    .color = .{ .rgba = colors.foreground },
                    .wrap = .words,
                }) else null,
            }),
        }));
    }

    /// The tree speaks a live region's value when it changes, and a changed label makes a
    /// new, silent element. A quiet alert therefore exposes its text only as the label.
    fn a11y(self: *const Alert) ui.A11y {
        const role: ui.Role = switch (self.variant) {
            .default, .success => .status,
            .warning, .danger => .alert,
        };
        if (self.live) {
            return .{ .role = role, .label = self.title, .value = self.description };
        }
        const label = self.title orelse self.description;
        assert(label != null);
        return .{ .role = role, .label = label };
    }
};

fn alertIcon(
    variant: Theme.AlertTone,
    icon: *const []const u8,
    size: u16,
) ui.Paint([]const u8) {
    assert(icon.len > 0);
    assert(size > 0);
    // Rows of text are taller than the font size; the icon sits on the title's first line.
    const extent: f32 = @floatFromInt(size + 2);
    const style: ui.Style = .{ .width = .{ .fixed = extent }, .height = .{ .fixed = extent } };
    return switch (variant) {
        inline else => |tone| ui.paint([]const u8, icon, AlertIcon(tone).paint, style),
    };
}

fn AlertIcon(comptime tone: Theme.AlertTone) type {
    return struct {
        fn paint(path: *const []const u8, painter: *ui.Painter) void {
            assert(path.len > 0);
            const color = painter.theme().alertColors(tone).icon;
            assert(color.a == 1);
            painter.svg(path.*, painter.bounds, .{
                .fill = null,
                .stroke = color,
                .stroke_width = 2,
            });
        }
    };
}

// A danger alert and a success status sit side by side. The live danger alert exposes
// its description as the value; the quiet status exposes only its label, so a reader is
// never interrupted unless the caller opted in.
test "alert variants reach accessibility with their roles and live value" {
    const Lucide = @import("lucide.zig").Lucide;
    const Alerts = struct {
        fn render(cx: *Cx) void {
            cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill, .gap = 8 } }, .{
                Alert{
                    .title = "Upload failed",
                    .description = "Disk full",
                    .variant = .danger,
                    .icon = Alert.icon_path(Lucide.circle_alert),
                    .live = true,
                },
                Alert{ .title = "Saved", .variant = .success },
            }));
        }
    };
    const App = gooey.App(struct {}, Alerts.render, .{
        .title = "Alerts",
        .width = 320,
        .height = 200,
        .limits = .small,
    });
    try gooey.testing.simulate(App, 3, &.{
        .{ .expect = .{ .role = .alert, .value = "Disk full" } },
        .{ .expect = .{ .role = .status } },
        .{ .absent = .progressbar },
    });
}
