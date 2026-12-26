const std = @import("std");
const c = @import("linux.zig");

const nodes = 4;
const count = 256;
const batch = 512;
const accounts = 32768;
const capacity = count * batch;
const Set = std.StaticBitSet(count);
const Block = struct {
    parents: Set,
    height: usize,
    miner: usize,
};
const Graph = [count]Block;
const Tx = struct { from: usize, to: usize, amount: u64 };
const State = struct {
    balances: [accounts]u64 = @splat(100),
    accepted: [capacity]bool = @splat(false),

    fn apply(self: *State, tx: Tx, id: usize) void {
        if (self.balances[tx.from] < tx.amount) return;
        self.balances[tx.from] -= tx.amount;
        self.balances[tx.to] += tx.amount;
        self.accepted[id] = true;
    }
};

fn sample(seed: *u64, bound: usize) usize {
    seed.* = seed.* *% 6364136223846793005 +% 1442695040888963407;
    return (seed.* >> 32) % bound;
}

// Each proposal has a unique slot. All remote deliveries have equal delay.
fn build(g: *Graph, delay_ms: usize, dag: bool) void {
    var seed: u64 = 42;
    for (g, 0..) |*b, i| {
        const miner = sample(&seed, nodes);
        var tips = Set.empty;
        var best: ?usize = null;
        for (g[0..i], 0..) |prev, j| {
            if (prev.miner != miner and (i - j) * 10 < delay_ms) continue;
            tips.set(j);
            tips.setIntersection(prev.parents.complement());
            if (best == null or prev.height > g[best.?].height) best = j;
        }
        if (!dag) {
            tips = Set.empty;
            if (best) |j| tips.set(j);
        }
        b.* = .{ .parents = tips, .height = if (best) |j| g[j].height + 1 else 1, .miner = miner };
    }
}

fn order(g: *const Graph, dag: bool, ids: *[count]usize) usize {
    if (dag) {
        // Slot IDs strictly increase on every edge.
        for (ids, 0..) |*id, i| id.* = i;
        return count;
    }
    var head: usize = 0;
    for (g, 0..) |b, i| if (b.height > g[head].height) {
        head = i;
    };
    const n = g[head].height;
    var i = n;
    while (i > 0) {
        i -= 1;
        ids[i] = head;
        if (i > 0) head = g[head].parents.findFirstSet().?;
    }
    return n;
}

const Schedule = struct {
    offsets: [capacity + 1]usize,
    ids: [capacity]usize,
    levels: usize,

    // The previous writer of each endpoint is an implicit predecessor.
    fn plan(self: *Schedule, input: []const Tx) void {
        var last: [accounts]usize = @splat(0);
        var level: [capacity]usize = undefined;
        @memset(&self.offsets, 0);
        self.levels = 0;
        for (input, 0..) |tx, i| {
            const l = @max(last[tx.from], last[tx.to]);
            level[i] = l;
            last[tx.from] = l + 1;
            last[tx.to] = l + 1;
            self.levels = @max(self.levels, l + 1);
            self.offsets[l] += 1;
        }
        var total: usize = 0;
        for (self.offsets[0..self.levels]) |*end| {
            total += end.*;
            end.* = total;
        }
        self.offsets[self.levels] = total;
        for (level[0..input.len], 0..) |l, i| {
            self.offsets[l] -= 1;
            self.ids[self.offsets[l]] = i;
        }
    }
};

const workers = 4;
const Pool = struct {
    schedule: *const Schedule,
    state: *State,
    txs: []const Tx,
    barrier: c.pthread_barrier_t = undefined,

    fn run(self: *Pool, rank: usize) void {
        const s = self.schedule;
        for (0..s.levels) |l| {
            const start = s.offsets[l];
            const n = s.offsets[l + 1] - start;
            for (s.ids[start + n * rank / workers .. start + n * (rank + 1) / workers]) |id|
                self.state.apply(self.txs[id], id);
            _ = c.pthread_barrier_wait(&self.barrier);
        }
    }

    fn execute(self: *Pool) void {
        if (c.pthread_barrier_init(&self.barrier, null, workers) != 0) @panic("barrier init");
        defer _ = c.pthread_barrier_destroy(&self.barrier);
        var threads: [workers - 1]std.Thread = undefined;
        for (&threads, 1..) |*t, i| t.* = std.Thread.spawn(.{}, run, .{ self, i }) catch @panic("thread spawn");
        self.run(0);
        for (threads) |t| t.join();
    }
};

