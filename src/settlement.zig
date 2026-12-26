// Paired extension of the original trace and reliable broadcast model.
// All times are in microseconds. No cryptographic or Byzantine assumptions.
const std = @import("std");
const nw = @import("network.zig");
const base = @import("ledger.zig");
const N = nw.nodes;
const T = nw.max_tx;
const B = nw.limit;
const TxSet = std.StaticBitSet(T);
const BlockSet = std.StaticBitSet(B);
const end = base.seconds * 1000000;
const cap = 65536;
const Profile = enum { normal, weak, pause };
const Config = struct { dag: bool, compact: bool, local: bool, profile: Profile, delay: usize, kib: usize, up: usize };
var trace: base.Trace = undefined;
var net: nw.Network = undefined;
var blocks: [B]Block = undefined;
var count: usize = 0;

// Every twentieth request tries to spend the preceding request's input.
// Each input initially holds one unit. A winner creates one unspent output.
fn coin(id: usize) usize {
    return if (id % 20 == 19) id - 1 else id;
}
fn recipient(id: usize) usize {
    return (id * 37 + 1) % 256;
}
const State = struct {
    won: TxSet = .empty,
    spent: TxSet = .empty,
    rejected: TxSet = .empty,
    fn apply(s: *State, id: usize) void {
        if (s.won.isSet(id)) return;
        const input = coin(id);
        if (s.spent.isSet(input)) {
            s.rejected.set(id);
            return;
        }
        s.spent.set(input);
        s.won.set(id);
    }
};
const Block = struct {
    owner: usize,
    key: u64,
    height: usize,
    pivot: ?usize,
    parents: BlockSet,
    past: BlockSet,
    ready: [N]usize,
    state: State,
    payload: [cap / 200]usize,
    len: usize,
    bytes: usize,
    fn execute(b: *const Block, s: *State) void {
        for (b.payload[0..b.len]) |id| s.apply(id);
    }
};
fn better(a: usize, b: usize) bool {
    return blocks[a].height > blocks[b].height or (blocks[a].height == blocks[b].height and blocks[a].key < blocks[b].key);
}
fn before(_: void, a: usize, b: usize) bool {
    return blocks[a].height < blocks[b].height or (blocks[a].height == blocks[b].height and blocks[a].key < blocks[b].key);
}
fn ancestor(head: ?usize, k: usize) ?usize {
    var h = head;
    for (0..k) |_| h = blocks[h orelse return null].pivot;
    return h;
}
fn ordered(set: BlockSet, ids: *[B]usize) []usize {
    var it = set.iterator(.{});
    var n: usize = 0;
    while (it.next()) |id| {
        ids[n] = id;
        n += 1;
    }
    std.mem.sort(usize, ids[0..n], {}, before);
    return ids[0..n];
}
// The pivot's full history is a prefix. Append unseen side blocks in
// topological order, breaking ties with a proposer-local nonce.
fn merge(b: *Block) void {
    b.state = .{};
    var extra = b.past;
    if (b.pivot) |p| {
        b.state = blocks[p].state;
        extra.setIntersection(blocks[p].past.complement());
    }
    var ids: [B]usize = undefined;
    for (ordered(extra, &ids)) |i| blocks[i].execute(&b.state);
}
fn submit(next: *usize, until: usize) void {
    while (next.* < T) {
        const id = next.*;
        const at = id * end / T;
        if (at > until) break;
        net.send(trace.origins[id], id, at, base.size(id));
        next.* += 1;
    }
}
fn paused(t: usize) bool {
    return t >= 6000000 and t < 10000000;
}
fn resumeAt(cfg: Config, node: usize, t: usize) usize {
    return if (cfg.profile == .pause and node == 0 and paused(t)) 10000000 else t;
}
// With reliable full transaction relay, a missing short ID waits for the
// original copy already in flight. Never mark an incomplete block ready.
fn refresh(node: usize, until: usize, cfg: Config) usize {
    net.receive(node, until);
    var misses: usize = 0;
    for (blocks[0..count], 0..) |*b, i| {
        const delivered = net.block[node][i];
        var at: usize = delivered;
        if (cfg.compact and delivered != nw.never) {
            for (b.payload[0..b.len]) |id| {
                if (net.tx[node][id] > delivered) misses += 1;
                at = @max(at, net.tx[node][id]);
            }
        }
        var it = b.parents.iterator(.{});
        while (it.next()) |j| at = @max(at, blocks[j].ready[node]);
        b.ready[node] = resumeAt(cfg, node, at);
    }
    return misses;
}
fn propose(cfg: Config, node: usize, now: usize, nonce: usize) void {
    _ = refresh(node, now, cfg);
    const b = &blocks[count];
    b.owner = node;
    b.key = std.hash.Wyhash.hash(node, std.mem.asBytes(&nonce));
    b.parents = .empty;
    b.pivot = null;
    b.past = .empty;
    b.height = 1;
    for (blocks[0..count], 0..) |*prev, i| {
        if (prev.key == b.key) @panic("duplicate nonce key");
        if (prev.ready[node] > now) continue;
        if (b.pivot == null or better(i, b.pivot.?)) b.pivot = i;
        if (cfg.dag) {
            b.parents.set(i);
            b.parents.setIntersection(prev.parents.complement());
        }
    }
    if (b.pivot) |p| {
        b.height = blocks[p].height + 1;
        if (!cfg.dag) b.parents.set(p);
    }
    var it = b.parents.iterator(.{});
    while (it.next()) |i| b.past.setUnion(blocks[i].past);
    merge(b);
    b.past.set(count);
    const header = 128 + 32 * @max(1, b.parents.count());
    b.bytes = header;
    b.len = 0;
    if (header > cfg.kib * 1024) @panic("parents exceed block limit");
    const pending = b.state.spent.complement();
    pack: for (0..@as(usize, if (cfg.local) 2 else 1)) |pass| {
        // Use the input bit for both competing transactions.
        const choices = if (cfg.local and pass == 0) trace.local[node] else TxSet.full;
        var iter = choices.iterator(.{});
        while (iter.next()) |id| {
            if (id * end / T > now) break;
            if (!pending.isSet(coin(id)) or b.state.spent.isSet(coin(id)) or net.tx[node][id] > now) continue;
            const sz = base.size(id);
            if (b.bytes + sz > cfg.kib * 1024) break :pack;
            b.bytes += sz;
            b.payload[b.len] = id;
            b.len += 1;
            b.state.apply(id);
        }
    }
    net.send(node, T + count, now, if (cfg.compact) header + 8 * b.len else b.bytes);
    count += 1;
}
fn arrival(node: usize, a: usize, b: usize) bool {
    if (blocks[a].ready[node] == blocks[b].ready[node]) return before({}, a, b);
    return blocks[a].ready[node] < blocks[b].ready[node];
}
const Metrics = struct {
    common: TxSet = .full,
    rolled: usize = 0,
    exposed: usize = 0,
    latest: [T]u32 = @splat(0),
    slow_count: usize = 0,
    peers: usize = 0,
    final_head: ?usize = null,
    fn observe(m: *Metrics, node: usize, depth: usize) void {
        var ids: [B]usize = undefined;
        for (0..count) |i| ids[i] = i;
        std.mem.sort(usize, ids[0..count], node, arrival);
        var head: ?usize = null;
        var confirmed = TxSet.empty;
        var ever = TxSet.empty;
        var lost = TxSet.empty;
        var since: [T]u32 = @splat(0);
        var i: usize = 0;
        while (i < count) {
            const at = blocks[ids[i]].ready[node];
            var next = head;
            // All blocks becoming usable at the same instant form one update.
            while (i < count and blocks[ids[i]].ready[node] == at) : (i += 1) {
                if (next == null or better(ids[i], next.?)) next = ids[i];
            }
            if (head == next) continue;
            head = next;
            const current = if (ancestor(head, depth)) |a| blocks[a].state.won else TxSet.empty;
            if (at > end) m.common.setIntersection(current);
            lost.setUnion(confirmed.intersectWith(current.complement()));
            if (at <= end) {
                const added = current.intersectWith(confirmed.complement());
                var it = added.iterator(.{});
                while (it.next()) |id| since[id] = @intCast(at);
                ever.setUnion(current);
            }
            confirmed = current;
        }
        if (head == null) @panic("empty trace");
        if (node != 0 and head != m.final_head) @panic("different final heads");
        m.final_head = head;
        // Cutoff snapshot is computed separately: a withdrawal followed by
        // reconfirmation before the deadline is a valid new confirmation.
        var cut: ?usize = null;
        for (blocks[0..count], 0..) |*b, j| if (b.ready[node] <= end and (cut == null or better(j, cut.?))) {
            cut = j;
        };
        const snapshot = if (ancestor(cut, depth)) |a| blocks[a].state.won else TxSet.empty;
        if (node == 0) m.slow_count = snapshot.count() else m.peers += snapshot.count();
        m.common.setIntersection(snapshot);
        m.common.setIntersection(confirmed);
        for (&m.latest, since) |*v, t| v.* = @max(v.*, t);
        m.rolled += lost.intersectWith(ever).count();
        m.exposed += ever.count();
    }
};
// Independent replay: rebuild the ordered log from the pivot spine, without
// reusing cached state. Check the actual outputs as well as spent inputs.
fn audit(head: usize) void {
    var path: [B]usize = undefined;
    var n: usize = 0;
    var cursor: ?usize = head;
    while (cursor) |h| {
        path[n] = h;
        n += 1;
        cursor = blocks[h].pivot;
    }
    var used = BlockSet.empty;
    var spent = TxSet.empty;
    var wins = TxSet.empty;
    var balances: [256]usize = @splat(0);
    while (n > 0) {
        n -= 1;
        const missing = blocks[path[n]].past.intersectWith(used.complement());
        var ids: [B]usize = undefined;
        for (ordered(missing, &ids)) |i| {
            const b = &blocks[i];
            if (!b.parents.subsetOf(used)) @panic("child before parent");
            used.set(i);
            for (b.payload[0..b.len]) |id| {
                if (spent.isSet(coin(id))) continue;
                spent.set(coin(id));
                wins.set(id);
                balances[recipient(id)] += 1;
            }
        }
    }
    var total: usize = 0;
    for (balances) |amount| total += amount;
    if (!wins.eql(blocks[head].state.won) or !spent.eql(blocks[head].state.spent) or total != spent.count()) @panic("state divergence");
}
fn run(seed: usize, cfg: Config) void {
    net.reset(.{ .up = cfg.up, .down = cfg.up * 2, .delay = cfg.delay, .cap = cfg.kib * 1024 });
    if (cfg.profile == .weak) net.slow = 0;
    count = 0;
    var next: usize = 0;
    var nonce: [N]usize = @splat(0);
    for (trace.proposals[0..trace.n]) |p| {
        const now = p.time * 1000;
        if (cfg.profile == .pause and p.owner == 0 and paused(now)) continue;
        submit(&next, now);
        propose(cfg, p.owner, now, nonce[p.owner]);
        nonce[p.owner] += 1;
    }
    submit(&next, end);
    var misses: usize = 0;
    var finish: usize = end;
    for (0..N) |node| {
        misses += refresh(node, nw.never, cfg);
        for (blocks[0..count]) |*b| {
            if (b.ready[node] >= nw.never) @panic("missing message");
            finish = @max(finish, b.ready[node]);
        }
    }
    for ([_]usize{ 2, 6 }) |depth| {
        var m = Metrics{};
        for (0..N) |node| m.observe(node, depth);
        const h = m.final_head.?;
        audit(h);
        const b = &blocks[h];
        var lat: [T]usize = undefined;
        var n: usize = 0;
        var it = m.common.iterator(.{});
        while (it.next()) |id| {
            if (m.latest[id] < id * end / T) @panic("pre-submission confirmation");
            lat[n] = m.latest[id] - id * end / T;
            n += 1;
        }
        std.mem.sort(usize, lat[0..n], {}, std.sort.asc(usize));
        std.debug.print("{d},{s},{d},{d},{d},{s},{s},{s},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d},{d}\n", .{
            seed, @tagName(cfg.profile), cfg.up, cfg.delay, cfg.kib, if (cfg.local) "local" else "fifo", if (cfg.compact) "compact" else "full", if (cfg.dag) "dag" else "chain", depth, count, b.past.count(), b.state.won.count(), b.state.rejected.count(), n, m.rolled, m.exposed, if (n == 0) 0 else lat[(95 * n - 1) / 100], if (n == 0) 0 else lat[(99 * n - 1) / 100], net.wire, finish - end, misses, m.slow_count, m.peers, b.height,
        });
    }
}
pub fn main() void {
    std.debug.print("seed,profile,up,delay,kib,policy,relay,mode,depth,proposed,retained,valid,conflicts,confirmed,rolled,exposed,p95_us,p99_us,bytes,drain_us,misses,node0,others,height\n", .{});
    for (1..21) |seed| {
        trace.generate(seed, 80, 1600);
        for ([_]Profile{ .normal, .weak, .pause }) |profile| {
            for ([_]usize{ 100, 10 }) |up| {
                for ([_]usize{ 32, 64 }) |kib| {
                    for ([_]bool{ true, false }) |local| {
                        if (profile != .normal and (up != 100 or kib != 32 or !local)) continue;
                        for ([_]bool{ false, true }) |compact| {
                            for ([_]bool{ false, true }) |dag| run(seed, .{ .dag = dag, .compact = compact, .local = local, .profile = profile, .delay = 80, .kib = kib, .up = up });
                        }
                    }
                }
            }
        }
    }
}
test "unique inputs, replay and conflicting recipient" {
    var state = State{};
    state.apply(19);
    state.apply(18);
    state.apply(19);
    try std.testing.expect(state.won.isSet(19) and state.won.count() == 1 and state.rejected.isSet(18) and recipient(18) != recipient(19));
}

