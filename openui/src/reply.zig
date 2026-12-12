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
        /// Each rendered Button's label, by ordinal, for a Button without an action.
        button_labels: [button_count_max]Value,
        /// Buttons whose action and label are valid against the current store: those the
        /// latest frame drew, or none after `reset` or a rebuild. A click queued before
        /// either names a button that is gone.
        button_count: u32,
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
            self.button_count = 0;
            self.image_count = 0;
            assert(self.program.statement_count == 0);
        }

        /// Starts a new reply: forgets the text, the built tree, and every `@Set` value.
        pub fn reset(self: *Self) void {
            assert(self.text_bytes <= text_bytes_max);
            self.text_bytes = 0;
            self.evaluator.clearOverrides();
            self.result.root = evaluate.null_value;
            self.result.limit = null;
            self.build_error = null;
            self.stale = false;
            self.finished = false;
            self.button_count = 0;
            self.image_count = 0;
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
        /// handler reports it. `@Set` and `@Reset` show on the next frame; the outcome's
        /// `external()` steps are the app's to perform, in order. A Button without an
        /// action sends its label, as upstream's `@ToAssistant(label)` does. A click on a
        /// button that `reset` or a rebuild removed does nothing.
        pub fn press(self: *Self, ordinal: u32) evaluate.ActionOutcome {
            assert(ordinal < button_count_max);
            assert(self.button_count <= button_count_max);
            if (ordinal >= self.button_count) return .{};
            // A Button exists only in a rendered reply, so there is text behind it.
            assert(self.text_bytes > 0);
            const action = self.button_actions[ordinal];
            if (evaluate.isNull(action)) {
                assert(self.button_labels[ordinal].tag == .string);
                var outcome: evaluate.ActionOutcome = .{};
                outcome.addExternal(.{
                    .name = "ToAssistant",
                    .args = self.button_labels[ordinal..][0..1],
                });
                assert(outcome.external().len == 1);
                return outcome;
            }
            const outcome = self.evaluator.runAction(action);
            if (outcome.applied > 0) self.stale = true;
            return outcome;
        }

        /// A step argument's text, such as `@ToAssistant`'s message or `@OpenUrl`'s url,
        /// or null when it is not a string. Valid until the next `update`.
        pub fn argText(self: *const Self, arg: Value) ?[]const u8 {
            assert(@backingInt(arg.tag) <= @backingInt(evaluate.Tag.binding));
            if (arg.tag != .string) return null;
            const result = self.evaluator.store.text(arg);
            assert(result.len == arg.b);
            return result;
        }

        /// Writes a step argument as JSON, such as `@ToAssistant`'s hidden `context`,
        /// for the app to pass to the model. Iterative, with a fixed stack.
        pub fn writeArgJson(self: *const Self, arg: Value, writer: *std.Io.Writer) !void {
            assert(@backingInt(arg.tag) <= @backingInt(evaluate.Tag.binding));
            assert(self.options.specs.len > 0);
            try evaluate.writeJson(&self.evaluator.store, self.options.specs, arg, writer);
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
                .button_labels = &self.button_labels,
                .image_keys = &self.image_keys,
                .image_sources = &self.image_sources,
            });
            self.button_count = @min(stats.buttons, button_count_max);
            self.image_count = stats.images;
            return stats;
        }

        /// Builds and evaluates the current text once, if it changed. `render` calls it;
        /// a headless app may call it directly.
        pub fn update(self: *Self) void {
            assert(self.text_bytes <= text_bytes_max);
            if (!self.stale) return;
            self.stale = false;
            // The rebuild resets the store the last frame's buttons and images point into.
            self.button_count = 0;
            self.image_count = 0;
            const source = self.text();
            const root = render_mod.root_component;
            const built = if (self.finished)
                self.program.build(source, root)
            else
                self.program.buildCompleted(source, root);
            built catch |err| {
                self.build_error = err;
                self.result.root = evaluate.null_value;
                self.result.limit = null;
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

// Goal: a click hands the app every external step with its arguments, as upstream's
// action plan does. Method: a Button without an action sends its label as
// `@ToAssistant(label)`; a bare step and a two-step `Action` report their steps in order,
// with the message, the hidden context as JSON, and the url readable through the reply.
test "press reports external steps with their arguments in click order" {
    const State = struct { reply: *TestReply = undefined };
    const App = gooey.App(State, struct {
        fn render(cx: *gooey.Cx) void {
            _ = cx.state(State).reply.render(cx, null);
        }
    }.render, .{ .title = "press", .width = 800, .height = 600, .limits = .small });
    const app = try std.testing.allocator.create(App);
    defer std.testing.allocator.destroy(app);
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    try app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();
    try reply.feed(
        \\root = Stack([Button("Tell me more"), Button("Hi", @ToAssistant("hello")), go])
        \\go = Button("Go", Action([@ToAssistant("Why?", {id: 42}), @OpenUrl("https://x.dev")]))
    );
    reply.finish();
    app.state.reply = reply;
    app.window.render_requested = true;
    app.tick(0);

    const label = reply.press(0);
    try std.testing.expectEqual(@as(usize, 1), label.external().len);
    try std.testing.expectEqualStrings("ToAssistant", label.external()[0].name);
    try std.testing.expectEqual(@as(usize, 1), label.external()[0].args.len);
    const message = reply.argText(label.external()[0].args[0]).?;
    try std.testing.expectEqualStrings("Tell me more", message);

    const bare = reply.press(1);
    try std.testing.expectEqual(@as(usize, 1), bare.external().len);
    try std.testing.expectEqualStrings("hello", reply.argText(bare.external()[0].args[0]).?);

    const plan = reply.press(2);
    const steps = plan.external();
    try std.testing.expectEqual(@as(usize, 2), steps.len);
    try std.testing.expectEqualStrings("ToAssistant", steps[0].name);
    try std.testing.expectEqualStrings("Why?", reply.argText(steps[0].args[0]).?);
    try std.testing.expectEqual(@as(?[]const u8, null), reply.argText(steps[0].args[1]));
    var buffer: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try reply.writeArgJson(steps[0].args[1], &writer);
    try std.testing.expectEqualStrings("{\"id\":42}", writer.buffered());
    try std.testing.expectEqualStrings("OpenUrl", steps[1].name);
    try std.testing.expectEqualStrings("https://x.dev", reply.argText(steps[1].args[0]).?);
}

// Goal: a click queued before `reset` or a rebuild is ignored instead of crashing or reading
// another reply's store. Method: render one button and press it, which sets state; press
// it again after the rebuild that state forces but before the next frame, then after
// `reset` (the chat flow's next stream), and one past the drawn buttons. Each reports
// nothing; before the fix the press after `reset` failed an assertion.
test "press after reset or a rebuild does nothing" {
    const State = struct { reply: *TestReply = undefined };
    const App = gooey.App(State, struct {
        fn render(cx: *gooey.Cx) void {
            _ = cx.state(State).reply.render(cx, null);
        }
    }.render, .{ .title = "press", .width = 800, .height = 600, .limits = .small });
    const app = try std.testing.allocator.create(App);
    defer std.testing.allocator.destroy(app);
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    try app.initHeadless(std.testing.allocator, std.testing.io, .{ .scale_factor = 1 });
    defer app.deinitHeadless();
    try reply.feed(
        \\$n = 1
        \\root = Stack([Button("Next", Action([@Set($n, 2), @ToAssistant("go")]))])
    );
    reply.finish();
    app.state.reply = reply;
    app.window.render_requested = true;
    app.tick(0);
    const first = reply.press(0);
    try std.testing.expectEqual(@as(usize, 1), first.external().len);
    try std.testing.expectEqual(@as(u32, 1), first.applied);
    try std.testing.expectEqual(@as(usize, 0), reply.press(1).external().len);

    reply.update();
    const rebuilt = reply.press(0);
    try std.testing.expectEqual(@as(usize, 0), rebuilt.external().len);
    try std.testing.expectEqual(@as(u32, 0), rebuilt.applied + rebuilt.rejected);

    app.window.render_requested = true;
    app.tick(0);
    try std.testing.expectEqual(@as(usize, 1), reply.press(0).external().len);
    reply.reset();
    try std.testing.expectEqual(@as(usize, 0), reply.press(0).external().len);
}

// Goal: `status` reports only the current reply's evaluation limit. Method: a run that
// hits the step limit reports it; after `reset`, and after a build that fails, it is gone.
test "status forgets an evaluation limit after reset and after a failed build" {
    const reply = try createTestReply();
    defer std.testing.allocator.destroy(reply);

    reply.result.limit = .steps;
    try std.testing.expect(reply.status().limit != null);
    reply.reset();
    try std.testing.expectEqual(@as(?evaluate.Limit, null), reply.status().limit);

    reply.result.limit = .steps;
    for (0..test_limits.program.statement_count_max + 1) |_| try reply.feed("a = 1\n");
    reply.finish();
    reply.update();
    try std.testing.expect(reply.status().build_error != null);
    try std.testing.expectEqual(@as(?evaluate.Limit, null), reply.status().limit);
}
