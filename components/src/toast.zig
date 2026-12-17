const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const ui = gooey.ui;
const Cx = gooey.Cx;
const Effects = gooey.Effects;
const Theme = gooey.Theme;
const IconButton = @import("icon_button.zig").IconButton;
const Lucide = @import("lucide.zig").Lucide;

/// Toasts shown at once. A fifth `push` returns `error.ToastQueueFull`.
pub const toast_count_max: u32 = 4;
pub const toast_title_bytes_max: u32 = 64;
pub const toast_description_bytes_max: u32 = 160;
pub const toast_duration_ms_default: u32 = 4_000;
/// One minute keeps every expiry inside the platform's render-delay bound.
pub const toast_duration_ms_max: u32 = 60_000;

comptime {
    assert(toast_count_max > 0);
    assert(toast_count_max <= 32);
    assert(toast_duration_ms_default <= toast_duration_ms_max);
}

pub const ToastOptions = struct {
    title: []const u8,
    description: ?[]const u8 = null,
    tone: Theme.AlertTone = .default,
    duration_ms: u32 = toast_duration_ms_default,
};

/// Fixed storage for up to `toast_count_max` notifications. Embed one in app state; it
/// owns its text, so callers may pass frame-lifetime slices.
///
/// Overload policy: `push` on a full queue returns `error.ToastQueueFull` and changes
/// nothing. It never grows, never evicts an older toast and never drops silently. The
/// caller decides: skip the new message, or dismiss one first.
pub const ToastQueue = struct {
    toasts: [toast_count_max]Toast = undefined,
    count: u32 = 0,
    serial_next: u32 = 1,

    /// Queues a toast and announces its title politely. `effects.announce` holds one
    /// announcement per handler, so the calling handler must not announce as well.
    pub fn push(self: *ToastQueue, options: ToastOptions, effects: *Effects) error{
        ToastQueueFull,
    }!void {
        assert(options.title.len > 0);
        assert(options.title.len <= toast_title_bytes_max);
        assert(options.duration_ms > 0);
        assert(options.duration_ms <= toast_duration_ms_max);
        assert(self.count <= toast_count_max);
        if (self.count == toast_count_max) return error.ToastQueueFull;
        const toast = &self.toasts[self.count];
        toast.* = .{
            .serial = self.serial_next,
            .tone = options.tone,
            .duration_ms = options.duration_ms,
            .shown_at_ns = null,
            .title_len = @intCast(options.title.len),
            .description_len = 0,
            .title_bytes = @splat(0),
            .description_bytes = @splat(0),
        };
        @memcpy(toast.title_bytes[0..options.title.len], options.title);
        if (options.description) |description| {
            assert(description.len > 0);
            assert(description.len <= toast_description_bytes_max);
            @memcpy(toast.description_bytes[0..description.len], description);
            toast.description_len = @intCast(description.len);
        }
        self.count += 1;
        self.serial_next +%= 1;
        if (self.serial_next == 0) self.serial_next = 1;
        effects.announce(toast.title(), .polite);
        effects.requestRender();
        assert(self.count <= toast_count_max);
    }

    /// Removes the toast with `serial`; an unknown serial already expired.
    pub fn dismiss(self: *ToastQueue, serial: u32) void {
        assert(serial != 0);
        assert(self.count <= toast_count_max);
        var index: u32 = 0;
        while (index < self.count) : (index += 1) {
            if (self.toasts[index].serial == serial) {
                self.remove(index);
                return;
            }
        }
    }

    fn remove(self: *ToastQueue, index: u32) void {
        assert(index < self.count);
        const tail = self.count - 1;
        var cursor = index;
        while (cursor < tail) : (cursor += 1) self.toasts[cursor] = self.toasts[cursor + 1];
        // Zero the vacated slot so a later owner never reads stale text.
        self.toasts[tail] = std.mem.zeroes(Toast);
        self.count = tail;
        assert(self.count < toast_count_max);
    }

    /// Stamps new toasts with `now_ns`, removes expired ones and returns the delay to the
    /// next expiry in milliseconds, or null when the queue is empty.
    fn expire(self: *ToastQueue, now_ns: u64) ?u32 {
        assert(self.count <= toast_count_max);
        var wait_ms: ?u32 = null;
        var index: u32 = 0;
        var steps: u32 = 0;
        while (index < self.count) {
            steps += 1;
            assert(steps <= toast_count_max);
            const toast = &self.toasts[index];
            const shown_at_ns = toast.shown_at_ns orelse now_ns;
            toast.shown_at_ns = shown_at_ns;
            const deadline_ns = shown_at_ns + @as(u64, toast.duration_ms) * std.time.ns_per_ms;
            if (deadline_ns <= now_ns) {
                self.remove(index);
            } else {
                const left_ms: u32 = @intCast(
                    @divFloor(deadline_ns - now_ns - 1, std.time.ns_per_ms) + 1,
                );
                assert(left_ms <= toast_duration_ms_max);
                wait_ms = if (wait_ms) |wait| @min(wait, left_ms) else left_ms;
                index += 1;
            }
        }
        return wait_ms;
    }
};

