const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const Key = gooey.Key;
const Theme = gooey.Theme;

pub const checkmark_path = "M9 16.17L4.83 12l-1.42 1.41L9 19 21 7l-1.41-1.41z";

/// Resolves the shared order disabled > pressed > hovered > rest for a toggle.
/// A null id (no key) cannot be tracked between frames, so it stays at rest.
pub fn controlState(cx: *Cx, id: ?gooey.ElementId, disabled: bool) Theme.ControlState {
    if (disabled) return .disabled;
    const target = id orelse return .rest;
    assert(target.isKeyed());
    if (cx.pressed(target)) return .pressed;
    if (cx.hovered(target)) return .hovered;
    return .rest;
}

pub const Checkbox = struct {
    checked: bool,
    on_click: ?Handler = null,
    key: ?Key = null,
    size: Theme.ControlSize = .medium,
    /// Overrides the box edge in logical pixels; null scales it with `size`.
    indicator_size: ?f32 = null,
    disabled: bool = false,
    label: ?[]const u8 = null,
    accessible_name: ?[]const u8 = null,
    accessible_description: ?[]const u8 = null,

    pub fn render(self: Checkbox, cx: *Cx) void {
        assert(self.accessible_name != null or self.label != null);
        if (self.indicator_size) |edge| assert(std.math.isFinite(edge));
        if (self.indicator_size) |edge| assert(edge > 0);
        const theme = cx.theme();
        const metrics = theme.controlMetrics(self.size);
        const edge = self.indicator_size orelse indicatorEdge(metrics);
        assert(edge > 0);
        // A keyless checkbox has no stable id, so it shows only rest and disabled states.
        const id = if (self.key) |key| cx.id(key) else null;
        const state = controlState(cx, id, self.disabled);
        const focus_target = if (self.disabled) null else id;
        const focused = if (focus_target) |target| cx.focusVisibleWithin(target) else false;
        const fill = theme.controlColors(if (self.checked) .primary else .input, state);
        const text = theme.controlColors(.input, state).foreground;
        const rest_border = fill.border orelse fill.background;
        const border = if (focused) theme.controlFocusColor() else rest_border;
        const on_click = if (self.disabled) null else self.on_click;
        if (self.disabled) assert(on_click == null);
        cx.render(ui.box(.{
            .key = self.key,
            .style = .{
                .direction = .row,
                .height = .{ .fixed = @max(metrics.min_height, edge) },
                .gap = metrics.gap,
                .alignment = .center_cross,
                .corner_radius = .all(theme.radius_sm),
                .cursor = if (on_click != null) .pointer else .default,
            },
            .focusable = on_click != null,
            .on_click = on_click,
            .a11y = .{
                .role = .checkbox,
                .label = self.accessible_name orelse self.label,
                .description = self.accessible_description,
                .checked = self.checked,
                .disabled = self.disabled,
            },
        }, .{
            ui.box(.{ .style = .{
                .width = .{ .fixed = edge },
                .height = .{ .fixed = edge },
                .background = .{ .rgba = fill.background },
                .border = .{ .width = if (focused) 2 else 1, .color = .{ .rgba = border } },
                .corner_radius = .all(@min(theme.radius_sm, edge / 4)),
                .alignment = .center,
            } }, .{
                if (self.checked) ui.paint(Checkmark, Checkmark.of(state), Checkmark.paint, .{
                    .width = .{ .fixed = edge * 0.7 },
                    .height = .{ .fixed = edge * 0.7 },
                }) else null,
            }),
            if (self.label) |label| ui.text(label, .{
                .size = metrics.font_size,
                .color = .{ .rgba = text },
            }) else null,
        }));
    }

    /// The box tracks the label: 16, 18 and 20 px beside 14, 16 and 18 px text.
    pub fn indicatorEdge(metrics: Theme.ControlMetrics) f32 {
        assert(metrics.font_size > 0);
        const edge = @as(f32, @floatFromInt(metrics.font_size)) + 2;
        assert(edge < metrics.min_height);
        return edge;
    }

    /// Paint data outlives the build, so each state has one static instance.
    const Checkmark = struct {
        state: Theme.ControlState,

        const states = blk: {
            const values = std.enums.values(Theme.ControlState);
            var result: [values.len]Checkmark = undefined;
            for (values, 0..) |value, index| {
                assert(@backingInt(value) == index);
                result[index] = .{ .state = value };
            }
            break :blk result;
        };

        fn of(state: Theme.ControlState) *const Checkmark {
            const mark = &states[@backingInt(state)];
            assert(mark.state == state);
            return mark;
        }

        fn paint(self: *const Checkmark, painter: *ui.Painter) void {
            assert(painter.bounds.width > 0);
            assert(painter.bounds.height > 0);
            const colors = painter.theme().controlColors(.primary, self.state);
            painter.svg(checkmark_path, painter.bounds, .{ .fill = colors.foreground });
        }
    };
};
