const std = @import("std");
const gooey = @import("gooey");
const assert = std.debug.assert;
const Cx = gooey.Cx;
const Handler = gooey.Handler;
const ElementId = gooey.ElementId;
const Key = gooey.Key;

/// Fixed lists bind a u32 position or an enum in declaration order. Only visible rows
/// construct handlers. The descriptor is static; the frame owns each bound value.
pub fn choices(comptime labels: []const []const u8, comptime method: anytype) Options {
    if (labels.len > select_option_count_max) {
        @compileError("fixed list exceeds select_option_count_max");
    }
    const parameters = @typeInfo(@TypeOf(method)).@"fn".param_types;
    if (parameters.len < 2) @compileError("selection requires a u32 or enum argument");
    const Value = parameters[1] orelse @compileError("selection requires a concrete argument");
    if (Value != u32) {
        if (@typeInfo(Value) != .@"enum") {
            @compileError("selection requires a u32 or enum argument");
        }
        if (comptime std.enums.values(Value).len != labels.len) {
            @compileError("selection requires one label per enum tag");
        }
    }
    const Descriptor = struct {
        const fixed = Options.Fixed{ .labels = labels, .bind = bind };

        fn bind(cx: *Cx, index: u16) Handler {
            assert(index < labels.len);
            assert(index < select_option_count_max);
            if (Value == u32) return cx.on(method, .{ .arg = index });
            const values = comptime std.enums.values(Value);
            const value = values[index];
            return cx.on(method, .{ .arg = value });
        }
    };
    return .{ .fixed = &Descriptor.fixed };
}

pub const Options = union(enum) {
    fixed: *const Fixed,
    /// For distinct callbacks or entity targets, change revision whenever the mapping changes.
    /// Labels must stay valid until the next build: Select typeahead reads them from key
    /// handlers. App state and static strings qualify; arrays local to render do not.
    each: struct { labels: []const []const u8, handlers: []const Handler, revision: u64 },

    const Fixed = struct {
        labels: []const []const u8,
        bind: *const fn (*Cx, u16) Handler,
    };
};

pub fn option_labels(options: *const Options) []const []const u8 {
    return switch (options.*) {
        .fixed => |list| list.labels,
        .each => |list| blk: {
            if (list.labels.len != list.handlers.len) {
                std.debug.panic("selection: {d} labels but {d} handlers", .{
                    list.labels.len, list.handlers.len,
                });
            }
            break :blk list.labels;
        },
    };
}

pub fn option_handler(options: *const Options, cx: *Cx, index: u16) Handler {
    assert(index < option_labels(options).len);
    return switch (options.*) {
        .fixed => |list| list.bind(cx, index),
        .each => |list| list.handlers[index],
    };
}

// A press can span several frames, including A -> B -> A. Never put an address into
// an element ID. The first build of each uninterrupted list supplies its namespace.
// Compare one descriptor per control and bind at most one 32-byte handler per visible
// option (1024 Select, 256 RadioGroup), with no scan or extra retained slot.
pub const OptionKeys = struct {
    fixed: ?*const Options.Fixed = null,
    revision: u64 = 0,
    first_frame: u64 = 0,
    last_frame: u64 = 0,
    parent: ElementId = .root,

    pub fn update(self: *OptionKeys, options: *const Options, frame: u64, root: ElementId) Key {
        assert(root.isKeyed());
        assert(frame > self.last_frame);
        const fixed = if (options.* == .fixed) options.fixed else null;
        const revision = if (options.* == .each) options.each.revision else 0;
        if (frame - self.last_frame != 1) self.first_frame = 0;
        if (self.first_frame == 0 or self.fixed != fixed or self.revision != revision) {
            self.first_frame = frame;
            self.fixed = fixed;
            self.revision = revision;
            self.parent = root.child(.{ .index = frame });
        }
        self.last_frame = frame;
        assert(self.parent.isKeyed());
        return .{ .index = self.first_frame };
    }
};

pub const select_option_count_max: u32 = 1024;