fn fixture(i: usize, key: u64, parent: ?usize, at: usize) void {
    const b = &blocks[i];
    b.key = key;
    b.pivot = parent;
    b.parents = .empty;
    b.past = .empty;
    b.len = 0;
    b.height = 1;
    b.ready = @splat(at);
    if (parent) |p| {
        b.parents.set(p);
        b.past = blocks[p].past;
        b.height = blocks[p].height + 1;
    }
    merge(b);
    b.past.set(i);
}
test "pivot before parallel conflict even if the other block was created first" {
    fixture(0, 9, null, 10);
    fixture(1, 1, null, 20);
    for (0..2) |i| {
        blocks[i].payload[0] = 18 + i;
        blocks[i].len = 1;
        blocks[i].state.apply(18 + i);
    }
    try std.testing.expect(better(1, 0));
    fixture(2, 3, 1, 30);
    blocks[2].parents.set(0);
    blocks[2].past.set(0);
    blocks[2].past.unset(2);
    merge(&blocks[2]);
    blocks[2].past.set(2);
    try std.testing.expect(blocks[2].state.won.isSet(19) and blocks[2].state.rejected.isSet(18));
    audit(2);
}
test "a deeper fork after cutoff retracts a prior confirmation" {
    count = 5;
    fixture(0, 1, null, 1);
    blocks[0].state.apply(0);
    fixture(1, 2, 0, 2);
    fixture(2, 3, null, 3);
    fixture(3, 4, 2, 4);
    fixture(4, 5, 3, end + 1);
    var m = Metrics{};
    m.observe(0, 1);
    try std.testing.expect(m.rolled == 1 and m.exposed == 1 and m.common.count() == 0);
}
test "compact reconstruction waits for a missing broadcast and suspension buffers blocks" {
    count = 1;
    fixture(0, 0, null, 1);
    blocks[0].len = 1;
    blocks[0].payload[0] = 7;
    net.reset(.{ .up = 100, .down = 200, .cap = 32768, .delay = 80 });
    net.block[0][0] = 5000000;
    net.tx[0][7] = 7000000;
    var cfg = Config{ .dag = true, .local = true, .compact = true, .profile = .normal, .delay = 80, .up = 100, .kib = 32 };
    try std.testing.expectEqual(1, refresh(0, end, cfg));
    try std.testing.expectEqual(7000000, blocks[0].ready[0]);
    cfg.profile = .pause;
    _ = refresh(0, end, cfg);
    try std.testing.expectEqual(10000000, blocks[0].ready[0]);
    cfg.compact = false;
    _ = refresh(0, end, cfg);
    try std.testing.expectEqual(5000000, blocks[0].ready[0]);
}
