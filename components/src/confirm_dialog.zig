const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Effects = gooey.Effects;
const ElementId = gooey.ElementId;
const Button = @import("button.zig").Button;
const Modal = @import("modal.zig").Modal;

/// A Modal with the `alertdialog` role that asks one question: a title, an optional
/// description, and Cancel and Confirm buttons. Every close path (either button, Escape,
/// or the backdrop when `close_on_backdrop` is set) runs exactly one of `on_cancel` or
/// `on_confirm`, then returns focus to `return_focus`. Each handler MUST set `open` to
/// false; a dialog that stays open after a choice is a programmer error.
///
/// Builds cannot move focus, so the handler that opens the dialog calls
/// `effects.focus(ConfirmDialog.focus_target(dialog))`, where `dialog` is
/// `cx.id(.{ .name = key })` taken next to the dialog. Escape reaches the dialog only
/// while focus is inside it.
pub const ConfirmDialog = struct {
    key: []const u8,
    open: bool,
    title: []const u8,
    description: ?[]const u8 = null,
    confirm_label: []const u8 = "Continue",
    cancel_label: []const u8 = "Cancel",
    /// Paints Confirm with the danger variant, for destructive choices.
    danger: bool = false,
    on_confirm: Handler,
    on_cancel: Handler,
    /// Where focus returns on close; null blurs.
    return_focus: ?ElementId = null,
    close_on_backdrop: bool = true,
    content_max_width: f32 = 440,

    /// The Cancel button, the safe first focus for a confirmation.
    pub fn focus_target(dialog: ElementId) ElementId {
        assert(dialog.isKeyed());
        return choice_id(dialog, .cancel).child(.{ .name = "press" });
    }

    pub fn render(self: ConfirmDialog, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.title.len > 0);
        assert(self.confirm_label.len > 0);
        assert(self.cancel_label.len > 0);
        assert(self.content_max_width > 0);
        if (self.description) |description| assert(description.len > 0);
        if (self.return_focus) |target| assert(target.isKeyed());
        const id = cx.id(.{ .name = self.key });
        const handle = cx.retain(DialogState, id, .frame, DialogState.init);
        const state = cx.get(DialogState, handle);
        // The chosen handler runs in the same drain as the press, before this build.
        if (state.pressed) assert(!self.open);
        if (!self.open) state.pressed = false;
        state.dialog = id;
        state.restore = self.return_focus orelse .root;
        cx.render(Modal(DialogBody){
            .key = self.key,
            .open = self.open,
            .role = .alertdialog,
            .on_close = cx.on(DialogState.dismiss, .{ .entity = handle }),
            .close_on_backdrop = self.close_on_backdrop,
            .content_max_width = self.content_max_width,
            .accessible_name = self.title,
            .accessible_description = self.description,
            .child = .{ .dialog = &self, .handle = handle },
        });
    }
};

const Choice = enum { cancel, confirm };

fn choice_id(dialog: ElementId, choice: Choice) ElementId {
    assert(dialog.isKeyed());
    const actions = dialog.child(.{ .name = "panel" }).child(.{ .name = "body" })
        .child(.{ .name = "actions" });
    return actions.child(.{ .name = @tagName(choice) });
}

/// Routes every close path through one guarded press so a choice fires once even when
/// two clicks land on the same displayed frame.
const DialogState = struct {
    dialog: ElementId,
    restore: ElementId,
    pressed: bool,

    fn init(self: *DialogState) void {
        self.* = .{ .dialog = .root, .restore = .root, .pressed = false };
    }

    fn press(self: *DialogState, choice: Choice, effects: *Effects) void {
        assert(self.dialog.isKeyed());
        effects.stopPropagation();
        if (self.pressed) return;
        self.pressed = true;
        // The wrapper box around the button holds the caller's handler.
        effects.click(choice_id(self.dialog, choice));
        if (self.restore == .root) effects.blur() else effects.focus(self.restore);
        effects.requestRender();
        assert(self.pressed);
    }

    fn dismiss(self: *DialogState, effects: *Effects) void {
        self.press(.cancel, effects);
    }

    fn on_key(self: *DialogState, effects: *Effects) void {
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        if (event.key_down.key != .escape) return;
        self.press(.cancel, effects);
    }
};

