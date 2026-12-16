const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;
const controlState = @import("checkbox.zig").controlState;
const Theme = gooey.Theme;

pub const Switch = struct {
    checked: bool,
    on_click: ?Handler = null,
    key: ?Key = null,
    size: Theme.ControlSize = .medium,
    label: ?[]const u8 = null,
    disabled: bool = false,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    const thumb_inset: f32 = 2;

    /// Track and thumb edges in logical pixels for one control size.
    const Track = struct {
        width: f32,
        height: f32,
        thumb: f32,

        /// 20, 22 and 24 px tracks beside 14, 16 and 18 px text, so a medium
        /// switch keeps its original 40 by 22 px shape.
        fn of(metrics: Theme.ControlMetrics) Track {
            const height = @as(f32, @floatFromInt(metrics.font_size)) + 6;
            assert(height < metrics.min_height);
            const track: Track = .{
                .width = height * 2 - 4,
                .height = height,
                .thumb = height - thumb_inset * 2,
            };
            assert(track.thumb > 0);
            assert(track.width > track.thumb * 2);
            return track;
        }
    };

    pub fn render(self: Switch, cx: *Cx) void {
        assert(self.accessible_name != null or self.label != null);
        if (self.label) |label| assert(label.len > 0);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const track = Track.of(metrics);
        const on_click = if (self.disabled) null else self.on_click;
        if (self.disabled) assert(on_click == null);
        // A keyless switch has no stable id, so it shows only rest and disabled states.
        const id = if (self.key) |key| cx.id(key) else null;
        const state = controlState(cx, id, self.disabled);
        const focus_target = if (on_click != null) id else null;
        const focused = if (focus_target) |target| cx.focusVisibleWithin(target) else false;
        // Checked uses the primary fill and label; unchecked uses the input field so
        // the thumb keeps the field's text contrast against its surface.
        const colors = theme.controlColors(if (self.checked) .primary else .input, state);
        const text = theme.controlColors(.input, state).foreground;
        const rest_border = colors.border orelse colors.background;
        const border = if (focused) theme.controlFocusColor() else rest_border;
        cx.render(ui.box(.{
            .key = self.key,
            .style = .{
                .direction = .row,
                .height = .{ .fixed = metrics.min_height },
                .gap = metrics.gap,
                .alignment = .center_cross,
                .corner_radius = .all(track.height / 2),
                .cursor = if (on_click != null) .pointer else .default,
            },
            .focusable = on_click != null,
            .on_click = on_click,
            .a11y = .{
                .role = .switch_,
                .label = self.accessible_name orelse self.label,
                .description = self.accessible_description,
                .checked = self.checked,
                .disabled = self.disabled,
            },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = track.width },
                .height = .{ .fixed = track.height },
                .padding = .all(thumb_inset),
                .background = .{ .rgba = colors.background },
                .border = .{ .width = if (focused) 2 else 1, .color = .{ .rgba = border } },
                .corner_radius = .all(track.height / 2),
                .direction = .row,
                .alignment = .{ .main = if (self.checked) .end else .start, .cross = .center },
            } }, .{
                ui.box(.{ .style = .{
                    .width = .{ .fixed = track.thumb },
                    .height = .{ .fixed = track.thumb },
                    .background = .{ .rgba = colors.foreground },
                    .corner_radius = .all(track.thumb / 2),
                    .shadow = .{ .blur = 3, .offset_y = 1 },
                } }, .{}),
            }),
            if (self.label) |label| ui.text(label, .{
                .size = metrics.font_size,
                .color = .{ .rgba = text },
            }) else null,
        }));
    }
};
