const std = @import("std");
const url_mod = @import("../../core/url.zig");
const file_dialog = @import("file_dialog.zig");
const shell = @import("shell.zig");

const assert = std.debug.assert;

/// Opens `url` in the user's default app for its scheme. `ShellExecuteW` would also run a
/// program, so the core lets only web and mail URLs reach it.
pub fn open(url: [:0]const u8) bool {
    assert(url.len > 0);
    assert(url.len <= url_mod.url_bytes_max);
    var wide: [url_mod.url_bytes_max + 1]u16 = undefined;
    for (url, wide[0..url.len]) |byte, *unit| {
        assert(byte < 0x80); // The core refuses anything but ASCII.
        unit.* = byte;
    }
    wide[url.len] = 0;
    const verb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    // Shell extensions that handle a URL may need COM.
    const apartment = file_dialog.comEnter();
    defer file_dialog.comLeave(apartment);
    const result = shell.ShellExecuteW(
        null,
        verb,
        wide[0..url.len :0],
        null,
        null,
        shell.SW_SHOWNORMAL,
    );
    return result > shell.shell_execute_error_max;
}
