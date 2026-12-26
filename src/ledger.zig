const std = @import("std");
const nw = @import("network.zig");
const summarize = @import("summarize.zig");
const nodes = nw.nodes;
var net: nw.Network = undefined;
const max_payload = 65536 / 200;
fn size(id: usize) usize {
    return 200 + std.hash.Wyhash.hash(42, std.mem.asBytes(&id)) % 401;
}

const seconds = 20;
const end = seconds * 1000;
const limit = nw.limit;
const batch = 64;
const max_tx = nw.max_tx;
const Blocks = std.StaticBitSet(limit);
const Transactions = std.StaticBitSet(max_tx);

const Random = struct {
    state: u64,
    fn draw(r: *Random, n: usize) usize {
        r.state = r.state *% 6364136223846793005 +% 1442695040888963407;
        return (r.state >> 32) % n;
    }
};
const Proposal = struct { time: usize, owner: usize, lag: [nodes]usize };
const Trace = struct {
    proposals: [limit]Proposal,
    n: usize,
    local: [nodes]Transactions = @splat(.empty),
    origins: [max_tx]usize,
    arrivals: [nodes][max_tx]u32,
    offered: usize,

    fn generate(t: *Trace, seed: usize, delay: usize, rate: usize) void {
        var rng = Random{ .state = seed };
        t.n = 0;
        for (0..end) |ms| {
            if (rng.draw(50) != 0) continue;
            if (t.n == limit) @panic("proposal capacity");
            const p = &t.proposals[t.n];
            t.n += 1;
            p.time = ms;
            p.owner = rng.draw(nodes);
            for (&p.lag, 0..) |*lag, j| {
                const jitter = rng.draw(1001);
                lag.* = if (j == p.owner) 0 else delay / 2 + delay * jitter / 1000;
            }
        }
        t.local = @splat(.empty);
        t.offered = rate * seconds;
        for (0..t.offered) |id| {
            const origin = rng.draw(nodes);
            t.local[origin].set(id);
            t.origins[id] = origin;
            for (&t.arrivals, 0..) |*pool, j| {
                const lag = rng.draw(41);
                pool[id] = @intCast(id * 1000 / rate + if (j == origin) @as(usize, 0) else lag);
            }
        }
    }
};
const Block = struct {
    ready: [nodes]usize,
    parents: Blocks,
    height: usize,
    included: Transactions,
    payload: [max_payload]usize,
    len: usize,
};
const Result = struct { blocks: usize, duplicates: usize, unique: usize, common: usize, drain: usize, body: usize, wire: usize };
const Ledger = struct {
    blocks: [limit]Block,

    // Rebuild the local fork choice from delivered, parent-complete blocks.
    fn tips(l: *const Ledger, n: usize, node: usize, time: usize, dag: bool) Blocks {
        var leaves = Blocks.empty;
        var best: ?usize = null;
        for (l.blocks[0..n], 0..) |*b, i| {
            if (b.ready[node] > time) continue;
            if (dag) {
                leaves.set(i);
                leaves.setIntersection(b.parents.complement());
            } else if (best == null or b.height > l.blocks[best.?].height) best = i;
        }
        if (best) |id| leaves.set(id);
        return leaves;
    }

    fn run(l: *Ledger, t: *const Trace, dag: bool, priority: bool) Result {
        return l.simulate(t, dag, priority, null);
    }
    fn refresh(l: *Ledger, node: usize, n: usize, until: usize) void {
        net.receive(node, until);
        for (l.blocks[0..n], 0..) |*b, i| {
            var at: usize = net.block[node][i];
            var parents = b.parents.iterator(.{});
            while (parents.next()) |j| at = @max(at, l.blocks[j].ready[node]);
            b.ready[node] = at;
        }
    }
    fn submit(t: *const Trace, next: *usize, until: usize) void {
        while (next.* < t.offered) {
            const id = next.*;
            const at = id * end * 1000 / t.offered;
            if (at > until) break;
            net.send(t.origins[id], id, at, size(id));
            next.* += 1;
        }
    }
    fn simulate(l: *Ledger, t: *const Trace, dag: bool, priority: bool, cfg: ?nw.Config) Result {
        const scale: usize = if (cfg != null) 1000 else 1;
        var finish: usize = end * scale;
        var next: usize = 0;
        var body: usize = 0;
        if (cfg) |c| net.reset(c);
        for (t.proposals[0..t.n], 0..) |*p, i| {
            const b = &l.blocks[i];
            const now = p.time * scale;
            if (cfg != null) {
                submit(t, &next, now);
                l.refresh(p.owner, i, now);
            }
            b.parents = l.tips(i, p.owner, now, dag);
            var bytes: usize = 128 + 32 * @max(1, b.parents.count());
            const cap = if (cfg) |c| c.cap else 65536;
            if (bytes > cap) @panic("parent list exceeds block budget");
            b.height = 1;
            b.included = .empty;
            for (&b.ready, p.lag) |*at, lag| at.* = p.time + lag;
            var it = b.parents.iterator(.{});
            while (it.next()) |j| {
                const prev = &l.blocks[j];
                b.height = @max(b.height, prev.height + 1);
                b.included.setUnion(prev.included);
                for (&b.ready, prev.ready) |*at, parent| at.* = @max(at.*, parent);
            }
            if (cfg == null) for (b.ready) |at| {
                finish = @max(finish, at);
            };
            // Oldest submitted first. A reorg automatically restores pending IDs.
            b.len = 0;
            const pending = b.included.complement();
            pack: for (0..@as(usize, if (priority) 2 else 1)) |pass| {
                const candidates = if (priority and pass == 0) pending.intersectWith(t.local[p.owner]) else pending;
                var available = candidates.iterator(.{});
                while (available.next()) |id| {
                    if (id >= t.offered) break;
                    if (cfg != null and id * end * 1000 / t.offered > now) break;
                    const arrival = if (cfg != null) net.tx[p.owner][id] else t.arrivals[p.owner][id];
                    if (arrival > now or b.included.isSet(id)) continue;
                    const tx_bytes = size(id);
                    if (bytes + tx_bytes > cap) break :pack;
                    bytes += tx_bytes;
                    b.payload[b.len] = id;
                    b.len += 1;
                    b.included.set(id);
                    if (cfg == null and b.len == batch) break :pack;
                }
            }
            body += bytes;
            if (cfg != null) net.send(p.owner, max_tx + i, now, bytes);
        }
        if (cfg != null) {
            submit(t, &next, end * scale);
            for (0..nodes) |node| {
                l.refresh(node, t.n, nw.never);
                for (l.blocks[0..t.n]) |*b| finish = @max(finish, b.ready[node]);
            }
        }
        var common = Transactions.full;
        for (0..nodes) |node| {
            const heads = l.tips(t.n, node, end * scale, dag);
            var local = Transactions.empty;
            var it = heads.iterator(.{});
            while (it.next()) |i| local.setUnion(l.blocks[i].included);
            common.setIntersection(local);
        }
        // Close the final tips under ancestry. Replay by (height, proposal ID).
        var chosen = l.tips(t.n, 0, finish, dag);
        var k = t.n;
        var height: usize = 0;
        while (k > 0) {
            k -= 1;
            if (chosen.isSet(k)) {
                chosen.setUnion(l.blocks[k].parents);
                height = @max(height, l.blocks[k].height);
            }
        }
        var seen = Transactions.empty;
        var duplicates: usize = 0;
        for (1..height + 1) |h| {
            for (l.blocks[0..t.n], 0..) |*b, i| {
                if (!chosen.isSet(i) or b.height != h) continue;
                for (b.payload[0..b.len]) |id| {
                    if (seen.isSet(id)) duplicates += 1;
                    seen.set(id);
                }
            }
        }
        common.setIntersection(seen);
        return .{ .blocks = chosen.count(), .duplicates = duplicates, .unique = seen.count(), .common = common.count(), .drain = (finish - end * scale + scale - 1) / scale, .body = body, .wire = if (cfg != null) net.wire else 0 };
    }
};
var trace: Trace = undefined;
var ledger: Ledger = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var raw_out: ?[]const u8 = null;
    var summary_out: ?[]const u8 = null;

    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--out") and ai + 2 < args.len) {
            raw_out = args[ai + 1];
            summary_out = args[ai + 2];
            ai += 2;
        }
    }

    var raw_buf: std.ArrayList(u8) = .empty;
    defer raw_buf.deinit(init.gpa);

    try raw_buf.appendSlice(init.gpa, "policy,seed,rate,delay_ms,up,down,kib,mode,proposed,retained,duplicates,unique_after_sync,drain_ms,common_at_end,common_tps,block_bytes,wire_bytes\n");
    for ([_]bool{ false, true }) |priority| {
        for ([_]usize{ 400, 1600 }) |rate| {
            for ([_]usize{ 30, 80 }) |delay| {
                for (1..21) |seed| {
                    trace.generate(seed, delay, rate);
                    for ([_]usize{ 5, 10, 100 }) |up| {
                        for ([_]usize{ 16, 32, 64 }) |kib| {
                            const cfg = nw.Config{ .up = up, .down = up * 2, .delay = delay, .cap = kib * 1024 };
                            for ([_]bool{ false, true }) |dag| {
                                const r = ledger.simulate(&trace, dag, priority, cfg);
                                try raw_buf.print(init.gpa, "{s},{d},{d},{d},{d},{d},{d},{s},{d},{d},{d},{d},{d},{d},{d:.2},{d},{d}\n", .{
                                    if (priority) "local" else "fifo",
                                    seed,
                                    rate,
                                    delay,
                                    up,
                                    cfg.down,
                                    kib,
                                    if (dag) "dag" else "chain",
                                    trace.n,
                                    r.blocks,
                                    r.duplicates,
                                    r.unique,
                                    r.drain,
                                    r.common,
                                    @as(f64, @floatFromInt(r.common)) / seconds,
                                    r.body,
                                    r.wire,
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    if (raw_out != null and summary_out != null) {
        const summary = try summarize.summarizeBytes(init.gpa, raw_buf.items);
        defer init.gpa.free(summary);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = raw_out.?, .data = raw_buf.items });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = summary_out.?, .data = summary });
        try std.Io.File.stdout().writeStreamingAll(io, summary);
    } else {
        try std.Io.File.stdout().writeStreamingAll(io, raw_buf.items);
    }
}

test "identical without propagation delay" {
    trace.generate(7, 0, 1600);
    const a = ledger.run(&trace, false, false);
    const b = ledger.run(&trace, true, false);
    try std.testing.expectEqualDeep(a, b);
    try std.testing.expect(a.common == a.unique and a.duplicates == 0);
}

test "fork, duplicate, requeue and child before parent" {
    trace.n = 3;
    trace.offered = 3;
    for (&trace.arrivals) |*row| @memset(row[0..3], 0);
    trace.arrivals[0][2] = 10;
    trace.arrivals[1][1] = 10;
    for (trace.proposals[0..3], 0..) |*p, i| {
        p.time = if (i == 2) 20 else i;
        p.owner = i;
        p.lag = @splat(if (i == 2) 1 else 10);
        p.lag[i] = 0;
    }
    trace.proposals[0].lag[3] = 50;
    const a = ledger.run(&trace, false, false);
    try std.testing.expect(a.blocks == 2 and a.unique == 3 and a.duplicates == 0);
    const b = ledger.run(&trace, true, false);
    try std.testing.expect(b.blocks == 3 and b.unique == 3 and b.duplicates == 1);
    try std.testing.expectEqual(50, ledger.blocks[2].ready[3]);
    try std.testing.expectEqual(2, ledger.blocks[2].parents.count());
}

test "local priority fills remaining space from other nodes without duplication" {
    trace.n = 1;
    trace.offered = batch + 1;
    trace.local = @splat(.empty);
    trace.local[0].set(batch);
    trace.proposals[0] = .{ .time = 10, .owner = 0, .lag = @splat(0) };
    @memset(trace.arrivals[0][0..trace.offered], 0);
    const r = ledger.run(&trace, true, true);
    try std.testing.expect(r.common == batch and r.duplicates == 0);
    try std.testing.expectEqual(batch, ledger.blocks[0].payload[0]);
    try std.testing.expectEqual(0, ledger.blocks[0].payload[1]);
}

test "network replay respects byte budget, parent availability and complete delivery" {
    trace.generate(3, 80, 1600);
    const cfg = nw.Config{ .up = 10, .down = 20, .cap = 16384, .delay = 80 };
    const r = ledger.simulate(&trace, true, true, cfg);
    var total: usize = 0;
    var joined = false;
    for (ledger.blocks[0..trace.n], 0..) |*b, i| {
        const p = trace.proposals[i];
        var bytes: usize = 128 + 32 * @max(1, b.parents.count());
        for (b.payload[0..b.len]) |id| {
            bytes += size(id);
            try std.testing.expect(net.tx[p.owner][id] <= p.time * 1000);
        }
        try std.testing.expect(bytes <= cfg.cap);
        total += bytes;
        if (b.parents.count() > 1) joined = true;
        for (b.ready, 0..) |at, node| {
            try std.testing.expect(at < nw.never and at >= net.block[node][i]);
            var it = b.parents.iterator(.{});
            while (it.next()) |j| {
                try std.testing.expect(j < i and ledger.blocks[j].ready[node] <= at);
                try std.testing.expect(ledger.blocks[j].ready[p.owner] <= p.time * 1000);
            }
        }
    }
    try std.testing.expect(joined and r.body == total and r.common <= r.unique);
    try std.testing.expectEqualDeep(r, ledger.simulate(&trace, true, true, cfg));
}
