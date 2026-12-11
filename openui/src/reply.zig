//! One streamed model reply, from chunks to native UI: the routing API for apps.
//!
//! The app owns the model call, the network, and saving replies. It routes each chunk it
//! receives into `feed`, calls `finish` when the stream ends, and calls `render` in its
//! render function. A click on a generated Button reaches the app's handler with the
//! button's ordinal, which the app passes to `press`.
//!
//! Work is batched per frame (CLAUDE.md rule 8): `feed` only copies bytes, and `render`
//! rebuilds at most once, so ten chunks in one frame cost one parse and one evaluation.
//! While the stream runs, only completed statements are built, so each component appears
//! once and whole; `finish` builds the rest.
//!
//! A reply the budget cannot hold degrades instead of crashing: text past
//! `source_bytes_max` is refused by `feed`, and a build that exhausts a program limit
//! leaves nothing rendered and reports the error in `status`. Both are operating errors
//! a model can cause, so neither asserts.
//!
//! Resource sketch: the reply text (`source_bytes_max`), one program, one evaluator, and
//! one Button action per possible visit, all reserved when the reply is created. A frame
//! with new text does one build and one run, bounded by their own limits; a frame without
//! new text only renders.
const std = @import("std");
const gooey = @import("gooey");
const program_mod = @import("program.zig");
const evaluate = @import("evaluate.zig");
const render_mod = @import("render.zig");

const assert = std.debug.assert;
const GenUILimits = std.meta.Child(@FieldType(gooey.ResourceLimits, "openui"));
const Value = evaluate.Value;

pub const FeedError = error{TextTooLarge};

