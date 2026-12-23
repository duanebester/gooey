const std = @import("std");
const gooey = @import("gooey");
const text_field = @import("text_field.zig");
const TextInput = @import("text_input.zig").TextInput;
const IconButton = @import("icon_button.zig").IconButton;
const Icon = @import("icon.zig").Icon;
const Lucide = @import("lucide.zig").Lucide;

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Key = gooey.Key;
const Theme = gooey.Theme;

/// A `TextInput` behind a search icon. A clear button appears while text is present, and
/// Escape clears the text. Disabled and read-only fields show no clear button and ignore
/// Escape, as their text cannot change.
pub const SearchInput = struct {
    key: []const u8,
    bind: gooey.TextBinding,
    placeholder: []const u8 = "Search...",
    size: Theme.ControlSize = .medium,
    width: f32 = 200,
    disabled: bool = false,
    read_only: bool = false,
    /// Runs on Return, as `TextInput.on_submit` does.
    on_submit: ?gooey.Handler = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: SearchInput, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.width > 0);
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(SearchState, id, .{ .scope = id }, SearchState.init);
        const state = cx.get(SearchState, handle);
        state.root = id;
        if (state.bind) |*previous| {
            // The version may wrap: handlers can only carry the displayed frame's version,
            // which is at most one rebind behind.
            if (!previous.same_document(&self.bind)) state.version +%= 1;
        }
        state.bind = self.bind;
        const target = .{ .entity = handle, .arg = state.version };
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const field_id = id.child(.{ .name = "input" });
        const colors = theme.controlColors(.input, text_field.control_state(cx, id, self.disabled));
        const editable = !self.disabled and !self.read_only;
        const clearable = editable and self.bind.text().len > 0;
        if (clearable) assert(!self.disabled);
        cx.render(ui.box(.{
            .key = key,
            .style = text_field.affix_style(theme, .{
                .colors = &colors,
                .focused = !self.disabled and cx.focused(field_id),
                .disabled = self.disabled,
                .size = self.size,
                .width = self.width,
            }),
            .on_key = if (editable) cx.on(SearchState.on_key, target) else null,
        }, .{
            // Shadcn pairs 16 px icons with 36 px rows; the glyph keeps that ratio.
            Icon{
                .path = Lucide.search,
                .size = @round(metrics.min_height * 16 / 36),
                .color = .muted,
            },
            TextInput{
                .key = "input",
                .bind = self.bind,
                .placeholder = self.placeholder,
                .size = self.size,
                .width = null,
                .padding = 0,
                .border_width = 0,
                .disabled = self.disabled,
                .read_only = self.read_only,
                .on_submit = self.on_submit,
                .accessible_name = self.accessible_name orelse self.placeholder,
                .accessible_description = self.accessible_description,
            },
            if (clearable) IconButton{
                .icon = Lucide.x,
                .accessible_name = "Clear search",
                .key = "clear",
                .size = .small,
                .on_click = cx.on(SearchState.clear, target),
            } else null,
        }));
    }
};

comptime {
    assert(@sizeOf(SearchState) <= 64);
}

const SearchState = struct {
    root: ElementId,
    /// The latest build's binding; handlers clear the app's text through it.
    bind: ?gooey.TextBinding,
    version: u32 = 0,

    fn init(self: *SearchState) void {
        self.* = .{ .root = .root, .bind = null };
    }

    /// Escape bubbles up from the input, whose keymap leaves it unbound.
    fn on_key(self: *SearchState, version: u32, effects: *Effects) void {
        assert(self.root.isKeyed());
        // Handlers exist only after a build stored the binding they act on.
        assert(self.bind != null);
        if (version != self.version) return;
        const bind = &self.bind.?;
        if (!bind.live()) return;
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        const key = event.key_down;
        if (key.key != .escape) return;
        if (key.modifiers.cmd or key.modifiers.ctrl or key.modifiers.alt) return;
        if (bind.text().len == 0) return;
        bind.set("");
        effects.requestRender();
        effects.stopPropagation();
    }

    /// The button disappears with the text, so focus returns to the input.
    fn clear(self: *SearchState, version: u32, effects: *Effects) void {
        assert(self.root.isKeyed());
        assert(self.bind != null);
        if (version != self.version) return;
        const bind = &self.bind.?;
        if (!bind.live()) return;
        bind.set("");
        effects.focus(self.root.child(.{ .name = "input" }));
        effects.requestRender();
    }
};

const TestState = struct {
    query: gooey.TextBuffer(256) = .{},
    searches: u32 = 0,

    pub fn search(self: *TestState) void {
        self.searches += 1;
    }

    fn render(cx: *Cx) void {
        const state = cx.state(@This());
        cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill } }, .{
            SearchInput{
                .key = "search",
                .bind = state.query.binding(cx),
                .accessible_name = "Search",
                .on_submit = cx.on(search, .{}),
            },
            ui.box(.{ .a11y = .{
                .role = .status,
                .label = cx.fmt("{d} searches", .{state.searches}),
            } }, .{}),
        }));
    }
};

const TestApp = gooey.App(TestState, TestState.render, .{
    .title = "SearchInput",
    .width = 300,
    .height = 120,
    .limits = .small,
    .keymap = gooey.keymaps.text_default,
});

// Typing shows the clear button; Escape and the button each empty the text and hide it.
// The 200 px field puts the 32 px button's center near (179, 19).
test "a search input clears on Escape and on its clear button" {
    try gooey.testing.simulate(TestApp, 11, &.{
        .{ .absent = .button },
        .{ .click = .{ .x = 100, .y = 18 } },
        .{ .text = "abc" },
        .{ .expect = .{ .role = .button, .name = "Clear search" } },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "abc" } },
        .{ .key = .escape },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "" } },
        .{ .absent = .button },
        .{ .text = "x" },
        .{ .click = .{ .x = 179, .y = 19 } },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "" } },
        .{ .absent = .button },
    });
}

test "Return in a search input submits and keeps the text" {
    try gooey.testing.simulate(TestApp, 12, &.{
        .{ .click = .{ .x = 100, .y = 18 } },
        .{ .text = "abc" },
        .{ .expect = .{ .role = .status, .name = "0 searches" } },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .status, .name = "1 searches" } },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "abc" } },
    });
}
