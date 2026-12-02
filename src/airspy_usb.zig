const std = @import("std");
const hf = @import("airspyhf");
const ring_mod = @import("ring.zig");

extern fn usleep(usecs: c_uint) c_int;

pub const AirspySource = struct {
    dev: *hf.airspyhf_device_t,
    allocator: std.mem.Allocator,
    running: *const ring_mod.Running,
    ring: ring_mod.ByteRing,

    pub fn serialAt(allocator: std.mem.Allocator, index: u32) !u64 {
        const count = hf.airspyhf_list_devices(null, 0);
        if (count < 0) return error.AirspyEnumeration;
        if (index >= @as(u32, @intCast(count))) return error.AirspyIndex;

        const serials = try allocator.alloc(u64, index + 1);
        defer allocator.free(serials);
        const found = hf.airspyhf_list_devices(serials.ptr, @intCast(serials.len));
        if (found < 0) return error.AirspyEnumeration;
        // A receiver may have been unplugged between the count and the list.
        if (index >= @as(u32, @intCast(found))) return error.AirspyIndex;
        return serials[index];
    }

    pub fn init(self: *AirspySource, allocator: std.mem.Allocator, running: *const ring_mod.Running, serial: ?u64, hz: u32, rate: u32) !void {
        var device: ?*hf.airspyhf_device_t = null;
        const rc = if (serial) |sn| hf.airspyhf_open_sn(&device, sn) else hf.airspyhf_open(&device);
        if (rc != 0) return error.AirspyOpen;
        const dev = device.?;
        errdefer _ = hf.airspyhf_close(dev);

        // The API accepts both rates and small integer rate indices. Check the
        // advertised rates so the DSP and the hardware always use the same Hz.
        var count: u32 = 0;
        if (hf.airspyhf_get_samplerates(dev, &count, 0) != 0 or count == 0) return error.AirspyRates;
        const rates = try allocator.alloc(u32, count);
        defer allocator.free(rates);
        if (hf.airspyhf_get_samplerates(dev, rates.ptr, count) != 0) return error.AirspyRates;
        if (std.mem.indexOfScalar(u32, rates, rate) == null or hf.airspyhf_set_samplerate(dev, rate) != 0)
            return error.AirspyRate;
        if (hf.airspyhf_set_freq(dev, hz) != 0) return error.AirspyTune;

        const buffer = try allocator.alloc(u8, 1 << 22);
        errdefer allocator.free(buffer);
        self.* = .{ .dev = dev, .allocator = allocator, .running = running, .ring = ring_mod.ByteRing.init(buffer) };
        if (hf.airspyhf_start(dev, callback, self) != 0) return error.AirspyStart;
    }

    fn callback(transfer: [*c]hf.airspyhf_transfer_t) callconv(.c) c_int {
        const t = transfer.*;
        const self: *AirspySource = @ptrCast(@alignCast(t.ctx.?));
        if (t.dropped_samples != 0) {
            const lost = t.dropped_samples * @sizeOf(hf.airspyhf_complex_float_t);
            _ = self.ring.dropped.fetchAdd(lost, .monotonic);
            _ = self.ring.rx.fetchAdd(lost, .monotonic);
        }
        self.ring.push(std.mem.sliceAsBytes(t.samples[0..@intCast(t.sample_count)]));
        return 0;
    }

    pub fn read(self: *AirspySource, bytes: []u8) !usize {
        std.debug.assert(bytes.len % 8 == 0);
        while (self.running.load(.monotonic)) {
            const n = self.ring.pop(bytes);
            if (n != 0) return n;
            if (hf.airspyhf_is_streaming(self.dev) != 1) return error.AirspyRead;
            _ = usleep(1000);
        }
        return 0;
    }

    pub fn close(self: *AirspySource) void {
        _ = hf.airspyhf_stop(self.dev);
        _ = hf.airspyhf_close(self.dev);
        self.allocator.free(self.ring.buf);
    }
};
