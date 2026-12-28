const std = @import("std");
const records = @import("records.zig");
const window_mod = @import("window.zig");
const cx_mod = @import("cx.zig");
const emit_mod = @import("emit.zig");
const pack_mod = @import("pack.zig");
const router = @import("router.zig");
const screen_reader = @import("screen_reader.zig");
const debugger = @import("debugger.zig");
const frame_trace = @import("frame_trace.zig");
const shader_mod = @import("shader.zig");

const assert = std.debug.assert;

const Window = window_mod.Window;

pub fn tick(app: anytype, window: *Window, now_ns: u64) void {
    if (tickMain(app, window, now_ns)) presentBuilt(window);
    flipPresented(window);
}

pub fn tickMain(app: anytype, window: *Window, now_ns: u64) bool {
    const App = @TypeOf(app.*);
    assert(now_ns >= window.now_ns);
    window.now_ns = now_ns;
    flipPresented(window);
    const in_flight = window.frame_in_flight.load(.acquire);
    if (frame_trace.beginTick(&window.trace, window, in_flight) == .quit) {
        window.quit_requested = true;
    }
    if (!in_flight) window.text_scratch_allocator.reset();
    // Windows share the text system and tick one at a time on the main thread.
    window.resources.text_system.useRunAllocator(window.text_scratch_allocator.allocator());
    if (drain(window)) {
        assert(window.render_requested);
        return false;
    }
    router.stepFling(window, now_ns);
    fireDeadline(window, now_ns);
    if (!in_flight) applyFont(window);
    if (!window.render_requested) return false;
    if (in_flight) return false;
    window.render_requested = false;

    buildFrame(App, window);
    if (window.resources.atlas_uploads.deferredSince(window.atlas_frame)) {
        window.render_requested = true;
    }
    publish(window);
    return true;
}

/// Ticks a headless driver runs at one instant before work due now must have drained.
pub const quiescence_round_max: u32 = 32;

/// Why `window` still has work due at `now_ns`, or null once a headless driver may observe
/// its frame. Future deadlines need a clock advance; only work due now blocks observation.
pub fn busyReason(window: *const Window, now_ns: u64) ?[]const u8 {
    assert(window.phase == .idle);
    assert(now_ns >= window.now_ns);
    if (window.frame_in_flight.load(.acquire)) return "a frame is in flight";
    if (window.awaiting_flip) return "a presented frame awaits its flip";
    if (window.render_requested) return "a render is requested";
    if (window.queue.count > 0) return "events are queued";
    if (ringPending(window)) return "completions are pending";
    if (window.renderDeadlineNs()) |deadline| {
        if (deadline <= now_ns) return "a render deadline is due";
    }
    return null;
}

pub fn ringPending(window: *const Window) bool {
    const ring = &window.completions;
    if (ring.a11y_pending.load(.acquire) != 0) return true;
    const head = ring.head.load(.acquire);
    const tail = ring.tail.load(.monotonic);
    assert(head -% tail <= ring.slots.len);
    return head != tail;
}

fn buildFrame(comptime App: type, window: *Window) void {
    assert(!window.frame_in_flight.load(.acquire));
    assert(!window.render_requested);
    window.setPhase(.idle, .build);
    if (window.resources.text_system.scale_factor != window.scale_factor) {
        window.resources.setScaleFactor(window.scale_factor);
    }
    window.frame_number += 1;
    frame_trace.mark(&window.trace, window.frame_number, .build);
    window.atlas_frame = window.resources.atlas_uploads.beginFrame(window.atlas_consumer_key);
    window.built().reset(window.frame_number, .{
        .width = window.width,
        .height = window.height,
        .scale_factor = window.scale_factor,
    });
    window.built().shader_time_s = shader_mod.timeSeconds(window.now_ns);
    window.built().announcements.copyFrom(&window.announcements);
    window.announcements.clear();
    window.clear_color = window.theme.bg;
    const build_ns = debugger.stamp(window);
    debugger.beginBuild();
    router.updateFocusPath(window);
    cx_mod.beginBuild(window);
    App.renderKind(window.kind, cx_mod.of(window));
    cx_mod.endBuild(window);

    window.setPhase(.build, .layout);
    frame_trace.mark(&window.trace, window.frame_number, .layout);
    const layout_ns = debugger.stamp(window);
    window.layout.endFrame() catch |err| std.debug.panic("layout failed in frame {d}: {s}", .{
        window.frame_number,
        @errorName(err),
    });

    window.setPhase(.layout, .emit);
    frame_trace.mark(&window.trace, window.frame_number, .emit);
    const emit_ns = debugger.stamp(window);
    emit_mod.emit(window);
    router.validateFocus(window);
    _ = window.retained.sweep(window.frame_number, &window.keys);
    window.inputs.sweep(window.frame_number);
    if (window.areas_reserved) window.areas.sweep(window.frame_number);
    if (window.editors_reserved) window.editors.sweep(window.frame_number);
    debugger.finishBuild(window, .{ .build = build_ns, .layout = layout_ns, .emit = emit_ns });
    window.setPhase(.emit, .idle);
    assert(window.built().frame_number == window.frame_number);
}

