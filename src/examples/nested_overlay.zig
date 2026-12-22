const std = @import("std");
const gooey = @import("gooey");
const components = @import("gooey-components");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Modal = components.Modal;
const Button = components.Button;
const Select = components.Select;

const assert = std.debug.assert;

pub const options = [_][]const u8{ "Alpha", "Bravo", "Charlie" };

pub const State = struct {
    selected: ?usize = null,
    dialog_open: bool = false,

    pub fn openDialog(self: *State) void {
        self.dialog_open = true;
    }

    pub fn closeDialog(self: *State) void {
        self.dialog_open = false;
    }

    pub fn selectOption(self: *State, index: u32) void {
        assert(index < options.len);
        self.selected = index;
        assert(self.selected.? == index);
    }
};

pub const App = gooey.App(State, render, .{
    .title = "Nested Overlay Z-Index Repro",
    .width = 700,
    .height = 500,
    .limits = .small,
    .dark_theme = &gooey.Theme.dark,
});

pub const main = App.main;

pub fn render(cx: *Cx) void {
    cx.render(ui.box(.{ .style = .{
        .width = .fill,
        .height = .fill,
        .background = .bg,
        .alignment = .center,
    } }, .{
        ui.text("Background content", .{ .size = 28 }),
        Modal(ModalContent){
            .key = "nested-overlay-modal",
            .open = true,
            .close_on_backdrop = false,
            .content_max_width = 360,
            .child = .{},
        },
    }));
}

const ModalContent = struct {
    pub fn render(_: ModalContent, cx: *Cx) void {
        const state = cx.state(State);
        if (state.selected) |index| assert(index < options.len);
        cx.render(ui.box(.{ .style = .{ .width = .{ .fixed = 312 }, .gap = 16 } }, .{
            ui.text("Modal with nested Select", .{ .size = 22, .wrap = .words }),
            ui.text("Open the dropdown: its options should show above this modal.", .{
                .size = 14,
                .color = .subtext,
                .wrap = .words,
            }),
            Select{
                .key = "nested-select",
                .options = components.choices(&options, State.selectOption),
                .selected = state.selected,
                .width = 280,
            },
            ui.box(.{ .key = .{ .name = "expected-area" }, .style = .{
                .width = .fill,
                .height = .{ .fixed = 120 },
                .background = .rgb(1.0, 0.93, 0.72),
                .padding = .all(16),
                .corner_radius = .all(8),
            } }, .{
                ui.text("Expected: Alpha / Bravo / Charlie overlay this yellow area.", .{
                    .size = 14,
                    // The yellow is fixed, so its label is too.
                    .color = .black,
                    .wrap = .words,
                }),
            }),
            Button{ .label = "Open dialog", .on_click = cx.on(State.openDialog, .{}) },
            Modal(DialogContent){
                .key = "nested-dialog",
                .open = state.dialog_open,
                .on_close = cx.on(State.closeDialog, .{}),
                .content_max_width = 240,
                .child = .{},
            },
        }));
    }
};

const DialogContent = struct {
    pub fn render(_: DialogContent, cx: *Cx) void {
        assert(cx.state(State).dialog_open);
        cx.render(ui.box(.{ .style = .{ .gap = 12 } }, .{
            ui.text("A dialog over the menu", .{ .size = 16, .wrap = .words }),
            Button{ .label = "Close", .on_click = cx.on(State.closeDialog, .{}) },
        }));
    }
};
