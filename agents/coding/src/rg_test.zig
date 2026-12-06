const std = @import("std");
const rg = @import("rg.zig");
const abi = @import("coding_abi");
const equal = std.testing.expectEqual;
const string = std.testing.expectEqualStrings;
const expect = std.testing.expect;

test "rg parseArgs rejects missing pattern, mutually exclusive case flags, and bad limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    for ([_][]const u8{
        "null",
        "{}",
        "{\"output_mode\":\"content\"}",
        "{\"pattern\":\"foo\",\"ignore_case\":true,\"smart_case\":true}",
        "{\"pattern\":\"foo\",\"max_filesize\":\"--exec\"}",
        "{\"pattern\":\"foo\",\"type\":[\"-bad\"]}",
        "{\"pattern\":\"foo\",\"sort\":\"size\"}",
        "{\"pattern\":\"foo\",\"yield_ms\":60001}",
        "{\"pattern\":\"foo\",\"pre\":\"echo\"}",
    }) |bad| {
        const res = rg.parseArgs(scratch, bad);
        try expect(res == .err);
        try string("invalid_request", res.err.code);
    }

    const files_ok = rg.parseArgs(scratch, "{\"output_mode\":\"files\",\"glob\":[\"*.zig\",\"!zig-out/**\"]}");
    try expect(files_ok == .ok);
}

test "rg buildProcessSpec prepends --no-config --color=never and maps modes and filters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = rg.parseArgs(scratch, "{\"pattern\":\"-foo\",\"fixed_strings\":true,\"smart_case\":true,\"glob\":[\"*.rs\",\"!target/**\"],\"context\":2,\"paths\":[\"src\"]}").ok;
    const spec = try rg.buildProcessSpec(scratch, parsed);
    try string("rg", spec.program);
    try string("--no-config", spec.args[0]);
    try string("--color=never", spec.args[1]);
    try string("--line-number", spec.args[2]);
    try string("--no-heading", spec.args[3]);

    var saw_e = false;
    var saw_sep = false;
    for (spec.args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "-e") and i + 1 < spec.args.len and std.mem.eql(u8, spec.args[i + 1], "-foo")) saw_e = true;
        if (std.mem.eql(u8, arg, "--") and i + 1 < spec.args.len and std.mem.eql(u8, spec.args[i + 1], "src")) saw_sep = true;
    }
    try expect(saw_e);
    try expect(saw_sep);
}

test "rg treats exit 1 as normal non-match success and exit 2 as ToolFailure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const no_match: abi.process_runner.ShortResult = .{
        .exit_code = 1,
        .failed_message = null,
        .stdout = "",
        .stderr = "",
    };
    try expect(rg.shortOutcomeFailure(scratch, no_match) == null);
    const json = try rg.shortOutcomeJson(scratch, no_match);
    try expect(std.mem.indexOf(u8, json, "\"matched\":false") != null);

    const err_res: abi.process_runner.ShortResult = .{
        .exit_code = 2,
        .failed_message = null,
        .stdout = "",
        .stderr = "regex parse error",
    };
    const failure = rg.shortOutcomeFailure(scratch, err_res).?;
    try string("failed", failure.code);
    try equal(@as(i32, 2), err_res.exit_code.?);
}
