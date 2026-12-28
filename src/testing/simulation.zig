//! Bounded headless scripts. See docs/simulation.md for the resource sketch.
const std = @import("std");
const assert = std.debug.assert;
const tick = @import("../core/tick.zig");
const input = @import("../input/mod.zig");
const records = @import("../core/records.zig");
const router = @import("../core/router.zig");
const Window = @import("../core/window.zig").Window;
const Role = @import("../accessibility/types.zig").Role;

/// One node of the displayed accessibility tree. Nodes behind an open modal do not count: a
/// user cannot act on them, and a page and its dialog often share a name. `name` is the
/// accessible name, such as a button's label. `index` picks among equal matches in tree
/// order, from 0; without it a second match is an error, so a script cannot act on
/// whichever happens to come first.
pub const Target = struct {
    role: Role,
    name: ?[]const u8 = null,
    index: ?u16 = null,
};

pub const Step = union(enum) {
    /// A left click at a point, for places that have no accessible node, such as a backdrop.
    click: struct { x: u16, y: u16 },
    /// A left click at the center of the visible part of a node. It fails when the click would
    /// not reach the node, because it is scrolled away or something covers it.
    click_on: Target,
    text: []const u8,
    key: input.KeyCode,
    expect: struct {
        role: Role,
        focused: ?bool = null,
        name: ?[]const u8 = null,
        index: ?u16 = null,
        value: ?[]const u8 = null,
    },
    absent: Role,
    absent_named: struct { role: Role, name: []const u8 },
};

/// Run a Zig test against the displayed accessibility tree. Each target must be unique.
/// The seed varies virtual input timing. Expectations consume neither time nor randomness.
pub fn simulate(comptime App: type, seed: u64, comptime steps: []const Step) !void {
    comptime {
        assert(@sizeOf(Step) <= 64);
        if (App.window_count != 1) @compileError("simulation requires one window");
        if (steps.len == 0 or steps.len > 64) @compileError("simulation requires 1 to 64 steps");
        switch (steps[steps.len - 1]) {
            .expect, .absent, .absent_named => {},
            else => @compileError("end simulation with an expectation"),
        }
        // KeyCode.from can visit every named tag for each of the 63 input steps.
        @setEvalBranchQuota(64 * (@typeInfo(input.KeyCode).@"enum".field_names.len + 16));
        for (steps) |step| switch (step) {
            .text => |text| {
                if (text.len > App.limits.events.text_bytes_max) {
                    @compileError("simulation text exceeds events.text_bytes_max");
                }
            },
            .key => |key| {
                if (input.KeyCode.from(@backingInt(key)) == .unknown) {
                    @compileError("unknown simulation key");
                }
            },
            else => {},
        };
    }

    const app = try std.testing.allocator.create(App);
    defer std.testing.allocator.destroy(app);

    try app.initHeadless(std.testing.allocator, std.testing.io, .{
        .scale_factor = 2,
        .image_decodes = .stepped,
        .job_runs = .stepped,
    });
    defer app.deinitHeadless();

    var random = std.Random.SplitMix64.init(seed);
    var now_ns: u64 = 0;
    var index: u32 = 0;
    errdefer std.debug.print("simulate seed {d} step {d} at {d} ns\n", .{
        seed, index, now_ns,
    });
    try settle(app, now_ns);
    for (steps) |*step| {
        index += 1;
        assert(index <= 64);
        switch (step.*) {
            .expect, .absent, .absent_named => try check(app.window.rendered(), step),
            else => {
                try deliver(&app.window, step);
                now_ns += (1 + (random.next() & 15)) * std.time.ns_per_ms;
                try settle(app, now_ns);
            },
        }
    }
}

fn settle(app: anytype, now_ns: u64) !void {
    assert(app.guard.lifecycle == .running);
    assert(now_ns >= app.window.now_ns);
    for (0..tick.quiescence_round_max) |_| {
        app.tick(now_ns);
        if (tick.busyReason(&app.window, now_ns) == null) return;
    }
    return error.SimulationNotIdle;
}

fn deliver(window: *Window, step: *const Step) !void {
    const queue = &window.queue;
    assert(queue.count == 0);
    assert(queue.events.len >= 2);
    switch (step.*) {
        .click => |point| {
            pushClick(window, .{ .x = @floatFromInt(point.x), .y = @floatFromInt(point.y) });
        },
        .click_on => |*target| {
            errdefer std.debug.print("click_on {t} \"{f}\"\n", .{
                target.role, std.zig.fmtString(target.name orelse ""),
            });
            const node = try find(window.rendered(), target);
            pushClick(window, try reachablePoint(window, node));
        },
        .key => |key| {
            const event: input.KeyEvent = .{
                .key = key,
                .modifiers = .{},
                .characters = null,
                .characters_ignoring_modifiers = null,
                .is_repeat = false,
            };
            queue.push(.{ .input = .{ .key_down = event } });
            queue.push(.{ .input = .{ .key_up = event } });
        },
        .text => |text| {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
            queue.push(.{ .input = .{ .text_input = .{ .text = text } } });
        },
        .expect, .absent, .absent_named => unreachable,
    }
    assert(queue.count == @as(u32, if (step.* == .text) 1 else 2));
}

fn pushClick(window: *Window, point: router.Point) void {
    assert(std.math.isFinite(point.x));
    assert(std.math.isFinite(point.y));
    const mouse: input.MouseEvent = .{
        .position = .{ .x = point.x, .y = point.y },
        .button = .left,
        .click_count = 1,
        .modifiers = .{},
    };
    window.queue.push(.{ .input = .{ .mouse_down = mouse } });
    window.queue.push(.{ .input = .{ .mouse_up = mouse } });
}

