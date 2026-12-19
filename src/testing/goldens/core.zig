const std = @import("std");
const gooey = @import("gooey");
const counter = @import("counter_example");
const todo = @import("todo_example");
const actions = @import("actions_example");
const grid_layout = @import("grid_layout_example");
const text_truncation = @import("text_truncation_example");
const shaders = @import("shaders_example");
const components = @import("components_example");
const trace_mod = @import("trace.zig");
const traces = @import("traces.zig");

const assert = std.debug.assert;

const testing = gooey.testing;
const TextBuffer = testing.record_dump.TextBuffer;
const NullRenderer = testing.NullRenderer;
const core_backend = gooey.internals.backend;
const records = gooey.internals.records;
const Window = gooey.internals.window.Window;
const tree_dump = gooey.internals.tree_dump;

const frame_interval_ns: u64 = 16_666_667;

pub fn CoreDriver(comptime App: type) type {
    return struct {
        app: App,
        renderer: NullRenderer,
        now_ns: u64,

        const Self = @This();

        pub fn deliver(self: *Self, event: gooey.input.InputEvent) void {
            self.app.window.queue.push(.{ .input = event });
        }

        pub fn frame(self: *Self) void {
            self.now_ns += frame_interval_ns;
            self.app.tick(self.now_ns);
            assert(self.renderer.draw_count > 0);
        }

        pub fn writeRecord(self: *const Self, out: *TextBuffer) void {
            out.print("{s}", .{self.renderer.frameDump()});
            out.print("hits\n", .{});
            writeHits(self.app.window.rendered(), out);
            out.print("a11y\n", .{});
            writeA11y(self.app.window.rendered(), out);
        }

        pub fn initInPlace(
            self: *Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            trace: *const trace_mod.Trace,
        ) !void {
            try self.initInPlaceWorkers(allocator, io, trace, .{
                .image_decodes = .worker,
                .job_runs = .host,
            });
        }

        pub const Workers = struct {
            image_decodes: gooey.internals.images.Mode,
            job_runs: gooey.internals.jobs.Mode,
        };

        pub fn initInPlaceWorkers(
            self: *Self,
            allocator: std.mem.Allocator,
            io: std.Io,
            trace: *const trace_mod.Trace,
            workers: Workers,
        ) !void {
            assert(trace.width == @as(f32, @floatFromInt(App.width)));
            assert(trace.height == @as(f32, @floatFromInt(App.height)));
            try self.app.initHeadless(allocator, io, .{
                .scale_factor = trace.scale_factor,
                .image_decodes = workers.image_decodes,
                .job_runs = workers.job_runs,
            });
            errdefer self.app.deinitHeadless();
            const RenderLimits = core_backend.RenderLimits;
            const render_limits = RenderLimits.fromResourceLimits(&App.limits_reserved);
            const surface = core_backend.Surface{
                .native = null,
                .size_px = .{
                    .width = @intFromFloat(trace.width * trace.scale_factor),
                    .height = @intFromFloat(trace.height * trace.scale_factor),
                },
                .scale_factor = trace.scale_factor,
            };
            try self.renderer.initInPlace(&surface, &render_limits);
            const atlas = self.app.resources.text_system.getAtlas();
            self.renderer.observeGlyphAtlas(.{ .pixels = atlas.getData(), .size = atlas.size });
            self.app.window.presenter = .{ .context = &self.renderer, .draw = present };
            self.now_ns = 0;
        }

        pub fn deinit(self: *Self) void {
            self.app.stop();
            self.renderer.deinit();
            self.app.deinit();
        }
    };
}

fn present(
    context: *anyopaque,
    packed_frame: *const core_backend.PackedFrame,
    frame: *const records.Frame,
    clear: records.Color,
) void {
    const renderer: *NullRenderer = @ptrCast(@alignCast(context));
    assert(frame.scale_factor > 0);
    const viewport = core_backend.Viewport.fromLogical(
        frame.viewport_width,
        frame.viewport_height,
        frame.scale_factor,
    );
    renderer.draw(packed_frame, viewport, clear);
}

