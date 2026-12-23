const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = ui.Color;
const InputEngine = gooey.InputEngine;

// Selection can change between two keys in one drain. The router checks it at dispatch.
// The field budget also reserves a key handler, a pointer handler, and a submit handler.
pub fn text_actions(
    cx: *Cx,
    comptime Engine: type,
    handle: anytype,
) [gooey.ResourceLimits.text_field_handlers - 3]ui.ActionBinding {
    const handler = cx.on(Engine.onAction, .{ .entity = handle });
    return .{
        .{ .action = ui.action(gooey.actions.TextCommand), .handler = handler },
        .{ .action = ui.action(gooey.actions.Undo), .handler = handler },
        .{ .action = ui.action(gooey.actions.Redo), .handler = handler },
        .{ .action = ui.action(gooey.actions.SelectAll), .handler = handler },
        .{ .action = ui.action(gooey.actions.Paste), .handler = handler },
        .{ .action = ui.action(gooey.actions.Copy), .handler = handler },
        .{ .action = ui.action(gooey.actions.Cut), .handler = handler },
    };
}

pub fn set_view(
    view: *InputEngine.View,
    theme: *const gooey.Theme,
    id: gooey.ElementId,
    placeholder: []const u8,
) void {
    assert(id.isKeyed());
    view.id = id;
    view.placeholder = placeholder;
    view.text_color = theme.text;
    view.placeholder_color = theme.muted;
    view.selection_color = theme.primary.withAlpha(0.3);
    view.caret_color = theme.text;
    view.preedit_underline_color = Color.rgb(0.3, 0.3, 0.3);
    view.scrollbar_track_color = theme.muted.withAlpha(0.1);
    view.scrollbar_thumb_color = theme.muted.withAlpha(0.4);
    assert(view.placeholder.len == placeholder.len);
}

/// Disabled wins over pressed, then hovered, as `Theme.controlColors` requires.
pub fn control_state(cx: *Cx, id: gooey.ElementId, disabled: bool) gooey.Theme.ControlState {
    assert(id.isKeyed());
    if (disabled) return .disabled;
    if (cx.pressed(id)) return .pressed;
    if (cx.hovered(id)) return .hovered;
    return .rest;
}

/// Fields paint text, caret and placeholder in the themed foreground so the disabled
/// state fades them together with the frame.
pub fn set_colors(view: *InputEngine.View, colors: *const gooey.Theme.ControlColors) void {
    assert(colors.foreground.a >= 0);
    view.text_color = colors.foreground;
    view.placeholder_color = colors.foreground;
    view.caret_color = colors.foreground;
    assert(std.meta.eql(view.caret_color, view.text_color));
}

pub const FrameOptions = struct {
    colors: *const gooey.Theme.ControlColors,
    focused: bool,
    disabled: bool,
    border_width: f32,
    border_color: ?ui.ColorToken = null,
    size: gooey.Theme.ControlSize,
    width: ui.Sizing,
    height: ui.Sizing,
    padding: @FieldType(ui.Style, "padding"),
};

/// The shared text-field frame: input-role colors, focus ring, themed radius and cursor.
pub fn frame_style(theme: *const gooey.Theme, options: FrameOptions) ui.Style {
    assert(options.border_width >= 0);
    if (options.disabled) assert(!options.focused);
    const border_color: ?ui.ColorToken = color: {
        if (options.focused) break :color .{ .rgba = theme.controlFocusColor() };
        if (options.border_color) |color| break :color color;
        if (options.colors.border) |color| break :color .{ .rgba = color };
        break :color null;
    };
    return .{
        .width = options.width,
        .height = options.height,
        .padding = options.padding,
        .background = .{ .rgba = options.colors.background },
        .border = if (border_color) |color|
            .{ .width = options.border_width, .color = color }
        else
            null,
        .corner_radius = .all(theme.controlMetrics(options.size).radius),
        .cursor = if (options.disabled) .default else .text,
    };
}

pub const AffixOptions = struct {
    colors: *const gooey.Theme.ControlColors,
    focused: bool,
    disabled: bool,
    size: gooey.Theme.ControlSize,
    width: f32,
};

