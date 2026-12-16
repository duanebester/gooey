const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;
const Theme = gooey.Theme;

pub const Button = struct {
    label: []const u8,
    key: ?[]const u8 = null,
    variant: Variant = .primary,
    size: Size = .medium,
    disabled: bool = false,
    on_click: ?Handler = null,
    accessible_name: ?[]const u8 = null,

    pub const Variant = enum { primary, secondary, danger, outline, ghost };
    pub const Size = Theme.ControlSize;

    pub fn render(self: Button, cx: *Cx) void {
        assert(self.label.len > 0);
        const theme = cx.theme();
        if (self.key) |name| assert(name.len > 0);
        const key = Key{ .name = self.key orelse self.label };
        const state: Theme.ControlState = state: {
            if (self.disabled) break :state .disabled;
            const id = cx.id(key);
            if (cx.pressed(id)) break :state .pressed;
            if (cx.hovered(id)) break :state .hovered;
            break :state .rest;
        };
        const role: Theme.ControlRole = switch (self.variant) {
            inline else => |variant| @field(Theme.ControlRole, @tagName(variant)),
        };
        const colors = theme.controlColors(role, state);
        const metrics = theme.controlMetrics(self.size);
        assert(std.math.isFinite(metrics.min_height));
        assert(std.math.isFinite(metrics.padding_x));
        assert(metrics.min_height > 0);
        assert(metrics.font_size > 0);
        assert(metrics.padding_x >= 0);
        // The label must fit the row; a taller font than the row would clip it.
        assert(@as(f32, @floatFromInt(metrics.font_size)) < metrics.min_height);
        if (self.accessible_name) |name| assert(name.len > 0);
        if (self.disabled) assert(state == .disabled);
        const on_click = if (self.disabled) null else self.on_click;
        // A disabled button must never route a click.
        if (self.disabled) assert(on_click == null);
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .height = .{ .fixed = metrics.min_height },
                .padding = .symmetric(metrics.padding_x, 0),
                .background = .{ .rgba = colors.background },
                .border = if (colors.border) |border|
                    .{ .width = 1, .color = .{ .rgba = border } }
                else
                    null,
                .corner_radius = .all(metrics.radius),
                .alignment = .center,
                .cursor = if (self.disabled) .default else .pointer,
            },
            .focusable = !self.disabled,
            .on_click = on_click,
            .a11y = .{
                .role = .button,
                .label = self.accessible_name orelse self.label,
                .disabled = self.disabled,
            },
        }, .{
            ui.text(self.label, .{
                .size = metrics.font_size,
                .color = .{ .rgba = colors.foreground },
            }),
        }));
    }
};
