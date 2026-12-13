const gooey = @import("gooey");

test "a raw unnamed key must fail before the simulation starts" {
    try gooey.testing.simulate(@import("chat_example").App, 42, &.{
        .{ .key = @fromBackingInt(0x42) },
        .{ .absent = .dialog },
    });
}
