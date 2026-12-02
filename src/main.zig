const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");
const pipeline = @import("pipeline.zig");
const ring_mod = @import("ring.zig");
const Running = ring_mod.Running;
const source_mod = @import("source.zig");
const sink_mod = @import("sink.zig");
const frontend_mod = @import("frontend.zig");
const rateplan = @import("rateplan.zig");
const detect = @import("detect.zig");
const complex = @import("complex.zig");
const build_options = @import("build_options");

const usage =
    \\rtl-sca: FM SCA subcarrier decoder
    \\
    \\usage:
    \\  rtl-sca <command> <input> [flags]
    \\
    \\commands:
    \\  scan   survey the MPX and report subcarrier slots
    \\  play   demodulate a subcarrier and play it live
    \\  rec    demodulate a subcarrier and write a WAV
    \\
    \\input (positional, required):
    \\  a frequency (89.9M, 89900000)  -> auto-select local USB receiver family
    \\  a file path  (capture.cu8)     -> read recorded IQ
    \\
    \\flags:
    \\  --airspyhf        select Airspy HF+ when both USB receiver families are attached
    \\  --serial HEX      choose an Airspy HF+ by serial number (default: first available)
    \\  --source PATH     explicit file source (overrides the positional)
    \\  --remote HOST[:PORT]  tune <input> over rtl_tcp or 8/16-bit hfp_tcp (default port 1234)
    \\  --sub HZ          subcarrier center: 67k, 92k, ...; 0 = main channel (default 67k)
    \\  --bw HZ           bandwidth to recover: audio for --sub 0, slot for a
    \\                    subcarrier (default 15k for --sub 0, otherwise 8k)
    \\  --mod MODE        demodulator (default fm):
    \\                      fm           narrowband FM; most SCAs and the main channel
    \\                      am-env       envelope AM; carrier present
    \\                      am-coherent  synchronous AM; suppressed-carrier DSB-SC
    \\  --deemph TAU      de-emphasis time constant, e.g. 120us; off=none
    \\                    (default 75us for --sub 0, 150us for SCA; use 50us for EU broadcast FM)
    \\  --rate HZ         IQ sample rate (default 1.024M for RTL-SDR, 768k for Airspy HF+)
    \\  --audio-rate HZ   audio output rate (default 48k; e.g. 16k for small files)
    \\  --deviation HZ    peak FM deviation used to scale --sub 0 (default 75k;
    \\                    use ~5k for narrowband FM such as weather radio)
    \\  --scan-seconds N  scan integration window, seconds (default 4; longer finds fading SCAs)
    \\  --gain DB|auto    tuner gain in dB, or 'auto' (default auto for HF+, 0 for RTL-SDR)
    \\  --device N        zero-based USB index; with both families attached, add --airspyhf for HF+
    \\  --ppm N           crystal frequency correction, ppm (default 0)
    \\  -o FILE           output WAV path (rec); - streams the WAV to stdout
    \\  -v, -vv           diagnostics to stderr:
    \\                      -v   rate plan, plus at-exit health + signal lines for
    \\                           play/rec; per-slot classifier metrics for scan
    \\                      -vv  also log the health + signal lines live (~every 2s)
    \\  -V, --version     print the version and exit
    \\
    \\examples:
    \\  rtl-sca scan 89.9M
    \\  rtl-sca play 89.9M --sub 67k --mod fm --deemph 150us
    \\  rtl-sca rec  89.9M --sub 67k -o gatewave.wav
    \\  rtl-sca play capture.cu8 --sub 86k --mod am-env --deemph off
    \\  rtl-sca play 89.9M --sub 0   # main program audio
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var buf: [2048]u8 = undefined;
    var fw: Io.File.Writer = .init(.stderr(), init.io, &buf);
    const w = &fw.interface;
    defer w.flush() catch {};

    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--version") or std.mem.eql(u8, a, "-V")) {
            var vbuf: [64]u8 = undefined;
            var vfw: Io.File.Writer = .init(.stdout(), init.io, &vbuf);
            try vfw.interface.print("rtl-sca {s}\n", .{build_options.version});
            try vfw.interface.flush();
            return;
        }
    }

    var diag: cli.Diag = .{};
    var opts = cli.parseWithDiag(args, &diag) catch |err| {
        try w.writeAll("rtl-sca: ");
        try cli.reportError(w, err, diag);
        try w.writeAll("\n\n");
        try w.writeAll(usage);
        try w.flush();
        std.process.exit(2);
    };

    if (opts.input == .freq and opts.remote == null and opts.usb == .auto) {
        const family = source_mod.detectUsb(opts.device != null) catch |err| reportRun(w, err, opts);
        if (family == .airspyhf) {
            opts.selectAirspy() catch |err| reportRun(w, err, opts);
        } else opts.usb = family;
    }
    if (opts.usb == .airspyhf) {
        if (!build_options.airspyhf) reportRun(w, error.AirspyDisabled, opts);
        if (opts.device) |index| {
            opts.serial = source_mod.AirspySource.serialAt(init.gpa, index) catch |err| reportRun(w, err, opts);
        }
    }
    var input: InputSource = .{};
    defer if (input.active) |source| source.close(init.io);
    if (opts.remote != null) {
        // Resolve the rate before any command builds its DSP plan. Keep this
        // connection and its buffered IQ for the lifetime of the command.
        input.storage = .{ .rtltcp = undefined };
        input.storage.rtltcp.init(init.io, &opts, &input.reader_buf) catch |err| reportRun(w, err, opts);
        input.active = .{ .rtltcp = &input.storage.rtltcp };
    }
    switch (opts.command) {
        .rec => try runRec(init, w, opts, &input),
        .play => try runPlay(init, w, opts, &input),
        .scan => try runScan(init, w, opts, &input),
    }
}

