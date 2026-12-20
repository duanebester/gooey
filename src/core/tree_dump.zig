//! The `--tree PATH` flag of every Debug and ReleaseSafe app: run headless, settle the first
//! frame, write the element tree and the accessibility tree as text, and exit.
//!
//! An agent or a script reads the layout the inspector shows without a window, display server,
//! or GPU. The run uses the app's window size at the goldens' 2x scale unless `--size` and
//! `--scale` say otherwise, within the app's minimum size and framebuffer budget. A virtual
//! clock fixed at zero shows animations at their first frame. Image decodes run on the main
//! thread between ticks and jobs never run, so for a given font set and asset directory the
//! output is the same on every run.
//!
//! Resource sketch: one headless app, reserved by its own budget as `simulate` reserves it;
//! decodes use the loader's reserved staging and a 4 KiB stack buffer streams the text, so the
//! dump allocates nothing more. Work is at most `quiescence_round_max` ticks per decode, for
//! at most `image_request_count_max` + 1 decodes, then one pass over the frame's nodes and
//! accessibility nodes. Text content is cut at `text_bytes_shown_max` bytes, which escaping
//! can at most quadruple, so every line is bounded.
//!
//! Function names are camelCase, not the snake_case of CLAUDE.md section 9: they follow every
//! other core module, and a mixed style would be harder to read than either one. Recorded as
//! an agreed exception in PR #361.
const std = @import("std");
const debugger = @import("debugger.zig");
const images = @import("images.zig");
const records = @import("records.zig");
const tick_mod = @import("tick.zig");
const window_mod = @import("window.zig");
const layout_types = @import("../layout/types.zig");
const LayoutElement = @import("../layout/engine.zig").LayoutElement;

const assert = std.debug.assert;

const Writer = std.Io.Writer;
const Window = window_mod.Window;
const Node = window_mod.Node;

pub const flag = "--tree";
pub const flag_size = "--size";
pub const flag_scale = "--scale";
pub const scale_factor_default: f32 = 2;
pub const text_bytes_shown_max: u32 = 80;

const arg_count_max: u32 = 4096;
const write_buffer_bytes: u32 = 4096;

/// The window the dump lays out: logical points and the backing scale, as a host reports them.
pub const Viewport = struct {
    width: u32,
    height: u32,
    scale_factor: f32,

    /// The app's configured window size at the goldens' 2x scale.
    pub fn default(comptime App: type) Viewport {
        comptime assert(App.width > 0);
        comptime assert(App.height > 0);
        return .{ .width = App.width, .height = App.height, .scale_factor = scale_factor_default };
    }

    /// The pixels `points` cover, rounded as `backend.Viewport.fromLogical` rounds them for a
    /// host. Kept in f64 so a huge scale compares against the budget instead of overflowing.
    fn pixels(self: *const Viewport, points: u32) f64 {
        assert(points > 0);
        assert(self.scale_factor > 0);
        return @round(@as(f64, @floatFromInt(points)) * self.scale_factor);
    }
};

const Request = struct { path: []const u8, viewport: Viewport };

const flag_names = [_][]const u8{ flag, flag_size, flag_scale };
const FlagValues = [flag_names.len]?[]const u8;

/// Dumps the tree when the arguments carry `--tree PATH`, writing to stdout for `-`.
/// `--size WIDTHxHEIGHT` and `--scale FACTOR` change the viewport; without `--tree` they are
/// left to the app. Returns whether it ran, so `App.main` exits instead of opening a window.
pub fn run(comptime App: type, init: std.process.Init) !bool {
    comptime assert(debugger.enabled);
    var args = try init.minimal.args.iterateAllocator(init.gpa);
    defer args.deinit();

    _ = args.skip();
    const request = try parseRequest(App, &args) orelse return false;
    assert(request.path.len > 0);
    if (std.mem.eql(u8, request.path, "-")) {
        var buffer: [write_buffer_bytes]u8 = undefined;
        var writer = std.Io.File.stdout().writerStreaming(init.io, &buffer);
        try writeFlushed(App, init.gpa, init.io, &request.viewport, &writer.interface);
        return true;
    }
    try writeFile(App, init.gpa, init.io, std.Io.Dir.cwd(), request.path, &request.viewport);
    return true;
}

