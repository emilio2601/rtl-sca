const std = @import("std");

pub const Stage = enum(u2) { unknown, input, processing };
const Deadline = packed struct(u64) { stage: Stage, us: u62 };
const Cause = enum { input, processing, callback_burst, unclear };

/// Producer deadlines and audio-callback timing only run for verbose playback.
/// The callback records counters; the DSP thread handles all formatting.
pub const GapTiming = struct {
    io: std.Io,
    deadline: std.atomic.Value(u64) = .init(0),
    // Only the callback touches the previous pull's timing.
    previous_pull_us: u64 = 0,
    previous_period_us: u64 = 0,
    counts: [4]std.atomic.Value(u64) = @splat(.init(0)),
    reported: u64 = 0,

    fn nowUs(self: *const GapTiming) u64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(self.io).nanoseconds, 1000));
    }

    pub fn begin(self: *GapTiming, stage: Stage, budget_us: u64) void {
        const d = Deadline{ .stage = stage, .us = @intCast(self.nowUs() + budget_us + @max(2000, budget_us / 4)) };
        self.deadline.store(@bitCast(d), .release);
    }

    pub fn clear(self: *GapTiming) void {
        self.deadline.store(0, .release);
    }

    // Sample both thread timings at callback entry, before the consumer changes
    // the ring. Only count the observation if this pull actually starts a gap.
    pub fn observePull(self: *GapTiming, frames: usize, rate: u32) Cause {
        const deadline: Deadline = @bitCast(self.deadline.load(.acquire));
        const now = self.nowUs();
        const cause = classify(deadline, now, now -| self.previous_pull_us, self.previous_period_us);
        self.previous_pull_us = now;
        self.previous_period_us = @as(u64, frames) * 1_000_000 / rate;
        return cause;
    }

    pub fn record(self: *GapTiming, cause: Cause) void {
        _ = self.counts[@intFromEnum(cause)].fetchAdd(1, .monotonic);
    }

    pub fn report(self: *GapTiming, w: *std.Io.Writer, remote: bool, final: bool, underruns: u64) !void {
        var counts: [4]u64 = undefined;
        for (&counts, &self.counts) |*dest, *src| dest.* = src.load(.monotonic);
        const total = counts[0] + counts[1] + counts[2] + counts[3];
        // A callback may start another gap while the stats line is being
        // printed. Defer that breakdown to the next matching snapshot.
        if (total == 0 or total != underruns or (!final and total == self.reported)) return;
        try w.print("gaps    : {s} input late {d} | local processing late {d} | early audio callback {d} | unclear {d}\n", .{
            if (remote) "TCP" else "IQ", counts[0], counts[1], counts[2], counts[3],
        });
        self.reported = total;
    }
};

fn classify(d: Deadline, now: u64, callback_interval: u64, previous_period: u64) Cause {
    // A pull arriving in less than half the time covered by its predecessor
    // can drain a queue unexpectedly. Allow 2 ms for ordinary scheduling jitter.
    const early = callback_interval < previous_period / 2 and previous_period -| callback_interval > 2000;
    if (d.stage != .unknown and now > d.us) {
        if (early) return .unclear; // both paths show a timing anomaly
        return if (d.stage == .input) .input else .processing;
    }
    return if (early) .callback_burst else .unclear;
}

test "gap evidence distinguishes overdue stages, callback bursts, and ambiguity" {
    const input = Deadline{ .stage = .input, .us = 100_000 };
    const processing = Deadline{ .stage = .processing, .us = 100_000 };
    try std.testing.expectEqual(Cause.input, classify(input, 130_000, 10_000, 10_000));
    try std.testing.expectEqual(Cause.processing, classify(processing, 130_000, 10_000, 10_000));
    try std.testing.expectEqual(Cause.unclear, classify(input, 95_000, 10_000, 10_000));
    try std.testing.expectEqual(Cause.callback_burst, classify(input, 95_000, 2000, 10_000));
    try std.testing.expectEqual(Cause.unclear, classify(input, 130_000, 2000, 10_000));
    try std.testing.expectEqual(Cause.unclear, classify(.{ .stage = .unknown, .us = 0 }, 130_000, 0, 0));
}