const Toast = struct {
    serial: u32,
    tone: Theme.AlertTone,
    duration_ms: u32,
    shown_at_ns: ?u64,
    title_len: u8,
    description_len: u8,
    title_bytes: [toast_title_bytes_max]u8,
    description_bytes: [toast_description_bytes_max]u8,

    fn title(self: *const Toast) []const u8 {
        assert(self.title_len > 0);
        return self.title_bytes[0..self.title_len];
    }

    fn description(self: *const Toast) ?[]const u8 {
        if (self.description_len == 0) return null;
        return self.description_bytes[0..self.description_len];
    }
};

comptime {
    assert(toast_title_bytes_max <= std.math.maxInt(u8));
    assert(toast_description_bytes_max <= std.math.maxInt(u8));
}

/// Draws a queue in the window's bottom-right corner. Rendering stamps new toasts and
/// removes expired ones, then schedules a render for the next expiry. Render the
/// Toaster every frame the queue is non-empty, or toasts never expire.
pub const Toaster = struct {
    key: []const u8 = "toasts",
    queue: *ToastQueue,
    width: f32 = 340,

    pub fn render(self: Toaster, cx: *Cx) void {
        assert(self.key.len > 0);
        assert(self.width > 0);
        const wait_ms = self.queue.expire(cx.now());
        if (wait_ms) |wait| cx.requestRenderAfter(wait);
        if (self.queue.count == 0) return;
        const id = cx.id(.{ .name = self.key });
        const handle = cx.retain(ToasterState, id, .frame, ToasterState.init);
        cx.get(ToasterState, handle).queue = self.queue;
        cx.render(ui.box(.{
            .layer = .{ .kind = .popover, .anchor = .{ .window = .{} }, .clip = .escape },
            .style = .{
                .width = .{ .grow = 1 },
                .height = .{ .grow = 1 },
                .padding = .all(16),
                .alignment = .{ .main = .end, .cross = .end },
            },
        }, .{ui.box(.{
            .key = .{ .name = self.key },
            .style = .{ .width = .{ .fixed = self.width }, .gap = 8 },
            .a11y = .{ .role = .region, .label = "Notifications" },
        }, .{ToastRows{ .queue = self.queue, .handle = handle }})}));
    }
};

/// The dismiss handler cannot bind to state nested in the app, so the Toaster's retained
/// state remembers the queue it drew last.
const ToasterState = struct {
    queue: ?*ToastQueue,

    fn init(self: *ToasterState) void {
        self.* = .{ .queue = null };
    }

    fn dismiss(self: *ToasterState, serial: u32, effects: *Effects) void {
        const queue = self.queue orelse return;
        queue.dismiss(serial);
        effects.requestRender();
    }
};

const ToastRows = struct {
    queue: *const ToastQueue,
    handle: gooey.Handle(ToasterState),

    pub fn render(self: ToastRows, cx: *Cx) void {
        assert(self.queue.count <= toast_count_max);
        for (self.queue.toasts[0..self.queue.count]) |*toast| {
            cx.render(ToastCard{ .toast = toast, .handle = self.handle });
        }
    }
};

