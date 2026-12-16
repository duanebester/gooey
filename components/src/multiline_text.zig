const std = @import("std");
const gooey = @import("gooey");
const text_field = @import("text_field.zig");

const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Key = gooey.Key;
const AreaEngine = gooey.AreaEngine;
const EditorEngine = gooey.EditorEngine;

pub const TextArea = struct {
    key: []const u8,
    bind: *[]const u8,
    placeholder: []const u8 = "",
    width: ?f32 = 300,
    rows: u16 = 4,
    padding: f32 = 8,
    border_width: f32 = 1,

    const scrollbar_width: f32 = 8;

    pub fn render(self: TextArea, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.rows > 0);
        if (self.width) |width| assert(width > 0);
        const theme = cx.theme();
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(AreaEngine, id, .{ .scope = id }, initEngine);
        const engine = cx.get(AreaEngine, handle);
        engine.syncBound(self.bind);
        const focused = cx.focused(id);
        text_field.set_view(&engine.view, theme, id, self.placeholder);
        const inset = self.padding + self.border_width;
        const line_height = cx.fontMetrics().line_height;
        const viewport_height = line_height * @as(f32, @floatFromInt(self.rows));
        engine.resolvePointer(cx, .{
            .text_x = inset,
            .text_y = inset,
            .right_inset = inset,
            .viewport_height = viewport_height,
            .gutter_end = 0,
        });
        const engine_actions = text_field.text_actions(cx, AreaEngine, handle);
        engine.follow(line_height, viewport_height);
        engine.blink(cx, focused);
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_key = cx.on(AreaEngine.onKey, .{ .entity = handle }),
            .key_context = gooey.keymaps.context_area,
            .actions = &engine_actions,
            .on_pointer_drag = cx.on(AreaEngine.onPointerDrag, .{ .entity = handle }),
            .style = .{
                .width = if (self.width) |width| .{ .fixed = width } else .{ .grow = 1 },
                .height = .{ .fixed = viewport_height + inset * 2 },
                .padding = .all(inset),
                .background = .surface,
                .border = .{
                    .width = self.border_width,
                    .color = if (focused) .border_focus else .border,
                },
                .corner_radius = .all(theme.radius_md),
                .cursor = .text,
            },
            .a11y = .{
                .role = .textarea,
                .label = self.placeholder,
                .value = if (engine.len > 0) engine.text() else null,
                .selection = .{ .start = engine.selectionStart(), .end = engine.selectionEnd() },
            },
        }, .{
            ui.paint(AreaEngine, engine, paintArea, .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
            }),
        }));
    }

    fn initEngine(engine: *AreaEngine) void {
        assert(engine.len == 0);
    }

    fn paintArea(engine: *const AreaEngine, painter: *ui.Painter) void {
        paintText(engine, painter);
    }

    fn paintText(engine: anytype, painter: *ui.Painter) void {
        const bounds = painter.bounds;
        const metrics = painter.fontMetrics();
        const size: u16 = @intFromFloat(metrics.point_size);
        painter.pushClip(bounds);
        defer painter.popClip();
        if (engine.len == 0 and engine.preedit_len == 0) {
            const style = ui.PaintText{ .size = size, .color = engine.view.placeholder_color };
            const baseline = metrics.calcBaseline(bounds.y, metrics.line_height);
            _ = painter.textOnBaseline(engine.view.placeholder, bounds.x, baseline, style);
        } else {
            paintLines(engine, painter, size);
        }
        if (engine.view.focused) paintCaret(engine, painter, size);
        paintScrollbar(engine, painter);
    }

    fn paintLines(engine: anytype, painter: *ui.Painter, size: u16) void {
        const bounds = painter.bounds;
        const line_height = painter.fontMetrics().line_height;
        var start: u32 = 0;
        var top = bounds.y - engine.scroll_y;
        var line_count: u32 = 0;
        const range = engine.preeditRange();
        while (line_count <= engine.len) : (line_count += 1) {
            if (top > bounds.y + bounds.height) break;
            var end = engine.lineEnd(start);
            const marked = engine.preedit_len > 0 and start <= range.start and range.start <= end;
            if (marked and range.end > end) end = engine.lineEnd(range.end);
            if (top + line_height >= bounds.y) {
                if (marked) {
                    paintMarkedLine(engine, painter, size, .{ .start = start, .end = end }, top);
                } else {
                    paintLine(engine, painter, size, start, end, top);
                }
            }
            if (end == engine.len) break;
            start = end + 1;
            top += line_height;
        }
        assert(line_count <= engine.len);
    }

    fn paintLine(
        engine: anytype,
        painter: *ui.Painter,
        size: u16,
        start: u32,
        end: u32,
        top: f32,
    ) void {
        assert(start <= end);
        const metrics = painter.fontMetrics();
        const style = ui.PaintText{ .size = size, .color = engine.view.text_color };
        const line = engine.text()[start..end];
        const left = painter.bounds.x;
        if (engine.view.focused and engine.preedit_len == 0 and engine.hasSelection()) {
            const from = @max(engine.selectionStart(), start);
            const to = @min(engine.selectionEnd(), end);
            if (from <= to and engine.selectionEnd() > start) {
                const x0 = painter.measureText(line[0 .. from - start], style);
                const x1 = painter.measureText(line[0 .. to - start], style);
                const newline: f32 = if (engine.selectionEnd() > end) 4 else 0;
                painter.fill(.{
                    .x = left + x0,
                    .y = top,
                    .width = x1 - x0 + newline,
                    .height = metrics.line_height,
                }, engine.view.selection_color);
            }
        }
        const baseline = metrics.calcBaseline(top, metrics.line_height);
        _ = painter.textOnBaseline(line, left, baseline, style);
    }

    fn paintMarkedLine(
        engine: anytype,
        painter: *ui.Painter,
        size: u16,
        line: struct { start: u32, end: u32 },
        top: f32,
    ) void {
        const range = engine.preeditRange();
        assert(line.start <= range.start);
        assert(range.end <= line.end);
        const text = engine.text();
        const metrics = painter.fontMetrics();
        const baseline = metrics.calcBaseline(top, metrics.line_height);
        const style = ui.PaintText{ .size = size, .color = engine.view.text_color };
        const origin_x = painter.bounds.x;
        const before = text[line.start..range.start];
        const pen = origin_x + painter.textOnBaseline(before, origin_x, baseline, style);
        const width = painter.textOnBaseline(engine.preeditText(), pen, baseline, style);
        painter.fill(
            .{ .x = pen, .y = baseline + 2, .width = width, .height = 1 },
            engine.view.preedit_underline_color,
        );
        _ = painter.textOnBaseline(text[range.end..line.end], pen + width, baseline, style);
    }

    fn paintCaret(engine: anytype, painter: *ui.Painter, size: u16) void {
        assert(engine.view.focused);
        const line_height = painter.fontMetrics().line_height;
        const style = ui.PaintText{ .size = size, .color = engine.view.caret_color };
        const cursor = engine.preeditRange().start;
        const start = engine.lineStart(cursor);
        const row: f32 = @floatFromInt(engine.lineOf(cursor));
        const prefix = engine.text()[start..cursor];
        const caret = ui.Rect{
            .x = painter.bounds.x + painter.measureText(prefix, style),
            .y = painter.bounds.y + row * line_height - engine.scroll_y,
            .width = 1.5,
            .height = line_height,
        };
        const preedit = engine.preeditText();
        if (preedit.len == 0 and engine.view.caret_visible) {
            painter.fill(caret, engine.view.caret_color);
        }
        var ime_rect = caret;
        ime_rect.x += painter.measureText(preedit, style);
        painter.imeCursor(.{
            .owner = engine.view.id,
            .cursor_rect = ime_rect,
            .selected_start = engine.selectionStart(),
            .selected_end = engine.selectionEnd(),
            .layout = .{
                .origin_x = painter.bounds.x,
                .first_line_y = painter.bounds.y - engine.scroll_y,
                .viewport = painter.bounds,
            },
        });
    }

    fn paintScrollbar(engine: anytype, painter: *ui.Painter) void {
        const bounds = painter.bounds;
        const line_height = painter.fontMetrics().line_height;
        const lines: f32 = @floatFromInt(engine.displayLineCount());
        const content_height = lines * line_height;
        if (content_height <= bounds.height) return;
        const track = ui.Rect{
            .x = bounds.x + bounds.width - scrollbar_width,
            .y = bounds.y,
            .width = scrollbar_width,
            .height = bounds.height,
        };
        painter.fill(track, engine.view.scrollbar_track_color);
        const thumb_height = @max(20, bounds.height * bounds.height / content_height);
        const travel = bounds.height - thumb_height;
        const scroll_max = content_height - bounds.height;
        assert(scroll_max > 0);
        var thumb = track;
        thumb.y += travel * engine.scroll_y / scroll_max;
        thumb.height = thumb_height;
        painter.fill(thumb, engine.view.scrollbar_thumb_color);
    }
};