/// Writes the dump to `path` in `dir`, replacing any earlier file. When the capture fails, it
/// deletes the file it created, so a failed run never leaves a partial tree behind.
pub fn writeFile(
    comptime App: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    path: []const u8,
    viewport: *const Viewport,
) !void {
    assert(path.len > 0);
    assert(!std.mem.eql(u8, path, "-"));
    // Truncate, so a shorter dump never keeps the tail of an earlier, longer one.
    const file = try dir.createFile(io, path, .{ .truncate = true });
    var buffer: [write_buffer_bytes]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    const written = writeFlushed(App, gpa, io, viewport, &writer.interface);
    // Close before any delete: Windows refuses to delete an open file.
    file.close(io);
    written catch |err| {
        dir.deleteFile(io, path) catch |delete_err| {
            std.debug.print("{s}: could not remove the partial dump {s}: {s}\n", .{
                flag,
                path,
                @errorName(delete_err),
            });
        };
        return err;
    };
}

fn writeFlushed(
    comptime App: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    viewport: *const Viewport,
    writer: *Writer,
) !void {
    assert(writer.end == 0);
    try capture(App, gpa, io, viewport, writer);
    try writer.flush();
    assert(writer.end == 0);
}

/// Reads the flags from `args`, positioned after the program name, and validates them.
fn parseRequest(comptime App: type, args: anytype) !?Request {
    var values: FlagValues = @splat(null);
    try collectFlags(args, &values);
    const tree_path = values[0] orelse return null;
    if (tree_path.len == 0) {
        std.debug.print("{s} needs a path, or - for stdout\n", .{flag});
        return error.MissingTreePath;
    }
    var viewport = Viewport.default(App);
    if (values[1]) |text| try parseSize(text, &viewport);
    if (values[2]) |text| viewport.scale_factor = try parseScale(text);
    try checkViewport(App, &viewport);
    assert(viewport.width > 0);
    assert(viewport.scale_factor > 0);
    return .{ .path = tree_path, .viewport = viewport };
}

/// Records each known flag's value in any order; a later repeat wins, as in most command
/// lines. A flag followed by another `--` argument, or by nothing, records an empty value so
/// its parser reports it, and the following flag still counts. Fails fast past
/// `arg_count_max` arguments rather than ignoring a `--tree` it never read.
fn collectFlags(args: anytype, values: *FlagValues) error{TooManyArguments}!void {
    for (values) |value| assert(value == null);
    var awaiting: ?u32 = null;
    var index: u32 = 0;
    while (index < arg_count_max) : (index += 1) {
        const arg = args.next() orelse return;
        if (awaiting) |slot| {
            awaiting = null;
            if (!std.mem.startsWith(u8, arg, "--")) {
                values[slot] = arg;
                continue;
            }
        }
        for (flag_names, 0..) |name, slot| {
            if (std.mem.eql(u8, arg, name)) {
                values[slot] = "";
                awaiting = @intCast(slot);
            }
        }
    }
    assert(index == arg_count_max);
    if (args.next() == null) return;
    std.debug.print("{s}: more than {d} arguments; the dump reads at most {d}\n", .{
        flag,
        arg_count_max,
        arg_count_max,
    });
    return error.TooManyArguments;
}

fn parseSize(text: []const u8, viewport: *Viewport) error{InvalidTreeSize}!void {
    assert(viewport.width > 0);
    assert(viewport.height > 0);
    const size = sizeOf(text) orelse {
        reportInvalid(flag_size, size_expected, text);
        return error.InvalidTreeSize;
    };
    viewport.width = size[0];
    viewport.height = size[1];
}

/// Width and height of `WIDTHxHEIGHT`, both positive, or null for any other text.
fn sizeOf(text: []const u8) ?[2]u32 {
    const separator = std.mem.indexOfScalar(u8, text, 'x') orelse return null;
    assert(separator < text.len);
    const width = std.fmt.parseInt(u32, text[0..separator], 10) catch return null;
    const height = std.fmt.parseInt(u32, text[separator + 1 ..], 10) catch return null;
    if (width == 0) return null;
    if (height == 0) return null;
    assert(width > 0);
    assert(height > 0);
    return .{ width, height };
}