const DialogBody = struct {
    dialog: *const ConfirmDialog,
    handle: gooey.Handle(DialogState),

    pub fn render(self: DialogBody, cx: *Cx) void {
        const dialog = self.dialog;
        assert(dialog.open);
        assert(dialog.title.len > 0);
        const theme = cx.theme();
        cx.render(ui.box(.{
            .key = .{ .name = "body" },
            .style = .{ .width = .fill, .gap = 12 },
            .on_key = cx.on(DialogState.on_key, .{ .entity = self.handle }),
        }, .{
            ui.text(dialog.title, .{
                .size = theme.font_size_base + 4,
                .weight = .semibold,
                .wrap = .words,
            }),
            if (dialog.description) |description| ui.text(description, .{
                .size = theme.font_size_base,
                .color = .subtext,
                .wrap = .words,
            }) else null,
            ui.box(.{ .key = .{ .name = "actions" }, .style = .{
                .direction = .row,
                .width = .fill,
                .gap = 8,
                .alignment = .{ .main = .end, .cross = .center },
            } }, .{
                DialogAction{
                    .choice = .cancel,
                    .label = dialog.cancel_label,
                    .variant = .outline,
                    .on_choose = dialog.on_cancel,
                    .handle = self.handle,
                },
                DialogAction{
                    .choice = .confirm,
                    .label = dialog.confirm_label,
                    .variant = if (dialog.danger) .danger else .primary,
                    .on_choose = dialog.on_confirm,
                    .handle = self.handle,
                },
            }),
        }));
    }
};

/// The wrapper owns the caller's handler and the button owns the guarded press, so a
/// pointer click, Return, Space, Escape and the backdrop share one path.
const DialogAction = struct {
    choice: Choice,
    label: []const u8,
    variant: Button.Variant,
    on_choose: Handler,
    handle: gooey.Handle(DialogState),

    pub fn render(self: DialogAction, cx: *Cx) void {
        assert(self.label.len > 0);
        if (self.choice == .cancel) assert(self.variant != .danger);
        cx.render(ui.box(.{
            .key = .{ .name = @tagName(self.choice) },
            .on_click = self.on_choose,
        }, .{Button{
            .key = "press",
            .label = self.label,
            .variant = self.variant,
            .on_click = cx.on(DialogState.press, .{ .entity = self.handle, .arg = self.choice }),
        }}));
    }
};

/// Counts each choice and exposes the counts as the status value, so tests observe which
/// handler ran, and how often, through the accessibility tree.
const Prompt = struct {
    open: bool = false,
    confirmed: u32 = 0,
    cancelled: u32 = 0,

    fn show(self: *Prompt, dialog: ElementId, effects: *Effects) void {
        assert(!self.open);
        self.open = true;
        effects.focus(ConfirmDialog.focus_target(dialog));
    }

    fn confirm(self: *Prompt) void {
        assert(self.open);
        self.open = false;
        self.confirmed += 1;
    }

    fn cancel(self: *Prompt) void {
        assert(self.open);
        self.open = false;
        self.cancelled += 1;
    }

    fn render(cx: *Cx) void {
        const state = cx.state(Prompt);
        const page = cx.id(.{ .name = "page" });
        cx.render(ui.box(.{
            .key = .{ .name = "page" },
            .style = .{ .width = .fill, .height = .fill, .gap = 8 },
        }, .{
            Button{
                .key = "delete",
                .label = "Delete",
                .on_click = cx.on(show, .{ .arg = page.child(.{ .name = "ask" }) }),
            },
            ui.box(.{ .a11y = .{
                .role = .status,
                .value = cx.fmt("{d} {d}", .{ state.confirmed, state.cancelled }),
            } }, .{}),
            ConfirmDialog{
                .key = "ask",
                .open = state.open,
                .title = "Delete file?",
                .confirm_label = "Delete file",
                .danger = true,
                .on_confirm = cx.on(confirm, .{}),
                .on_cancel = cx.on(cancel, .{}),
                .return_focus = page.child(.{ .name = "delete" }),
            },
        }));
    }
};

const PromptApp = gooey.App(Prompt, Prompt.render, .{
    .title = "ConfirmDialog",
    .width = 480,
    .height = 320,
    .limits = .small,
});

// Opening focuses Cancel, so Escape runs only the cancel handler and focus returns to
// the opener, the one button left once the dialog closes.
test "Escape cancels a confirm dialog and returns focus to its opener" {
    try gooey.testing.simulate(PromptApp, 7, &.{
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .alertdialog, .name = "Delete file?" } },
        .{ .key = .escape },
        .{ .absent = .alertdialog },
        .{ .expect = .{ .role = .status, .value = "0 1" } },
        .{ .expect = .{ .role = .button, .name = "Delete", .focused = true } },
    });
}

// Tab moves from Cancel to Confirm inside the dialog. Return there must run the confirm
// handler exactly once, not also Cancel or a bubbled second click.
test "confirming fires once and closes the dialog" {
    try gooey.testing.simulate(PromptApp, 8, &.{
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .absent = .alertdialog },
        .{ .expect = .{ .role = .status, .value = "1 0" } },
        .{ .expect = .{ .role = .button, .name = "Delete", .focused = true } },
    });
}