pub const CodeEditor = struct {
    key: []const u8,
    bind: *[]const u8,
    placeholder: []const u8 = "",
    width: ?f32 = 500,
    rows: ?u16 = 10,
    padding: f32 = 8,
    border_width: f32 = 1,
    show_line_numbers: bool = true,
    gutter_width: f32 = 50,
    show_status_bar: bool = true,
    status_bar_height: f32 = 22,
    language_mode: []const u8 = "Plain Text",
    encoding: []const u8 = "UTF-8",
    tab_size: u8 = 4,
    use_hard_tabs: bool = false,

    pub fn render(self: CodeEditor, cx: *Cx) void {
        assert(self.key.len > 0);
        if (self.rows) |rows| assert(rows > 0);
        const theme = cx.theme();
        const key = Key{ .name = self.key };
        const id = cx.id(key);
        const handle = cx.retain(EditorEngine, id, .{ .scope = id }, initEngine);
        const engine = cx.get(EditorEngine, handle);
        engine.syncBound(self.bind);
        const focused = cx.focused(id);
        text_field.set_view(&engine.view, theme, id, self.placeholder);
        engine.indent = .{ .size = self.tab_size, .hard_tabs = self.use_hard_tabs };
        const gutter = if (self.show_line_numbers) self.gutter_width else 0;
        const line_height = cx.fontMetrics().line_height;
        const viewport_height = if (self.rows) |rows|
            line_height * @as(f32, @floatFromInt(rows))
        else
            self.filledViewportHeight(cx, id, line_height);
        const separator: f32 = if (gutter > 0) 1 else 0;
        engine.resolvePointer(cx, .{
            .text_x = self.border_width + gutter + separator + self.padding,
            .text_y = self.border_width + self.padding,
            .right_inset = self.border_width + self.padding,
            .viewport_height = viewport_height,
            .gutter_end = self.border_width + gutter,
        });
        const engine_actions = text_field.text_actions(cx, EditorEngine, handle);
        engine.follow(line_height, viewport_height);
        engine.blink(cx, focused);
        cx.render(ui.box(.{
            .key = key,
            .focusable = true,
            .on_key = cx.on(EditorEngine.onKey, .{ .entity = handle }),
            .key_context = gooey.keymaps.context_editor,
            .actions = &engine_actions,
            .on_pointer_drag = cx.on(EditorEngine.onPointerDrag, .{ .entity = handle }),
            .style = .{
                .width = if (self.width) |width| .{ .fixed = width } else .{ .grow = 1 },
                .height = if (self.rows == null) .{ .grow = 1 } else .fit,
                .padding = .all(self.border_width),
                .background = .surface,
                .border = .{
                    .width = self.border_width,
                    .color = if (focused) .border_focus else .border,
                },
                .corner_radius = .all(theme.radius_md),
                .cursor = .text,
            },
            .a11y = .{
                .role = .textarea,
                .label = if (self.placeholder.len > 0) self.placeholder else "Code editor",
                .value = if (engine.len > 0) engine.text() else null,
                .selection = .{ .start = engine.selectionStart(), .end = engine.selectionEnd() },
            },
        }, .{
            ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = if (self.rows == null)
                    .{ .grow = 1 }
                else
                    .{ .fixed = viewport_height + self.padding * 2 },
            } }, .{
                if (gutter > 0) ui.box(.{ .style = .{
                    .width = .{ .fixed = gutter },
                    .height = .{ .grow = 1 },
                    .padding = .symmetric(0, self.padding),
                } }, .{
                    ui.paint(EditorEngine, engine, paintGutter, .{
                        .width = .{ .grow = 1 },
                        .height = .{ .grow = 1 },
                    }),
                }) else null,
                if (gutter > 0) separatorBox(.vertical) else null,
                ui.box(.{ .style = .{
                    .width = .{ .grow = 1 },
                    .height = .{ .grow = 1 },
                    .padding = .all(self.padding),
                } }, .{
                    ui.paint(EditorEngine, engine, paintEditorText, .{
                        .width = .{ .grow = 1 },
                        .height = .{ .grow = 1 },
                    }),
                }),
            }),
            if (self.show_status_bar) separatorBox(.horizontal) else null,
            if (self.show_status_bar) StatusBar{ .editor = &self, .engine = engine } else null,
        }));
    }

    fn filledViewportHeight(
        self: *const CodeEditor,
        cx: *Cx,
        id: gooey.ElementId,
        line_height: f32,
    ) f32 {
        assert(self.rows == null);
        assert(line_height > 0);
        const bounds = cx.bounds(id) orelse {
            cx.requestRenderAfter(0);
            return line_height;
        };
        var chrome = self.border_width * 2 + self.padding * 2;
        if (self.show_status_bar) chrome += self.status_bar_height + 1;
        const lines = @floor(@max(0, bounds.height - chrome) / line_height);
        return @max(1, lines) * line_height;
    }

    fn initEngine(engine: *EditorEngine) void {
        assert(engine.len == 0);
    }

    fn paintEditorText(engine: *const EditorEngine, painter: *ui.Painter) void {
        if (engine.view.focused) {
            const line_height = painter.fontMetrics().line_height;
            const row: f32 = @floatFromInt(engine.lineOf(engine.preeditRange().start));
            painter.pushClip(painter.bounds);
            painter.fill(.{
                .x = painter.bounds.x,
                .y = painter.bounds.y + row * line_height - engine.scroll_y,
                .width = painter.bounds.width,
                .height = line_height,
            }, engine.view.selection_color.withAlpha(0.08));
            painter.popClip();
        }
        TextArea.paintText(engine, painter);
    }

    fn separatorBox(direction: enum { vertical, horizontal }) ui.Box.Element(@TypeOf(.{})) {
        const thickness = ui.Sizing{ .fixed = 1 };
        const span = ui.Sizing{ .grow = 1 };
        return ui.box(.{ .style = .{
            .width = if (direction == .vertical) thickness else span,
            .height = if (direction == .vertical) span else thickness,
            .background = .border,
        } }, .{});
    }

    fn paintGutter(engine: *const EditorEngine, painter: *ui.Painter) void {
        const bounds = painter.bounds;
        const metrics = painter.fontMetrics();
        const line_height = metrics.line_height;
        const size: u16 = @intFromFloat(metrics.point_size);
        painter.pushClip(bounds);
        defer painter.popClip();
        const line_count = engine.displayLineCount();
        const caret_line = engine.lineOf(engine.preeditRange().start);
        const first: u32 = @intFromFloat(engine.scroll_y / line_height);
        const visible: u32 = @intFromFloat(@ceil(bounds.height / line_height) + 1);
        var line = first;
        while (line < @min(line_count, first + visible)) : (line += 1) {
            var buffer: [10]u8 = undefined;
            comptime assert(std.fmt.count("{d}", .{std.math.maxInt(u32)}) <= buffer.len);
            const label = std.fmt.bufPrint(&buffer, "{d}", .{line + 1}) catch unreachable;
            const view = &engine.view;
            const color = if (line == caret_line) view.text_color else view.placeholder_color;
            const style = ui.PaintText{ .size = size, .color = color };
            const x = bounds.x + bounds.width - 8 - painter.measureText(label, style);
            const row: f32 = @floatFromInt(line);
            const top = bounds.y + row * line_height - engine.scroll_y;
            _ = painter.textOnBaseline(label, x, metrics.calcBaseline(top, line_height), style);
        }
    }

    const StatusBar = struct {
        editor: *const CodeEditor,
        engine: *const EditorEngine,

        pub fn render(self: StatusBar, cx: *Cx) void {
            const engine = self.engine;
            const line = engine.lineOf(engine.cursor) + 1;
            const column = engine.cursor - engine.lineStart(engine.cursor) + 1;
            var position_buffer: [32]u8 = undefined;
            var indent_buffer: [16]u8 = undefined;
            comptime assert(std.fmt.count("Ln {d}, Col {d}", .{
                std.math.maxInt(u32),
                std.math.maxInt(u32),
            }) <= position_buffer.len);
            const position = std.fmt.bufPrint(&position_buffer, "Ln {d}, Col {d}", .{
                line,
                column,
            }) catch unreachable;
            const indent_name = if (self.editor.use_hard_tabs) "Tab" else "Spaces";
            comptime assert(std.fmt.count("Spaces: {d}", .{
                std.math.maxInt(u8),
            }) <= indent_buffer.len);
            const indent = std.fmt.bufPrint(&indent_buffer, "{s}: {d}", .{
                indent_name,
                self.editor.tab_size,
            }) catch unreachable;
            const style = ui.Text{ .size = 12, .color = .muted };
            cx.render(ui.box(.{ .style = .{
                .direction = .row,
                .width = .{ .grow = 1 },
                .height = .{ .fixed = self.editor.status_bar_height },
                .padding = .symmetric(10, 0),
                .gap = 16,
                .alignment = .center_cross,
            } }, .{
                ui.text(position, style),
                ui.box(.{ .style = .{ .width = .{ .grow = 1 } } }, .{}),
                ui.text(indent, style),
                ui.text(self.editor.encoding, style),
                ui.text(self.editor.language_mode, style),
            }));
        }
    };
};