pub fn writeHits(frame: *const records.Frame, out: *TextBuffer) void {
    for (frame.hits[0..frame.hit_count]) |*record| {
        const click = record.on_click != records.index_none;
        const key = record.on_key != records.index_none;
        if (!click and !key and !record.focusable) continue;
        out.print("  hit {f}{s}{s}{s}\n", .{
            dumpRect(record.bounds),
            if (click) " click" else "",
            if (record.focusable) " focus" else "",
            if (key) " key" else "",
        });
    }
}

pub fn writeA11y(frame: *const records.Frame, out: *TextBuffer) void {
    assert(frame.a11y_count <= frame.a11y.len);
    var writer: std.Io.Writer = .fixed(out.bytes[out.len..]);
    tree_dump.writeA11y(frame, &writer) catch exhausted(out);
    out.len += @intCast(writer.end);
    assert(out.len <= out.bytes.len);
}

fn exhausted(out: *const TextBuffer) noreturn {
    assert(out.len <= out.bytes.len);
    std.debug.panic("record dump '{s}' exhausted: capacity {d} bytes, {d} used", .{
        out.name,
        out.bytes.len,
        out.len,
    });
}

fn dumpRect(rect: records.Rect) testing.record_dump.Rect {
    return .{ .x = rect.x, .y = rect.y, .w = rect.width, .h = rect.height };
}

fn capture(
    allocator: std.mem.Allocator,
    io: std.Io,
    comptime App: type,
    trace: *const trace_mod.Trace,
    out: *TextBuffer,
) !void {
    const Driver = CoreDriver(App);
    const driver = try allocator.create(Driver);
    defer allocator.destroy(driver);
    try driver.initInPlace(allocator, io, trace);
    defer driver.deinit();
    gooey.internals.window.useKeymapConvention(&driver.app.window, .mac);
    trace_mod.run(driver, trace, out);
}

pub fn captureCounter(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, counter.App, &traces.counter, out);
}

pub fn captureTodo(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, todo.App, &traces.todo, out);
}

pub fn captureActions(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, actions.AppWith(.cmd), &traces.actions, out);
}

pub fn captureGrid(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, grid_layout.App, &traces.grid, out);
}

pub fn captureShaders(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, shaders.App, &traces.shaders, out);
}

pub fn captureComponents(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, components.App, &traces.components, out);
}

/// The `--tree` output for the counter, through the same headless capture the flag runs.
pub fn captureCounterTree(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    assert(out.len == 0);
    try captureTree(counter.App, allocator, io, &.default(counter.App), out);
    assert(out.len > 0);
}

/// `--tree - --size 360x480 --scale 1`: narrower and taller than the counter's 580x350 window,
/// so the grow spacers shrink to fit a 296-point column and the column centers vertically.
pub fn captureCounterTreeNarrow(
    allocator: std.mem.Allocator,
    io: std.Io,
    out: *TextBuffer,
) !void {
    const viewport: tree_dump.Viewport = .{ .width = 360, .height = 480, .scale_factor = 1 };
    comptime assert(viewport.width < counter.App.width);
    assert(out.len == 0);
    try captureTree(counter.App, allocator, io, &viewport, out);
}

/// Runs `tree_dump.capture` for `App` into `out`, reporting a full buffer as the record dumps
/// do, with the bytes written so far.
pub fn captureTree(
    comptime App: type,
    allocator: std.mem.Allocator,
    io: std.Io,
    viewport: *const tree_dump.Viewport,
    out: *TextBuffer,
) !void {
    assert(out.len == 0);
    assert(viewport.scale_factor > 0);
    var writer: std.Io.Writer = .fixed(out.bytes);
    const captured = tree_dump.capture(App, allocator, io, viewport, &writer);
    out.len = @intCast(writer.end);
    captured catch |err| switch (err) {
        error.WriteFailed => exhausted(out),
        else => return err,
    };
    assert(out.len > 0);
}

pub fn captureTruncation(allocator: std.mem.Allocator, io: std.Io, out: *TextBuffer) !void {
    try capture(allocator, io, text_truncation.App, &traces.truncation, out);
}
