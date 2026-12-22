//! The system's light or dark setting on Linux, from the desktop portal's `color-scheme`.
//!
//! GNOME, KDE and others report it there. A system without the portal stays light. The host
//! opens the watch only for an app with a `dark_theme`, so others never touch the bus.

const std = @import("std");
const dbus = @import("dbus.zig");
const Appearance = @import("../../core/theme.zig").Appearance;

const assert = std.debug.assert;

const setting_namespace = "org.freedesktop.appearance";
const setting_key = "color-scheme";
const match_rule = "type='signal',interface='" ++ dbus.PORTAL_SETTINGS_INTERFACE ++
    "',member='SettingChanged',path='" ++ dbus.PORTAL_OBJECT_PATH ++
    "',arg0='" ++ setting_namespace ++ "'";

/// Startup waits for the first answer so the first frame has the right theme. A portal that is
/// slower than this leaves the app light until the setting next changes.
const read_timeout_ms: c_int = 250;
/// `Read` wraps the value in a second variant; `SettingChanged` does not.
const variant_depth_max: u32 = 2;

pub const Watch = struct {
    connection: dbus.Connection,

    pub const messages_per_poll_max: u32 = 16;

    pub const Status = struct {
        appearance: ?Appearance,
        /// More messages may be waiting, so poll again without waiting for the socket.
        more: bool,
    };

    /// Subscribes before the first read, so a change between the two is not lost.
    pub fn open(self: *Watch) !void {
        self.connection = try dbus.Connection.connectSessionPrivate();
        errdefer self.connection.deinit();
        self.connection.surviveDisconnect();
        try self.connection.addMatch(match_rule);
        assert(self.connection.unixFd() != null);
    }

    pub fn close(self: *Watch) void {
        self.connection.deinit();
        self.* = undefined;
    }

    pub fn fd(self: *Watch) ?std.posix.fd_t {
        return self.connection.unixFd();
    }

    pub fn read(self: *Watch) !Appearance {
        var message = try dbus.Message.newMethodCall(
            dbus.PORTAL_BUS_NAME,
            dbus.PORTAL_OBJECT_PATH,
            dbus.PORTAL_SETTINGS_INTERFACE,
            "Read",
        );
        defer message.deinit();
        var arguments = message.iterInitAppend();
        if (!arguments.appendString(setting_namespace)) return error.AppendFailed;
        if (!arguments.appendString(setting_key)) return error.AppendFailed;
        var reply = try self.connection.callMethod(&message, read_timeout_ms);
        defer reply.deinit();
        var value = reply.iterInit() orelse return error.InvalidReply;
        return parseValue(&value) orelse error.InvalidReply;
    }

    /// Reads what has arrived without blocking and returns the latest setting among it.
    pub fn poll(self: *Watch) !Status {
        if (!self.connection.readWrite(0)) return error.Disconnected;
        var latest: ?Appearance = null;
        var handled: u32 = 0;
        while (handled < messages_per_poll_max) : (handled += 1) {
            var message = self.connection.popMessage() orelse {
                return .{ .appearance = latest, .more = false };
            };
            defer message.deinit();
            if (parseSignal(&message)) |appearance| latest = appearance;
        }
        assert(handled == messages_per_poll_max);
        return .{ .appearance = latest, .more = true };
    }
};

fn parseSignal(message: *dbus.Message) ?Appearance {
    if (!message.isSignal(dbus.PORTAL_SETTINGS_INTERFACE, "SettingChanged")) return null;
    var iter = message.iterInit() orelse return null;
    if (!nextStringIs(&iter, setting_namespace)) return null;
    if (!nextStringIs(&iter, setting_key)) return null;
    return parseValue(&iter);
}

fn nextStringIs(iter: *dbus.MessageIter, expected: []const u8) bool {
    assert(expected.len > 0);
    if (iter.getArgType() != dbus.TYPE_STRING) return false;
    const text = iter.getString() orelse return false;
    if (!std.mem.eql(u8, text, expected)) return false;
    return iter.next();
}

/// 0 is no preference, 1 prefers dark and 2 prefers light. The portal asks apps to treat any
/// other number as no preference.
fn parseValue(iter: *dbus.MessageIter) ?Appearance {
    var value = iter.*;
    var depth: u32 = 0;
    while (value.getArgType() == dbus.TYPE_VARIANT) : (depth += 1) {
        if (depth == variant_depth_max) return null;
        value = value.recurse();
    }
    assert(depth <= variant_depth_max);
    if (value.getArgType() != dbus.TYPE_UINT32) return null;
    return if (value.getUint32() == 1) .dark else .light;
}