pub fn Reply(comptime limits: GenUILimits) type {
    const text_bytes_max = limits.program.source_bytes_max;
    const button_count_max = limits.render.visit_count_max;
    const image_count_max = limits.render.visit_count_max;
    const Program = program_mod.Program(limits.program);
    const Evaluator = evaluate.Evaluator(limits.evaluate, Program);
    comptime {
        assert(text_bytes_max > 0);
        assert(button_count_max > 0);
    }
    return struct {
        text_buffer: [text_bytes_max]u8,
        text_bytes: u32,
        program: Program,
        evaluator: Evaluator,
        options: evaluate.Options,
        result: evaluate.Result,
        /// Each rendered Button's action, by ordinal, from the latest frame.
        button_actions: [button_count_max]Value,
        /// Each rendered Image's key and `src`, by ordinal, from the latest frame.
        image_keys: [image_count_max]gooey.images.Key,
        image_sources: [image_count_max]Value,
        image_count: u32,
        /// The last build's error, if it failed; nothing renders until a build succeeds.
        build_error: ?program_mod.Error,
        /// New text or state since the last build.
        stale: bool,
        finished: bool,

        const Self = @This();

        pub const Status = struct {
            text_bytes: u32,
            finished: bool,
            build_error: ?program_mod.Error,
            /// An evaluation limit that stopped the run, the limit to raise.
            limit: ?evaluate.Limit,
        };

        /// Large: create it on the heap during initialization and initialize it here.
        /// `options` names the component catalog and the app's functions and actions;
        /// `render.specs` is the standard catalog `render` draws.
        pub noinline fn initInPlace(self: *Self, options: evaluate.Options) void {
            assert(options.specs.len > 0);
            self.program.initInPlace();
            self.evaluator.initInPlace();
            self.options = options;
            self.text_bytes = 0;
            self.result = .{
                .root = evaluate.null_value,
                .limit = null,
                .degraded = null,
                .steps = 0,
            };
            self.build_error = null;
            self.stale = false;
            self.finished = false;
            self.image_count = 0;
            assert(self.program.statement_count == 0);
        }

        /// Starts a new reply: forgets the text, the built tree, and every `@Set` value.
        pub fn reset(self: *Self) void {
            assert(self.text_bytes <= text_bytes_max);
            self.text_bytes = 0;
            self.evaluator.clearOverrides();
            self.result.root = evaluate.null_value;
            self.build_error = null;
            self.stale = false;
            self.finished = false;
            assert(self.text().len == 0);
        }

        /// Appends a streamed chunk. A chunk that would pass `source_bytes_max` is refused
        /// whole, so the reply never holds half a chunk.
        pub fn feed(self: *Self, chunk: []const u8) FeedError!void {
            assert(!self.finished);
            assert(self.text_bytes <= text_bytes_max);
            if (chunk.len > text_bytes_max - self.text_bytes) return error.TextTooLarge;
            @memcpy(self.text_buffer[self.text_bytes..][0..chunk.len], chunk);
            self.text_bytes += @intCast(chunk.len);
            if (chunk.len > 0) self.stale = true;
            assert(self.text_bytes <= text_bytes_max);
        }

        /// The stream ended: the next build includes the last, unterminated statement.
        pub fn finish(self: *Self) void {
            assert(!self.finished);
            assert(self.text_bytes <= text_bytes_max);
            self.finished = true;
            self.stale = true;
        }

        /// Runs the action of the Button with this ordinal, as `render`'s `on_button`
        /// handler reports it. `@Set` and `@Reset` show on the next frame.
        pub fn press(self: *Self, ordinal: u32) evaluate.ActionOutcome {
            assert(ordinal < button_count_max);
            // A Button exists only in a rendered reply, so there is text behind it.
            assert(self.text_bytes > 0);
            const outcome = self.evaluator.runAction(self.button_actions[ordinal]);
            if (outcome.applied > 0) self.stale = true;
            return outcome;
        }

        /// Rebuilds if anything changed, then draws the tree. `on_button` is the app's
        /// handler, bound with a `u32` argument; a click sends the button's ordinal.
        pub fn render(self: *Self, cx: *gooey.Cx, on_button: ?gooey.Handler) render_mod.Stats {
            assert(self.text_bytes <= text_bytes_max);
            self.update();
            assert(!self.stale);
            const store = &self.evaluator.store;
            const stats = render_mod.render(cx, limits.render, store, self.result.root, .{
                .on_button = on_button,
                .button_actions = &self.button_actions,
                .image_keys = &self.image_keys,
                .image_sources = &self.image_sources,
            });
            self.image_count = stats.images;
            return stats;
        }

        /// Builds and evaluates the current text once, if it changed. `render` calls it;
        /// a headless app may call it directly.
        pub fn update(self: *Self) void {
            assert(self.text_bytes <= text_bytes_max);
            if (!self.stale) return;
            self.stale = false;
            const source = self.text();
            const root = render_mod.root_component;
            const built = if (self.finished)
                self.program.build(source, root)
            else
                self.program.buildCompleted(source, root);
            built catch |err| {
                self.build_error = err;
                self.result.root = evaluate.null_value;
                return;
            };
            self.build_error = null;
            self.result = self.evaluator.run(&self.program, self.options);
            assert(self.result.root.tag == .component or self.result.root.tag == .null_value);
        }

        /// The `src` of each Image the last frame drew, for the app to fetch and feed
        /// under `gooey.images.keyOf(src)`. Valid until the next `update`.
        pub fn imageSource(self: *const Self, ordinal: u32) []const u8 {
            assert(ordinal < self.image_count);
            assert(self.image_sources[ordinal].tag == .string);
            return self.evaluator.store.text(self.image_sources[ordinal]);
        }

        pub fn imageCount(self: *const Self) u32 {
            assert(self.image_count <= image_count_max);
            return self.image_count;
        }

        pub fn text(self: *const Self) []const u8 {
            assert(self.text_bytes <= text_bytes_max);
            return self.text_buffer[0..self.text_bytes];
        }

        pub fn status(self: *const Self) Status {
            assert(self.text_bytes <= text_bytes_max);
            if (self.build_error != null) assert(self.result.root.tag == .null_value);
            return .{
                .text_bytes = self.text_bytes,
                .finished = self.finished,
                .build_error = self.build_error,
                .limit = self.result.limit,
            };
        }
    };
}

