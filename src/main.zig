const std = @import("std");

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

// Pure-Zig sense-reversing atomic barrier (zero libc dependency).
const Barrier = struct {
    arrived: std.atomic.Value(u32) = .init(0),
    phase: std.atomic.Value(u32) = .init(0),
    total: u32,

    fn wait(self: *Barrier) void {
        const p = self.phase.load(.acquire);
        if (self.arrived.fetchAdd(1, .acq_rel) + 1 == self.total) {
            self.arrived.store(0, .release);
            self.phase.store(p +% 1, .release);
        } else {
            while (self.phase.load(.acquire) == p) {
                std.atomic.spinLoopHint();
            }
        }
    }
};

const workers = 4;
const Pool = struct {
    schedule: *const Schedule,
    state: *State,
    txs: []const Tx,
    barrier: Barrier = .{ .total = workers },

    fn run(self: *Pool, rank: usize) void {
        const s = self.schedule;
        for (0..s.levels) |l| {
            const start = s.offsets[l];
            const n = s.offsets[l + 1] - start;
            for (s.ids[start + n * rank / workers .. start + n * (rank + 1) / workers]) |id|
                self.state.apply(self.txs[id], id);
            self.barrier.wait();
        }
    }

    fn execute(self: *Pool) void {
        var threads: [workers - 1]std.Thread = undefined;
        for (&threads, 1..) |*t, i| t.* = std.Thread.spawn(.{}, run, .{ self, i }) catch @panic("thread spawn");
        self.run(0);
        for (threads) |t| t.join();
    }
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).toNanoseconds();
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

const Row = struct {
    delay_ms: usize,
    mode: []const u8,
    blocks: usize,
    attempts: usize,
    accepted: usize,
    levels: usize,
    plan_us: u64,
    execute_us: u64,
};

fn measureAll(io: std.Io, out: *[9]Row) !void {
    var ids: [count]usize = undefined;
    var idx: usize = 0;
    for ([_]usize{ 0, 30, 80 }) |delay| {
        for ([_]bool{ false, true }) |dag| {
            build(&graph, delay, dag);
            const n = order(&graph, dag, &ids);
            serial = .{};
            const start = nowNs(io);
            for (ids[0..n]) |b| {
                for (b * batch..(b + 1) * batch) |i| serial.apply(txs[i], i);
            }
            const elapsed: u64 = @intCast(@divTrunc(nowNs(io) - start, 1000));
            const ok = std.mem.count(bool, &serial.accepted, &.{true});
            out[idx] = .{
                .delay_ms = delay,
                .mode = if (dag) "dag" else "chain",
                .blocks = n,
                .attempts = n * batch,
                .accepted = ok,
                .levels = 0,
                .plan_us = 0,
                .execute_us = elapsed,
            };
            idx += 1;
            if (!dag) continue;
            parallel = .{};
            var pool = Pool{ .schedule = &schedule, .state = &parallel, .txs = &txs };
            const t = nowNs(io);
            schedule.plan(&txs);
            const u = nowNs(io);
            pool.execute();
            const v = nowNs(io);
            try verify(&serial, &parallel);
            out[idx] = .{
                .delay_ms = delay,
                .mode = "dual",
                .blocks = n,
                .attempts = n * batch,
                .accepted = ok,
                .levels = schedule.levels,
                .plan_us = @intCast(@divTrunc(u - t, 1000)),
                .execute_us = @intCast(@divTrunc(v - u, 1000)),
            };
            idx += 1;
        }
    }
}

fn median10(vals: *[10]u64) f64 {
    std.mem.sort(u64, vals, {}, std.sort.asc(u64));
    return @as(f64, @floatFromInt(vals[4] + vals[5])) / 2.0;
}

fn formatMedian(buf: []u8, v: f64) ![]const u8 {
    if (v == @trunc(v)) {
        return std.fmt.bufPrint(buf, "{d}", .{@as(u64, @intFromFloat(v))});
    }
    return std.fmt.bufPrint(buf, "{d:.1}", .{v});
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var bench_mode = false;
    var out_path: ?[]const u8 = null;
    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--bench")) {
            bench_mode = true;
        } else if (std.mem.eql(u8, args[ai], "--out") and ai + 1 < args.len) {
            ai += 1;
            out_path = args[ai];
        }
    }

    generate(17, accounts);
    // Touch scheduler storage before timing any delay.
    schedule.plan(&txs);
    var warm = Pool{ .schedule = &schedule, .state = &parallel, .txs = &txs };
    parallel = .{};
    warm.execute();

    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(init.gpa);

    if (!bench_mode) {
        var rows: [9]Row = undefined;
        try measureAll(io, &rows);
        try out_buf.appendSlice(init.gpa, "delay_ms,mode,blocks,attempts,accepted,levels,plan_us,execute_us\n");
        for (rows) |r| {
            try out_buf.print(init.gpa, "{d},{s},{d},{d},{d},{d},{d},{d}\n", .{
                r.delay_ms, r.mode, r.blocks, r.attempts, r.accepted, r.levels, r.plan_us, r.execute_us,
            });
        }
    } else {
        // Discard first trial, then take median of 10 trials (matching former bench.py).
        var dummy: [9]Row = undefined;
        try measureAll(io, &dummy);

        var trials: [10][9]Row = undefined;
        for (0..10) |t| try measureAll(io, &trials[t]);

        try out_buf.appendSlice(init.gpa, "delay_ms,mode,blocks,attempts,accepted,levels,plan_us,execute_us,total_us\n");
        for (0..9) |ri| {
            var plans: [10]u64 = undefined;
            var execs: [10]u64 = undefined;
            var totals: [10]u64 = undefined;
            for (0..10) |t| {
                plans[t] = trials[t][ri].plan_us;
                execs[t] = trials[t][ri].execute_us;
                totals[t] = plans[t] + execs[t];
            }
            const r = trials[0][ri];
            var b1: [32]u8 = undefined;
            var b2: [32]u8 = undefined;
            var b3: [32]u8 = undefined;
            try out_buf.print(init.gpa, "{d},{s},{d},{d},{d},{d},{s},{s},{s}\n", .{
                r.delay_ms,
                r.mode,
                r.blocks,
                r.attempts,
                r.accepted,
                r.levels,
                try formatMedian(&b1, median10(&plans)),
                try formatMedian(&b2, median10(&execs)),
                try formatMedian(&b3, median10(&totals)),
            });
        }
    }

    if (out_path) |p| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = out_buf.items });
    }
    try std.Io.File.stdout().writeStreamingAll(io, out_buf.items);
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
