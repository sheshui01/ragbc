const std = @import("std");
pub const nodes = 8;
pub const limit = 800;
pub const max_tx = 32000;
pub const never = std.math.maxInt(u32);
pub const Config = struct { up: usize, down: usize, cap: usize, delay: usize };
const Message = struct { at: u32, id: u32, bytes: u32 };
const Link = struct {
    queue: [max_tx + limit]Message,
    head: usize,
    tail: usize,

    fn push(q: *Link, at: usize, id: usize, bytes: usize) void {
        // Preserve stream order even when the next message has less jitter.
        const last = if (q.tail == 0) 0 else q.queue[q.tail - 1].at;
        q.queue[q.tail] = .{ .at = @intCast(@max(last, at)), .id = @intCast(id), .bytes = @intCast(bytes) };
        q.tail += 1;
    }
};
fn duration(bytes: usize, mbps: usize) usize {
    return (bytes * 8 + mbps - 1) / mbps;
}
pub const Network = struct {
    cfg: Config,
    links: [nodes][nodes]Link,
    upload: [nodes]usize,
    download: [nodes]usize,
    tx: [nodes][max_tx]u32,
    block: [nodes][limit]u32,
    wire: usize,
    slow: ?usize,

    pub fn reset(net: *Network, cfg: Config) void {
        net.cfg = cfg;
        net.slow = null;
        net.upload = @splat(0);
        net.download = @splat(0);
        net.wire = 0;
        for (0..nodes) |j| {
            @memset(&net.tx[j], never);
            @memset(&net.block[j], never);
            for (&net.links[j]) |*q| {
                q.head = 0;
                q.tail = 0;
            }
        }
    }
    fn record(net: *Network, dest: usize, id: usize, at: usize) void {
        if (id < max_tx) net.tx[dest][id] = @intCast(at) else net.block[dest][id - max_tx] = @intCast(at);
    }
    // Microseconds. A broadcast shares the uplink equally among seven copies.
    pub fn send(net: *Network, src: usize, id: usize, time: usize, body: usize) void {
        net.record(src, id, time);
        const bytes = body + 24 + 40 * ((body + 24 + 1459) / 1460);
        net.wire += bytes * (nodes - 1);
        net.upload[src] = @max(time, net.upload[src]) + duration(bytes * (nodes - 1), if (net.slow == src) 5 else net.cfg.up);
        for (0..nodes) |dest| {
            if (src == dest) continue;
            // Stable pair-specific propagation and independent message jitter.
            const base = 70 + (src * 31 + dest * 47) % 61;
            const jitter = std.hash.Wyhash.hash(dest, std.mem.asBytes(&id)) % 21;
            const lag = net.cfg.delay * 10 * (base + jitter - 10);
            net.links[dest][src].push(net.upload[src] + lag, id, bytes);
        }
    }
    // Merge incoming streams in arrival order before charging receiver service.
    pub fn receive(net: *Network, dest: usize, until: usize) void {
        const links = &net.links[dest];
        while (true) {
            var first: usize = never;
            var src: usize = 0;
            for (links, 0..) |*q, j| {
                if (q.head < q.tail and q.queue[q.head].at < first) {
                    first = q.queue[q.head].at;
                    src = j;
                }
            }
            if (first == never or first > until) return;
            const q = &links[src];
            const msg = q.queue[q.head];
            q.head += 1;
            net.download[dest] = @max(first, net.download[dest]) + duration(msg.bytes, if (net.slow == dest) 10 else net.cfg.down);
            net.record(dest, msg.id, net.download[dest]);
        }
    }
};
test "uplink fanout, incoming contention, local delivery and queue reset" {
    const net = try std.testing.allocator.create(Network);
    defer std.testing.allocator.destroy(net);
    const cfg = Config{ .up = 8, .down = 8, .delay = 0, .cap = 16384 };
    net.reset(cfg);
    net.send(0, 0, 0, 936);
    net.send(1, 1, 0, 936);
    net.send(0, max_tx, 1, 936);
    try std.testing.expectEqual(0, net.tx[0][0]);
    net.receive(2, 6999);
    try std.testing.expectEqual(never, net.tx[2][0]);
    net.receive(2, never);
    try std.testing.expectEqual(8000, net.tx[2][0]);
    try std.testing.expectEqual(9000, net.tx[2][1]);
    try std.testing.expectEqual(15000, net.block[2][0]);
    net.reset(cfg);
    try std.testing.expectEqual(never, net.block[2][0]);
}
