const std = @import("std");
const audio = @import("audio");
const GapTiming = @import("gap_timing.zig").GapTiming;
const Ring = @import("ring.zig").Ring;
const Running = @import("ring.zig").Running;

extern fn usleep(usecs: c_uint) c_int; // libc; backpressure pacing for the producer

/// Writes a canonical 16-bit PCM mono WAV. For a real file the 44-byte header is
/// written with placeholder sizes that `finish` seeks back and patches. The path
/// `-` writes to stdout: a pipe isn't seekable, so the sizes are advertised as
/// unknown (0xFFFFFFFF) up front and never patched — players read to EOF.
/// Constructed in place (the File.Writer must keep a stable address).
pub const WavSink = struct {
    file: std.Io.File,
    fw: std.Io.File.Writer,
    sample_rate: u32,
    frames: u32 = 0,
    streaming: bool = false, // non-seekable output (stdout): can't back-patch sizes

    pub fn init(self: *WavSink, io: std.Io, path: []const u8, wbuf: []u8, sample_rate: u32) !void {
        const to_stdout = std.mem.eql(u8, path, "-");
        self.* = .{
            .file = if (to_stdout) std.Io.File.stdout() else try std.Io.Dir.cwd().createFile(io, path, .{}),
            .fw = undefined,
            .sample_rate = sample_rate,
            .frames = 0,
            .streaming = to_stdout,
        };
        self.fw = self.file.writer(io, wbuf);
        try self.writeHeader();
    }

    fn writeHeader(self: *WavSink) !void {
        const w = &self.fw.interface;
        // Real file: 0 now, patched in finish(). Stdout: 0xFFFFFFFF (unknown length).
        const data_bytes: u32 = if (self.streaming) 0xFFFF_FFFF else 0;
        const riff_bytes: u32 = if (self.streaming) 0xFFFF_FFFF else 36;
        try w.writeAll("RIFF");
        try w.writeInt(u32, riff_bytes, .little);
        try w.writeAll("WAVE");
        try w.writeAll("fmt ");
        try w.writeInt(u32, 16, .little); // PCM fmt chunk size
        try w.writeInt(u16, 1, .little); // PCM
        try w.writeInt(u16, 1, .little); // mono
        try w.writeInt(u32, self.sample_rate, .little);
        try w.writeInt(u32, self.sample_rate * 2, .little); // byte rate = fs * ch * 2
        try w.writeInt(u16, 2, .little); // block align = ch * 2
        try w.writeInt(u16, 16, .little); // bits per sample
        try w.writeAll("data");
        try w.writeInt(u32, data_bytes, .little);
    }

    pub fn writeAudio(self: *WavSink, samples: []const f32) !void {
        const w = &self.fw.interface;
        for (samples) |s| {
            const v: i16 = @round(std.math.clamp(s, -1.0, 1.0) * 32767.0);
            try w.writeInt(i16, v, .little);
        }
        self.frames += @intCast(samples.len);
    }

    pub fn finish(self: *WavSink, io: std.Io) !void {
        if (!self.streaming) {
            const data_bytes = self.frames * 2;
            try self.fw.seekTo(4);
            try self.fw.interface.writeInt(u32, 36 + data_bytes, .little);
            try self.fw.seekTo(40);
            try self.fw.interface.writeInt(u32, data_bytes, .little);
        }
        try self.fw.interface.flush();
        if (!self.streaming) self.file.close(io); // leave stdout open for the shell
    }
};

