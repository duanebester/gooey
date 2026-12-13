// Either consumer fits alone. Adding the reply must fail before anyone instantiates Reply.
const gooey = @import("gooey");
const openui = @import("gooey-openui");

comptime {
    const host = gooey.ResourceLimits.standard.with_demand(.{ .glyphs = 2049 });
    _ = openui.Budget(host, .chat);
}
