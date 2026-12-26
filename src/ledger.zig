const std = @import("std");
const nodes = 8;
const seconds = 20;
const end = seconds * 1000;
const limit = 800;
const batch = 64;
const max_tx = seconds * 1600;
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
    payload: [batch]usize,
    len: usize,
};
const Result = struct { blocks: usize, duplicates: usize, unique: usize, common: usize, drain: usize };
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
        var finish: usize = end;
        for (t.proposals[0..t.n], 0..) |*p, i| {
            const b = &l.blocks[i];
            b.parents = l.tips(i, p.owner, p.time, dag);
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
            for (b.ready) |at| finish = @max(finish, at);
            // Oldest submitted first. A reorg automatically restores pending IDs.
            b.len = 0;
            const pending = b.included.complement();
            for (0..@as(usize, if (priority) 2 else 1)) |pass| {
                const candidates = if (priority and pass == 0) pending.intersectWith(t.local[p.owner]) else pending;
                var available = candidates.iterator(.{});
                while (available.next()) |id| {
                    if (id >= t.offered or b.len == batch) break;
                    if (t.arrivals[p.owner][id] > p.time or b.included.isSet(id)) continue;
                    b.payload[b.len] = id;
                    b.len += 1;
                    b.included.set(id);
                }
                if (b.len == batch) break;
            }
        }
        var common = Transactions.full;
        for (0..nodes) |node| {
            const heads = l.tips(t.n, node, end, dag);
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
        return .{ .blocks = chosen.count(), .duplicates = duplicates, .unique = seen.count(), .common = common.count(), .drain = finish - end };
    }
};
var trace: Trace = undefined;
var ledger: Ledger = undefined;
pub fn main() void {
    std.debug.print("policy,seed,rate,delay_ms,mode,proposed,retained,duplicates,unique_after_sync,drain_ms,common_at_end,common_tps\n", .{});
    for ([_]bool{ false, true }) |priority| {
        for ([_]usize{ 400, 1600 }) |rate| {
            for ([_]usize{ 0, 30, 80, 150 }) |delay| {
                for (1..21) |seed| {
                    trace.generate(seed, delay, rate);
                    for ([_]bool{ false, true }) |dag| {
                        const r = ledger.run(&trace, dag, priority);
                        std.debug.print("{s},{d},{d},{d},{s},{d},{d},{d},{d},{d},{d},{d:.2}\n", .{ if (priority) "local" else "fifo", seed, rate, delay, if (dag) "dag" else "chain", trace.n, r.blocks, r.duplicates, r.unique, r.drain, r.common, @as(f64, @floatFromInt(r.common)) / seconds });
                    }
                }
            }
        }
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