const ToastCard = struct {
    toast: *const Toast,
    handle: gooey.Handle(ToasterState),

    pub fn render(self: ToastCard, cx: *Cx) void {
        const toast = self.toast;
        assert(toast.serial != 0);
        const theme = cx.theme();
        const colors = theme.alertColors(toast.tone);
        const size = theme.font_size_base;
        assert(size > 2);
        cx.render(ui.box(.{
            .key = .{ .index = toast.serial },
            .style = .{
                .direction = .row,
                .width = .fill,
                .padding = .symmetric(14, 10),
                .gap = 8,
                .background = .{ .rgba = colors.background },
                .border = .{ .width = 1, .color = .{ .rgba = colors.border } },
                .corner_radius = .all(theme.radius_md),
                .shadow = .{ .blur = 12, .offset_y = 4 },
            },
            .a11y = .{ .role = .status, .label = toast.title() },
        }, .{
            ui.box(.{ .style = .{ .width = .fill, .gap = 2 } }, .{
                ui.text(toast.title(), .{
                    .size = size,
                    .weight = .semibold,
                    .color = .{ .rgba = colors.foreground },
                    .wrap = .words,
                }),
                if (toast.description()) |text| ui.text(text, .{
                    .size = size - 2,
                    .color = .{ .rgba = colors.foreground },
                    .wrap = .words,
                }) else null,
            }),
            IconButton{
                .icon = Lucide.x,
                .accessible_name = "Dismiss notification",
                .size = .small,
                .on_click = cx.on(ToasterState.dismiss, .{
                    .entity = self.handle,
                    .arg = toast.serial,
                }),
            },
        }));
    }
};

/// Pushes one toast per press and exposes the outcome as the group value, so tests read
/// the queue count and the overload error through the accessibility tree.
fn Notifier(comptime duration_ms: u32) type {
    return struct {
        queue: ToastQueue = .{},
        full: bool = false,

        const Self = @This();

        fn notify(self: *Self, effects: *Effects) void {
            self.queue.push(.{
                .title = "Saved",
                .tone = .success,
                .duration_ms = duration_ms,
            }, effects) catch |err| switch (err) {
                error.ToastQueueFull => self.full = true,
            };
        }

        fn render(cx: *Cx) void {
            const state = cx.state(Self);
            // The Toaster expires toasts while it builds, so it comes before the count.
            cx.render(ui.box(.{ .style = .{ .width = .fill, .height = .fill } }, .{
                Toaster{ .queue = &state.queue },
                @import("button.zig").Button{ .label = "Notify", .on_click = cx.on(notify, .{}) },
                Count{},
            }));
        }

        const Count = struct {
            pub fn render(_: Count, cx: *Cx) void {
                const state = cx.state(Self);
                cx.render(ui.box(.{ .a11y = .{
                    .role = .group,
                    .value = cx.fmt("{d} {s}", .{
                        state.queue.count,
                        if (state.full) "full" else "open",
                    }),
                } }, .{}));
            }
        };

        const App = gooey.App(Self, render, .{
            .title = "Toast",
            .width = 480,
            .height = 360,
            .limits = .small,
        });
    };
}

// Every simulated step advances the clock by at least 1 ms, so a 1 ms toast is shown by
// the push's build and gone after the next input.
test "a toast expires after its duration" {
    try gooey.testing.simulate(Notifier(1).App, 11, &.{
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .status, .name = "Saved" } },
        .{ .key = .shift },
        .{ .absent = .status },
        .{ .expect = .{ .role = .group, .value = "0 open" } },
    });
}

// Fill the queue exactly, then push once more: the fifth push fails without evicting.
test "a full toast queue rejects one more push and keeps its toasts" {
    try gooey.testing.simulate(Notifier(toast_duration_ms_max).App, 12, &.{
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .key = .@"return" },
        .{ .key = .@"return" },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .group, .value = "4 open" } },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .group, .value = "4 full" } },
    });
}

// Tab leaves the Notify button for the toast's dismiss button, which removes the toast.
test "the dismiss button removes its toast" {
    try gooey.testing.simulate(Notifier(toast_duration_ms_max).App, 13, &.{
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .key = .tab },
        .{ .key = .@"return" },
        .{ .absent = .status },
        .{ .expect = .{ .role = .group, .value = "0 open" } },
    });
}
