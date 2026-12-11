const std = @import("std");
const imports = @import("imports.zig");
const clipboard = @import("clipboard.zig");
const io_mod = @import("io.zig");
const platform_mod = @import("platform.zig");
const window_mod = @import("window.zig");
const renderer_mod = @import("renderer.zig");
const video_mod = @import("video.zig");
const key_events = @import("key_events.zig");
const mouse_events = @import("mouse_events.zig");
const scroll_events = @import("scroll_events.zig");
const text_buffer = @import("text_buffer.zig");
const composition_buffer = @import("composition_buffer.zig");
const core_window = @import("../../core/window.zig");
const backend = @import("../../core/backend.zig");
const core_element = @import("../../core/element.zig");
const core_router = @import("../../core/router.zig");
const core_events = @import("../../core/events.zig");
const records = @import("../../core/records.zig");
const limits_mod = @import("../../core/limits.zig");
const ResourceLimits = limits_mod.ResourceLimits;

const assert = std.debug.assert;

const WebPlatform = platform_mod.WebPlatform;
const WebWindow = window_mod.WebWindow;
const WebRenderer = renderer_mod.WebRenderer;

pub fn Exports(comptime App: type) type {
    return struct {
        var app: ?*App = null;
        var host: ?*Host = null;

        fn init() callconv(.c) void {
            initApp() catch |err| imports.err("gooey init failed: {}", .{err});
        }

        noinline fn initApp() !void {
            assert(app == null);
            const backing = std.heap.wasm_allocator;
            const self = try backing.create(App);
            self.setBrowserProcess(io_mod.browser);
            self.beginInit(backing);
            const gpa = self.guard.allocator();
            const created = try gpa.create(Host);
            try created.initInPlace(gpa, &.{
                .title = App.title,
                .width = App.width,
                .height = App.height,
                .limits = App.limits_reserved,
            });
            try self.initCore(io_mod.browser, @floatCast(created.window.scale_factor));
            created.bind(&self.window);
            self.finishInit();
            app = self;
            host = created;
            created.platform.run();
        }

        fn frame(timestamp_ms: f64) callconv(.c) void {
            const self = app orelse return;
            const active = host.?;
            const now_ns = active.beginFrame(timestamp_ms);
            active.startImageDecode();
            self.tick(now_ns);
            active.presentTextures();
            active.endFrame();
        }

        fn videoReport(
            index: u32,
            status: u32,
            position_s: f64,
            duration_s: f64,
            width: u32,
            height: u32,
        ) callconv(.c) void {
            const active = host orelse return;
            active.video.report(index, &.{
                .status = status,
                .position_s = position_s,
                .duration_s = duration_s,
                .width = width,
                .height = height,
            });
        }

        /// The browser's answer to `imageDecode`: 0 decoded into staging, 1 not an
        /// image, 2 decoded but larger than staging.
        fn imageDecoded(entry: u32, width: u32, height: u32, status: u32) callconv(.c) void {
            const active = host orelse return;
            active.finishImageDecode(entry, width, height, status);
        }

        fn resize(width: u32, height: u32) callconv(.c) void {
            _ = width;
            _ = height;
        }

        comptime {
            @export(&init, .{ .name = "init" });
            @export(&frame, .{ .name = "frame" });
            @export(&resize, .{ .name = "resize" });
            @export(&videoReport, .{ .name = "videoReport" });
            @export(&imageDecoded, .{ .name = "imageDecoded" });
        }
    };
}

