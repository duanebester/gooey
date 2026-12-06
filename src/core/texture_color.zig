const std = @import("std");
const assert = std.debug.assert;

pub const Matrix = enum(u8) {
    bt601,
    bt709,

    pub fn fallback(height: u32) Matrix {
        assert(height > 0);
        return if (height >= 720) .bt709 else .bt601;
    }

    fn luma(self: Matrix) struct { red: f64, blue: f64 } {
        return switch (self) {
            .bt601 => .{ .red = 0.299, .blue = 0.114 },
            .bt709 => .{ .red = 0.2126, .blue = 0.0722 },
        };
    }
};

pub const Range = enum(u8) { video, full };

pub const Conversion = extern struct {
    rows: [3][4]f32,
    kind: u32,
    _pad: [3]u32 = .{ 0, 0, 0 },

    pub const kind_rgb: u32 = 0;
    pub const kind_ycbcr: u32 = 1;

    pub const rgb: Conversion = .{
        .rows = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 } },
        .kind = kind_rgb,
    };
};

comptime {
    assert(@sizeOf(Conversion) == 64);
    assert(@offsetOf(Conversion, "kind") == 48);
}

pub fn ycbcr(matrix: Matrix, range: Range) Conversion {
    return switch (matrix) {
        inline else => |standard| switch (range) {
            inline else => |levels| comptime ycbcr_matrix(standard, levels),
        },
    };
}

fn ycbcr_matrix(comptime matrix: Matrix, comptime range: Range) Conversion {
    const luma = matrix.luma();
    const green = 1 - luma.red - luma.blue;
    assert(green > 0);
    const y_scale: f64, const y_offset: f64, const c_scale: f64, const c_offset: f64 =
        switch (range) {
            .video => .{ 255.0 / 219.0, -16.0 / 219.0, 255.0 / 224.0, -128.0 / 224.0 },
            .full => .{ 1, 0, 1, -128.0 / 255.0 },
        };
    const red_cr = 2 * (1 - luma.red);
    const blue_cb = 2 * (1 - luma.blue);
    const green_cb = -2 * luma.blue * (1 - luma.blue) / green;
    const green_cr = -2 * luma.red * (1 - luma.red) / green;
    const conversion = Conversion{
        .rows = .{
            row(y_scale, 0, red_cr * c_scale, y_offset + red_cr * c_offset),
            row(y_scale, green_cb * c_scale, green_cr * c_scale, y_offset +
                (green_cb + green_cr) * c_offset),
            row(y_scale, blue_cb * c_scale, 0, y_offset + blue_cb * c_offset),
        },
        .kind = Conversion.kind_ycbcr,
    };
    assert(conversion.rows[0][0] == conversion.rows[1][0]);
    assert(conversion.rows[0][1] == 0);
    return conversion;
}

fn row(y: f64, cb: f64, cr: f64, offset: f64) [4]f32 {
    assert(y > 0);
    assert(std.math.isFinite(offset));
    return .{ @floatCast(y), @floatCast(cb), @floatCast(cr), @floatCast(offset) };
}

fn apply(conversion: *const Conversion, sample: [3]f32) [3]f32 {
    assert(conversion.kind == Conversion.kind_ycbcr);
    var result: [3]f32 = undefined;
    for (&result, conversion.rows) |*channel, matrix_row| {
        channel.* = matrix_row[0] * sample[0] + matrix_row[1] * sample[1] +
            matrix_row[2] * sample[2] + matrix_row[3];
    }
    return result;
}

const tolerance: f32 = 1e-5;

test "video range BT.709 and BT.601 match the published coefficients" {
    const hd = ycbcr(.bt709, .video);
    const sd = ycbcr(.bt601, .video);
    const expected_hd = [_]f32{ 1.164384, 1.792741, -0.213249, -0.532909, 2.112402 };
    const expected_sd = [_]f32{ 1.164384, 1.596027, -0.391762, -0.812968, 2.017232 };
    for ([_]*const Conversion{ &hd, &sd }, [_][]const f32{ &expected_hd, &expected_sd }) |
        conversion,
        expected,
    | {
        const rows = conversion.rows;
        try std.testing.expectApproxEqAbs(expected[0], rows[0][0], tolerance);
        try std.testing.expectApproxEqAbs(expected[1], rows[0][2], tolerance);
        try std.testing.expectApproxEqAbs(expected[2], rows[1][1], tolerance);
        try std.testing.expectApproxEqAbs(expected[3], rows[1][2], tolerance);
        try std.testing.expectApproxEqAbs(expected[4], rows[2][1], tolerance);
        try std.testing.expectEqual(@as(f32, 0), rows[2][2]);
    }
}

test "full range BT.709 uses unscaled luma and the matrix's own chroma weights" {
    const conversion = ycbcr(.bt709, .full);
    try std.testing.expectEqual(@as(f32, 1), conversion.rows[0][0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5748), conversion.rows[0][2], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, -0.187324), conversion.rows[1][1], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, -0.468124), conversion.rows[1][2], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 1.8556), conversion.rows[2][1], tolerance);
}

test "range endpoints decode to black and white, and 709 red decodes to red" {
    const video = ycbcr(.bt709, .video);
    const black = apply(&video, .{ 16.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0 });
    const white = apply(&video, .{ 235.0 / 255.0, 128.0 / 255.0, 128.0 / 255.0 });
    for (black, white) |dark, light| {
        try std.testing.expectApproxEqAbs(@as(f32, 0), dark, tolerance);
        try std.testing.expectApproxEqAbs(@as(f32, 1), light, tolerance);
    }
    const red_sample = [3]f32{
        0.2126,
        (-0.2126 / 1.8556) + 128.0 / 255.0,
        0.5 + 128.0 / 255.0,
    };
    const red = apply(&ycbcr(.bt709, .full), red_sample);
    try std.testing.expectApproxEqAbs(@as(f32, 1), red[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), red[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), red[2], 1e-4);
    const wrong = apply(&ycbcr(.bt601, .full), red_sample);
    try std.testing.expect(@abs(wrong[1]) > 0.05);
}

test "the fallback matrix switches to BT.709 at 720 lines" {
    try std.testing.expectEqual(Matrix.bt601, Matrix.fallback(719));
    try std.testing.expectEqual(Matrix.bt709, Matrix.fallback(720));
    try std.testing.expectEqual(Matrix.bt601, Matrix.fallback(1));
}
