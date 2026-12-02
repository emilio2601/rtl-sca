const std = @import("std");
const C32 = @import("complex.zig").C32;
const FmDemod = @import("fmdemod.zig").FmDemod;
const fir = @import("firdecim.zig");
const rateplan = @import("rateplan.zig");
const RatePlan = rateplan.RatePlan;

pub const Error = fir.BuildError;

/// IQ → real MPX front-end shared by `play`/`rec` (pipeline) and `scan` (detect).
/// Decimate-first 3-stage chain (SPEC §4 rate plan): a gentle complex anti-alias
/// drops the IQ to `fs_demod` (still ≥ Carson bandwidth, lossless), the polar
/// discriminator runs there, then a real FIR decimates to `fs_mpx`. Owns the
/// intermediate buffers sized at init; callers provide only the final output.
pub const Frontend = struct {
    fir0: fir.FirDecim(C32),
    demod1: FmDemod,
    fir1: fir.FirDecim(f32),
    iq_dec: []C32,
    mpx_demod: []f32,
    d1: usize,
    decim_total: usize,
    fs_mpx: f64,

    pub fn init(a: std.mem.Allocator, plan: RatePlan, max_block: usize) Error!Frontend {
        const cutoff1 = plan.fs_mpx * 0.43; // ~110 kHz at 256 ksps
        const mpx_demod = try a.alloc(f32, max_block / plan.d0 + 2);

        // Filter the IQ before nonlinear FM demodulation even when d0 is one.
        // Otherwise out-of-channel energy is already mixed into the audio by
        // the time the MPX filter runs.
        const cutoff0 = @min(rateplan.CARSON_BW / 2.0, plan.fs_demod * 0.45);
        return .{
            .fir0 = try fir.build(C32, a, plan.fs_iq, cutoff0, plan.d0),
            .demod1 = .{},
            .fir1 = try fir.build(f32, a, plan.fs_demod, cutoff1, plan.d1),
            .iq_dec = try a.alloc(C32, max_block / plan.d0 + 2),
            .mpx_demod = mpx_demod,
            .d1 = plan.d1,
            .decim_total = plan.decimTotal(),
            .fs_mpx = plan.fs_mpx,
        };
    }

    /// IQ block → real MPX at fs_mpx. `out` must hold >= outCap(iq.len) samples.
    pub fn process(self: *Frontend, iq: []const C32, out: []f32) usize {
        const nd = self.fir0.process(iq, self.iq_dec);
        const nmpx = self.demod1.process(self.iq_dec[0..nd], self.mpx_demod);
        return self.fir1.process(self.mpx_demod[0..nmpx], out);
    }

    /// Upper bound on MPX samples produced from `in_len` IQ samples.
    pub fn outCap(self: *const Frontend, in_len: usize) usize {
        return in_len / self.decim_total + 2;
    }
};

test "768 kS/s rejects out-of-channel interference before FM demodulation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fs = 768_000.0;
    const n = 24_576;
    const plan = try rateplan.plan(768_000, 48_000, 0, 15_000);
    try std.testing.expectEqual(@as(usize, 1), plan.d0);
    var fe = try Frontend.init(arena.allocator(), plan, n);

    var iq: [n]C32 = undefined;
    for (&iq, 0..) |*v, k| {
        const t = @as(f64, @floatFromInt(k)) / fs;
        // A 1 kHz tone with 15 kHz deviation, plus a stronger off-channel carrier.
        const wanted = 15.0 * @sin(2.0 * std.math.pi * 1000.0 * t);
        const blocker = 2.0 * std.math.pi * 300_000.0 * t;
        v.* = .{
            .re = @floatCast(@cos(wanted) + 2 * @cos(blocker)),
            .im = @floatCast(@sin(wanted) + 2 * @sin(blocker)),
        };
    }
    var mpx: [n / 3 + 2]f32 = undefined;
    const written = fe.process(&iq, &mpx);
    const settled = mpx[256..written];
    const power = @import("testutil.zig").goertzelPower(settled, 1000, plan.fs_mpx);
    const amplitude = 2.0 * @sqrt(power) / @as(f64, @floatFromInt(settled.len));
    try std.testing.expectApproxEqRel(2.0 * std.math.pi * 15_000.0 / fs, amplitude, 0.05);
}