fn runRec(init: std.process.Init, w: *Io.Writer, opts: cli.Options, input: *InputSource) !void {
    const out_path = opts.out.?; // cli.parse guarantees rec has -o
    const dest = if (std.mem.eql(u8, out_path, "-")) "stdout" else out_path;

    var p: pipeline.Pipeline = undefined;
    p.init(init.gpa, opts) catch |err| reportInit(w, err);
    defer p.deinit();
    try printSummary(w, opts, dest);
    if (opts.verbose > 0) try printRatePlan(w, p.plan, true);
    try w.flush();

    var wsink: sink_mod.WavSink = undefined;
    var wbuf: [1 << 16]u8 = undefined;
    wsink.init(init.io, out_path, &wbuf, p.fs_audio) catch |err| reportRun(w, err, opts);

    installSigint(&input.running); // Ctrl-C finalizes a live recording cleanly
    driveSource(&p, init, w, opts, input, .{ .wav = &wsink }) catch |err| reportRun(w, err, opts);
    try w.print("wrote {s}\n", .{dest});
}

fn runPlay(init: std.process.Init, w: *Io.Writer, opts: cli.Options, input: *InputSource) !void {
    // Live playback: unless the user pinned --audio-rate, target the device's
    // native rate so our resampler owns the conversion, not miniaudio's mixer.
    var o = opts;
    if (o.audio_rate_hz == null) {
        const native = sink_mod.defaultDeviceRate();
        if (native != 0) o.audio_rate_hz = native;
    }

    var p: pipeline.Pipeline = undefined;
    p.init(init.gpa, o) catch |err| reportInit(w, err);
    defer p.deinit();
    try printSummary(w, opts, "speakers");
    if (opts.verbose > 0) try printRatePlan(w, p.plan, true);
    try w.flush();

    const remote = opts.remote != null;
    const capacity = try std.math.ceilPowerOfTwo(usize, @max(1 << 15, if (remote) @as(usize, p.fs_audio) else @as(usize, p.fs_audio / 10)));
    const ring_buf = try init.gpa.alloc(f32, capacity);
    defer init.gpa.free(ring_buf);
    var ring = ring_mod.Ring.init(ring_buf);
    var asink: sink_mod.AudioSink = undefined;
    asink.init(&ring, &input.running, p.fs_audio, remote, if (opts.verbose > 0) init.io else null) catch |err| reportRun(w, err, opts);
    installSigint(&input.running);

    driveSource(&p, init, w, opts, input, .{ .audio = &asink }) catch |err| reportRun(w, err, opts);
}

