const std = @import("std");
const gooey = @import("gooey");
const ui = gooey.ui;
const assert = std.debug.assert;
const Icon = @import("icon.zig").Icon;
const Lucide = @import("lucide.zig").Lucide;

/// Put this first in a full-width column with `.title_bar = .transparent`.
/// The host chooses between native and client buttons and handles unclaimed presses.
pub const TitleBar = struct {
    pub const Options = struct {
        height: f32 = 34,
        background: ui.ColorToken = .surface,
        accessible_name: []const u8 = "Title bar",
    };

    /// Two boxes plus the caller's content. Client chrome adds a group, three
    /// buttons with one icon each and three handlers in the existing frame pools.
    pub fn init(
        cx: *const gooey.Cx,
        options: Options,
        children: anytype,
    ) ui.Box.Element(struct { ui.Box.Element(@TypeOf(children)), ?Controls }) {
        assert(std.math.isFinite(options.height));
        assert(options.height > 0);
        assert(options.accessible_name.len > 0);
        const inset = cx.titleBarInset();
        const client = inset.controls != .none;
        const minimum: f32 = if (client) 30 else 0;
        const controls: ?Controls = if (client) .{
            .maximized = inset.controls == .maximized,
        } else null;
        const content = ui.row(.{
            .width = .fill,
            .height = .fill,
            .padding = .{ .left = inset.left + 8, .right = inset.right + 8 },
            .alignment = .{ .main = .space_between, .cross = .center },
            .clip = .clip,
        }, children);
        return .{ .box = .{
            .title_bar = true,
            .style = .{
                .direction = .row,
                .width = .fill,
                .height = .{ .fixed = @max(inset.top, options.height, minimum) },
                .background = options.background,
            },
            .a11y = .{ .role = .toolbar, .label = options.accessible_name },
        }, .children = .{ content, controls } };
    }
};

const Controls = struct {
    maximized: bool,

    pub fn render(self: Controls, cx: *gooey.Cx) void {
        cx.render(ui.box(.{
            .key = .{ .name = "window-controls" },
            .style = .{
                .direction = .row,
                .height = .fill,
                .width = .{ .fixed = 3 * button_width },
            },
        }, .{
            Button.minimize,
            if (self.maximized) Button.restore else Button.maximize,
            Button.close,
        }));
    }
};

const button_width: f32 = 42;
const Button = struct {
    action: gooey.TitleBar.Control,
    label: []const u8,
    icon: [:0]const u8,

    const minimize = Button{ .action = .minimize, .label = "Minimize", .icon = Lucide.minus };
    const maximize = Button{ .action = .maximize, .label = "Maximize", .icon = Lucide.square };
    const restore = Button{ .action = .restore, .label = "Restore", .icon = Lucide.copy };
    const close = Button{ .action = .close, .label = "Close", .icon = Lucide.x };

    pub fn render(self: Button, cx: *gooey.Cx) void {
        const key = gooey.Key{ .name = if (self.action == .restore) "Maximize" else self.label };
        const id = cx.id(key);
        const pressed = cx.pressed(id);
        const active = pressed or cx.hovered(id);
        const danger = active and self.action == .close;
        const background: ?ui.ColorToken = if (danger) .danger else if (active) .overlay else null;
        const handler = switch (self.action) {
            inline else => |action| cx.windowControl(action),
        };
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_click = handler,
            .a11y = .{ .role = .button, .label = self.label },
            .style = .{
                .width = .{ .fixed = button_width },
                .height = .fill,
                .alignment = .center,
                .background = background,
                .opacity = if (pressed) 0.8 else 1,
                .border = if (cx.focusVisibleWithin(id)) .{ .color = .border_focus } else null,
            },
        }, .{Icon{
            .path = self.icon,
            .size = 14,
            .color = if (danger) .on_danger else .text,
        }}));
    }
};