fn parseScale(text: []const u8) error{InvalidTreeScale}!f32 {
    const value = scaleOf(text) orelse {
        reportInvalid(flag_scale, scale_expected, text);
        return error.InvalidTreeScale;
    };
    assert(value > 0);
    assert(std.math.isFinite(value));
    return value;
}

/// A positive, finite factor, or null for any other text.
fn scaleOf(text: []const u8) ?f32 {
    const value = std.fmt.parseFloat(f32, text) catch return null;
    if (!std.math.isFinite(value)) return null;
    if (value <= 0) return null;
    assert(value > 0);
    assert(std.math.isFinite(value));
    return value;
}

/// Reports a malformed flag value. The caller returns its own error, so each parser keeps a
/// precise error set.
fn reportInvalid(name: []const u8, expected: []const u8, text: []const u8) void {
    assert(std.mem.startsWith(u8, name, "--"));
    assert(expected.len > 0);
    std.debug.print("{s} needs {s}; got \"{s}\"\n", .{ name, expected, text });
}

const size_expected = "WIDTHxHEIGHT in points, such as 800x600";
const scale_expected = "a positive factor, such as 1 or 2";

/// A real window is no smaller than the app's minimum, has at least one pixel each way, and
/// fits the framebuffer budget, so the dump refuses anything else instead of showing a layout
/// no host produces.
fn checkViewport(comptime App: type, viewport: *const Viewport) !void {
    assert(viewport.width > 0);
    assert(viewport.scale_factor > 0);
    if (viewport.width < App.min_width) return belowMinimum(App, viewport);
    if (viewport.height < App.min_height) return belowMinimum(App, viewport);
    const width_px = viewport.pixels(viewport.width);
    const height_px = viewport.pixels(viewport.height);
    if (width_px < 1) return outsideBudget(App, viewport);
    if (height_px < 1) return outsideBudget(App, viewport);
    const window_limits = &App.limits.window;
    if (width_px > @as(f64, @floatFromInt(window_limits.framebuffer_width_max))) {
        return outsideBudget(App, viewport);
    }
    if (height_px > @as(f64, @floatFromInt(window_limits.framebuffer_height_max))) {
        return outsideBudget(App, viewport);
    }
}

fn belowMinimum(comptime App: type, viewport: *const Viewport) error{TreeSizeBelowMinimum} {
    assert(viewport.width > 0);
    if (viewport.width >= App.min_width) assert(viewport.height < App.min_height);
    std.debug.print("{s} {d}x{d} is below the app's minimum size {d}x{d}\n", .{
        flag_size,
        viewport.width,
        viewport.height,
        App.min_width,
        App.min_height,
    });
    return error.TreeSizeBelowMinimum;
}

fn outsideBudget(comptime App: type, viewport: *const Viewport) error{TreeSizeOutsideBudget} {
    const window_limits = &App.limits.window;
    assert(window_limits.framebuffer_width_max > 0);
    assert(viewport.scale_factor > 0);
    std.debug.print("{s}: {d:.0}x{d:.0} pixels fall outside 1x1 to ResourceLimits.window " ++
        "framebuffer_width_max x framebuffer_height_max ({d}x{d})\n", .{
        flag,
        viewport.pixels(viewport.width),
        viewport.pixels(viewport.height),
        window_limits.framebuffer_width_max,
        window_limits.framebuffer_height_max,
    });
    return error.TreeSizeOutsideBudget;
}

