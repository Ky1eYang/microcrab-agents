const std = @import("std");
const catalog = @import("catalog.zig");
const shell = @import("shell.zig");
const support = @import("shell_support.zig");
const types = @import("coding_abi").types;
const equal = std.testing.expectEqual;
const string = std.testing.expectEqualStrings;
const expect = std.testing.expect;

fn fixtureHost(os_family: @TypeOf(@as(catalog.HostInfo, undefined).os_family), sh: []const u8) catalog.HostInfo {
    return .{
        .os_family = os_family,
        .os = if (os_family == .windows) "windows" else "linux",
        .arch = "x86_64",
        .shell = sh,
        .path_separator = if (os_family == .windows) "\\" else "/",
        .newline = if (os_family == .windows) "\r\n" else "\n",
        .capabilities = &.{"process"},
    };
}

test "shell parseArgs rejects invalid JSON, NULs, unknown fields, and out-of-range yield_ms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    for ([_][]const u8{
        "null",                                   "{}",                                     "{\"command\":\"\"}",                   "{\"command\":\"x\\u0000y\"}",            "{\"command\":[65]}",
        "{\"command\":\"x\",\"command\":\"y\"}",  "{\"command\":\"x\",\"shell\":\"init\"}", "{\"command\":\"x\",\"cwd\":null}",     "{\"command\":\"x\",\"cwd\":\"\"}",       "{\"command\":\"x\",\"yield_ms\":null}",
        "{\"command\":\"x\",\"yield_ms\":60001}", "{\"command\":\"x\",\"yield_ms\":-0}",    "{\"command\":\"x\",\"yield_ms\":0.0}", "{\"command\":\"x\",\"yield_ms\":\"0\"}",
    }) |invalid_args| {
        const res = shell.parseArgs(scratch, invalid_args);
        try expect(res == .err);
        try string("invalid_request", res.err.code);
    }

    const ok = shell.parseArgs(scratch, "{\"command\":\"echo hi\",\"cwd\":\"sub\",\"yield_ms\":250}");
    try expect(ok == .ok);
    try string("echo hi", ok.ok.command.value);
    try string("sub", ok.ok.cwd.value.?);
    try equal(@as(u64, 250), ok.ok.yield_ms.value);

    const def = shell.parseArgs(scratch, "{\"command\":\"pwd\"}");
    try expect(def == .ok);
    try equal(@as(u64, 1000), def.ok.yield_ms.value);
    try expect(def.ok.cwd.value == null);
}

test "buildProcessSpec wraps Windows pwsh UTF-8 preamble and uses -c on Unix/Other" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const win_spec = try shell.buildProcessSpec(scratch, fixtureHost(.windows, "pwsh.exe"), "echo 1", "dir");
    try string("pwsh.exe", win_spec.program);
    try equal(@as(usize, 5), win_spec.args.len);
    try string("-NoLogo", win_spec.args[0]);
    try string("-Command", win_spec.args[3]);
    try expect(std.mem.indexOf(u8, win_spec.args[4], "[Console]::OutputEncoding") != null);
    try expect(std.mem.endsWith(u8, win_spec.args[4], "\necho 1"));
    try string("dir", win_spec.cwd.?);
    try equal(types.CaptureMode.pipes, win_spec.capture);

    const unix_spec = try shell.buildProcessSpec(scratch, fixtureHost(.unix, "bash"), "ls -la", null);
    try string("bash", unix_spec.program);
    try equal(@as(usize, 2), unix_spec.args.len);
    try string("-c", unix_spec.args[0]);
    try string("ls -la", unix_spec.args[1]);
    try expect(unix_spec.cwd == null);
}

test "terminalFailure and hostFailure map process states and HostError categories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    try expect(shell.terminalFailure(scratch, .{ .running = {} }) == null);
    try expect(shell.terminalFailure(scratch, .{ .exited = .{ .code = 0, .signal = null } }) == null);

    const nonzero = shell.terminalFailure(scratch, .{ .exited = .{ .code = 17, .signal = null } }).?;
    try string("failed", nonzero.code);
    try string("Process exited with code 17", nonzero.message);

    const proc_fail = shell.terminalFailure(scratch, .{ .failed = "backend producer failed" }).?;
    try string("backend producer failed", proc_fail.message);

    const to = support.hostFailure(.{ .category = .timeout, .retryable = true, .message = "host timeout" });
    try equal(@TypeOf(to.kind).timeout, to.kind);
    try string("timeout", to.code);
    try expect(!to.retryable);
}

test "lossyUtf8, processErrorToFailure, and shortOutcomeJson preserve Coding diagnostics" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const lossy = try shell.lossyUtf8(scratch, &.{ 'a', 0xff, 'b' });
    try expect(std.unicode.utf8ValidateSlice(lossy));
    try string("a\u{FFFD}b", lossy);

    const startup = shell.processErrorToFailure(.{
        .stage = .spawn,
        .host = .{ .category = .timeout, .retryable = true, .message = "spawn timed out" },
    });
    try equal(@TypeOf(startup.kind).timeout, startup.kind);
    try string("startup_timeout", startup.code);

    const wait_to = shell.processErrorToFailure(.{
        .stage = .wait_for_state,
        .host = .{ .category = .timeout, .retryable = true, .message = "wait timed out" },
    });
    try equal(@TypeOf(wait_to.kind).timeout, wait_to.kind);
    try string("timeout", wait_to.code);

    const payload = try shell.shortOutcomeJson(scratch, .{
        .exit_code = 0,
        .failed_message = null,
        .stdout = &.{ 'o', 0x80, 'k' },
        .stderr = "",
    });
    try expect(std.unicode.utf8ValidateSlice(payload));
    try string("{\"exit_code\":0,\"stderr\":\"\",\"stdout\":\"o\u{FFFD}k\"}", payload);
}