// Stream readers and USB callbacks retain pointers into this storage.
const InputSource = struct {
    storage: union {
        file: source_mod.FileSource,
        rtltcp: source_mod.RtlTcpSource,
        usb: source_mod.UsbSource,
        airspy: source_mod.AirspySource,
    } = undefined,
    reader_buf: [1 << 16]u8 = undefined,
    active: ?source_mod.Source = null,
    running: Running = .init(true),

    fn open(self: *InputSource, io: Io, gpa: std.mem.Allocator, opts: cli.Options) !source_mod.Source {
        if (self.active) |source| return source;
        self.active = switch (opts.input) {
            .file => |path| blk: {
                self.storage = .{ .file = undefined };
                try self.storage.file.init(io, path, &self.reader_buf);
                break :blk .{ .file = &self.storage.file };
            },
            .freq => |freq| blk: {
                if (opts.usb == .airspyhf) {
                    if (!build_options.airspyhf) unreachable;
                    self.storage = .{ .airspy = undefined };
                    try self.storage.airspy.init(gpa, &self.running, opts.serial, freq, opts.rate_hz);
                    break :blk .{ .airspy = &self.storage.airspy };
                }
                self.storage = .{ .usb = undefined };
                try self.storage.usb.init(gpa, &self.running, opts.device orelse 0, freq, opts.rate_hz, opts.gain, opts.ppm);
                break :blk .{ .usb = &self.storage.usb };
            },
        };
        return self.active.?;
    }
};

fn driveSource(p: *pipeline.Pipeline, init: std.process.Init, w: *Io.Writer, opts: cli.Options, input: *InputSource, sink: sink_mod.Sink) !void {
    const source = try input.open(init.io, init.gpa, opts);
    const dbg: ?pipeline.Pipeline.Debug = if (opts.verbose > 0)
        .{ .w = w, .periodic = opts.verbose >= 2 }
    else
        null;
    try p.run(init.io, source, sink, &input.running, w, dbg);
}

const scan_read_bytes = 1 << 18;

fn runScan(init: std.process.Init, w: *Io.Writer, opts: cli.Options, input: *InputSource) !void {
    const io = init.io;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // The results table is the command's output → stdout (pipeable/redirectable);
    // the rate plan and USB stats are diagnostics and stay on stderr (`w`).
    var obuf: [4096]u8 = undefined;
    var ofw: Io.File.Writer = .init(.stdout(), io, &obuf);
    const out = &ofw.interface;
    defer out.flush() catch {};

    const max_iq = scan_read_bytes / 2;
    const plan = rateplan.plan(opts.rate_hz, opts.audio_rate_hz orelse 48_000, opts.sub_hz, opts.bw_hz) catch |err| reportInit(w, err);
    var fe = frontend_mod.Frontend.init(a, plan, max_iq) catch |err| reportInit(w, err);
    if (opts.verbose > 0) {
        try printRatePlan(w, plan, false);
    }
    // Source + radio params to stderr (the gain sets the SNR scale); the stdout
    // table stays clean for parsing.
    try printSource(w, opts);
    try w.writeAll("\n");
    try w.flush();

    const cap: usize = opts.scan_seconds * @as(usize, @intFromFloat(fe.fs_mpx));
    const mpx = try a.alloc(f32, cap);
    const block = try a.alloc(u8, scan_read_bytes);
    const iq = try a.alloc(complex.C32, max_iq);
    const mpx_tmp = try a.alloc(f32, fe.outCap(max_iq));

    installSigint(&input.running);

    const source = input.open(io, init.gpa, opts) catch |err| reportRun(w, err, opts);

    // Flush the tune-in window on a live source: the first ~1.5 s after (re)tuning
    // is the *previous* station bleeding through the rtl_tcp buffer (it has no
    // flush-on-retune command) plus tuner settling. Discard it so the PSD isn't
    // contaminated — a fresh connection's buffer is well under this.
    if (source.isLive()) {
        const flush_bytes: usize = source.format().bytesPerSample() * @as(usize, @intFromFloat(1.5 * @as(f64, @floatFromInt(opts.rate_hz))));
        var flushed: usize = 0;
        while (input.running.load(.monotonic) and flushed < flush_bytes) {
            const nb = source.read(block) catch |err| reportRun(w, err, opts);
            if (nb == 0) break;
            flushed += nb;
        }
    }

    var filled: usize = 0;
    while (input.running.load(.monotonic) and filled < cap) {
        const nb = source.read(block) catch |err| reportRun(w, err, opts);
        if (nb == 0) break;
        const niq = source.format().unpack(block[0..nb], iq);
        const n256 = fe.process(iq[0..niq], mpx_tmp);
        const take = @min(n256, cap - filled);
        @memcpy(mpx[filled .. filled + take], mpx_tmp[0..take]);
        filled += take;
    }

    if (opts.verbose > 0) if (source.stats()) |s| {
        const drop_pct = if (s.rx_bytes > 0)
            100.0 * @as(f64, @floatFromInt(s.dropped_bytes)) / @as(f64, @floatFromInt(s.rx_bytes))
        else
            0.0;
        try w.print("usb     : {d:.1} MB, drop {d} ({d:.2}%), ring peak {d}%\n", .{
            @as(f64, @floatFromInt(s.rx_bytes)) / 1e6, s.dropped_bytes, drop_pct, 100 * s.ring_high_water / s.ring_capacity,
        });
        try w.flush();
    };

    if (opts.verbose > 0 and source == .rtltcp) {
        try source.rtltcp.printStats(w);
        try w.writeAll("\n");
        try w.flush();
    }

    var res = detect.scan(init.gpa, mpx[0..filled], .{ .fs_mpx = fe.fs_mpx }) catch |err| reportRun(w, err, opts);
    defer res.deinit();
    try printScan(out, res, opts.verbose);
}

