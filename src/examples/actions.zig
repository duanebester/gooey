const builtin = @import("builtin");
const gooey = @import("gooey");
const components = @import("gooey-components");

const ui = gooey.ui;
const Cx = gooey.Cx;
const Button = components.Button;
const TextInput = components.TextInput;

const Undo = gooey.actions.Undo;
const Redo = gooey.actions.Redo;
const Save = struct {};
const Cancel = struct {};
const ToggleLoud = struct {};
const NewInspector = struct {};
const CloseWindow = struct {};

pub const State = struct {
    message: []const u8 = "",
    draft: []const u8 = "",
    loud: bool = false,

    pub fn toggleLoud(self: *State) void {
        self.loud = !self.loud;
        self.message = if (self.loud) "Loud on" else "Loud off";
    }

    fn isLoud(self: *const State) bool {
        return self.loud;
    }

    pub fn openInspector(self: *State, effects: *gooey.Effects) void {
        effects.openWindow(Inspector);
        self.message = "Inspector opened";
    }

    pub fn closeWindow(_: *State, effects: *gooey.Effects) void {
        effects.closeWindow();
    }

    pub fn undo(self: *State) void {
        self.message = "Undo!";
    }

    pub fn redo(self: *State) void {
        self.message = "Redo!";
    }

    pub fn cancel(self: *State) void {
        self.message = "Cancelled!";
    }

    pub fn save(self: *State) void {
        self.message = "Saved!";
    }
};

pub const Modifier = enum { cmd, ctrl };

pub const modifier_native: Modifier = if (builtin.os.tag.isDarwin()) .cmd else .ctrl;

pub const App = AppWith(modifier_native);

pub const main = App.main;

pub fn AppWith(comptime modifier: Modifier) type {
    const m = @tagName(modifier);
    return gooey.App(State, Demo(modifier).render, .{
        .title = "Actions Demo",
        .width = 800,
        .height = 600,
        .limits = limits,
        .windows = &.{Inspector},
        .keymap = gooey.keymaps.text_default ++ &[_]gooey.keymaps.Binding{
            .{ .keys = m ++ "-s", .action = ui.action(Save), .key_context = .named("Editor") },
            .{ .keys = "escape", .action = ui.action(Cancel) },
            .{ .keys = m ++ "-l", .action = ui.action(ToggleLoud) },
            .{ .keys = m ++ "-n", .action = ui.action(NewInspector) },
            .{ .keys = m ++ "-w", .action = ui.action(CloseWindow) },
        },
        // The native menu bar (macOS): each item shows the keymap's shortcut for its action
        // and runs the same handler; Save is enabled only while the editor has focus.
        .menus = &.{
            .edit,
            .{ .title = "View", .role = .submenu, .items = &.{
                .{ .title = "Save", .action = ui.action(Save) },
                .{ .title = "Cancel", .action = ui.action(Cancel) },
                .separator,
                .{ .title = "Loud", .action = ui.action(ToggleLoud), .checked = State.isLoud },
            } },
            .{
                .title = "Window",
                .role = .submenu,
                .items = &.{
                    .{ .title = "New Inspector", .action = ui.action(NewInspector) },
                    // Enabled only in an Inspector: the main window has no CloseWindow handler.
                    .{ .title = "Close Window", .action = ui.action(CloseWindow) },
                },
            },
        },
    });
}

/// One main window and up to one Inspector open at once (contract decision 31). Each
/// window keeps its own frame open on the shared atlases, so the caches hold two.
const limits = blk: {
    var value = gooey.ResourceLimits.nano;
    value.window.count_max = 2;
    value.atlas.svg_entry_count_max = @max(
        value.atlas.svg_entry_count_max,
        2 * value.paint.svg_count_frame_max,
    );
    value.atlas.image_entry_count_max = @max(
        value.atlas.image_entry_count_max,
        2 * value.paint.image_count_frame_max,
    );
    break :blk value;
};

/// A second window kind: it reads the same `State` as the main window.
const Inspector = struct {
    pub const title = "Inspector";
    pub const width: u32 = 360;
    pub const height: u32 = 240;

    pub fn render(cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{
            .actions = &.{
                .{ .action = ui.action(CloseWindow), .handler = cx.on(State.closeWindow, .{}) },
                .{ .action = ui.action(ToggleLoud), .handler = cx.on(State.toggleLoud, .{}) },
            },
            .style = .{ .padding = .all(24), .gap = 12 },
        }, .{
            ui.text("Inspector", .{ .size = 20 }),
            ui.text(if (s.loud) "Loud: on" else "Loud: off", .{ .size = 14 }),
            ui.text(s.message, .{ .size = 14 }),
            Button{ .label = "Close", .on_click = cx.on(State.closeWindow, .{}) },
        }));
    }
};

fn Demo(comptime modifier: Modifier) type {
    const m = @tagName(modifier);
    return struct {
        fn render(cx: *Cx) void {
            renderDemo(cx, .{
                .placeholder = "Type here... (" ++ m ++ "+s to save)",
                .undo = "Undo (" ++ m ++ "+z)",
                .redo = "Redo (" ++ m ++ "+shift+z)",
            });
        }
    };
}

const Labels = struct {
    placeholder: []const u8,
    undo: []const u8,
    redo: []const u8,
};

fn renderDemo(cx: *Cx, labels: Labels) void {
    const s = cx.state(State);
    cx.render(ui.box(.{
        .actions = &.{
            .{ .action = ui.action(Undo), .handler = cx.on(State.undo, .{}) },
            .{ .action = ui.action(Redo), .handler = cx.on(State.redo, .{}) },
            .{ .action = ui.action(Cancel), .handler = cx.on(State.cancel, .{}) },
            .{ .action = ui.action(ToggleLoud), .handler = cx.on(State.toggleLoud, .{}) },
            .{ .action = ui.action(NewInspector), .handler = cx.on(State.openInspector, .{}) },
        },
        .style = .{ .padding = .all(24), .gap = 16 },
    }, .{
        ui.text("Actions Demo", .{ .size = 24 }),
        ui.text(s.message, .{ .size = 14 }),
        EditorPanel{ .placeholder = labels.placeholder },
        ButtonRow{ .undo = labels.undo, .redo = labels.redo },
    }));
}

const EditorPanel = struct {
    placeholder: []const u8,

    pub fn render(self: EditorPanel, cx: *Cx) void {
        const s = cx.state(State);
        cx.render(ui.box(.{
            .key_context = .named("Editor"),
            .actions = &.{.{ .action = ui.action(Save), .handler = cx.on(State.save, .{}) }},
            .style = .{ .background = .{ .rgba = .rgb(0.95, 0.95, 0.95) } },
        }, .{
            TextInput{
                .key = "editor",
                .placeholder = self.placeholder,
                .bind = &s.draft,
            },
        }));
    }
};

const ButtonRow = struct {
    undo: []const u8,
    redo: []const u8,

    pub fn render(self: ButtonRow, cx: *Cx) void {
        cx.render(ui.box(.{ .style = .{ .direction = .row, .gap = 8 } }, .{
            Button{ .label = self.undo, .on_click = cx.on(State.undo, .{}) },
            Button{ .label = self.redo, .on_click = cx.on(State.redo, .{}) },
        }));
    }
};