/// A field frame around an icon, a borderless `TextInput` and trailing controls. The
/// frame draws the border and focus ring the inner input omits.
pub fn affix_style(theme: *const gooey.Theme, options: AffixOptions) ui.Style {
    assert(options.width > 0);
    if (options.disabled) assert(!options.focused);
    const metrics = theme.controlMetrics(options.size);
    var style = frame_style(theme, .{
        .colors = options.colors,
        .focused = options.focused,
        .disabled = options.disabled,
        .border_width = 1,
        .size = options.size,
        .width = .{ .fixed = options.width },
        .height = .fit,
        .padding = .{ .left = metrics.padding_x, .right = metrics.gap / 2 },
    });
    style.direction = .row;
    style.gap = metrics.gap;
    style.alignment = .{ .main = .start, .cross = .center };
    return style;
}

/// Disabled fields bind no actions; read-only fields keep them so copy and select-all
/// work, and the engine leaves the editing ones unhandled.
pub fn bound_actions(actions: []const ui.ActionBinding, disabled: bool) []const ui.ActionBinding {
    assert(actions.len > 0);
    const bound = actions[0..if (disabled) 0 else actions.len];
    if (disabled) assert(bound.len == 0);
    return bound;
}

// A disabled input above a read-only area. Clicks and typing reach both through the
// headless router; the accessibility tree shows focus and the unchanged values. Without
// the flags the click would focus the input and both strings would gain "x".
test "a disabled field ignores focus and input while a read-only field focuses but rejects edits" {
    const Fields = struct {
        locked: gooey.TextBuffer(64) = .init("Locked"),
        notes: gooey.TextBuffer(64) = .init("Notes"),

        fn render(cx: *Cx) void {
            const state = cx.state(@This());
            cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill, .gap = 8 } }, .{
                @import("text_input.zig").TextInput{
                    .key = "locked",
                    .bind = state.locked.binding(cx),
                    .width = 200,
                    .disabled = true,
                },
                @import("multiline_text.zig").TextArea{
                    .key = "notes",
                    .bind = state.notes.binding(cx),
                    .width = 200,
                    .rows = 2,
                    .read_only = true,
                },
            }));
        }
    };
    const App = gooey.App(Fields, Fields.render, .{
        .title = "Fields",
        .width = 300,
        .height = 200,
        .limits = .small,
        .keymap = gooey.keymaps.text_default,
    });
    try gooey.testing.simulate(App, 7, &.{
        .{ .click = .{ .x = 20, .y = 18 } },
        .{ .text = "x" },
        .{ .expect = .{ .role = .textbox, .focused = false, .value = "Locked" } },
        .{ .click = .{ .x = 20, .y = 70 } },
        .{ .expect = .{ .role = .textarea, .focused = true } },
        .{ .text = "x" },
        .{ .key = .delete },
        .{ .expect = .{ .role = .textarea, .focused = true, .value = "Notes" } },
    });
}

test "a text field edits in an app that binds only its own shortcut" {
    // Leaves the text bindings out of the keymap, as a new app would, then edits with keys
    // that only a binding can route: Left moves the caret and Backspace deletes before it.
    const Close = struct {};
    const Draft = struct {
        draft: gooey.TextBuffer(64) = .{},

        fn render(cx: *Cx) void {
            cx.render(@import("text_input.zig").TextInput{
                .key = "draft",
                .bind = cx.state(@This()).draft.binding(cx),
            });
        }
    };
    const App = gooey.App(Draft, Draft.render, .{
        .title = "Draft",
        .width = 300,
        .height = 200,
        .limits = .small,
        .keymap = &.{.{ .keys = "escape", .action = ui.action(Close) }},
    });
    try gooey.testing.simulate(App, 7, &.{
        .{ .click = .{ .x = 20, .y = 18 } },
        .{ .text = "abc" },
        .{ .key = .left },
        .{ .key = .delete },
        .{ .expect = .{ .role = .textbox, .focused = true, .value = "ac" } },
    });
}