fn printScan(w: *Io.Writer, res: detect.ScanResult, verbose: u8) !void {
    if (res.slots.len == 0) {
        try w.writeAll("nothing detected above the noise floor\n");
        return;
    }
    // The table is the complete MPX inventory; stereo is visible as the 19 kHz pilot
    // row (no prose summary needed). Classifier metrics (-v) apply only to the
    // measured subcarriers, not the inferred main-channel/pilot rows.
    try w.writeAll("slot      mod       bw         snr     guess\n");
    for (res.slots) |s| {
        try w.print("{f}\n", .{s});
        if (verbose >= 1 and s.mod != .none and s.mod != .tone) try printSlotMetrics(w, s.metrics);
    }
}

/// `-v`: the metrics behind each verdict — FM keys on `carrier` clearing carr_present,
/// DSB on it going below carr_null (suppressed) with high `sym`. NaN sym ⇒ slot fell out
/// below the SNR gate; NaN carrier ⇒ shoulders off the analyzed band.
fn printSlotMetrics(w: *Io.Writer, m: detect.SlotMetrics) !void {
    const g = detect.ScanConfig{};
    if (std.math.isNan(m.sym)) {
        try w.writeAll("          \u{2514} (not classified — below SNR gate)\n");
        return;
    }
    if (std.math.isNan(m.carrier_db)) {
        try w.print("          \u{2514} carrier n/a (shoulders off-band)  sym {d:.2}\n", .{m.sym});
        return;
    }
    try w.print("          \u{2514} carrier {d:.1} dB (FM > {d:.1}, DSB < {d:.1})  sym {d:.2}\n", .{
        m.carrier_db, g.carr_present_db, g.carr_null_db, m.sym,
    });
}

var g_running: ?*Running = null;

fn onSigint(_: std.posix.SIG) callconv(.c) void {
    if (g_running) |r| r.store(false, .release);
}

