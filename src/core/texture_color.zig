//! Color conversion for texture slots: the 3x4 matrix a renderer applies to a sampled
//! (Y, Cb, Cr, 1) to get R'G'B', or the identity for frames that are already RGB.
//!
//! Every renderer sends the same matrix, so the color math is written and tested once
//! here. The shader only multiplies. For 10-bit P010, a format would pass its own range
//! scale to `ycbcr`, since P010's normalized code values are MSB-aligned like 8-bit ones.
//! HDR also needs a `Transfer` other than `.sdr` and an extended-range drawable. Neither
//! exists yet.

const std = @import("std");
const assert = std.debug.assert;

/// The YCbCr matrix a frame was encoded with (ITU-R BT.601 or BT.709).
pub const Matrix = enum(u8) {
    bt601,
    bt709,

    /// The matrix to assume when a frame does not say: HD (at least 720 lines) is 709.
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

/// Video range codes 8-bit luma 16..235 and chroma 16..240; full range uses 0..255.
pub const Range = enum(u8) { video, full };

/// The transfer function. Only SDR exists; HDR (PQ, HLG) would add a variant here.
pub const Transfer = enum(u8) { sdr };

/// One frame's conversion, laid out for a fragment shader's constant buffer.
pub const Conversion = extern struct {
    /// R, G, and B each as dot(row, (Y, Cb, Cr, 1)), on normalized samples.
    rows: [3][4]f32,
    /// `kind_rgb` samples the first plane as RGB; `kind_ycbcr` applies `rows`.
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

/// Builds the matrix that decodes 8-bit `range` YCbCr encoded with `matrix`. The math is
/// carried in f64 and rounded once to f32.
pub fn ycbcr(matrix: Matrix, range: Range, transfer: Transfer) Conversion {
    assert(transfer == .sdr);
    const luma = matrix.luma();
    const green = 1 - luma.red - luma.blue;
    assert(green > 0);
    // Normalized code value v maps to Y' = v * y_scale + y_offset and to a chroma
    // difference of v * c_scale + c_offset, centered on 128.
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

/// Applies `conversion` to one normalized (Y, Cb, Cr) sample, as the shader does.
pub fn apply(conversion: *const Conversion, sample: [3]f32) [3]f32 {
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
    // The coefficients are the familiar decode constants: 1.164384 = 255/219 for luma,
    // then, for 709, Cr->R 1.792741, Cb->G -0.213249, Cr->G -0.532909, Cb->B 2.112402,
    // and, for 601, 1.596027, -0.391762, -0.812968, 2.017232.
    const hd = ycbcr(.bt709, .video, .sdr);
    const sd = ycbcr(.bt601, .video, .sdr);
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
    const conversion = ycbcr(.bt709, .full, .sdr);
    try std.testing.expectEqual(@as(f32, 1), conversion.rows[0][0]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5748), conversion.rows[0][2], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, -0.187324), conversion.rows[1][1], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, -0.468124), conversion.rows[1][2], tolerance);
    try std.testing.expectApproxEqAbs(@as(f32, 1.8556), conversion.rows[2][1], tolerance);
}

test "range endpoints decode to black and white, and 709 red decodes to red" {
    // Methodology: decode code values whose RGB is known from the standards' definitions.
    // Video-range black is (16, 128, 128) and white is (235, 128, 128); 8-bit full-range
    // BT.709 pure red is Y = 0.2126, Cb = -0.2126 / 1.8556, Cr = 0.5, encoded at x255
    // around 128. Using 601 for the red sample must not give red: it pins the matrix.
    const video = ycbcr(.bt709, .video, .sdr);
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
    const red = apply(&ycbcr(.bt709, .full, .sdr), red_sample);
    try std.testing.expectApproxEqAbs(@as(f32, 1), red[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), red[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), red[2], 1e-4);
    const wrong = apply(&ycbcr(.bt601, .full, .sdr), red_sample);
    try std.testing.expect(@abs(wrong[1]) > 0.05);
}

test "the fallback matrix switches to BT.709 at 720 lines" {
    try std.testing.expectEqual(Matrix.bt601, Matrix.fallback(719));
    try std.testing.expectEqual(Matrix.bt709, Matrix.fallback(720));
    try std.testing.expectEqual(Matrix.bt601, Matrix.fallback(1));
}