const test_limits = @import("test_limits.zig").limits;
const TestReply = Reply(test_limits);
const test_options: evaluate.Options = .{
    .specs = render_mod.specs,
    .functions = &.{},
    .actions = &.{},
};

fn createTestReply() !*TestReply {
    const reply = try std.testing.allocator.create(TestReply);
    reply.initInPlace(test_options);
    return reply;
}

// Goal: chunks build only completed statements until `finish`, and many chunks cost one
// build. Method: feed a reply split mid-statement; before `finish` the unterminated
// `t = Text(...)` is held back, so root has no resolved child; after, it renders.
test "feed builds completed statements and finish builds the rest" {
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    try reply.feed("root = Stack([t])\n");
    try reply.feed("t = Text(\"he");
    try reply.feed("llo\")");
    try std.testing.expect(reply.stale);
    reply.update();
    try std.testing.expect(!reply.stale);
    try std.testing.expectEqual(@as(?evaluate.Limit, null), reply.status().limit);
    const children_before = reply.evaluator.store.value_count;
    reply.finish();
    reply.update();
    try std.testing.expectEqual(evaluate.Tag.component, reply.result.root.tag);
    try std.testing.expect(reply.evaluator.store.value_count > children_before);
    try std.testing.expectEqualStrings("root = Stack([t])\nt = Text(\"hello\")", reply.text());
}

// Goal: text fills the source limit exactly and a chunk one past is refused whole.
test "feed fills the source limit exactly and refuses one byte past" {
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    const half = test_limits.program.source_bytes_max / 2;
    var bytes: [half]u8 = @splat(' ');
    try reply.feed(&bytes);
    try reply.feed(&bytes);
    try std.testing.expectError(error.TextTooLarge, reply.feed("x"));
    try std.testing.expectEqual(@as(u32, half * 2), reply.status().text_bytes);
}

// Goal: a reply past a program limit degrades instead of crashing, and `reset` recovers.
// Method: more statements than `statement_count_max`; the build fails, nothing renders,
// and the error is reported. After `reset`, a small reply builds again.
test "a reply past a program limit reports the error and reset recovers" {
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    for (0..test_limits.program.statement_count_max + 1) |_| try reply.feed("a = 1\n");
    reply.finish();
    reply.update();
    try std.testing.expect(reply.status().build_error != null);
    try std.testing.expectEqual(evaluate.Tag.null_value, reply.result.root.tag);
    reply.reset();
    try reply.feed("root = Stack([Text(\"ok\")])");
    reply.finish();
    reply.update();
    try std.testing.expectEqual(@as(?program_mod.Error, null), reply.status().build_error);
    try std.testing.expectEqual(evaluate.Tag.component, reply.result.root.tag);
}

// Goal: an Image records its source for the app and its key matches `keyOf(src)`.
// Method: render a reply with two images in a headless app; the reply reports both
// sources in tree order, and an empty source is skipped.
test "Image components report their sources in tree order" {
    const State = struct { reply: *TestReply = undefined };
    const App = gooey.App(State, struct {
        fn render(cx: *gooey.Cx) void {
            _ = cx.state(State).reply.render(cx, null);
        }
    }.render, .{ .title = "img", .width = 800, .height = 600, .limits = .small });
    const app = try std.testing.allocator.create(App);
    defer std.testing.allocator.destroy(app);
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    try app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();
    try reply.feed("root = Stack([Image(\"a.png\", \"A\"), Image(\"\"), Image(\"b.png\")])");
    reply.finish();
    app.state.reply = reply;
    app.window.render_requested = true;
    app.tick(0);
    try std.testing.expectEqual(@as(u32, 2), reply.imageCount());
    try std.testing.expectEqualStrings("a.png", reply.imageSource(0));
    try std.testing.expectEqualStrings("b.png", reply.imageSource(1));
    const expected = gooey.images.keyOf("b.png").source_hash;
    try std.testing.expectEqual(expected, reply.image_keys[1].source_hash);
}
