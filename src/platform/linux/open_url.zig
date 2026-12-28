//! Opens a URL through the desktop portal, which also works inside Flatpak and Snap.

const std = @import("std");
const dbus = @import("dbus.zig");

const assert = std.debug.assert;

/// The portal answers once it has accepted the request, before the browser starts. The main
/// thread waits this long at most.
const reply_timeout_ms: c_int = 2_000;

/// Sends the request and returns its connection. The caller keeps it open, because the portal
/// drops the requests of a client that leaves, even while it asks which browser to use.
pub fn open(url: [:0]const u8) !dbus.Connection {
    assert(url.len > 0);
    var connection = try dbus.Connection.connectSessionPrivate();
    errdefer connection.deinit();
    connection.surviveDisconnect();
    var message = try dbus.Message.newMethodCall(
        dbus.PORTAL_BUS_NAME,
        dbus.PORTAL_OBJECT_PATH,
        dbus.PORTAL_OPEN_URI_INTERFACE,
        "OpenURI",
    );
    defer message.deinit();
    var arguments = message.iterInitAppend();
    if (!arguments.appendString("")) return error.AppendFailed; // No parent window.
    if (!arguments.appendString(url)) return error.AppendFailed;
    var options = arguments.openContainer(dbus.TYPE_ARRAY, "{sv}") orelse
        return error.ContainerFailed;
    if (!arguments.closeContainer(&options)) return error.ContainerFailed;
    var reply = try connection.callMethod(&message, reply_timeout_ms);
    reply.deinit();
    return connection;
}