/// Runs `App` headless in `viewport` until its first frame settles and writes the tree.
/// Image decodes run on this thread between ticks, so each lands at a fixed frame. Jobs never
/// run: one may sleep or stream for minutes, so the header counts them as pending instead.
pub fn capture(
    comptime App: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    viewport: *const Viewport,
    writer: *Writer,
) !void {
    comptime assert(App.window_count >= 1);
    const window_limits = &App.limits.window;
    const width_px = viewport.pixels(viewport.width);
    const height_px = viewport.pixels(viewport.height);
    assert(width_px >= 1);
    assert(height_px >= 1);
    assert(width_px <= @as(f64, @floatFromInt(window_limits.framebuffer_width_max)));
    assert(height_px <= @as(f64, @floatFromInt(window_limits.framebuffer_height_max)));
    const app = try gpa.create(App);
    defer gpa.destroy(app);

    try app.initHeadless(gpa, io, .{
        .scale_factor = viewport.scale_factor,
        .image_decodes = if (images.supported) .stepped else .worker,
        .job_runs = .stepped,
    });
    defer app.deinitHeadless();

    app.window.bindViewport(.{
        .width = @floatFromInt(viewport.width),
        .height = @floatFromInt(viewport.height),
        .scale_factor = viewport.scale_factor,
    });
    try settle(App, app);
    assert(app.window.rendered().frame_number > 0);
    try write(&app.window, writer);
}

/// Alternates settling the window with decoding one waiting image, until neither has work.
/// Each landed decode frees its request slot, so the first frame needs at most one decode
/// per slot; more means the app requests images without end.
fn settle(comptime App: type, app: *App) error{TreeNotSettled}!void {
    assert(app.guard.lifecycle == .running);
    assert(app.window.now_ns == 0);
    const decode_count_max = App.limits.atlas.image_request_count_max;
    var decode_count: u32 = 0;
    while (decode_count <= decode_count_max) : (decode_count += 1) {
        try settleInstant(app);
        if (!images.supported) return;
        if (!app.window.images.decodeStepped()) return;
    }
    std.debug.print("{s}: the first frame requested more than {d} image decodes " ++
        "(ResourceLimits.atlas.image_request_count_max)\n", .{ flag, decode_count_max });
    return error.TreeNotSettled;
}

fn settleInstant(app: anytype) error{TreeNotSettled}!void {
    assert(app.guard.lifecycle == .running);
    assert(app.window.phase == .idle);
    var round: u32 = 0;
    while (round < tick_mod.quiescence_round_max) : (round += 1) {
        app.tick(0);
        if (tick_mod.busyReason(&app.window, 0) == null) return;
    }
    // The loop ends only when the last tick left work due, so a reason exists.
    const reason = tick_mod.busyReason(&app.window, 0).?;
    std.debug.print("{s}: the first frame did not settle in {d} ticks: {s}\n", .{
        flag,
        round,
        reason,
    });
    return error.TreeNotSettled;
}

/// Writes the window's last presented frame: one line per element in build order, indented by
/// depth, then the accessibility tree.
pub fn write(window: *const Window, writer: *Writer) Writer.Error!void {
    const frame = window.rendered();
    const elements = window.layout.elements.items();
    assert(frame.frame_number > 0);
    assert(elements.len == window.node_count);
    try writer.print("tree {d}x{d}@{d:.2} frame={d} nodes={d} jobs_pending={d}\n", .{
        frame.viewport_width,
        frame.viewport_height,
        frame.scale_factor,
        frame.frame_number,
        window.node_count,
        window.jobs.busyCount(),
    });
    for (window.nodes[0..window.node_count], elements) |*node, *element| {
        try writeNode(frame, node, element, writer);
    }
    try writer.writeAll("a11y\n");
    try writeA11y(frame, writer);
}

fn writeNode(
    frame: *const records.Frame,
    node: *const Node,
    element: *const LayoutElement,
    writer: *Writer,
) Writer.Error!void {
    const box = element.computed.bounding_box;
    assert(box.width >= 0);
    assert(box.height >= 0);
    try writeIndent(node.depth + 1, writer);
    try writer.print("{t} ({d:.2} {d:.2} {d:.2} {d:.2})", .{
        node.kind,
        box.x,
        box.y,
        box.width,
        box.height,
    });
    switch (node.kind) {
        .box => try writeBox(&element.config.layout, writer),
        .text => try writeText(frame, node, writer),
        .paint => {},
    }
    try writeFlags(node, writer);
    if (comptime debugger.enabled) {
        if (node.source) |source| try writer.print(" src={s}:{d}", .{
            source.basename(),
            source.line,
        });
    }
    try writer.writeByte('\n');
}

fn writeIndent(level: u32, writer: *Writer) Writer.Error!void {
    assert(level >= 1);
    assert(level <= window_mod.box_depth_ceiling + 1);
    try writer.splatBytesAll("  ", level);
}

