//! `effects.openUrl`: checks a URL, copies it, and hands it to the platform after the drain.
//!
//! The check is the security boundary. A URL can come from data, such as a chat message or a
//! model's reply, and the platforms' openers do more than browse: `ShellExecuteW` runs a
//! program given its path, and `file:` opens a local file. So only web and mail URLs pass, and
//! only the characters RFC 3986 allows, which leaves no quote, space or control byte.
//!
//! Resource sketch: one fixed buffer per window, one URL per drain, and one pass over at most
//! `url_bytes_max` bytes to check it. Nothing is allocated.
const std = @import("std");

const assert = std.debug.assert;

/// Browsers and servers handle URLs of about this length reliably; longer ones often fail.
pub const url_bytes_max: u32 = 2048;

pub const Error = error{
    /// Not an absolute URL, or it holds a byte that must be percent-encoded.
    UrlInvalid,
    UrlTooLong,
    /// A scheme other than `http`, `https` and `mailto`.
    UrlSchemeRefused,
    /// Another handler in this drain already opened one.
    UrlBusy,
};

/// The platform's side, bound by the host. `open` runs on the main thread after the drain and
/// logs its own failures, since the handler that asked has returned.
pub const Service = struct {
    context: *anyopaque,
    open: *const fn (context: *anyopaque, url: [:0]const u8) void,
};

pub const Opener = struct {
    service: ?Service = null,
    buffer: [url_bytes_max + 1]u8 = @splat(0),
    pending_len: ?u32 = null,

    pub fn request(self: *Opener, url: []const u8) Error!void {
        try check(url);
        if (self.pending_len != null) return error.UrlBusy;
        assert(url.len < self.buffer.len);
        @memcpy(self.buffer[0..url.len], url);
        self.buffer[url.len] = 0;
        self.pending_len = @intCast(url.len);
    }

    /// Opens the pending URL, if any, then clears it so its bytes do not outlive the call.
    pub fn flush(self: *Opener) void {
        const len = self.pending_len orelse return;
        assert(len > 0);
        assert(len <= url_bytes_max);
        self.pending_len = null;
        defer @memset(self.buffer[0..len], 0);
        const service = self.service orelse return;
        service.open(service.context, self.buffer[0..len :0]);
    }
};

fn check(url: []const u8) Error!void {
    if (url.len == 0) return error.UrlInvalid;
    if (url.len > url_bytes_max) return error.UrlTooLong;
    for (url, 0..) |byte, index| {
        if (!allowed(byte)) return error.UrlInvalid;
        if (byte != '%') continue;
        if (url.len - index < 3) return error.UrlInvalid;
        if (!std.ascii.isHex(url[index + 1])) return error.UrlInvalid;
        if (!std.ascii.isHex(url[index + 2])) return error.UrlInvalid;
    }
    const colon = std.mem.indexOfScalar(u8, url, ':') orelse return error.UrlInvalid;
    const scheme = url[0..colon];
    const rest = url[colon + 1 ..];
    if (std.ascii.eqlIgnoreCase(scheme, "mailto")) {
        if (rest.len == 0) return error.UrlInvalid;
        return;
    }
    const web = std.ascii.eqlIgnoreCase(scheme, "https") or
        std.ascii.eqlIgnoreCase(scheme, "http");
    if (!web) return error.UrlSchemeRefused;
    if (!std.mem.startsWith(u8, rest, "//")) return error.UrlInvalid;
    if (rest.len == 2) return error.UrlInvalid;
    if (std.mem.indexOfScalar(u8, "/?#:", rest[2]) != null) return error.UrlInvalid;
}

/// RFC 3986's unreserved and reserved characters, and the percent sign that starts an escape.
fn allowed(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return std.mem.indexOfScalar(u8, "-._~:/?#[]@!$&'()*+,;=%", byte) != null;
}

test "only absolute web and mail URLs pass the check" {
    const good = [_][]const u8{
        "https://a.b", "HTTP://a.b/c?d=e&f=%20#g", "http://[::1]:80/", "mailto:a@b.c?subject=x",
    };
    for (good) |url| try check(url);
    const refused = [_][]const u8{
        "file:///etc/passwd", "javascript:alert(1)", "data:text/html,x",
        "ms-msdt:/id",        "calc.exe:x",          "httpsx://a.b",
    };
    for (refused) |url| try std.testing.expectError(error.UrlSchemeRefused, check(url));
    const invalid = [_][]const u8{
        "",                "docs/a.md",            "//a.b",          "https:",
        "https:a.b",       "https://",             "https:///a",     "mailto:",
        "https://a.b/c d", "https://a.b\n",        "https://a.b\"x", "https://a.b\x00",
        "C:\\calc.exe",    "https://a.b/%2",       "https://a.b/%",  "https://a.b/%zz",
        "\\\\host\\share", "https://a.b/\xc3\xa9",
    };
    for (invalid) |url| try std.testing.expectError(error.UrlInvalid, check(url));
}

test "a URL of exactly the maximum length passes and one byte more does not" {
    const prefix = "https://a.b/";
    const longest = prefix ++ @as([url_bytes_max - prefix.len]u8, @splat('x'));
    var opener = Opener{};
    try opener.request(longest);
    try std.testing.expectError(error.UrlTooLong, opener.request(longest ++ "x"));
    try std.testing.expectError(error.UrlBusy, opener.request("https://a.b"));
    try std.testing.expectEqualStrings(longest, opener.buffer[0..opener.pending_len.?]);
    opener.flush();
    try std.testing.expect(std.mem.allEqual(u8, &opener.buffer, 0));
    try opener.request("https://a.b");
}
