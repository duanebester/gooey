//! `zig build bench-openui` times warm headless frames through paint emission, not GPU
//! presentation. One chat reply and at most 64 KiB of fixture data are reused. A stream
//! feeds four equal chunks, one per frame, so at most 160 KiB of prefixes are parsed.
const std = @import("std");
const gooey = @import("gooey");
const openui = @import("root.zig");
const bench = @import("bench");
const assert = std.debug.assert;

const app_limits = blk: {
    var limits = gooey.ResourceLimits.standard;
    limits.openui = .chat;
    break :blk limits;
};
const Reply = openui.Reply(app_limits.openui.?);
const State = struct {
    reply: Reply = undefined,
    now_ns: u64 = 0,
};
const App = gooey.App(State, render, .{
    .title = "openui-bench",
    .width = 800,
    .height = 600,
    .limits = app_limits,
});
const Case = enum { initial, streamed, unchanged, click };
const stream_frames = 4;

pub fn main(init: std.process.Init) !void {
    var reporter = bench.Reporter.init("openui", init.io, init.minimal.args.vector);
    std.debug.print("OpenUI: {d} bytes/reply, average us/frame\n", .{@sizeOf(Reply)});

    const app = try init.gpa.create(App);
    defer init.gpa.destroy(app);

    try app.initHeadless(init.gpa, init.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();

    app.state.reply.init_in_place();
    var buffer: [64 * 1024]u8 = undefined;
    for ([_]u32{ 1, 16, 64 }) |kib| {
        const source = buffer[0 .. kib * 1024];
        try fixture(source);
        for (std.meta.tags(Case)) |case| {
            var label: [32]u8 = undefined;
            const name = try std.fmt.bufPrint(&label, "{s}_{d}kib", .{ @tagName(case), kib });
            try measure(&reporter, app, source, case, name);
        }
    }
    reporter.finish();
}

// Scale the array behind the count, not the visible tree. Put the button before the
// data so clicks are available in the first chunk. Toggle one digit to keep caches warm.
fn fixture(buffer: []u8) !void {
    assert(buffer.len >= 1024);
    assert(buffer.len <= app_limits.openui.?.program.source_bytes_max);
    var writer = std.Io.Writer.fixed(buffer);
    try writer.writeAll(
        \\$n = 0
        \\root = Stack([Metric("Flag", $n), Button("Toggle", Action([@Set($n, 1 - $n)])), summary])
        \\pages = [["Checkout fails on Safari"
    );
    // Group tickets so the parser's 128 operands hold both the pages and the current page.
    const row = "\"A customer reported a duplicate charge after retrying checkout\"";
    const end = "]]\nsummary = Text(\"Pages: \" + @Count(pages))\n";
    var count: u32 = 1;
    while (buffer.len - writer.end >= row.len + 3 + end.len) : (count += 1) {
        try writer.writeAll(if (count % 32 == 0) "],[" else ",");
        try writer.writeAll(row);
    }
    @memset(buffer[writer.end .. buffer.len - end.len], ' ');
    @memcpy(buffer[buffer.len - end.len ..], end);
}

fn measure(
    reporter: *bench.Reporter,
    app: *App,
    source: []const u8,
    case: Case,
    name: []const u8,
) !void {
    assert(source.len >= 1024);
    assert(name.len > 0);
    // Start each case independently with a complete tree and warm text caches.
    try run(app, source, .initial);
    for (0..5) |_| try run(app, source, case);
    var sampler: bench.Sampler = .{};
    while (sampler.iterations < 10 or sampler.total_time_ns < bench.sample_time_ns_min) {
        if (sampler.iterations == 100_000) return error.SampleTimeNotReached;
        const start = std.Io.Timestamp.now(reporter.io, .awake);
        try run(app, source, case);
        const end = std.Io.Timestamp.now(reporter.io, .awake);
        sampler.record(@intCast(start.durationTo(end).toNanoseconds()));
    }
    const frames: u32 = if (case == .streamed) stream_frames else 1;
    const result = bench.entry(
        name,
        frames,
        sampler.total_time_ns,
        sampler.iterations,
        sampler.minPerOpNs(frames),
    );
    reporter.addEntry(result);
    std.debug.print("{s:<20} {d:>9.2}\n", .{ name, result.timePerOpNs() / std.time.ns_per_us });
}

fn run(app: *App, source: []const u8, case: Case) !void {
    const reply = &app.state.reply;
    switch (case) {
        .initial, .streamed => {
            reply.reset();
            const count: u32 = if (case == .streamed) stream_frames else 1;
            const bytes = @divExact(source.len, count);
            for (0..count) |index| {
                try reply.feed(source[index * bytes ..][0..bytes]);
                if (index + 1 == count) reply.finish();
                try frame(app);
            }
            assert(reply.status().finished);
            return;
        },
        .click => if (reply.press(0).applied != 1) return error.ClickNotApplied,
        .unchanged => {},
    }
    assert(reply.status().text_bytes == source.len);
    try frame(app);
}

fn frame(app: *App) !void {
    app.window.render_requested = true;
    app.state.now_ns += 16_666_667;
    app.tick(app.state.now_ns);
    if (app.window.rendered().paint_count == 0) return error.EmptyFrame;
}

fn render(cx: *gooey.Cx) void {
    const reply = &cx.state(State).reply;
    const stats = reply.render(cx, .{});
    const status = reply.status();
    // Only the final chunk completes the array and adds the summary text.
    const visits: u32 = if (status.finished) 4 else 3;
    if (stats.buttons != 1 or stats.truncated != 0 or stats.visits != visits) {
        std.debug.panic("Unexpected OpenUI frame: {any}, {any}", .{ stats, status });
    }
}
