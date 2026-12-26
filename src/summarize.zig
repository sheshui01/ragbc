//! Validate the complete 72 x 20 paired simulation grid and produce network_summary.csv.
const std = @import("std");

const policies = [_][]const u8{ "fifo", "local" };
const rates = [_]u64{ 400, 1600 };
const delays = [_]u64{ 30, 80 };
const ups = [_]u64{ 5, 10, 100 };
const kibs = [_]u64{ 16, 32, 64 };
const seeds_count = 20;
const groups_count = policies.len * rates.len * delays.len * ups.len * kibs.len; // 72

const Run = struct {
    seen: bool = false,
    proposed: u64 = 0,
    retained: u64 = 0,
    duplicates: u64 = 0,
    unique_after_sync: u64 = 0,
    drain_ms: u64 = 0,
    common_at_end: u64 = 0,
    common_tps: f64 = 0,
    block_bytes: u64 = 0,
    wire_bytes: u64 = 0,
};

const Pair = struct {
    chain: Run = .{},
    dag: Run = .{},
};

fn indexOfU64(slice: []const u64, val: u64) !usize {
    for (slice, 0..) |item, i| if (item == val) return i;
    return error.InvalidGridValue;
}

fn groupIndex(p: usize, r: usize, d: usize, u: usize, k: usize) usize {
    return ((((p * rates.len + r) * delays.len + d) * ups.len + u) * kibs.len) + k;
}

fn meanSlice(vals: []const f64) f64 {
    var sum: f64 = 0;
    for (vals) |v| sum += v;
    return sum / @as(f64, @floatFromInt(vals.len));
}

fn stdevSlice(vals: []const f64, avg: f64) f64 {
    var ss: f64 = 0;
    for (vals) |v| {
        const diff = v - avg;
        ss += diff * diff;
    }
    return @sqrt(ss / @as(f64, @floatFromInt(vals.len - 1)));
}