fn writeBox(layout: *const layout_types.LayoutConfig, writer: *Writer) Writer.Error!void {
    if (layout.aspect_ratio) |ratio| assert(ratio > 0);
    if (layout.aspect_ratio) |ratio| assert(std.math.isFinite(ratio));
    try writeSizing(" w=", layout.sizing.width, writer);
    try writeSizing(" h=", layout.sizing.height, writer);
    try writer.writeAll(switch (layout.layout_direction) {
        .left_to_right => " row",
        .top_to_bottom => " column",
    });
    if (layout.child_gap > 0) try writer.print(" gap={d}", .{layout.child_gap});
    const padding = layout.padding;
    const padded = padding.top | padding.right | padding.bottom | padding.left;
    if (padded > 0) try writer.print(" pad={d},{d},{d},{d}", .{
        padding.top,
        padding.right,
        padding.bottom,
        padding.left,
    });
}

fn writeSizing(
    label: []const u8,
    axis: layout_types.SizingAxis,
    writer: *Writer,
) Writer.Error!void {
    assert(label.len > 0);
    assert(axis.getMin() <= axis.getMax());
    try writer.writeAll(label);
    switch (axis.value) {
        .fit => try writer.writeAll("fit"),
        .grow => try writer.writeAll("grow"),
        .fixed => |fixed| return writer.print("fixed:{d}", .{fixed.min}),
        .percent => |percent| try writer.print("percent:{d}%", .{percent.value * 100}),
    }
    const min = axis.getMin();
    const max = axis.getMax();
    const bounded = max < std.math.floatMax(f32);
    if (min > 0) {
        if (bounded) return writer.print("[{d}..{d}]", .{ min, max });
        return writer.print("[>={d}]", .{min});
    }
    if (bounded) return writer.print("[<={d}]", .{max});
}

fn writeText(frame: *const records.Frame, node: *const Node, writer: *Writer) Writer.Error!void {
    assert(node.kind == .text);
    const content = frame.text(node.text) orelse return;
    assert(content.len == node.text.len);
    const shown = utf8Prefix(content, text_bytes_shown_max);
    try writer.print(" \"{f}\"", .{std.zig.fmtString(shown)});
    if (shown.len < content.len) try writer.print(" (+{d} bytes)", .{content.len - shown.len});
}

/// The longest prefix of at most `len_max` bytes that ends on a UTF-8 sequence boundary.
fn utf8Prefix(bytes: []const u8, len_max: u32) []const u8 {
    assert(len_max >= 4);
    if (bytes.len <= len_max) return bytes;
    var end: u32 = len_max;
    // A sequence is at most four bytes, so at most three continuation bytes precede its end.
    while (end > len_max - 3) : (end -= 1) {
        const continuation = bytes[end] & 0xc0 == 0x80;
        if (!continuation) break;
    }
    assert(end > 0);
    assert(end <= len_max);
    return bytes[0..end];
}

fn writeFlags(node: *const Node, writer: *Writer) Writer.Error!void {
    assert(node.opacity >= 0);
    assert(node.opacity <= 1);
    if (node.on_click != records.index_none) try writer.writeAll(" click");
    if (node.on_key != records.index_none) try writer.writeAll(" key");
    if (node.focusable) try writer.writeAll(" focus");
    if (node.scroll != null) try writer.writeAll(" scroll");
    if (node.clip) try writer.writeAll(" clip");
    if (node.layer) |layer| try writer.print(" layer={t}", .{layer.kind});
    if (node.opacity < 1) try writer.print(" opacity={d:.2}", .{node.opacity});
    if (node.background) |color| {
        try writer.print(" bg={f}", .{Rgba{ .color = .{ color.r, color.g, color.b, color.a } }});
    }
}

/// A color as `#rrggbbaa`, each channel clamped to 0..1 and rounded. The draw-record dumps in
/// `testing/record_dump.zig` share it, so goldens and tree dumps spell a color the same way.
pub const Rgba = struct {
    color: [4]f32,

    pub fn format(self: Rgba, writer: *Writer) Writer.Error!void {
        var bytes: [4]u8 = undefined;
        for (self.color, &bytes) |value, *byte| {
            assert(!std.math.isNan(value));
            byte.* = @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
        }
        const hex = "#{x:0>2}{x:0>2}{x:0>2}{x:0>2}";
        try writer.print(hex, .{ bytes[0], bytes[1], bytes[2], bytes[3] });
    }
};

