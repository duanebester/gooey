const std = @import("std");
const gooey = @import("gooey");
const chat = @import("chat.zig");

test "Return leaves Clear open and dismissal preserves the Summit draft" {
    if (@import("simulation_options").seed) |seed| return replay(seed, seed % 2 == 0);
    try replay(42, true);
    try replay(43, false);

    // Change only the final focus expectation so a disabled checker cannot pass both replays.
    try std.testing.expectError(error.FocusMismatch, replay(43, true));
}

// A late enum tag exercises the longest valid key script against the comptime branch quota.
test "a full simulation script accepts 63 named keys and one expectation" {
    if (@import("simulation_options").seed != null) return;
    const Step = gooey.testing.SimulationStep;
    const keys: [63]Step = @splat(.{ .key = .page_down });
    const script = keys ++ [_]Step{.{ .absent = .dialog }};
    try gooey.testing.simulate(chat.App, 42, &script);
}

fn replay(comptime seed: u64, comptime expected_focus: bool) !void {
    const keep_editing = seed % 2 == 0;
    try gooey.testing.simulate(chat.App, seed, &.{
        .{ .click = .{ .x = 100, .y = 645 } },
        .{ .text = "Wind tonight?" },
        .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = true } },
        // The fixed 800 by 720 replay clicks the center of the rendered Clear button.
        .{ .click = .{ .x = 676, .y = 648 } },
        .{ .expect = .{ .role = .dialog } },
        .{ .key = .@"return" },
        .{ .expect = .{ .role = .dialog } },
        .{ .click = if (keep_editing) .{ .x = 210, .y = 400 } else .{ .x = 100, .y = 200 } },
        .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = expected_focus } },
        .{ .absent = .dialog },
    });
}
