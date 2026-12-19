const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");
const ui = gooey.ui;
const Lucide = components.Lucide;
const IconButton = components.IconButton;
const assert = std.debug.assert;

// One toolbar, up to six buttons and a single visible page. All content is static:
// fewer than 32 nodes, 512 glyphs and eight icons, with no file or network work.
pub const App = gooey.App(State, render, .{
    .title = "Gooey Handbook",
    .title_bar = .transparent,
    .width = 640,
    .height = 280,
    .min_width = 420,
    .min_height = 240,
    .limits = .small,
});
pub const main = App.main;

const pages = [_]struct { title: []const u8, body: []const u8 }{
    .{
        .title = "Window controls",
        .body = "Drag the empty title strip to move the window. Double-click to maximize " ++
            "or restore it, or use your preferred window action on macOS.",
    },
    .{
        .title = "Custom content",
        .body = "The title and actions are ordinary row children. Try the theme button, " ++
            "or use Tab to move between the controls.",
    },
    .{
        .title = "Native insets",
        .body = "The bar leaves room for the Mac’s traffic lights on either side. " ++
            "On Windows and Wayland, Gooey can draw the window buttons itself.",
    },
};

pub const State = struct {
    page: u8 = 0,
    dark: bool = false,

    fn select(self: *State, page: u8) void {
        assert(page < pages.len);
        self.page = page;
    }

    fn toggle_theme(self: *State, effects: *gooey.Effects) void {
        self.dark = !self.dark;
        effects.setTheme(if (self.dark) &gooey.Theme.dark else &gooey.Theme.light);
    }
};

fn render(cx: *gooey.Cx) void {
    const state = cx.state(State);
    assert(state.page < pages.len);
    const page = pages[state.page];
    const previous = state.page -| 1;
    const next = @min(state.page + 1, pages.len - 1);
    cx.render(ui.box(.{ .style = .{
        .width = .fill,
        .height = .fill,
        .background = .bg,
        .padding = cx.safeArea(),
    } }, .{
        components.TitleBar.init(cx, .{}, .{
            ui.row(.{ .gap = 8, .alignment = .center_cross }, .{
                components.Icon{ .path = Lucide.book_open, .color = .accent },
                ui.text("Gooey Handbook", .{ .size = 13, .weight = .semibold }),
            }),
            ui.row(.{ .gap = 2, .alignment = .center_cross }, .{
                IconButton{
                    .icon = Lucide.chevron_left,
                    .size = .small,
                    .accessible_name = "Previous page",
                    .disabled = previous == state.page,
                    .on_click = cx.on(State.select, .{ .arg = previous }),
                },
                IconButton{
                    .icon = Lucide.chevron_right,
                    .size = .small,
                    .accessible_name = "Next page",
                    .disabled = next == state.page,
                    .on_click = cx.on(State.select, .{ .arg = next }),
                },
                IconButton{
                    .key = "theme",
                    .icon = if (state.dark) Lucide.sun else Lucide.moon,
                    .size = .small,
                    .accessible_name = if (state.dark) "Use light theme" else "Use dark theme",
                    .on_click = cx.on(State.toggle_theme, .{}),
                },
            }),
        }),
        ui.box(.{ .style = .{
            .width = .fill,
            .height = .{ .fixed = 1 },
            .background = .border,
        } }, .{}),
        ui.box(.{ .style = .{ .width = .fill, .padding = .all(28), .gap = 12 } }, .{
            ui.text("Title bar", .{ .size = 13, .weight = .medium, .color = .accent }),
            ui.text(page.title, .{ .size = 26, .weight = .bold }),
            ui.text(page.body, .{ .size = 16, .color = .subtext, .wrap = .words }),
        }),
    }));
}