/// Writes the frame's accessibility nodes, indented by depth, then its pending announcements.
pub fn writeA11y(frame: *const records.Frame, writer: *Writer) Writer.Error!void {
    assert(frame.frame_number > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count]) |*node| try writeA11yNode(frame, node, writer);
    for (frame.announcements.slice()) |item| {
        try writer.print("  announce {t} \"{s}\"\n", .{
            item.live,
            frame.announcements.text(item),
        });
    }
}

fn writeA11yNode(
    frame: *const records.Frame,
    node: *const records.A11yNode,
    writer: *Writer,
) Writer.Error!void {
    assert(node.depth <= window_mod.box_depth_ceiling);
    try writeIndent(node.depth + 1, writer);
    const bounds = node.bounds;
    assert(bounds.width >= 0);
    assert(bounds.height >= 0);
    try writer.print("{s} ({d:.2} {d:.2} {d:.2} {d:.2})", .{
        @tagName(node.role),
        bounds.x,
        bounds.y,
        bounds.width,
        bounds.height,
    });
    if (frame.text(node.name)) |name| try writer.print(" name=\"{s}\"", .{name});
    if (frame.text(node.value)) |value| try writer.print(" value=\"{s}\"", .{value});
    if (node.state.focused) try writer.writeAll(" focused");
    if (node.state.checked) try writer.writeAll(" checked");
    if (node.state.selected) try writer.writeAll(" selected");
    if (node.state.disabled) try writer.writeAll(" disabled");
    if (node.heading_level != .none) try writer.print(" {t}", .{node.heading_level});
    if (node.live != .off) try writer.print(" live={t}", .{node.live});
    if (frame.text(node.href)) |href| try writer.print(" href=\"{s}\"", .{href});
    try writer.writeByte('\n');
}

test "--size accepts WIDTHxHEIGHT and rejects every other shape" {
    // Each rejected input is one plausible typo or one boundary past a valid size.
    var viewport: Viewport = .{ .width = 1, .height = 1, .scale_factor = 1 };
    try parseSize("800x600", &viewport);
    try std.testing.expectEqual(@as(u32, 800), viewport.width);
    try std.testing.expectEqual(@as(u32, 600), viewport.height);
    try parseSize("1x1", &viewport);
    try std.testing.expectEqual(@as(u32, 1), viewport.width);
    const rejected = [_][]const u8{ "", "800", "800x", "x600", "0x600", "800x0", "800X600" };
    for (rejected) |text| {
        try std.testing.expectError(error.InvalidTreeSize, parseSize(text, &viewport));
    }
    try std.testing.expectError(error.InvalidTreeSize, parseSize("-1x600", &viewport));
    try std.testing.expectError(error.InvalidTreeSize, parseSize("4294967296x1", &viewport));
    try std.testing.expectEqual(@as(u32, 1), viewport.width);
}

test "--scale accepts positive finite factors only" {
    try std.testing.expectEqual(@as(f32, 1.5), try parseScale("1.5"));
    try std.testing.expectEqual(@as(f32, 3), try parseScale("3"));
    const rejected = [_][]const u8{ "", "0", "-1", "nan", "inf", "two" };
    for (rejected) |text| {
        try std.testing.expectError(error.InvalidTreeScale, parseScale(text));
    }
}

/// A stand-in for a `gooey.App` type: the declarations the flag parser and budget check read.
const TestApp = struct {
    pub const width: u32 = 580;
    pub const height: u32 = 350;
    pub const min_width: u32 = 10;
    pub const min_height: u32 = 5;
    pub const limits = @import("limits.zig").ResourceLimits.nano;
};

/// Arguments after the program name, as `std.process.Args.Iterator` yields them.
const TestArgs = struct {
    items: []const []const u8,
    index: u32 = 0,

    fn next(self: *TestArgs) ?[]const u8 {
        assert(self.items.len <= arg_count_max + 1);
        assert(self.index <= self.items.len);
        if (self.index == self.items.len) return null;
        self.index += 1;
        return self.items[self.index - 1];
    }
};

