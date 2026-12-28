const std = @import("std");
const gooey = @import("gooey");
const chat = @import("chat.zig");

test "Return keeps the Summit draft and dismissal preserves it" {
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
    const script = keys ++ [_]Step{.{ .absent = .alertdialog }};
    try gooey.testing.simulate(chat.App, 42, &script);
}

fn replay(comptime seed: u64, comptime expected_focus: bool) !void {
    const keep_editing = seed % 2 == 0;
    try gooey.testing.simulate(chat.App, seed, &.{
        .{ .click_on = .{ .role = .textbox } },
        .{ .text = "Wind tonight?" },
        .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = true } },
        .{ .click_on = .{ .role = .button, .name = "Clear" } },
        .{ .expect = .{ .role = .alertdialog, .name = "Clear draft?" } },
        // Opening focuses Cancel; Return closes only by pressing it, keeping the draft.
        .{ .key = .@"return" },
        .{ .absent = .alertdialog },
        .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = true } },
        .{ .click_on = .{ .role = .button, .name = "Clear" } },
        .{ .expect = .{ .role = .alertdialog } },
        if (keep_editing) .{ .key = .escape } else .{ .click = .{ .x = 100, .y = 200 } },
        .{ .expect = .{ .role = .textbox, .value = "Wind tonight?", .focused = expected_focus } },
        .{ .absent = .alertdialog },
    });
}
