const std = @import("std");
const cli = @import("cli.zig");
const complex = @import("complex.zig");
const C32 = complex.C32;
const fir = @import("firdecim.zig");
const Deemph = @import("deemph.zig").Deemph;
const Subcarrier = @import("subcarrier.zig").Subcarrier;
const rateplan = @import("rateplan.zig");
const Resampler = @import("resampler.zig").Resampler;
const frontend_mod = @import("frontend.zig");
const Frontend = frontend_mod.Frontend;
const source_mod = @import("source.zig");
const Source = source_mod.Source;
const sink_mod = @import("sink.zig");
const Sink = sink_mod.Sink;
const Running = @import("ring.zig").Running;

const READ_BYTES: usize = 1 << 18; // 256 KiB; sizes the one-shot DSP buffers
// Live read granularity: the DSP emits audio one chunk at a time, so a smaller
// chunk means smaller audio bursts and a lower output-latency floor. 64 KiB is
// ~32 ms at 1.024 Msps. Bounded by READ_BYTES (the buffer capacity).
const CHUNK_BYTES: usize = 1 << 16;

// The first ~180 ms after a live (re)tune is front-end overload while the tuner
// PLL and gain settle — the discriminator outputs ±π garbage (measured: input
// clip 60%→0 over ~180 ms). Drop the output for a margin past that, rather than
// record/play the settling garbage; the filters still run, so they stay warm. No
// added latency, and live sources only (a file has no tuner transient). The
// input-clip metric still surfaces the overload, and a *later* overload — a real
// gain problem — is left audible.
const STARTUP_SKIP_S: f64 = 0.3;

pub const InitError = error{SubcarrierAboveNyquist} || frontend_mod.Error || rateplan.Error;

/// Signal-quality counters for the `-v`/`-vv` readout — input/output peak level
/// and clip counts. Accumulated only when a Debug sink is attached, so the
/// default hot path is untouched.
const Metrics = struct {
    in_peak: f32 = 0, // peak |I|,|Q|, normalized to [0,1] (1.0 = ADC rail)
    in_clip: u64 = 0, // IQ samples at/over ~0.98 of full scale
    in_n: u64 = 0,
    out_peak: f32 = 0, // peak |audio|
    out_clip: u64 = 0, // audio samples that hit ±1.0 (would clamp in the WAV)
    out_n: u64 = 0,
};