fn testFlags(items: []const []const u8) !FlagValues {
    assert(items.len <= arg_count_max + 1);
    var args: TestArgs = .{ .items = items };
    var values: FlagValues = @splat(null);
    try collectFlags(&args, &values);
    // Without TooManyArguments, collectFlags read every argument.
    assert(args.index == items.len);
    return values;
}

test "flags read in any order, a later repeat wins, and other arguments stay the app's" {
    const all = try testFlags(&.{ "--scale", "1", "--verbose", "--tree", "-", "--size", "3x4" });
    try std.testing.expectEqualStrings("-", all[0].?);
    try std.testing.expectEqualStrings("3x4", all[1].?);
    try std.testing.expectEqualStrings("1", all[2].?);
    const repeated = try testFlags(&.{ "--tree", "a.txt", "--tree", "b.txt" });
    try std.testing.expectEqualStrings("b.txt", repeated[0].?);
    const none = try testFlags(&.{ "--size", "3x4", "file.txt" });
    try std.testing.expectEqual(@as(?[]const u8, null), none[0]);
}

test "a flag never takes the next flag as its value" {
    // `--tree --size 360x480` once wrote the dump to a file named `--size`.
    const tree_first = try testFlags(&.{ "--tree", "--size", "360x480" });
    try std.testing.expectEqualStrings("", tree_first[0].?);
    try std.testing.expectEqualStrings("360x480", tree_first[1].?);
    const size_first = try testFlags(&.{ "--size", "--tree", "out.txt" });
    try std.testing.expectEqualStrings("", size_first[1].?);
    try std.testing.expectEqualStrings("out.txt", size_first[0].?);
    const last = try testFlags(&.{ "--tree", "-", "--scale" });
    try std.testing.expectEqualStrings("", last[2].?);
    // A value with one dash is not a flag: `-` is stdout, and `-1` reaches the scale parser.
    const dashes = try testFlags(&.{ "--tree", "-", "--scale", "-1" });
    try std.testing.expectEqualStrings("-1", dashes[2].?);
}

test "flags read up to arg_count_max arguments and fail one past it" {
    const filler: [arg_count_max + 1][]const u8 = @splat("x");
    const full = try testFlags(filler[0..arg_count_max]);
    for (full) |value| try std.testing.expectEqual(@as(?[]const u8, null), value);
    try std.testing.expectError(error.TooManyArguments, testFlags(&filler));
}

test "parseRequest returns null without --tree and the app's viewport by default" {
    var none: TestArgs = .{ .items = &.{ "--size", "3x4" } };
    try std.testing.expectEqual(@as(?Request, null), try parseRequest(TestApp, &none));
    var plain: TestArgs = .{ .items = &.{ "--tree", "-" } };
    const request = (try parseRequest(TestApp, &plain)).?;
    try std.testing.expectEqual(@as(u32, 580), request.viewport.width);
    try std.testing.expectEqual(@as(u32, 350), request.viewport.height);
    try std.testing.expectEqual(scale_factor_default, request.viewport.scale_factor);
    var sized: TestArgs = .{ .items = &.{ "--size", "300x200", "--scale", "1", "--tree", "-" } };
    const resized = (try parseRequest(TestApp, &sized)).?;
    try std.testing.expectEqual(@as(u32, 300), resized.viewport.width);
    try std.testing.expectEqual(@as(f32, 1), resized.viewport.scale_factor);
    var missing: TestArgs = .{ .items = &.{"--tree"} };
    try std.testing.expectError(error.MissingTreePath, parseRequest(TestApp, &missing));
}