/// Plays mono f32 audio live through the default device (miniaudio, via the C
/// shim). The DSP thread calls `writeAudio` (producer); miniaudio's audio thread
/// pulls from the ring in `pullCb` (consumer). The ring is caller-owned and must
/// outlive the device.
pub const AudioSink = struct {
    handle: *audio.sca_audio,
    ring: *Ring,
    running: *const Running,
    underruns: std.atomic.Value(u64) = .init(0),
    draining: std.atomic.Value(bool) = .init(false),
    sample_rate: u32,
    remote: bool,
    gap_timing: ?GapTiming = null,
    // The following state belongs to the audio callback. Skip totals are
    // read only after the device has stopped.
    target_ms: u32,
    buffering: bool = true,
    stable_frames: u64 = 0,
    skips: u64 = 0,
    skipped_frames: u64 = 0,

    pub fn init(self: *AudioSink, ring: *Ring, running: *const Running, sample_rate: u32, remote: bool, diagnostic_io: ?std.Io) !void {
        const h = audio.sca_audio_create() orelse return error.AudioInit;
        self.* = .{
            .handle = h,
            .ring = ring,
            .running = running,
            .sample_rate = sample_rate,
            .remote = remote,
            .gap_timing = if (diagnostic_io) |io| .{ .io = io } else null,
            .target_ms = if (remote) 80 else 50,
        };
        if (audio.sca_audio_start(h, sample_rate, pullCb, @ptrCast(self)) != 0) {
            audio.sca_audio_destroy(h);
            return error.AudioStart;
        }
    }

    pub fn writeAudio(self: *AudioSink, samples: []const f32) !void {
        var i: usize = 0;
        while (i < samples.len) {
            i += self.ring.tryPush(samples[i..]);
            if (i < samples.len) {
                if (!self.running.load(.monotonic)) return; // shutting down
                _ = usleep(2000); // ~2 ms; the audio period is ~27 ms
            }
        }
    }

    fn pull(self: *AudioSink, buf: []f32) void {
        const evidence = if (self.gap_timing) |*t| t.observePull(buf.len, self.sample_rate) else null;
        const draining = self.draining.load(.acquire);
        const queued = self.ring.used();
        const target = @max(@as(usize, self.sample_rate) * self.target_ms / 1000, buf.len);
        if (self.buffering and !draining and queued < target) {
            @memset(buf, 0);
            return;
        }
        self.buffering = false;

        if (self.remote and !draining and queued > self.sample_rate / 2 and queued > target) {
            const skip = queued - target;
            self.ring.skipWithFade(skip, self.sample_rate / 200); // 5 ms
            self.skips += 1;
            self.skipped_frames += skip;
        }
        const n = self.ring.pop(buf);
        @memset(buf[n..], 0);
        if (draining or !self.running.load(.monotonic)) return;
        if (n < buf.len) {
            if (evidence) |cause| self.gap_timing.?.record(cause);
            _ = self.underruns.fetchAdd(1, .release);
            self.buffering = true;
            self.stable_frames = 0;
            if (self.remote) self.target_ms = @min(self.target_ms * 2, 250);
        } else if (self.remote and self.target_ms > 80) {
            self.stable_frames += n;
            if (self.stable_frames >= @as(u64, self.sample_rate) * 10) {
                self.target_ms = if (self.target_ms == 250) 160 else 80;
                self.stable_frames = 0;
            }
        }
    }

    pub fn finish(self: *AudioSink, io: std.Io) !void {
        _ = io;
        // A short stream may reach EOF before hitting its startup threshold.
        self.draining.store(true, .release);
        // Let the device play out what is buffered before tearing down.
        while (self.running.load(.monotonic) and !self.ring.isEmpty()) {
            _ = usleep(2000);
        }
        audio.sca_audio_destroy(self.handle);
    }
};

fn pullCb(ctx: ?*anyopaque, out: [*c]f32, frames: c_uint) callconv(.c) void {
    const self: *AudioSink = @ptrCast(@alignCast(ctx.?));
    self.pull(out[0..frames]);
}

/// Native sample rate of the default playback device, or 0 if none is available.
/// Lets the caller resample to the device rate instead of leaving an opaque
/// conversion to miniaudio's mixer.
pub fn defaultDeviceRate() u32 {
    return @intCast(audio.sca_audio_default_rate());
}

/// Output endpoint for the pipeline: a WAV file or the live audio device.
pub const Sink = union(enum) {
    wav: *WavSink,
    audio: *AudioSink,

    pub fn writeAudio(self: Sink, samples: []const f32) !void {
        switch (self) {
            .wav => |w| try w.writeAudio(samples),
            .audio => |a| try a.writeAudio(samples),
        }
    }
    pub fn finish(self: Sink, io: std.Io) !void {
        switch (self) {
            .wav => |w| try w.finish(io),
            .audio => |a| try a.finish(io),
        }
    }
};

const testing = std.testing;