pub fn summarizeBytes(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const grid = try allocator.alloc([seeds_count]Pair, groups_count);
    defer allocator.free(grid);
    for (grid) |*g| g.* = @splat(Pair{});

    var lines = std.mem.splitScalar(u8, input, '\n');
    const header = std.mem.trimEnd(u8, lines.next() orelse return error.EmptyInput, "\r");
    const expected_header = "policy,seed,rate,delay_ms,up,down,kib,mode,proposed,retained,duplicates,unique_after_sync,drain_ms,common_at_end,common_tps,block_bytes,wire_bytes";
    if (!std.mem.eql(u8, header, expected_header)) return error.InvalidHeader;

    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        var fields: [17][]const u8 = undefined;
        var it = std.mem.splitScalar(u8, line, ',');
        for (0..17) |fi| fields[fi] = it.next() orelse return error.MissingField;
        if (it.next() != null) return error.ExtraField;

        const p_idx: usize = if (std.mem.eql(u8, fields[0], "fifo"))
            0
        else if (std.mem.eql(u8, fields[0], "local"))
            1
        else
            return error.InvalidPolicy;

        const seed = try std.fmt.parseInt(u64, fields[1], 10);
        if (seed < 1 or seed > seeds_count) return error.InvalidSeed;
        const rate = try std.fmt.parseInt(u64, fields[2], 10);
        const delay = try std.fmt.parseInt(u64, fields[3], 10);
        const up = try std.fmt.parseInt(u64, fields[4], 10);
        const down = try std.fmt.parseInt(u64, fields[5], 10);
        const kib = try std.fmt.parseInt(u64, fields[6], 10);
        const mode = fields[7];
        const proposed = try std.fmt.parseInt(u64, fields[8], 10);
        const retained = try std.fmt.parseInt(u64, fields[9], 10);
        const duplicates = try std.fmt.parseInt(u64, fields[10], 10);
        const unique_after_sync = try std.fmt.parseInt(u64, fields[11], 10);
        const drain_ms = try std.fmt.parseInt(u64, fields[12], 10);
        const common_at_end = try std.fmt.parseInt(u64, fields[13], 10);
        const common_tps = try std.fmt.parseFloat(f64, fields[14]);
        const block_bytes = try std.fmt.parseInt(u64, fields[15], 10);
        const wire_bytes = try std.fmt.parseInt(u64, fields[16], 10);

        if (down != 2 * up) return error.InvalidBandwidthRatio;
        if (common_at_end > unique_after_sync or unique_after_sync > rate * 20) return error.InvalidTxCounts;
        if (@abs(common_tps - @as(f64, @floatFromInt(common_at_end)) / 20.0) > 1e-9) return error.InvalidTps;
        if ((duplicates + unique_after_sync) * 200 > block_bytes or block_bytes > proposed * kib * 1024) return error.InvalidBlockBytes;
        if (wire_bytes <= 7 * block_bytes) return error.InvalidWireBytes;

        const r_idx = try indexOfU64(&rates, rate);
        const d_idx = try indexOfU64(&delays, delay);
        const u_idx = try indexOfU64(&ups, up);
        const k_idx = try indexOfU64(&kibs, kib);
        const pair = &grid[groupIndex(p_idx, r_idx, d_idx, u_idx, k_idx)][seed - 1];

        const slot = if (std.mem.eql(u8, mode, "chain"))
            &pair.chain
        else if (std.mem.eql(u8, mode, "dag"))
            &pair.dag
        else
            return error.InvalidMode;

        if (slot.seen) return error.DuplicateEntry;
        slot.* = .{
            .seen = true,
            .proposed = proposed,
            .retained = retained,
            .duplicates = duplicates,
            .unique_after_sync = unique_after_sync,
            .drain_ms = drain_ms,
            .common_at_end = common_at_end,
            .common_tps = common_tps,
            .block_bytes = block_bytes,
            .wire_bytes = wire_bytes,
        };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "policy,input_tps,delay_ms,up_mbps,down_mbps,kib,chain_tps,dag_tps,gain_pct,delta_tps,ci95_low,ci95_high,dag_dup_pct,chain_drain_ms,dag_drain_ms,chain_mean_block_kib,dag_mean_block_kib,chain_load_pct,dag_load_pct,chain_bytes_per_tx,dag_bytes_per_tx,bytes_saved_pct\n");

    for (policies, 0..) |policy, p_idx| {
        for (rates, 0..) |rate, r_idx| {
            for (delays, 0..) |delay, d_idx| {
                for (ups, 0..) |up, u_idx| {
                    for (kibs, 0..) |kib, k_idx| {
                        const pairs = &grid[groupIndex(p_idx, r_idx, d_idx, u_idx, k_idx)];

                        var delta_arr: [seeds_count]f64 = undefined;
                        var dag_dup_arr: [seeds_count]f64 = undefined;
                        var chain_drain_arr: [seeds_count]f64 = undefined;
                        var dag_drain_arr: [seeds_count]f64 = undefined;
                        var chain_blk_arr: [seeds_count]f64 = undefined;
                        var dag_blk_arr: [seeds_count]f64 = undefined;
                        var chain_load_arr: [seeds_count]f64 = undefined;
                        var dag_load_arr: [seeds_count]f64 = undefined;

                        var chain_wire_sum: u128 = 0;
                        var dag_wire_sum: u128 = 0;
                        var chain_common_sum: u128 = 0;
                        var dag_common_sum: u128 = 0;

                        const denom_load = 8.0 * 20.0 * @as(f64, @floatFromInt(up)) * 1e6;

                        for (pairs, 0..) |pair, si| {
                            if (!pair.chain.seen or !pair.dag.seen) return error.IncompleteGrid;
                            const a = pair.chain;
                            const b = pair.dag;
                            if (a.proposed != b.proposed or b.proposed != b.retained) return error.MismatchedProposals;
                            if (a.duplicates != 0 or a.retained > a.proposed) return error.InvalidChainRetention;

                            delta_arr[si] = b.common_tps - a.common_tps;
                            dag_dup_arr[si] = 100.0 * @as(f64, @floatFromInt(b.duplicates)) /
                                @as(f64, @floatFromInt(b.duplicates + b.unique_after_sync));

                            chain_drain_arr[si] = @floatFromInt(a.drain_ms);
                            dag_drain_arr[si] = @floatFromInt(b.drain_ms);
                            chain_blk_arr[si] = @as(f64, @floatFromInt(a.block_bytes)) / @as(f64, @floatFromInt(a.proposed)) / 1024.0;
                            dag_blk_arr[si] = @as(f64, @floatFromInt(b.block_bytes)) / @as(f64, @floatFromInt(b.proposed)) / 1024.0;
                            chain_load_arr[si] = 100.0 * @as(f64, @floatFromInt(a.wire_bytes)) * 8.0 / denom_load;
                            dag_load_arr[si] = 100.0 * @as(f64, @floatFromInt(b.wire_bytes)) * 8.0 / denom_load;

                            chain_wire_sum += a.wire_bytes;
                            dag_wire_sum += b.wire_bytes;
                            chain_common_sum += a.common_at_end;
                            dag_common_sum += b.common_at_end;
                        }

                        const base = @as(f64, @floatFromInt(chain_common_sum)) / 400.0;
                        const dag_tps = @as(f64, @floatFromInt(dag_common_sum)) / 400.0;
                        const m = dag_tps - base;
                        const half = 2.093 * stdevSlice(&delta_arr, m) / @sqrt(@as(f64, seeds_count));
                        const gain_pct = 100.0 * m / base;

                        const a_bytes = @as(f64, @floatFromInt(chain_wire_sum)) / @as(f64, @floatFromInt(chain_common_sum));
                        const b_bytes = @as(f64, @floatFromInt(dag_wire_sum)) / @as(f64, @floatFromInt(dag_common_sum));
                        const saved = 100.0 * (1.0 - b_bytes / a_bytes);

                        try out.print(allocator, "{s},{d},{d},{d},{d},{d}", .{
                            policy, rate, delay, up, 2 * up, kib,
                        });
                        const metrics = [_]f64{
                            base,
                            dag_tps,
                            gain_pct,
                            m,
                            m - half,
                            m + half,
                            meanSlice(&dag_dup_arr),
                            meanSlice(&chain_drain_arr),
                            meanSlice(&dag_drain_arr),
                            meanSlice(&chain_blk_arr),
                            meanSlice(&dag_blk_arr),
                            meanSlice(&chain_load_arr),
                            meanSlice(&dag_load_arr),
                            a_bytes,
                            b_bytes,
                            saved,
                        };
                        for (metrics) |mv| {
                            try out.print(allocator, ",{d:.2}", .{mv});
                        }
                        try out.append(allocator, '\n');
                    }
                }
            }
        }
    }

    return out.toOwnedSlice(allocator);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var in_path: []const u8 = "network.csv";
    var out_path: ?[]const u8 = null;

    var ai: usize = 1;
    while (ai < args.len) : (ai += 1) {
        if ((std.mem.eql(u8, args[ai], "-o") or std.mem.eql(u8, args[ai], "--out")) and ai + 1 < args.len) {
            ai += 1;
            out_path = args[ai];
        } else {
            in_path = args[ai];
        }
    }

    const input = try std.Io.Dir.cwd().readFileAlloc(io, in_path, init.gpa, .unlimited);
    defer init.gpa.free(input);

    const summary = try summarizeBytes(init.gpa, input);
    defer init.gpa.free(summary);

    if (out_path) |p| {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = summary });
    }
    try std.Io.File.stdout().writeStreamingAll(io, summary);
}

test "mean and sample standard deviation match expected values" {
    const vals = [_]f64{ 2.0, 4.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0 };
    const m = meanSlice(&vals);
    try std.testing.expectApproxEqAbs(5.0, m, 1e-12);
    // Sample stdev = sqrt(32 / 7)
    try std.testing.expectApproxEqAbs(@sqrt(32.0 / 7.0), stdevSlice(&vals, m), 1e-12);
}

test "summarize rejects incomplete grid" {
    const bad = "policy,seed,rate,delay_ms,up,down,kib,mode,proposed,retained,duplicates,unique_after_sync,drain_ms,common_at_end,common_tps,block_bytes,wire_bytes\n";
    try std.testing.expectError(error.IncompleteGrid, summarizeBytes(std.testing.allocator, bad));
}