test "the viewport may fill the framebuffer budget exactly, and not one pixel more" {
    // Pixels round as a host's `Viewport.fromLogical` rounds them. At scale 2, 1280 points
    // fill nano's 2560-pixel width and 1281 overflow it. At 1.0001, 2560 points are 2560.256
    // pixels and round to 2560, so they fit; at 1.0002 they round to 2561.
    const limits = TestApp.limits.window;
    comptime assert(limits.framebuffer_width_max == 2560);
    comptime assert(limits.framebuffer_height_max == 1600);
    try checkViewport(TestApp, &.{ .width = 1280, .height = 800, .scale_factor = 2 });
    try checkViewport(TestApp, &.{ .width = 2560, .height = 100, .scale_factor = 1.0001 });
    const outside = error.TreeSizeOutsideBudget;
    const too_wide: Viewport = .{ .width = 1281, .height = 800, .scale_factor = 2 };
    try std.testing.expectError(outside, checkViewport(TestApp, &too_wide));
    const too_high: Viewport = .{ .width = 1280, .height = 801, .scale_factor = 2 };
    try std.testing.expectError(outside, checkViewport(TestApp, &too_high));
    const rounded_up: Viewport = .{ .width = 2560, .height = 100, .scale_factor = 1.0002 };
    try std.testing.expectError(outside, checkViewport(TestApp, &rounded_up));
    // A scale that would overflow an integer pixel count is refused, not a panic.
    const huge: Viewport = .{ .width = 580, .height = 350, .scale_factor = 1e20 };
    try std.testing.expectError(outside, checkViewport(TestApp, &huge));
}

test "the viewport needs at least one pixel each way and the app's minimum size" {
    // 1/128 is exact in f32: 64 points are half a pixel and round to one, 63 round to none.
    const scale: f32 = 1.0 / 128.0;
    try checkViewport(TestApp, &.{ .width = 64, .height = 64, .scale_factor = scale });
    const outside = error.TreeSizeOutsideBudget;
    const no_width: Viewport = .{ .width = 63, .height = 64, .scale_factor = scale };
    try std.testing.expectError(outside, checkViewport(TestApp, &no_width));
    const no_height: Viewport = .{ .width = 64, .height = 63, .scale_factor = scale };
    try std.testing.expectError(outside, checkViewport(TestApp, &no_height));
    try checkViewport(TestApp, &.{ .width = 10, .height = 5, .scale_factor = 2 });
    const below = error.TreeSizeBelowMinimum;
    const narrow: Viewport = .{ .width = 9, .height = 5, .scale_factor = 2 };
    try std.testing.expectError(below, checkViewport(TestApp, &narrow));
    const short: Viewport = .{ .width = 10, .height = 4, .scale_factor = 2 };
    try std.testing.expectError(below, checkViewport(TestApp, &short));
}

test "text is cut on a UTF-8 boundary at text_bytes_shown_max" {
    // A sequence straddling the cut backs off to its first byte; one ending at it is kept.
    const shown = text_bytes_shown_max;
    const pad: [shown]u8 = @splat('a');
    const two_byte = pad[0 .. shown - 1] ++ "é" ++ "z";
    try std.testing.expectEqual(@as(usize, shown - 1), utf8Prefix(two_byte, shown).len);
    const four_byte = pad[0 .. shown - 3] ++ "😀" ++ "z";
    try std.testing.expectEqual(@as(usize, shown - 3), utf8Prefix(four_byte, shown).len);
    const ends_at_cut = pad[0 .. shown - 2] ++ "é" ++ "z";
    try std.testing.expectEqual(@as(usize, shown), utf8Prefix(ends_at_cut, shown).len);
    try std.testing.expectEqual(@as(usize, shown), utf8Prefix(&pad, shown).len);
}

test "sizing prints its kind and only the bounds that differ from the defaults" {
    const SizingAxis = layout_types.SizingAxis;
    const cases = [_]struct { axis: SizingAxis, expected: []const u8 }{
        .{ .axis = .fit(), .expected = "fit" },
        .{ .axis = .fixed(40), .expected = "fixed:40" },
        .{ .axis = .percent(0.5), .expected = "percent:50%" },
        .{ .axis = .fitMin(10), .expected = "fit[>=10]" },
        .{ .axis = .growMax(560), .expected = "grow[<=560]" },
        .{ .axis = .growMinMax(10, 20), .expected = "grow[10..20]" },
    };
    for (cases) |case| {
        var bytes: [64]u8 = undefined;
        var writer: Writer = .fixed(&bytes);
        try writeSizing("w=", case.axis, &writer);
        try std.testing.expectEqualStrings(case.expected, writer.buffered()[2..]);
    }
}
