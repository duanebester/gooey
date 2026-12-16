const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;
const Theme = gooey.Theme;
const icon = @import("icon.zig");
const Button = @import("button.zig").Button;

/// A square button that shows only an icon. The icon carries no text, so the accessible name
/// is required; it also keys the element unless `key` is given.
pub const IconButton = struct {
    /// A static SVG body, such as a `Lucide` constant.
    icon: [:0]const u8,
    accessible_name: []const u8,
    key: ?[]const u8 = null,
    variant: Variant = .ghost,
    size: Size = .medium,
    disabled: bool = false,
    on_click: ?Handler = null,

    pub const Variant = Button.Variant;
    pub const Size = Theme.ControlSize;

    pub fn render(self: IconButton, cx: *Cx) void {
        assert(self.icon.len > 0);
        assert(self.accessible_name.len > 0);
        if (self.key) |name| assert(name.len > 0);
        const theme = cx.theme();
        const key = Key{ .name = self.key orelse self.accessible_name };
        const id = cx.id(key);
        const state: Theme.ControlState = state: {
            if (self.disabled) break :state .disabled;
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
        assert(metrics.min_height > glyphSize(metrics.min_height));
        const focus_visible = !self.disabled and cx.focusVisibleWithin(id);
        const border = if (focus_visible) theme.controlFocusColor() else colors.border;
        const on_click = if (self.disabled) null else self.on_click;
        // A disabled button must never route a click.
        if (self.disabled) assert(on_click == null);
        const glyph = glyphSize(metrics.min_height);
        cx.render(ui.box(.{
            .key = key,
            .style = .{
                .width = .{ .fixed = metrics.min_height },
                .height = .{ .fixed = metrics.min_height },
                .background = .{ .rgba = colors.background },
                .border = if (border) |color|
                    .{ .width = 1, .color = .{ .rgba = color } }
                else
                    null,
                .corner_radius = .all(metrics.radius),
                .alignment = .center,
                .cursor = if (self.disabled) .default else .pointer,
            },
            .focusable = !self.disabled,
            .on_click = on_click,
            .a11y = .{ .role = .button, .label = self.accessible_name, .disabled = self.disabled },
        }, .{
            glyphPaint(&self.icon[0], role, state, glyph),
        }));
    }
};

/// Shadcn pairs 16 px icons with 36 px rows; the glyph keeps that ratio as the theme scales.
fn glyphSize(row_height: f32) f32 {
    assert(row_height > 0);
    const glyph = @round(row_height * 16 / 36);
    assert(glyph > 0);
    return glyph;
}

/// The glyph uses the control foreground, so it matches label contrast for every state.
/// Paint functions are comptime, so each role and state pair gets its own instance.
fn glyphPaint(
    first: *const u8,
    role: Theme.ControlRole,
    state: Theme.ControlState,
    glyph: f32,
) ui.Paint(u8) {
    assert(glyph > 0);
    const style: ui.Style = .{ .width = .{ .fixed = glyph }, .height = .{ .fixed = glyph } };
    return switch (role) {
        inline else => |role_tag| switch (state) {
            inline else => |state_tag| ui.paint(u8, first, struct {
                fn paint(data: *const u8, painter: *ui.Painter) void {
                    const colors = painter.theme().controlColors(role_tag, state_tag);
                    icon.strokeIcon(data, painter, colors.foreground);
                }
            }.paint, style),
        },
    };
}

/// Counts clicks and exposes the count as the status value, so tests observe routing through
/// the accessibility tree. `disabled` is comptime so each test builds a fixed app.
fn ClickCounter(comptime disabled: bool) type {
    return struct {
        clicks: u32 = 0,

        fn click(self: *@This()) void {
            assert(!disabled);
            self.clicks += 1;
        }

        fn render(cx: *Cx) void {
            const state = cx.state(@This());
            assert(state.clicks < 64);
            cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill } }, .{
                IconButton{
                    .icon = @import("lucide.zig").Lucide.plus,
                    .accessible_name = "Add item",
                    .disabled = disabled,
                    .on_click = cx.on(click, .{}),
                },
                ui.box(.{ .a11y = .{
                    .role = .status,
                    .value = cx.fmt("{d}", .{state.clicks}),
                } }, .{}),
            }));
        }
    };
}

fn ClickApp(comptime disabled: bool) type {
    const Counter = ClickCounter(disabled);
    return gooey.App(Counter, Counter.render, .{
        .title = "IconButton",
        .width = 200,
        .height = 120,
        .limits = .small,
    });
}

test "an icon button routes clicks and exposes its accessible name" {
    // The 36 px medium button sits at the origin; (18, 18) is its center, (60, 18) is outside.
    try gooey.testing.simulate(ClickApp(false), 3, &.{
        .{ .expect = .{ .role = .button, .name = "Add item" } },
        .{ .click = .{ .x = 18, .y = 18 } },
        .{ .expect = .{ .role = .status, .value = "1" } },
        .{ .click = .{ .x = 60, .y = 18 } },
        .{ .expect = .{ .role = .status, .value = "1" } },
        .{ .click = .{ .x = 18, .y = 18 } },
        .{ .expect = .{ .role = .status, .value = "2" } },
    });
}

test "a disabled icon button ignores clicks and focus" {
    try gooey.testing.simulate(ClickApp(true), 5, &.{
        .{ .click = .{ .x = 18, .y = 18 } },
        .{ .key = .tab },
        .{ .expect = .{ .role = .button, .name = "Add item", .focused = false } },
        .{ .expect = .{ .role = .status, .value = "0" } },
    });
}
