const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Key = gooey.Key;

pub fn Tooltip(comptime Child: type) type {
    return struct {
        key: []const u8,
        text: []const u8,
        child: Child,
        delay_ms: u32 = tooltip_delay_ms_default,
        width_max: f32 = 320,

        const Self = @This();

        pub fn render(self: Self, cx: *Cx) void {
            assert(self.key.len > 0);
            assert(self.text.len > 0);
            assert(self.width_max > 0);
            const key = Key{ .name = self.key };
            const id = cx.id(key);
            const handle = cx.retain(TooltipState, id, .frame, TooltipState.init);
            const state = cx.get(TooltipState, handle);
            const shown = state.update(.{
                .hovered = cx.hovered(id),
                .focused = cx.focusVisibleWithin(id),
                .now_ns = cx.now(),
                .delay_ns = @as(u64, self.delay_ms) * std.time.ns_per_ms,
            });
            if (state.wait_ms) |wait_ms| cx.requestRenderAfter(wait_ms);
            const height = if (cx.bounds(id)) |rect| rect.height else 0;
            cx.render(ui.box(.{
                .key = key,
                .on_key = cx.on(TooltipState.onKey, .{ .entity = handle }),
            }, .{
                self.child,
                if (shown) TooltipBubble{
                    .text = self.text,
                    .offset_y = height + tooltip_gap,
                    .width_max = self.width_max,
                } else null,
            }));
        }
    };
}

pub const tooltip_delay_ms_default: u32 = 500;
const tooltip_gap: f32 = 4;

const TooltipState = struct {
    hover_since_ns: ?u64,
    wait_ms: ?u32,
    shown: bool,
    dismissed: bool,

    const Inputs = struct { hovered: bool, focused: bool, now_ns: u64, delay_ns: u64 };

    fn init(self: *TooltipState) void {
        self.* = .{ .hover_since_ns = null, .wait_ms = null, .shown = false, .dismissed = false };
    }

    fn update(self: *TooltipState, inputs: Inputs) bool {
        self.wait_ms = null;
        if (!inputs.hovered and !inputs.focused) {
            self.hover_since_ns = null;
            self.dismissed = false;
            self.shown = false;
            return false;
        }
        if (!inputs.hovered) {
            self.hover_since_ns = null;
        } else {
            if (self.hover_since_ns == null) self.hover_since_ns = inputs.now_ns;
        }
        var rested = false;
        if (self.hover_since_ns) |since_ns| {
            assert(since_ns <= inputs.now_ns);
            const elapsed_ns = inputs.now_ns - since_ns;
            rested = elapsed_ns >= inputs.delay_ns;
            if (!rested) {
                const wait_ns = inputs.delay_ns - elapsed_ns;
                assert(wait_ns > 0);
                const wait_ms = @divFloor(wait_ns - 1, std.time.ns_per_ms) + 1;
                assert(wait_ms <= std.math.maxInt(u32));
                self.wait_ms = @intCast(wait_ms);
            }
        }
        self.shown = !self.dismissed and (inputs.focused or rested);
        if (self.shown or self.dismissed) self.wait_ms = null;
        if (self.shown) assert(!self.dismissed);
        return self.shown;
    }

    fn onKey(self: *TooltipState, effects: *Effects) void {
        const event = effects.inputEvent() orelse return;
        if (event.* != .key_down) return;
        if (event.key_down.key != .escape) return;
        if (!self.shown) return;
        self.dismissed = true;
        self.shown = false;
        effects.requestRender();
        effects.stopPropagation();
    }
};

const TooltipBubble = struct {
    text: []const u8,
    offset_y: f32,
    width_max: f32,

    pub fn render(self: TooltipBubble, cx: *Cx) void {
        assert(self.offset_y >= tooltip_gap);
        assert(self.width_max > 0);
        const theme = cx.theme();
        cx.render(ui.box(.{
            .layer = .{
                .kind = .tooltip,
                .anchor = .{ .parent = .{ .y = self.offset_y } },
                .clip = .escape,
            },
            .style = .{
                .width_max = self.width_max,
                .padding = .symmetric(8, 4),
                .background = .overlay,
                .border = .{ .width = 1, .color = .border },
                .corner_radius = .all(theme.radius_sm),
                .shadow = .{ .blur = 8, .offset_y = 2 },
            },
            .a11y = .{ .role = .tooltip, .label = self.text },
        }, .{
            ui.text(self.text, .{
                .size = theme.font_size_base -| 2,
                .color = .text,
                .wrap = .words,
            }),
        }));
    }
};
