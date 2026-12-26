const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size") orelse .fast;

    const ledger_exe = b.addExecutable(.{
        .name = "ledger",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/ledger.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(ledger_exe);

    const summarize_exe = b.addExecutable(.{
        .name = "summarize",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/summarize.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(summarize_exe);

    const fastbc_exe = b.addExecutable(.{
        .name = "fastbc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(fastbc_exe);

    // `zig build ledger`: run all 2,880 simulations and update network.csv + network_summary.csv
    const ledger_cmd = b.addRunArtifact(ledger_exe);
    ledger_cmd.addArgs(&.{ "--out", "network.csv", "network_summary.csv" });
    b.step("ledger", "Run all 2,880 paired simulations and update CSV outputs").dependOn(&ledger_cmd.step);

    // `zig build summarize`: validate network.csv and update network_summary.csv
    const summarize_cmd = b.addRunArtifact(summarize_exe);
    summarize_cmd.addArgs(&.{ "network.csv", "-o", "network_summary.csv" });
    b.step("summarize", "Validate network.csv and regenerate network_summary.csv").dependOn(&summarize_cmd.step);

    // `zig build run`: run the execution microbenchmark once
    const run_cmd = b.addRunArtifact(fastbc_exe);
    b.step("run", "Run the early DAG execution microbenchmark").dependOn(&run_cmd.step);

    // `zig build bench`: run 11 trials (drop first) and update results.csv
    const bench_cmd = b.addRunArtifact(fastbc_exe);
    bench_cmd.addArgs(&.{ "--bench", "--out", "results.csv" });
    b.step("bench", "Run 10-trial median execution benchmark and update results.csv").dependOn(&bench_cmd.step);

    // `zig build test`: run all unit tests across pure-Zig modules
    const test_step = b.step("test", "Run all unit tests");
    for ([_][]const u8{ "src/main.zig", "src/ledger.zig", "src/summarize.zig" }) |src| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(src),
                .target = target,
                .optimize = .debug,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }
}