pub fn presentBuilt(window: *Window) void {
    assert(window.frame_in_flight.load(.acquire));
    assert(window.render_phase == .idle);
    const frame = &window.frames[window.built_index];
    window.render_phase = .pack;
    frame_trace.mark(&window.trace, frame.frame_number, .pack);
    const pack_ns = debugger.stamp(window);
    pack_mod.pack(frame, &window.packed_frame);
    window.render_phase = .draw;
    frame_trace.mark(&window.trace, frame.frame_number, .draw);
    const draw_ns = debugger.stamp(window);
    if (window.presenter) |presenter| {
        presenter.draw(presenter.context, &window.packed_frame, frame, window.clear_color);
    }
    debugger.notePresent(window, pack_ns, draw_ns);
    frame_trace.mark(&window.trace, frame.frame_number, .done);
    window.render_phase = .idle;
    window.frame_in_flight.store(false, .release);
}

fn publish(window: *Window) void {
    assert(!window.awaiting_flip);
    assert(!window.frame_in_flight.load(.monotonic));
    if (frame_trace.enabled) {
        const frame = window.built();
        frame_trace.noteFrame(&window.trace, frame.frame_number, .{
            .paint_count = frame.paint_count,
            .node_count = window.node_count,
            .viewport_width_px = @intFromFloat(@round(frame.viewport_width * frame.scale_factor)),
            .viewport_height_px = @intFromFloat(@round(frame.viewport_height * frame.scale_factor)),
        });
        frame_trace.mark(&window.trace, frame.frame_number, .publish);
    }
    window.awaiting_flip = true;
    window.frame_in_flight.store(true, .release);
}

fn flipPresented(window: *Window) void {
    assert(window.phase == .idle);
    if (!window.awaiting_flip) return;
    if (window.frame_in_flight.load(.acquire)) return;
    window.awaiting_flip = false;
    window.built_index ^= 1;
    // Only read packed counts after acquiring the render thread's completed frame.
    if (comptime debugger.enabled) window.debugger.usage.presented(window);
    router.updateHover(window);
    router.revalidatePress(window);
    screen_reader.publish(
        window.screen_reader,
        &window.screen_reader_poll,
        window.rendered(),
        window.now_ns,
    );
}

fn fireDeadline(window: *Window, now_ns: u64) void {
    assert(window.phase == .idle);
    const deadline = window.renderDeadlineNs() orelse return;
    if (now_ns < deadline) return;
    window.render_requested = true;
    window.render_deadline_ns = window_mod.deadline_none;
}

fn applyFont(window: *Window) void {
    assert(window.phase == .idle);
    const pending = window.pending_font orelse return;
    window.pending_font = null;
    assert(!window.frame_in_flight.load(.acquire));
    window.resources.text_system.loadFont(pending.name(), pending.size) catch |err| {
        std.log.err("effects.setFont(\"{s}\", {d}) failed: {s}; the previous font stays", .{
            pending.name(),
            pending.size,
            @errorName(err),
        });
    };
    window.render_requested = true;
}

fn routeVideos(window: *Window, videos: u16) void {
    assert(window.phase == .drain);
    var index: u8 = 0;
    while (index < window.media.count_max) : (index += 1) {
        if (videos & (@as(u16, 1) << @intCast(index)) != 0) router.routeVideo(window, index);
    }
    assert(videos >> @intCast(window.media.count_max) == 0);
}