/// The center of the visible part of `node`, once a click there is known to reach it. Hit
/// bounds are already clipped to scroll boxes; a node without a hit record, such as a label,
/// has only its layout bounds.
fn reachablePoint(window: *const Window, node: *const records.A11yNode) !router.Point {
    const frame = window.rendered();
    assert(frame.hit_count <= frame.hits.len);
    var bounds = node.bounds;
    var has_hit = false;
    for (frame.hits[0..frame.hit_count]) |*hit| {
        if (hit.id != node.id) continue;
        has_hit = true;
        bounds = hit.bounds;
        if (bounds.width > 0 and bounds.height > 0) break; // A wrapped link has a hit per line.
    }
    bounds = bounds.intersect(.{ .x = 0, .y = 0, .width = window.width, .height = window.height });
    if (bounds.width <= 0 or bounds.height <= 0) return error.TargetHidden;
    const point: router.Point = .{
        .x = bounds.x + bounds.width / 2,
        .y = bounds.y + bounds.height / 2,
    };
    assert(bounds.contains(point.x, point.y));

    assert(!behindModal(frame, node)); // `find` skips these.
    var index = router.hitIndex(frame, point);
    if (!has_hit) {
        // Only a layer above can be told apart from the control this node labels.
        if (index == records.index_none) return point;
        if (frame.hits[index].fragment != node.fragment) return error.TargetCovered;
        return point;
    }
    // A popup's parents continue into the page that opened it, so stop at the layer's edge:
    // a click on the popup does not reach the control under it.
    while (index != records.index_none and frame.hits[index].fragment == node.fragment) {
        if (frame.hits[index].id == node.id) return point;
        assert(frame.hits[index].parent == records.index_none or
            frame.hits[index].parent < index);
        index = frame.hits[index].parent;
    }
    return error.TargetCovered;
}

/// Whether a modal opened over `node`, by the rule the router blocks its input with.
fn behindModal(frame: *const records.Frame, node: *const records.A11yNode) bool {
    assert(frame.a11y_count <= frame.a11y.len);
    if (frame.modal_hit_start > 0) assert(frame.modal_fragment > 0);
    return node.fragment < frame.modal_fragment;
}

fn find(frame: *const records.Frame, target: *const Target) !*const records.A11yNode {
    assert(frame.frame_number > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    var match: ?*const records.A11yNode = null;
    var match_count: u32 = 0;
    var role_count: u32 = 0;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != target.role or behindModal(frame, node)) continue;
        role_count += 1;
        if (target.name) |name| {
            if (!std.mem.eql(u8, name, frame.text(node.name) orelse "")) continue;
        }
        if (match_count == target.index orelse 0) match = node;
        match_count += 1;
    }
    assert(match_count <= role_count);
    if (match != null and (match_count == 1 or target.index != null)) return match.?;
    printCandidates(frame, target.role);
    if (role_count == 0) return error.MissingRole;
    if (match_count == 0) return error.NameMismatch;
    if (target.index != null) return error.MissingIndex;
    return error.AmbiguousRole;
}

/// Lists the names a script could have used, so a failure shows how to fix the target.
fn printCandidates(frame: *const records.Frame, role: Role) void {
    assert(frame.a11y_count <= frame.a11y.len);
    var printed: u32 = 0;
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != role) continue;
        if (printed == candidates_printed_max) {
            std.debug.print("  and more\n", .{});
            return;
        }
        const name = frame.text(node.name) orelse "";
        const shown = name[0..@min(name.len, candidate_bytes_max)];
        const note = if (behindModal(frame, node)) " behind a modal" else "";
        std.debug.print("  found {t} \"{f}\"{s}\n", .{ role, std.zig.fmtString(shown), note });
        printed += 1;
    }
    assert(printed <= candidates_printed_max);
}

const candidates_printed_max: u32 = 16;
const candidate_bytes_max: u32 = 80;

fn check(frame: *const records.Frame, step: *const Step) !void {
    assert(frame.frame_number > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    switch (step.*) {
        .expect => {},
        .absent => |role| return checkAbsent(frame, role, null),
        .absent_named => |*absent| return checkAbsent(frame, absent.role, absent.name),
        else => unreachable,
    }
    const expected = &step.expect;
    errdefer std.debug.print("expect {t}\n", .{expected.role});
    const node = try find(frame, &.{
        .role = expected.role,
        .name = expected.name,
        .index = expected.index,
    });
    if (expected.focused) |focused| {
        if (focused != node.state.focused) {
            std.debug.print("expected focused={}, got {}\n", .{ focused, node.state.focused });
            return error.FocusMismatch;
        }
    }
    if (expected.value) |value| {
        const actual = frame.text(node.value) orelse "";
        if (!std.mem.eql(u8, value, actual)) {
            std.debug.print("expected {d} value bytes, got {d}\n", .{ value.len, actual.len });
            return error.ValueMismatch;
        }
    }
}

fn checkAbsent(frame: *const records.Frame, role: Role, name: ?[]const u8) !void {
    assert(frame.frame_number > 0);
    assert(frame.a11y_count <= frame.a11y.len);
    for (frame.a11y[0..frame.a11y_count]) |*node| {
        if (node.role != role or behindModal(frame, node)) continue;
        const actual = frame.text(node.name) orelse "";
        if (name) |rejected| {
            if (!std.mem.eql(u8, rejected, actual)) continue;
        }
        const shown = actual[0..@min(actual.len, candidate_bytes_max)];
        std.debug.print("unexpected {t} \"{f}\"\n", .{ role, std.zig.fmtString(shown) });
        return error.UnexpectedRole;
    }
}