fn installSigint(running: *Running) void {
    g_running = running;
    var act = std.posix.Sigaction{
        .handler = .{ .handler = onSigint },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
}

fn reportInit(w: *Io.Writer, err: pipeline.InitError) noreturn {
    w.print("rtl-sca: {s}\n", .{pipelineErrorText(err)}) catch {};
    w.flush() catch {};
    std.process.exit(1);
}

/// Facts-only runtime error report: the operation that failed and the concrete
/// identifier (host:port / file / device). No cause-guessing, no remedies.
fn reportRun(w: *Io.Writer, err: anyerror, opts: cli.Options) noreturn {
    const remote = opts.remote orelse "";
    w.writeAll("rtl-sca: ") catch {};
    (switch (err) {
        error.HfpSampleFormat => w.print("unsupported hfp_tcp sample format at {s} (supported modes are -b 8 and -b 16)", .{remote}),
        error.AudioInit, error.AudioStart => w.writeAll("could not open the audio output device"),
        error.MixedReceivers => w.writeAll("found both RTL-SDR and Airspy HF+. Select --device 0 for RTL-SDR or --airspyhf for HF+"),
        error.NoUsbReceiver => w.writeAll(if (build_options.airspyhf) "no accessible RTL-SDR or Airspy HF+ found on USB" else "no RTL-SDR found on USB (this build has RTL-SDR support only)"),
        error.AirspyEnumeration => w.writeAll("could not enumerate Airspy HF+ USB devices"),
        error.AirspyFlags => w.writeAll(cli.errorText(error.AirspyFlags)),
        error.AirspyDisabled => w.writeAll("Airspy HF+ support requires a build with -Dairspyhf=true"),
        error.AirspyOpen => if (opts.serial) |sn| w.print("could not open Airspy HF+ serial {x} (check USB access and exclusive use)", .{sn}) else w.writeAll("could not open an Airspy HF+ (check USB access and exclusive use)"),
        error.AirspyIndex => w.print("no Airspy HF+ at device index {d} (indices start at 0)", .{opts.device.?}),
        error.AirspyRates => w.writeAll("could not query Airspy HF+ sample rates"),
        error.AirspyRate => w.print("Airspy HF+ cannot use the requested rate of {d} Hz", .{opts.rate_hz}),
        error.AirspyTune => w.print("could not tune Airspy HF+ to {d} Hz", .{opts.input.freq}),
        error.AirspyStart => w.writeAll("could not start Airspy HF+ USB streaming"),
        error.AirspyRead => w.writeAll("Airspy HF+ USB stream stopped"),
        error.UsbThread => w.writeAll("could not start the RTL-SDR reader thread"),
        error.UsbOpen => w.print("could not open RTL-SDR device {d}", .{opts.device orelse 0}),
        error.UsbConfig => w.print("could not configure RTL-SDR device {d} (rate/freq/gain)", .{opts.device orelse 0}),
        error.UsbRead => w.print("RTL-SDR read failed (device {d})", .{opts.device orelse 0}),
        error.ReadFailed => if (opts.remote) |r|
            w.print("lost the rtl_tcp stream from {s}", .{r})
        else
            w.print("read error: {s}", .{inputPath(opts)}),
        error.ConnectionRefused => w.print("connection refused: {s}", .{remote}),
        error.ConnectionResetByPeer => w.print("connection reset: {s}", .{remote}),
        error.ConnectionTimedOut => w.print("connection timed out: {s}", .{remote}),
        error.NetworkUnreachable => w.print("network unreachable: {s}", .{remote}),
        error.UnknownHostName => w.print("could not resolve host: {s}", .{remote}),
        error.InvalidAddress, error.InvalidPort, error.InvalidHostName => w.print("invalid --remote address: {s}", .{remote}),
        error.FileNotFound => w.print("input file not found: {s}", .{inputPath(opts)}),
        error.AccessDenied => w.print("permission denied: {s}", .{inputPath(opts)}),
        error.WriteFailed => w.print("write failed: {s}", .{opts.out orelse "output"}),
        else => w.writeAll(@errorName(err)),
    }) catch {};
    w.writeAll("\n") catch {};
    w.flush() catch {};
    std.process.exit(1);
}

/// The input file path for error context, or a placeholder for a radio source.
fn inputPath(opts: cli.Options) []const u8 {
    return switch (opts.input) {
        .file => |p| p,
        .freq => "input",
    };
}

fn pipelineErrorText(err: pipeline.InitError) []const u8 {
    return switch (err) {
        error.NyquistTrap => "sample rate too low to extract the subcarrier safely",
        error.SubcarrierAboveNyquist => "subcarrier + bandwidth falls outside the usable MPX band",
        error.FilterTooSharp => "requested bandwidth needs an impractically sharp filter",
        error.BadBandwidth => "invalid --bw for this rate",
        error.OutOfMemory => "out of memory",
    };
}

/// Dump the derived rate chain (under -v). `audio_stages` is false for `scan`,
/// which only runs the IQ→MPX front-end and never reaches the channel/output.
fn printRatePlan(w: *Io.Writer, p: rateplan.RatePlan, audio_stages: bool) !void {
    try w.print("plan    : IQ {d:.0} → demod {d:.0} (÷{d}) → MPX {d:.0} (÷{d})", .{ p.fs_iq, p.fs_demod, p.d0, p.fs_mpx, p.d1 });
    if (audio_stages) {
        try w.print(" → chan {d:.0} (÷{d}) → out {d} (×{d}/{d})", .{ p.fs_chan, p.d2, p.fs_audio, p.resamp.l, p.resamp.m });
    }
    try w.writeAll(" Hz\n");
}

fn modName(m: cli.Mod) []const u8 {
    return switch (m) {
        .fm => "fm",
        .am_env => "am-env",
        .am_coherent => "am-coherent",
    };
}

/// Shared startup prefix: `rtl-sca: <source>` plus the live-radio params (gain, rate,
/// ppm when set). Frequency prints in shortest form (89.9, not 89.900). No newline.
fn printSource(w: *Io.Writer, opts: cli.Options) !void {
    try w.writeAll("rtl-sca: ");
    if (opts.remote) |hp| {
        try w.print("{d} MHz · remote {s}", .{ freqMhz(opts), hp });
        if (opts.hfp_bits) |bits| try w.print(" (hfp_tcp, {d}-bit IQ)", .{bits});
        try printRadioParams(w, opts);
    } else switch (opts.input) {
        .file => |path| try w.writeAll(path),
        .freq => {
            if (opts.usb == .airspyhf) {
                try w.print("{d} MHz · Airspy HF+", .{freqMhz(opts)});
                if (opts.serial) |sn| try w.print(" {x}", .{sn});
            } else try w.print("{d} MHz · dongle {d}", .{ freqMhz(opts), opts.device orelse 0 });
            try printRadioParams(w, opts);
        },
    }
}

/// One-line startup summary for `play`/`rec`, printed to stderr regardless of `-v`.
/// For a subcarrier, recovered audio bandwidth is half of `--bw` (the slot width).
fn printSummary(w: *Io.Writer, opts: cli.Options, dest: []const u8) !void {
    try printSource(w, opts);

    if (opts.sub_hz == 0)
        try w.print(" · main channel · {d:.0} kHz dev", .{khz(opts.deviation_hz)})
    else
        try w.print(" · sub {d:.0} kHz", .{khz(opts.sub_hz)});

    try w.print(" · {s}", .{modName(opts.mod)});

    if (opts.sub_hz == 0)
        try w.print(" · {d:.0} kHz audio", .{khz(opts.bw_hz)})
    else
        try w.print(" · slot {d:.0} kHz (audio ≤{d:.1} kHz)", .{ khz(opts.bw_hz), rateplan.channelCutoff(opts.sub_hz, opts.bw_hz) / 1000.0 });

    if (opts.deemph_us == 0)
        try w.writeAll(" · no deemph")
    else
        try w.print(" · {d:.0}µs deemph", .{opts.deemph_us});

    try w.print(" → {s}\n", .{dest});
}

/// The radio knobs we feed a live source: gain (auto vs manual) and sample rate
/// always; ppm only when non-zero. The device index is already shown by the caller.
fn printRadioParams(w: *Io.Writer, opts: cli.Options) !void {
    if (opts.gain) |g| try w.print(" · gain {d:.1} dB", .{g}) else try w.writeAll(" · gain auto");
    try w.print(" · {d:.3} Msps", .{@as(f64, @floatFromInt(opts.rate_hz)) / 1e6});
    if (opts.ppm != 0) try w.print(" · ppm {d}", .{opts.ppm});
}

fn freqMhz(opts: cli.Options) f64 {
    return switch (opts.input) {
        .freq => |f| @as(f64, @floatFromInt(f)) / 1e6,
        .file => 0,
    };
}

fn khz(hz: u32) f64 {
    return @as(f64, @floatFromInt(hz)) / 1000.0;
}

test {
    _ = cli;
    _ = @import("complex.zig");
    _ = @import("fmdemod.zig");
    _ = @import("firdecim.zig");
    _ = @import("nco.zig");
    _ = @import("deemph.zig");
    _ = @import("sink.zig");
    _ = @import("source.zig");
    _ = @import("subcarrier.zig");
    _ = @import("pipeline.zig");
    _ = @import("ring.zig");
    _ = @import("fft.zig");
    _ = @import("frontend.zig");
    _ = @import("detect.zig");
    _ = @import("demod_am.zig");
    _ = @import("rateplan.zig");
    _ = @import("resampler.zig");
}
