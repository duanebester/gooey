const std = @import("std");
const gooey = @import("gooey");
const text_field = @import("text_field.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;
const Color = ui.Color;
const InputEngine = gooey.InputEngine;

pub const TextInput = struct {
    key: []const u8,
    /// Bind one app-owned TextBuffer per editor. Unmount drops editing state only.
    bind: gooey.TextBinding,
    placeholder: []const u8 = "",
    size: gooey.Theme.ControlSize = .medium,
    width: ?f32 = 200,
    /// Overrides horizontal padding and sets the minimum vertical padding.
    padding: ?f32 = null,
    border_width: f32 = 1,
    border_color: ?ui.ColorToken = null,
    /// False inside a frame the parent draws, as `SearchInput` and `Combobox` do. The input then
    /// draws no background, border or focus ring, which would cover the parent's border.
    framed: bool = true,
    /// Runs on Return, but not on the Return that ends an IME composition or on key repeat.
    /// The handler decides whether to clear the text. Never runs while disabled.
    on_submit: ?gooey.Handler = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,
    /// Not focusable, ignores input and shows the disabled colors.
    disabled: bool = false,
    /// Focusable and selectable; copy works, every edit is rejected.
    read_only: bool = false,

    pub fn render(self: TextInput, cx: *Cx) void {
        assert(self.key.len > 0);
        const theme = cx.theme();
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = InputEngine.mount(cx, id, &self.bind);
        const engine = cx.get(InputEngine, handle);
        engine.setReadOnly(self.read_only or self.disabled);
        const focused = !self.disabled and cx.focused(id);
        const colors = theme.controlColors(.input, text_field.control_state(cx, id, self.disabled));
        text_field.set_view(&engine.view, theme, id, self.placeholder);
        text_field.set_colors(&engine.view, &colors);
        const font = cx.fontMetrics();
        const font_size = theme.controlMetrics(self.size).font_size;
        assert(font_size > 0);
        assert(font.point_size > 0);
        // The engine scales every measurement, hit, and scroll by this, so the painted
        // text, caret, selection, IME rect, and pointer all agree at the themed size.
        engine.view.font_scale = @as(f32, @floatFromInt(font_size)) / font.point_size;
        const line_height = font.line_height * engine.view.font_scale;
        const style = self.control_style(theme, .{
            .colors = &colors,
            .focused = focused,
            .line_height = line_height,
        });
        engine.resolvePointer(cx, .{
            .text_x = style.padding.left,
            .text_y = style.padding.top,
            .right_inset = style.padding.right,
            .viewport_height = line_height,
            .gutter_end = 0,
        });
        engine.followHorizontal(cx, self.viewportWidth(cx, id, style.padding.left));
        var action_storage: FieldActions = undefined;
        const field_actions = self.fieldActions(cx, handle, &action_storage);
        engine.blink(cx, focused);
        const enabled = !self.disabled;
        cx.render(ui.box(.{
            .key = key,
            .focusable = enabled,
            .on_key = if (enabled) cx.on(InputEngine.onKey, .{ .entity = handle }) else null,
            .on_pointer_drag = if (enabled)
                cx.on(InputEngine.onPointerDrag, .{ .entity = handle })
            else
                null,
            .key_context = gooey.keymaps.context_input,
            .actions = text_field.bound_actions(field_actions, self.disabled),
            .style = style,
            .a11y = .{
                .role = .textbox,
                .label = self.accessible_name orelse self.placeholder,
                .description = self.accessible_description,
                .value = if (engine.len > 0) engine.text() else null,
                .selection = .{ .start = engine.selectionStart(), .end = engine.selectionEnd() },
                .disabled = self.disabled,
                .read_only = self.read_only,
            },
        }, .{
            ui.paint(InputEngine, engine, paintInput, .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
            }),
        }));
    }

    const engine_action_count = gooey.ResourceLimits.text_field_handlers - 3;
    const FieldActions = [engine_action_count + 1]ui.ActionBinding;

    /// The editing actions, then `on_submit` if set. Unset, it binds nothing, so Return goes on
    /// to `on_key` handlers around the input, as Combobox needs.
    fn fieldActions(
        self: *const TextInput,
        cx: *Cx,
        handle: anytype,
        storage: *FieldActions,
    ) []const ui.ActionBinding {
        storage[0..engine_action_count].* = text_field.text_actions(cx, InputEngine, handle);
        const handler = self.on_submit orelse return storage[0..engine_action_count];
        storage[engine_action_count] = .{
            .action = ui.action(gooey.actions.Submit),
            .handler = handler,
        };
        return storage;
    }

    fn control_style(self: *const TextInput, theme: *const gooey.Theme, options: struct {
        colors: *const gooey.Theme.ControlColors,
        focused: bool,
        line_height: f32,
    }) ui.Style {
        assert(self.border_width >= 0);
        assert((self.padding orelse 0) >= 0);
        assert(options.line_height > 0);
        if (!self.framed) assert(self.border_color == null);
        const metrics = theme.controlMetrics(self.size);
        const border_width = if (self.framed) self.border_width else 0;
        const inset_x = (self.padding orelse metrics.padding_x) + border_width;
        const inset_y_min = (self.padding orelse 0) + border_width;
        // Keep the app font's full line visible, even if it exceeds the themed row.
        const height = @max(metrics.min_height, options.line_height + 2 * inset_y_min);
        const inset_y = (height - options.line_height) * 0.5;
        var style = text_field.frame_style(theme, .{
            .colors = options.colors,
            .focused = options.focused,
            .disabled = self.disabled,
            .border_width = border_width,
            .border_color = self.border_color,
            .size = self.size,
            .width = if (self.width) |width| .{ .fixed = width } else .{ .grow = 1 },
            .height = .{ .fixed = height },
            .padding = .symmetric(inset_x, inset_y),
        });
        if (!self.framed) {
            style.background = null;
            style.border = null;
        }
        return style;
    }

    const Metrics = struct { size: u16, ascender: f32, descender: f32, line_height: f32 };

    fn scaledMetrics(font: gooey.text.Metrics, scale: f32) Metrics {
        assert(font.point_size > 0);
        assert(scale > 0);
        // The scale came from a whole themed size, so rounding recovers it exactly.
        const size: u16 = @intFromFloat(@round(font.point_size * scale));
        assert(size > 0);
        return .{
            .size = size,
            .ascender = font.ascender * scale,
            .descender = font.descender * scale,
            .line_height = font.line_height * scale,
        };
    }

    fn viewportWidth(self: TextInput, cx: *Cx, id: gooey.ElementId, inset: f32) f32 {
        assert(inset >= 0);
        if (cx.bounds(id)) |bounds| return @max(0, bounds.width - inset * 2);
        if (self.width) |width| {
            assert(width >= 0);
            return @max(0, width - inset * 2);
        }
        return 0;
    }

    fn paintSelection(engine: *const InputEngine, painter: *ui.Painter, metrics: Metrics) void {
        assert(engine.view.focused);
        assert(std.math.isFinite(engine.scroll_x));
        if (!engine.hasSelection()) return;
        const bounds = painter.bounds;
        const line_height = metrics.line_height;
        const style = ui.PaintText{ .size = metrics.size, .color = engine.view.text_color };
        const text = engine.text();
        const start = painter.measureText(text[0..engine.selectionStart()], style);
        const end = painter.measureText(text[0..engine.selectionEnd()], style);
        assert(end >= start);
        painter.fill(.{
            .x = bounds.x + start - engine.scroll_x,
            .y = bounds.y + (bounds.height - line_height) / 2,
            .width = end - start,
            .height = line_height,
        }, engine.view.selection_color);
    }

    fn paintInput(engine: *const InputEngine, painter: *ui.Painter) void {
        const view = &engine.view;
        const bounds = painter.bounds;
        const metrics = scaledMetrics(painter.fontMetrics(), view.font_scale);
        const size = metrics.size;
        const text_height = metrics.ascender + metrics.descender;
        const baseline = bounds.y + (bounds.height - text_height) * 0.5 + metrics.ascender;
        assert(std.math.isFinite(engine.scroll_x));
        assert(engine.scroll_x >= 0);
        painter.pushClip(bounds);
        defer painter.popClip();
        if (view.focused and engine.preedit_len == 0) paintSelection(engine, painter, metrics);
        const text = engine.text();
        const preedit = engine.preeditText();
        const range = engine.preeditRange();
        const origin_x = bounds.x - engine.scroll_x;
        if (text.len == 0 and preedit.len == 0) {
            const style = ui.PaintText{ .size = size, .color = view.placeholder_color };
            _ = painter.textOnBaseline(view.placeholder, bounds.x, baseline, style);
        } else {
            const style = ui.PaintText{ .size = size, .color = view.text_color };
            const before = text[0..range.start];
            var pen = origin_x + painter.textOnBaseline(before, origin_x, baseline, style);
            if (preedit.len > 0) {
                const width = painter.textOnBaseline(preedit, pen, baseline, style);
                const underline = ui.Rect{
                    .x = pen,
                    .y = baseline + 2,
                    .width = width,
                    .height = 1,
                };
                painter.fill(underline, view.preedit_underline_color);
                pen += width;
            }
            _ = painter.textOnBaseline(text[range.end..], pen, baseline, style);
        }
        if (!view.focused) return;
        const caret_style = ui.PaintText{ .size = size, .color = view.caret_color };
        const caret_x = origin_x + painter.measureText(text[0..range.start], caret_style);
        const preedit_width = painter.measureText(preedit, caret_style);
        const caret = ui.Rect{
            .x = caret_x,
            .y = bounds.y + (bounds.height - metrics.line_height) / 2,
            .width = InputEngine.caret_width,
            .height = metrics.line_height,
        };
        if (preedit.len == 0 and view.caret_visible) {
            if (view.caret_pulse.active()) {
                painter.fillPulse(caret, view.caret_color, view.caret_pulse);
            } else {
                painter.fill(caret, view.caret_color);
            }
        }
        var ime_rect = caret;
        ime_rect.x += preedit_width;
        painter.imeCursor(.{
            .owner = view.id,
            .cursor_rect = ime_rect,
            .selected_start = engine.selectionStart(),
            .selected_end = engine.selectionEnd(),
            .layout = .{ .origin_x = origin_x, .first_line_y = caret.y, .viewport = bounds },
        });
    }
};