fn now() u64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) @panic("clock");
    return @intCast(ts.tv_sec * 1000000000 + ts.tv_nsec);
}

var graph: Graph = undefined;
var txs: [capacity]Tx = undefined;
var schedule: Schedule = undefined;
var serial: State = undefined;
var parallel: State = undefined;

fn generate(seed0: u64, range: usize) void {
    var seed = seed0;
    for (&txs) |*tx| {
        const a = sample(&seed, range);
        tx.* = .{ .from = a, .to = (a + 1 + sample(&seed, range - 1)) % range, .amount = 1 + sample(&seed, 100) };
    }
}

fn verify(a: *const State, b: *const State) !void {
    if (!std.mem.eql(u64, &a.balances, &b.balances) or !std.mem.eql(bool, &a.accepted, &b.accepted)) return error.Divergence;
    var sum: u64 = 0;
    for (a.balances) |v| sum += v;
    if (sum != accounts * 100) return error.MoneySupply;
}

pub fn main() !void {
    generate(17, accounts);
    // Touch scheduler storage before timing any delay.
    schedule.plan(&txs);
    var warm = Pool{ .schedule = &schedule, .state = &parallel, .txs = &txs };
    parallel = .{};
    warm.execute();
    var ids: [count]usize = undefined;
    std.debug.print("delay_ms,mode,blocks,attempts,accepted,levels,plan_us,execute_us\n", .{});
    for ([_]usize{ 0, 30, 80 }) |delay| {
        for ([_]bool{ false, true }) |dag| {
            build(&graph, delay, dag);
            const n = order(&graph, dag, &ids);
            serial = .{};
            const start = now();
            for (ids[0..n]) |b| {
                for (b * batch..(b + 1) * batch) |i| serial.apply(txs[i], i);
            }
            const elapsed = now() - start;
            const ok = std.mem.count(bool, &serial.accepted, &.{true});
            std.debug.print("{d},{s},{d},{d},{d},0,0,{d}\n", .{ delay, if (dag) "dag" else "chain", n, n * batch, ok, elapsed / 1000 });
            if (!dag) continue;
            parallel = .{};
            var pool = Pool{ .schedule = &schedule, .state = &parallel, .txs = &txs };
            const t = now();
            schedule.plan(&txs);
            const u = now();
            pool.execute();
            const v = now();
            try verify(&serial, &parallel);
            std.debug.print("{d},dual,{d},{d},{d},{d},{d},{d}\n", .{ delay, n, n * batch, ok, schedule.levels, (u - t) / 1000, (v - u) / 1000 });
        }
    }
}

test "zero delay produces one chain in both modes" {
    var ids: [count]usize = undefined;
    for ([_]bool{ false, true }) |dag| {
        build(&graph, 0, dag);
        try std.testing.expectEqual(count, order(&graph, dag, &ids));
        for (graph, 0..) |b, i| {
            try std.testing.expectEqual(i, ids[i]);
            try std.testing.expectEqual(i + 1, b.height);
            if (i > 0) try std.testing.expect(b.parents.count() == 1 and b.parents.isSet(i - 1));
        }
    }
}

test "delay induces forks and DAG joins only visible tips" {
    var ids: [count]usize = undefined;
    build(&graph, 30, false);
    try std.testing.expect(order(&graph, false, &ids) < count);
    build(&graph, 30, true);
    var joined = false;
    for (graph, 0..) |b, i| {
        if (b.parents.count() > 1) joined = true;
        var parents = b.parents;
        while (parents.toggleFirstSet()) |j| {
            try std.testing.expect(j < i and graph[j].height < b.height);
            try std.testing.expect(b.miner == graph[j].miner or i - j >= 3);
        }
    }
    try std.testing.expect(joined);
}

test "conflicts across blocks, rejection and conservation" {
    for ([_]usize{ 8, 512, accounts }) |range| {
        generate(99, range);
        const input = txs[0 .. batch * 4];
        input[0] = .{ .from = 0, .to = 1, .amount = 101 };
        input[batch] = .{ .from = 1, .to = 0, .amount = 3 };
        serial = .{};
        parallel = .{};
        for (input, 0..) |tx, i| serial.apply(tx, i);
        try std.testing.expect(!serial.accepted[0]);
        schedule.plan(input);
        var pool = Pool{ .schedule = &schedule, .state = &parallel, .txs = input };
        pool.execute();
        try verify(&serial, &parallel);
    }
}