pub const Host = struct {
    platform: WebPlatform,
    window: *WebWindow,
    renderer: *WebRenderer,
    video: video_mod.Players,
    core: *core_window.Window,
    query: core_router.Query,
    now_ns: u64,
    width: f64,
    height: f64,
    scale_factor: f64,
    viewport: backend.Viewport,
    window_limits: limits_mod.WindowLimits,
    downscaled: bool,
    ime_rect: ?records.Rect,
    cursor: core_element.CursorShape,
    last_clear: ?records.Color,
    drew: bool,
    updated_mask: u16,
    /// The fed image the browser is decoding; one at a time, as the loader's single
    /// staging buffer allows.
    image_decoding: ?u32,

    pub const Options = struct {
        title: []const u8,
        width: u32,
        height: u32,
        limits: ResourceLimits,
    };

    pub fn initInPlace(self: *Host, gpa: std.mem.Allocator, options: *const Options) !void {
        assert(options.width > 0);
        assert(options.height > 0);
        try self.platform.initInPlace();
        try reserveInput(gpa, &options.limits);
        self.window = try WebWindow.init(gpa, &self.platform, &.{
            .title = options.title,
            .width = @floatFromInt(options.width),
            .height = @floatFromInt(options.height),
            .limits = options.limits,
        });
        self.window_limits = options.limits.window;
        self.downscaled = false;
        self.width = self.window.size.width;
        self.height = self.window.size.height;
        self.scale_factor = self.window.scale_factor;
        self.viewport = self.fitViewport(self.width, self.height, self.scale_factor);
        self.renderer = try gpa.create(WebRenderer);
        const render_limits = backend.RenderLimits.fromResourceLimits(&options.limits);
        try self.renderer.initInPlace(&.{
            .native = null,
            .size_px = self.viewport.size_px,
            .scale_factor = self.viewport.scale_factor,
        }, &render_limits);
        self.video.init(options.limits.media.video_player_count_max);
        self.now_ns = 0;
        self.ime_rect = null;
        self.cursor = .default;
        self.last_clear = null;
        self.drew = false;
        self.updated_mask = 0;
        self.image_decoding = null;
        assert(self.scale_factor > 0);
        assert(std.meta.eql(self.renderer.size_px, self.viewport.size_px));
    }

    pub fn bind(self: *Host, core: *core_window.Window) void {
        assert(core.presenter == null);
        self.core = core;
        self.query = .{ .window = core };
        const resources = core.resources;
        const key = @intFromPtr(self.window);
        assert(resources.atlas_uploads.storage == .gpu_upload);
        resources.registerAtlasConsumer(key);
        core.atlas_consumer_key = key;
        core.bindViewport(.{
            .width = @floatCast(self.width),
            .height = @floatCast(self.height),
            .scale_factor = @floatCast(self.scale_factor),
        });
        core.presenter = .{ .context = self, .draw = draw };
        core.bindScreenReader(null, null);
        assert(core.media.count_max == self.video.count);
        core.media.service = self.video.service();
        core_window.useKeymapConvention(core, if (imports.isApplePlatform()) .mac else .pc);
        core.clipboard.service = .{
            .context = self,
            .read = clipboardRead,
            .write = clipboardWrite,
        };
        assert(core.file_dialog == null);
    }

    /// Hands the oldest fed image to the browser when none is decoding. Path images never
    /// reach the queue on the web: `request` refuses them.
    pub fn startImageDecode(self: *Host) void {
        assert(self.core.phase == .idle);
        if (self.image_decoding != null) return;
        const loader = &self.core.images;
        const entry = loader.takeStepped() orelse return;
        const bytes = loader.fedBytes(entry);
        assert(bytes.len > 0);
        self.image_decoding = entry;
        const staging = loader.staging;
        const bytes_len: u32 = @intCast(bytes.len);
        imports.imageDecode(entry, bytes.ptr, bytes_len, staging.ptr, @intCast(staging.len));
    }

    pub fn finishImageDecode(self: *Host, entry: u32, width: u32, height: u32, status: u32) void {
        assert(status <= 2);
        const decoding = self.image_decoding orelse unreachable;
        assert(decoding == entry);
        self.image_decoding = null;
        const loader = &self.core.images;
        const ok = status == 0 and width > 0 and height > 0;
        const pixel_bytes = @as(u64, width) * height * 4;
        if (ok and pixel_bytes <= loader.staging.len) {
            // Records the high-water mark the release zeroes; the pixels are in place.
            _ = loader.stagingStepped(@intCast(pixel_bytes));
            self.core.completions.pushImage(.{
                .entry = entry,
                .width = width,
                .height = height,
                .pixel_offset = 0,
                .failure = null,
            });
            return;
        }
        const failure: anyerror = if (status == 2) error.StagingExhausted else error.InvalidData;
        self.core.completions.pushImage(.{
            .entry = entry,
            .width = 0,
            .height = 0,
            .pixel_offset = 0,
            .failure = failure,
        });
    }

    pub fn beginFrame(self: *Host, timestamp_ms: f64) u64 {
        assert(self.core.phase == .idle);
        const timestamp_ns = @max(0, timestamp_ms) * std.time.ns_per_ms;
        self.now_ns = @max(self.now_ns, @as(u64, @intFromFloat(timestamp_ns)));
        self.queueResize();
        self.forwardInput();
        return self.now_ns;
    }

    pub fn endFrame(self: *Host) void {
        assert(self.core.phase == .idle);
        const rect = self.query.imeCursorRect();
        if (!std.meta.eql(rect, self.ime_rect)) {
            self.ime_rect = rect;
            if (rect) |caret| {
                self.window.setImeCursorRect(caret.x, caret.y, caret.width, caret.height);
            }
        }
        if (self.core.cursor != self.cursor) {
            self.window.setCursorShape(self.core.cursor);
            self.cursor = self.core.cursor;
        }
        assert(self.cursor == self.core.cursor);
        if (self.core.quit_requested) self.platform.quit();
        if (self.platform.isRunning()) imports.requestAnimationFrame();
    }

    pub fn presentTextures(self: *Host) void {
        assert(self.core.phase == .idle);
        const slots = &self.core.texture_slots;
        const drew = self.drew;
        self.drew = false;
        if (!drew) {
            self.updated_mask = 0;
            const clear = self.last_clear orelse return;
            const mask = self.core.packed_frame.texture_mask;
            if (mask != 0 and slots.demanded()) {
                self.updated_mask = self.renderer.pullTextures(slots, mask);
                if (self.updated_mask != 0) {
                    self.renderer.draw(&self.core.packed_frame, self.viewport, clear);
                }
            }
        }
        var index: u8 = 0;
        while (index < slots.count_max) : (index += 1) {
            const shown = self.updated_mask & (@as(u16, 1) << @intCast(index)) != 0;
            _ = slots.tickOnce(index, shown);
        }
        assert(!self.drew);
    }

    fn queueResize(self: *Host) void {
        if (!hasRoom(&self.core.queue)) return;
        self.window.updateSize();
        const size = self.window.size;
        const scale = self.window.scale_factor;
        const viewport = self.fitViewport(size.width, size.height, scale);
        const buffer_resized = !std.meta.eql(viewport.size_px, self.viewport.size_px);
        if (buffer_resized) self.renderer.resize(viewport.size_px);
        self.viewport = viewport;
        const same_size = size.width == self.width and size.height == self.height;
        if (same_size and scale == self.scale_factor and !buffer_resized) return;
        self.width = size.width;
        self.height = size.height;
        self.scale_factor = scale;
        self.core.queue.push(.{ .window = .{ .resized = .{
            .width = @floatCast(size.width),
            .height = @floatCast(size.height),
            .scale_factor = @floatCast(scale),
        } } });
    }

    fn fitViewport(self: *Host, width: f64, height: f64, scale_factor: f64) backend.Viewport {
        assert(width >= 0);
        assert(height >= 0);
        assert(scale_factor > 0);
        const scale: f32 = @floatCast(scale_factor);
        if (width == 0 or height == 0) {
            return .{ .size_px = .{ .width = 0, .height = 0 }, .scale_factor = scale };
        }
        const limits = &self.window_limits;
        const viewport = backend.Viewport.fitLogical(
            @floatCast(width),
            @floatCast(height),
            scale,
            limits,
        );
        const downscaled = viewport.scale_factor < scale;
        if (downscaled and !self.downscaled) {
            imports.log("renderer: a {d}x{d} canvas at scale {d} exceeds ResourceLimits.window " ++
                "({d}x{d} px); rendering at scale {d}", .{
                width,
                height,
                scale,
                limits.framebuffer_width_max,
                limits.framebuffer_height_max,
                viewport.scale_factor,
            });
        }
        self.downscaled = downscaled;
        return viewport;
    }

    fn forwardInput(self: *Host) void {
        const queue = &self.core.queue;
        forwardRing(queue, &key_events.g_key_ring, key_events.toInputEvent);
        if (hasRoom(queue)) {
            const buffer: *volatile text_buffer.TextInputBuffer = &text_buffer.g_text_buffer;
            if (buffer.hasText()) {
                queue.push(.{ .input = .{ .text_input = .{ .text = buffer.getText() } } });
                buffer.clear();
            }
        }
        if (hasRoom(queue)) {
            const buffer: *volatile composition_buffer.CompositionBuffer =
                &composition_buffer.g_composition_buffer;
            if (buffer.hasPending()) {
                queue.push(.{ .input = .{ .composition = .{ .text = buffer.getText() } } });
                buffer.pending = 0;
            }
        }
        forwardRing(queue, &scroll_events.g_scroll_ring, scroll_events.toInputEvent);
        forwardRing(queue, &mouse_events.g_mouse_ring, mouse_events.toInputEvent);
    }
};

