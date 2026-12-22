const std = @import("std");
const gooey = @import("gooey");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Theme = gooey.Theme;

/// Lays out a label, one control, an optional description and an optional error, as
/// shadcn's form item does. The accessibility model has no label or description relations,
/// so the field fills the control's `accessible_name` with the label and its
/// `accessible_description` with the error, or else the description. Values the control
/// already sets win. The error also renders as an assertive alert in the danger color.
pub fn FormField(comptime Control: type) type {
    comptime {
        assert(@hasField(Control, "accessible_name"));
        assert(@hasField(Control, "accessible_description"));
        assert(@FieldType(Control, "accessible_description") == ?[]const u8);
    }
    return struct {
        label: []const u8,
        child: Control,
        description: ?[]const u8 = null,
        error_message: ?[]const u8 = null,
        size: Theme.ControlSize = .medium,

        const Self = @This();

        pub fn render(self: Self, cx: *Cx) void {
            assert(self.label.len > 0);
            if (self.description) |text| assert(text.len > 0);
            if (self.error_message) |text| assert(text.len > 0);
            const theme = cx.theme();
            const metrics = theme.controlMetrics(self.size);
            assert(metrics.font_size > 2);
            const text_size = metrics.font_size - 2;
            const danger = dangerText(theme);
            const failed = self.error_message != null;
            cx.render(ui.box(.{ .style = .{ .gap = metrics.gap * 0.75 } }, .{
                ui.text(self.label, .{
                    .size = text_size,
                    .weight = .medium,
                    .color = .{ .rgba = if (failed) danger else theme.text },
                }),
                self.wiredChild(danger),
                if (self.description) |text| ui.text(text, .{
                    .size = text_size,
                    .color = .{ .rgba = theme.subtext },
                }) else null,
                if (self.error_message) |text| ui.box(.{
                    .a11y = .{ .role = .alert, .label = text, .live = .assertive },
                }, .{
                    ui.text(text, .{ .size = text_size, .color = .{ .rgba = danger } }),
                }) else null,
            }));
        }

        fn wiredChild(self: *const Self, danger: ui.Color) Control {
            var child = self.child;
            if (child.accessible_name == null) child.accessible_name = self.label;
            if (child.accessible_description == null) {
                child.accessible_description = self.error_message orelse self.description;
            }
            if (@hasField(Control, "border_color")) {
                if (self.error_message != null and child.border_color == null) {
                    child.border_color = .{ .rgba = danger };
                }
            }
            assert(child.accessible_name != null);
            if (self.error_message != null) assert(child.accessible_description != null);
            return child;
        }
    };
}

/// Error text reads at 4.5:1 against the page and the control surface. Some themes'
/// danger fill is tuned for white text on red, so its hue steps toward the theme's text
/// color until it reads as text on both backgrounds.
fn dangerText(theme: *const Theme) ui.Color {
    assert(theme.danger.a == 1);
    assert(theme.bg.a == 1);
    assert(theme.surface.a == 1);
    var step: u32 = 0;
    while (step <= danger_step_count_max) : (step += 1) {
        const weight = @as(f32, @floatFromInt(step)) / danger_step_count_max;
        const color = ui.Color.rgba(
            theme.danger.r + (theme.text.r - theme.danger.r) * weight,
            theme.danger.g + (theme.text.g - theme.danger.g) * weight,
            theme.danger.b + (theme.text.b - theme.danger.b) * weight,
            1,
        );
        if (Theme.contrastRatio(color, theme.bg) < Theme.contrast_text_min) continue;
        if (Theme.contrastRatio(color, theme.surface) < Theme.contrast_text_min) continue;
        return color;
    }
    std.debug.panic("FormField: theme text lacks 4.5:1 contrast on bg and surface", .{});
}

const danger_step_count_max: u32 = 8;

comptime {
    @setEvalBranchQuota(100_000);
    const themes = [_]*const Theme{
        &Theme.light,
        &Theme.dark,
        &Theme.catppuccin_latte,
        &Theme.catppuccin_macchiato,
    };
    for (themes) |theme| {
        const color = dangerText(theme);
        assert(Theme.contrastRatio(color, theme.bg) >= Theme.contrast_text_min);
        assert(Theme.contrastRatio(color, theme.surface) >= Theme.contrast_text_min);
    }
}