test "remote playback adapts its refill target and counts each starvation once" {
    const silence = [_]f32{0} ** 256;
    var storage: [1024]f32 = undefined;
    var ring = Ring.init(&storage);
    const running = Running.init(true);
    var sink = AudioSink{ .handle = undefined, .ring = &ring, .running = &running, .sample_rate = 1000, .remote = true, .target_ms = 80 };
    var out: [10]f32 = undefined;

    // Startup silence and consecutive callback requests while refilling
    // are not separate interruptions.
    _ = ring.tryPush(silence[0..79]);
    sink.pull(&out);
    try testing.expectEqual(@as(usize, 79), ring.used());
    _ = ring.tryPush(silence[0..1]);
    for (0..10) |_| sink.pull(&out);
    try testing.expect(sink.buffering);
    try testing.expectEqual(@as(u32, 160), sink.target_ms);
    try testing.expectEqual(@as(u64, 1), sink.underruns.load(.monotonic));
    _ = ring.tryPush(silence[0..160]);
    for (0..17) |_| sink.pull(&out);
    try testing.expectEqual(@as(u32, 250), sink.target_ms);
    try testing.expectEqual(@as(u64, 2), sink.underruns.load(.monotonic));

    _ = ring.tryPush(silence[0..250]);
    for ([_]u32{ 160, 80 }) |next_target| {
        for (0..1000) |_| {
            sink.pull(&out);
            _ = ring.tryPush(&out);
        }
        try testing.expectEqual(next_target, sink.target_ms);
    }
    try testing.expectEqual(@as(u64, 0), sink.skips);
}

test "live catch-up has a separate counter and short streams drain at normal speed" {
    var storage: [1024]f32 = undefined;
    var ring = Ring.init(&storage);
    const running = Running.init(true);
    var sink = AudioSink{ .handle = undefined, .ring = &ring, .running = &running, .sample_rate = 1000, .remote = true, .target_ms = 80 };
    var signal: [511]f32 = undefined;
    for (&signal, 0..) |*x, i| x.* = @floatFromInt(i);
    var out: [10]f32 = undefined;
    _ = ring.tryPush(signal[0..500]);
    sink.pull(&out);
    try testing.expectEqualSlices(f32, signal[0..10], &out);
    _ = ring.tryPush(signal[500..]);
    sink.pull(&out);
    try testing.expectEqual(@as(u64, 1), sink.skips);
    try testing.expectEqual(@as(u64, 421), sink.skipped_frames);
    try testing.expect(out[0] > 10 and out[0] < 431);
    try testing.expectEqualSlices(f32, signal[436..441], out[5..]);
    try testing.expectEqual(@as(u64, 0), sink.underruns.load(.monotonic));

    sink.buffering = true;
    sink.draining.store(true, .release);
    sink.pull(&out);
    try testing.expectEqualSlices(f32, signal[441..451], &out);
}

test "WavSink round-trips header and samples" {
    const io = testing.io;
    const path = "rtl_sca_wavsink_test.wav";

    var wbuf: [512]u8 = undefined;
    var sink: WavSink = undefined;
    try sink.init(io, path, &wbuf, 16000);
    try sink.writeAudio(&.{ 0.0, 1.0, -1.0, 0.5 });
    try sink.finish(io);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var rbuf: [128]u8 = undefined;
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var fr = f.reader(io, &rbuf);
    var buf: [44 + 8]u8 = undefined;
    try fr.interface.readSliceAll(&buf);

    try testing.expectEqualSlices(u8, "RIFF", buf[0..4]);
    try testing.expectEqualSlices(u8, "WAVE", buf[8..12]);
    try testing.expectEqualSlices(u8, "data", buf[36..40]);
    try testing.expectEqual(@as(u32, 16000), std.mem.readInt(u32, buf[24..28], .little));
    try testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, buf[40..44], .little)); // 4 frames * 2
    try testing.expectEqual(@as(u32, 36 + 8), std.mem.readInt(u32, buf[4..8], .little));
    try testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, buf[44..46], .little));
    try testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, buf[46..48], .little));
    try testing.expectEqual(@as(i16, -32767), std.mem.readInt(i16, buf[48..50], .little));
    try testing.expectEqual(@as(i16, 16384), std.mem.readInt(i16, buf[50..52], .little)); // 0.5*32767≈16384
}