fn reserveInput(gpa: std.mem.Allocator, limits: *const ResourceLimits) !void {
    const ring_capacity = std.math.ceilPowerOfTwoAssert(u32, limits.events.queue_count_max);
    try key_events.g_key_ring.reserve(gpa, ring_capacity);
    try mouse_events.g_mouse_ring.reserve(gpa, ring_capacity);
    try scroll_events.g_scroll_ring.reserve(gpa, ring_capacity);
    try text_buffer.g_text_buffer.reserve(gpa, limits.events.text_bytes_max);
    try composition_buffer.g_composition_buffer.reserve(gpa, limits.text.preedit_bytes_max);
    assert(key_events.g_key_ring.capacity >= limits.events.queue_count_max);
    assert(limits.text.preedit_bytes_max <= limits.events.text_bytes_max);
}

fn forwardRing(queue: *core_events.EventQueue, ring: anytype, comptime convert: anytype) void {
    const Ring = @typeInfo(@TypeOf(ring)).pointer.child;
    const volatile_ring: *volatile Ring = ring;
    const forward_count_max = volatile_ring.capacity;
    assert(forward_count_max > 0);
    var forwarded: u32 = 0;
    while (forwarded < forward_count_max) : (forwarded += 1) {
        if (!hasRoom(queue)) return;
        const raw = volatile_ring.pop() orelse return;
        queue.push(.{ .input = convert(raw) });
    }
}

fn hasRoom(queue: *const core_events.EventQueue) bool {
    assert(queue.count <= queue.events.len);
    return queue.count < queue.events.len;
}

fn draw(
    context: *anyopaque,
    packed_frame: *const core_window.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const host: *Host = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    assert(host.core.render_phase == .draw);
    const renderer = host.renderer;
    const uploads = host.core.resources.atlas_uploads;
    backend.uploadPendingAtlases(renderer, uploads, host.core.atlas_consumer_key);
    backend.checkCapabilities(renderer.capabilities(), packed_frame);
    host.updated_mask = 0;
    if (packed_frame.texture_mask != 0) {
        const slots = &host.core.texture_slots;
        host.updated_mask = renderer.pullTextures(slots, packed_frame.texture_mask);
    }
    renderer.draw(packed_frame, host.viewport, clear);
    host.last_clear = clear;
    host.drew = true;
}

fn clipboardRead(_: *anyopaque, out: []u8) u32 {
    assert(out.len > 0);
    return 0;
}

fn clipboardWrite(_: *anyopaque, text: []const u8) void {
    assert(text.len > 0);
    _ = clipboard.setText(text);
}