fn drain(window: *Window) bool {
    window.setPhase(.idle, .drain);
    const videos = if (window.media.count_max > 0) window.media.pending_mask.load(.acquire) else 0;
    const completions = window.completions.drainInto(
        &window.queue,
        &window.images.landed,
        &window.job_inbox,
        &window.a11y_actions,
    );
    if (window.images.landed != null) window.render_requested = true;
    const pending = window.queue.pending();
    if (comptime debugger.enabled) {
        const queues = &window.debugger.usage.queues;
        queues[0].record(window.queue.count);
        queues[1].record(window.queue.text_len);
        queues[2].record(completions);
    }
    for (pending) |*event| router.route(window, event);
    window.queue.clear();
    for (window.job_inbox.pending()) |*entry| router.routeJob(window, entry);
    window.job_inbox.count = 0;
    for (window.a11y_actions.constSlice()) |*request| router.routeA11yAction(window, request);
    window.a11y_actions.clear();
    routeVideos(window, videos);
    window.clipboard.flush();
    window.url_opener.flush();
    window.store.freeRemoved();
    if (window.jobs.runQueued()) window.render_requested = true;
    var dialog_ran = false;
    if (window.pending_dialog) |request| {
        window.pending_dialog = null;
        dialog_ran = openDialog(window, request);
        if (dialog_ran) assert(window.queue.count > 0);
    }
    serviceWindowRequests(window);
    window.setPhase(.drain, .idle);
    return dialog_ran;
}

/// Runs the drain's queued window opens and its own close, after every handler, so the
/// host shows and hides windows between handlers' effects and the build.
fn serviceWindowRequests(window: *Window) void {
    window.assertPhase(.drain);
    assert(window.window_open_count <= window.window_opens.len);
    if (window.close_window_requested) assert(window.kind != window_mod.kind_main);
    if (window.window_open_count == 0 and !window.close_window_requested) return;
    const service = window.window_service orelse std.debug.panic("window pool 'windows' " ++
        "exhausted: capacity 1, 1 open, {d} requested (frame {d}). This backend shows " ++
        "one window; effects.openWindow needs the macOS host.", .{
        window.window_open_count,
        window.frame_number,
    });
    const opens = window.window_opens[0..window.window_open_count];
    window.window_open_count = 0;
    for (opens) |type_id| service.open(service.context, type_id);
    if (window.close_window_requested) {
        window.close_window_requested = false;
        service.close(service.context);
    }
    assert(window.window_open_count == 0);
}

fn openDialog(window: *Window, request: @import("handler.zig").FileDialogRequest) bool {
    const service = window.file_dialog orelse std.debug.panic(
        "a file dialog was requested but this backend binds no file dialog service",
        .{},
    );
    const request_id = freeDialogSlot(window);
    window.dialog_handlers[request_id] = request.on_complete;
    window.dialogs_opened += 1;
    const outcome = service.open(
        service.context,
        window.text_scratch_allocator.allocator(),
        request_id,
        request,
    ) orelse {
        assert(window.dialog_handlers[request_id] != null);
        return false;
    };
    switch (outcome) {
        .file_selected => |paths| {
            checkSelection(window, selectsMany(request), paths.count, paths.bytes.len);
        },
        .cancelled, .failed => {},
    }
    window.queue.push(.{ .completion = .{ .request_id = request_id, .outcome = outcome } });
    window.render_requested = true;
    return true;
}

pub fn selectsMany(request: @import("handler.zig").FileDialogRequest) bool {
    return switch (request.kind) {
        .open => |options| options.multiple,
        .save => false,
    };
}

pub fn checkSelection(window: *const Window, many: bool, count: u32, bytes_len: u64) void {
    assert(count > 0);
    if (!many) assert(count == 1);
    assert(bytes_len >= @as(u64, count) * 2 - 1);
    const limits = &window.limits.events;
    if (count > limits.dialog_path_count_max) {
        std.debug.panic("file dialog selected {d} paths: capacity {d}. Raise " ++
            "ResourceLimits.events.dialog_path_count_max.", .{
            count,
            limits.dialog_path_count_max,
        });
    }
    if (bytes_len > limits.dialog_path_bytes_max) {
        std.debug.panic("file dialog selected {d} bytes of paths: capacity {d}. Raise " ++
            "ResourceLimits.events.dialog_path_bytes_max.", .{
            bytes_len,
            limits.dialog_path_bytes_max,
        });
    }
}

fn freeDialogSlot(window: *Window) u32 {
    assert(window.dialog_handlers.len == window.limits.events.dialog_count_max);
    for (window.dialog_handlers, 0..) |slot, index| {
        if (slot == null) return @intCast(index);
    }
    unreachable;
}

comptime {
    assert(@sizeOf(records.Record) <= 96);
}