/// The full offline `rec` chain. Owns an arena holding every DSP buffer, sized
/// once at init; the per-sample path never allocates.
pub const Pipeline = struct {
    arena: std.heap.ArenaAllocator,

    frontend: Frontend,
    sub: Subcarrier,
    deemph: Deemph,
    resampler: Resampler,
    plan: rateplan.RatePlan,
    audio_gain: f32,
    fs_audio: u32,
    metrics: Metrics = .{},

    // buffers
    block: []u8,
    iq: []C32,
    mpx: []f32,
    chan: []f32, // subcarrier output at fs_chan, pre-resample
    audio: []f32,

    pub fn init(self: *Pipeline, base: std.mem.Allocator, opts: cli.Options) InitError!void {
        self.arena = std.heap.ArenaAllocator.init(base);
        errdefer self.arena.deinit(); // a later guard may reject after we allocate
        const a = self.arena.allocator();
        const max_iq = READ_BYTES / 2;

        // One planner owns the whole rate chain (SPEC §4 rate plan).
        // null reaches here only for `rec` (play resolves the device rate first);
        // file output defaults to 48 kHz.
        const fs_audio_target = opts.audio_rate_hz orelse 48_000;
        const plan = try rateplan.plan(opts.rate_hz, fs_audio_target, opts.sub_hz, opts.bw_hz);
        self.frontend = try Frontend.init(a, plan, max_iq);
        const fs_mpx = plan.fs_mpx;

        // Upper edge of the isolated channel: sub + the (unique-bandwidth) cutoff.
        const slot_edge = @as(f64, @floatFromInt(opts.sub_hz)) + rateplan.channelCutoff(opts.sub_hz, opts.bw_hz);
        if (slot_edge >= fs_mpx * 0.43) return error.SubcarrierAboveNyquist;

        // ── stages ──
        const max_mpx = self.frontend.outCap(max_iq);
        const max_chan = max_mpx / plan.d2 + 2;
        self.sub = try Subcarrier.init(a, opts.sub_hz, opts.bw_hz, fs_mpx, plan.d2, max_mpx, opts.mod);
        // De-emphasis runs at fs_chan; the resampler then converts to fs_audio,
        // preserving the analog corner (SPEC §5).
        self.deemph = Deemph.init(opts.deemph_us, plan.fs_chan);
        const cutoff_rs = 0.45 * @min(plan.fs_chan, @as(f64, @floatFromInt(plan.fs_audio)));
        self.resampler = try Resampler.build(a, plan.fs_chan, plan.resamp.l, plan.resamp.m, cutoff_rs);
        // The discriminator emits radians/sample, so main-channel gain is
        // fs_demod/(2π·Δf). Subcarriers are demodulated later at fs_chan and retain
        // their established 0.5 gain. The output sink clamps rare over-deviation.
        self.audio_gain = if (opts.sub_hz == 0)
            @floatCast(plan.fs_demod / (2.0 * std.math.pi * @as(f64, @floatFromInt(opts.deviation_hz))))
        else
            0.5;
        self.plan = plan;
        self.fs_audio = plan.fs_audio;

        // ── buffers ──
        self.block = try a.alloc(u8, READ_BYTES);
        self.iq = try a.alloc(C32, max_iq);
        self.mpx = try a.alloc(f32, max_mpx);
        self.chan = try a.alloc(f32, max_chan);
        self.audio = try a.alloc(f32, max_chan * plan.resamp.l / plan.resamp.m + 2);
    }

    pub fn deinit(self: *Pipeline) void {
        self.arena.deinit();
    }

    /// Run one IQ block through demod→decimate→subcarrier→de-emph. The audio
    /// lands in self.audio[0..return]; gain is NOT applied (callers that play it
    /// out apply gain, tests read it raw).
    fn processIq(self: *Pipeline, iq: []const C32) usize {
        const n_mpx = self.frontend.process(iq, self.mpx);
        const n_chan = self.sub.process(self.mpx[0..n_mpx], self.chan);
        self.deemph.process(self.chan[0..n_chan]);
        return self.resampler.process(self.chan[0..n_chan], self.audio);
    }

    /// Front-end level: peak |I|,|Q| and how often the ADC railed (clipping ⇒ gain
    /// too high; a very low peak ⇒ too low). Only called under `-v`/`-vv`.
    fn accInput(self: *Pipeline, iq: []const C32) void {
        const m = &self.metrics;
        for (iq) |c| {
            const a = @max(@abs(c.re), @abs(c.im));
            if (a > m.in_peak) m.in_peak = a;
            if (a >= 0.98) m.in_clip += 1;
        }
        m.in_n += iq.len;
    }

    /// Output level: peak |audio| and how many samples would clamp at ±1.0. Only
    /// called under `-v`/`-vv`.
    fn accOutput(self: *Pipeline, audio: []const f32) void {
        const m = &self.metrics;
        for (audio) |s| {
            const a = @abs(s);
            if (a > m.out_peak) m.out_peak = a;
            if (a >= 1.0) m.out_clip += 1;
        }
        m.out_n += audio.len;
    }

    /// Optional runtime diagnostics for `run` (driven by `-v`/`-vv`). Logged to
    /// `w` (stderr); `periodic` adds an in-flight line roughly every 2 s of stream.
    pub const Debug = struct {
        w: *std.Io.Writer,
        periodic: bool,
    };

    /// Pump `source` through the DSP into `sink` until the source ends (file EOF)
    /// or `running` is cleared (SIGINT for live sources), then finalize the sink.
    pub fn run(self: *Pipeline, io: std.Io, source: Source, sink: Sink, running: *Running, w: *std.Io.Writer, dbg: ?Debug) !void {
        const fmt = source.format();
        self.metrics = .{};
        var busy_ns: u64 = 0; // wall time spent in the DSP (vs. blocked on I/O)
        var in_samples: u64 = 0;
        const report_every: u64 = @intFromFloat(2.0 * self.plan.fs_iq);
        var report_at = report_every;
        const skip_until: u64 = if (source.isLive()) @intFromFloat(STARTUP_SKIP_S * self.plan.fs_iq) else 0;

        const timing = if (sink == .audio) if (sink.audio.gap_timing) |*t| t else null else null;
        const us_per_byte = 1e6 / (self.plan.fs_iq * @as(f64, @floatFromInt(fmt.bytesPerSample())));
        const block_us: u64 = @intFromFloat(CHUNK_BYTES * us_per_byte);

        while (running.load(.monotonic)) {
            if (timing) |t| t.begin(.input, block_us);
            const nb = source.read(self.block[0..CHUNK_BYTES]) catch |err| {
                // A live feed dropping after data has flowed is a clean end of
                // stream — finalize what we have. Startup failures (in_samples==0)
                // and file read errors still propagate as real errors.
                if (source.isLive() and in_samples > 0) {
                    try w.print("rtl-sca: input stream ended after {d:.0}s\n", .{@as(f64, @floatFromInt(in_samples)) / self.plan.fs_iq});
                    break;
                }
                return err;
            };
            if (nb == 0) break; // EOF (file source)
            if (timing) |t| t.begin(.processing, @intFromFloat(@as(f64, @floatFromInt(nb)) * us_per_byte));
            const niq = fmt.unpack(self.block[0..nb], self.iq);
            if (dbg != null) self.accInput(self.iq[0..niq]); // before t0: not counted as DSP time
            const t0 = std.Io.Clock.awake.now(io);
            const na = self.processIq(self.iq[0..niq]);
            for (self.audio[0..na]) |*s| s.* *= self.audio_gain;
            busy_ns += @intCast(t0.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
            // Drop the live tune-in transient: don't record/play the settling
            // garbage. The filters above still ran, so they stay warm.
            if (in_samples >= skip_until and dbg != null) self.accOutput(self.audio[0..na]);
            if (timing) |t| t.clear();
            if (in_samples >= skip_until) {
                try sink.writeAudio(self.audio[0..na]);
            }

            in_samples += niq;
            if (dbg) |d| if (d.periodic and in_samples >= report_at) {
                try self.logStats(d.w, source, sink, in_samples, busy_ns, false);
                report_at += report_every;
                // Window the signal metrics per -vv interval so each line reflects
                // "now" — peak and clip% otherwise freeze/asymptote at a startup
                // transient. Plumbing (stream time, drops, underruns) stays cumulative.
                self.metrics = .{};
            };
        }
        if (timing) |t| t.clear();
        try sink.finish(io);
        if (dbg) |d| try self.logStats(d.w, source, sink, in_samples, busy_ns, true);
    }

    /// One-line health snapshot: how much faster than real time the DSP ran, plus
    /// the cross-thread loss counters (USB ring drops, audio underruns) that a
    /// "looks fine but sounds choppy" bug otherwise hides.
    fn logStats(self: *Pipeline, w: *std.Io.Writer, source: Source, sink: Sink, in_samples: u64, busy_ns: u64, final: bool) !void {
        const stream_s = @as(f64, @floatFromInt(in_samples)) / self.plan.fs_iq;
        const busy_s = @as(f64, @floatFromInt(busy_ns)) / 1e9;
        const rt = if (busy_s > 0) stream_s / busy_s else 0;
        try w.print("stats   : stream {d:.1}s | dsp {d:.1}x realtime", .{ stream_s, rt });
        const iq_ms = source.queuedIqMs(self.plan.fs_iq);
        if (iq_ms) |ms| {
            try w.print(" | queues: IQ {d:.0} ms", .{ms});
        }
        const underruns = if (sink == .audio) sink.audio.underruns.load(.acquire) else 0;
        if (sink == .audio) {
            const ms = 1000 * @as(f64, @floatFromInt(sink.audio.ring.used())) / @as(f64, @floatFromInt(self.fs_audio));
            const separator = if (iq_ms != null) ", " else " | queues: ";
            try w.print("{s}audio {d:.0} ms | underruns {d}", .{ separator, ms, underruns });
        }
        if (final) if (source.stats()) |s| {
            const drop_pct = if (s.rx_bytes > 0)
                100.0 * @as(f64, @floatFromInt(s.dropped_bytes)) / @as(f64, @floatFromInt(s.rx_bytes))
            else
                0.0;
            const hw_pct = 100 * s.ring_high_water / s.ring_capacity;
            try w.print(" | usb {d:.1} MB, drop {d} ({d:.2}%), ring peak {d}%", .{
                @as(f64, @floatFromInt(s.rx_bytes)) / 1e6, s.dropped_bytes, drop_pct, hw_pct,
            });
        };
        if (final and source == .rtltcp) {
            try w.writeAll(" | ");
            try source.rtltcp.printStats(w);
        }
        if (final and sink == .audio and sink.audio.remote) {
            const skipped_ms = 1000 * @as(f64, @floatFromInt(sink.audio.skipped_frames)) / @as(f64, @floatFromInt(self.fs_audio));
            try w.print(" | catch-up skips {d} ({d:.0} ms)", .{ sink.audio.skips, skipped_ms });
        }
        try w.writeAll("\n");

        if (sink == .audio) if (sink.audio.gap_timing) |*timing| {
            try timing.report(w, sink.audio.remote, final, underruns);
        };

        // signal-quality line: front-end level/clip, Costas lock (am-coherent),
        // and output level/clip — the "is the signal good" view (vs. plumbing above).
        const m = self.metrics;
        if (m.in_n > 0) {
            try w.print("signal  : in {d:.1} dBFS, clip {d:.2}%", .{ dbfs(m.in_peak), clipPct(m.in_clip, m.in_n) });
            if (self.sub.demodStats()) |ds| {
                const df = @as(f64, ds.freq) * self.plan.fs_chan / (2.0 * std.math.pi);
                try w.print(" | lock {d:.2}, Δf {d:.0} Hz", .{ ds.lock, df });
            }
            if (m.out_n > 0) try w.print(" | out {d:.1} dBFS, clip {d:.2}%", .{ dbfs(m.out_peak), clipPct(m.out_clip, m.out_n) });
            try w.writeAll("\n");
        }
        try w.flush();
    }
};

fn dbfs(peak: f32) f64 {
    return 20.0 * std.math.log10(@as(f64, peak) + 1e-9);
}

fn clipPct(clip: u64, n: u64) f64 {
    return 100.0 * @as(f64, @floatFromInt(clip)) / @as(f64, @floatFromInt(n));
}

// ── tests ──
const testing = std.testing;
const tu = @import("testutil.zig");

fn testOpts(sub_hz: u32, bw_hz: u32) cli.Options {
    return .{ .command = .rec, .input = .{ .file = "x.cu8" }, .sub_hz = sub_hz, .bw_hz = bw_hz, .deemph_us = 0, .rate_hz = 1_024_000, .audio_rate_hz = 16_000 };
}

test "non-divisible rate now resamples instead of being rejected" {
    var p: Pipeline = undefined;
    var o = testOpts(67000, 8000);
    o.rate_hz = 1_000_000; // 250k → 16k is 128/125, handled by the resampler
    try p.init(testing.allocator, o);
    defer p.deinit();
    try testing.expectEqual(@as(u32, 16_000), p.fs_audio);
}

test "main-channel gain follows deviation while subcarrier gain stays fixed" {
    var broadcast: Pipeline = undefined;
    try broadcast.init(testing.allocator, testOpts(0, 15000));
    const broadcast_gain = broadcast.audio_gain;
    broadcast.deinit();

    var narrow_opts = testOpts(0, 15000);
    narrow_opts.deviation_hz = 5_000;
    var narrow: Pipeline = undefined;
    try narrow.init(testing.allocator, narrow_opts);
    const narrow_gain = narrow.audio_gain;
    narrow.deinit();
    try testing.expectApproxEqRel(broadcast_gain * 15.0, narrow_gain, 1e-6);

    var sca_opts = testOpts(67000, 8000);
    sca_opts.deviation_hz = 5_000;
    var sca: Pipeline = undefined;
    try sca.init(testing.allocator, sca_opts);
    const sca_gain = sca.audio_gain;
    sca.deinit();
    try testing.expectEqual(@as(f32, 0.5), sca_gain);
}

test "integration: full chain recovers a 1 kHz tone through a 67 kHz SCA" {
    var p: Pipeline = undefined;
    try p.init(testing.allocator, testOpts(67000, 8000));
    defer p.deinit();

    // synthetic IQ: an FM carrier modulated by an MPX = 19k pilot + a 67k
    // subcarrier that is itself FM-modulated by a 1 kHz tone.
    const n = READ_BYTES / 2;
    const iq = try testing.allocator.alloc(C32, n);
    defer testing.allocator.free(iq);
    const fs = 1_024_000.0;
    var ph: f64 = 0;
    for (iq, 0..) |*c, k| {
        const t = @as(f64, @floatFromInt(k)) / fs;
        const pilot = 0.1 * @cos(2.0 * std.math.pi * 19000.0 * t);
        const sca = 0.3 * @cos(2.0 * std.math.pi * 67000.0 * t + 3.0 * @sin(2.0 * std.math.pi * 1000.0 * t));
        const mpx = pilot + sca;
        ph += 2.0 * std.math.pi * (75000.0 * mpx) / fs; // ~FM, ≤30k dev
        c.* = .{ .re = @floatCast(@cos(ph)), .im = @floatCast(@sin(ph)) };
    }

    const na = p.processIq(iq);
    const dom = tu.toneDominance(p.audio[256..na], 1000, 2500, 16000);
    try testing.expect(dom > 30);
}

test "integration: 48 kHz output recovers the SCA tone through the resampler" {
    var p: Pipeline = undefined;
    var o = testOpts(67000, 8000);
    o.audio_rate_hz = 48_000; // 256k→fs_chan→48k via a 15/16 resampler
    try p.init(testing.allocator, o);
    defer p.deinit();
    try testing.expectEqual(@as(u32, 48_000), p.fs_audio);

    const n = READ_BYTES / 2;
    const iq = try testing.allocator.alloc(C32, n);
    defer testing.allocator.free(iq);
    const fs = 1_024_000.0;
    var ph: f64 = 0;
    for (iq, 0..) |*c, k| {
        const t = @as(f64, @floatFromInt(k)) / fs;
        const pilot = 0.1 * @cos(2.0 * std.math.pi * 19000.0 * t);
        const sca = 0.3 * @cos(2.0 * std.math.pi * 67000.0 * t + 3.0 * @sin(2.0 * std.math.pi * 1000.0 * t));
        ph += 2.0 * std.math.pi * (75000.0 * (pilot + sca)) / fs;
        c.* = .{ .re = @floatCast(@cos(ph)), .im = @floatCast(@sin(ph)) };
    }

    const na = p.processIq(iq);
    const dom = tu.toneDominance(p.audio[768..na], 1000, 2500, 48000);
    try testing.expect(dom > 30);
}

test "integration: main channel recovers a baseband tone" {
    var p: Pipeline = undefined;
    try p.init(testing.allocator, testOpts(0, 15000));
    defer p.deinit();

    const n = READ_BYTES / 2;
    const iq = try testing.allocator.alloc(C32, n);
    defer testing.allocator.free(iq);
    const fs = 1_024_000.0;
    var ph: f64 = 0;
    for (iq, 0..) |*c, k| {
        const t = @as(f64, @floatFromInt(k)) / fs;
        const mpx = 0.5 * @cos(2.0 * std.math.pi * 1000.0 * t); // mono tone in 0–15k
        ph += 2.0 * std.math.pi * (75000.0 * mpx) / fs;
        c.* = .{ .re = @floatCast(@cos(ph)), .im = @floatCast(@sin(ph)) };
    }

    const na = p.processIq(iq);
    const dom = tu.toneDominance(p.audio[256..na], 1000, 2500, 16000);
    try testing.expect(dom > 30);
}
