const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Color = ui.Color;
const InputEngine = gooey.InputEngine;

// Selection can change between two keys in one drain. The router checks it at dispatch.
// The field budget also reserves one key handler and one pointer handler.
pub fn text_actions(
    cx: *Cx,
    comptime Engine: type,
    handle: anytype,
) [gooey.ResourceLimits.text_field_handlers - 2]ui.ActionBinding {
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
