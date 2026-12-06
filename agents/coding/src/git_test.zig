const std = @import("std");
const git = @import("git.zig");
const types = @import("coding_abi").types;
const equal = std.testing.expectEqual;
const string = std.testing.expectEqualStrings;
const expect = std.testing.expect;

fn specFor(scratch: std.mem.Allocator, json_args: []const u8) !types.Result(types.ProcessSpec, types.ToolFailure) {
    const parsed = switch (git.parseArgs(scratch, json_args)) {
        .ok => |v| v,
        .err => |f| return .{ .err = f },
    };
    return try git.buildProcessSpec(scratch, parsed);
}

test "git parseArgs rejects invalid commands, missing or stray operation, NULs, and leading dashes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    for ([_][]const u8{
        "null",
        "{}",
        "{\"command\":\"clean\"}",
        "{\"command\":\"branch\"}",
        "{\"command\":\"worktree\"}",
        "{\"command\":\"status\",\"operation\":\"list\"}",
        "{\"command\":\"branch\",\"operation\":\"bogus\"}",
        "{\"command\":\"diff\",\"base\":\"--ext-diff\"}",
        "{\"command\":\"status\",\"cwd\":\"sub\\u0000\"}",
        "{\"command\":\"status\",\"extra_args\":[\"--help\"]}",
        "{\"command\":\"status\",\"yield_ms\":60001}",
        "{\"command\":\"blame\",\"paths\":[\"a.zig\"],\"line_range\":\"1,/eval/\"}",
    }) |bad| {
        const res = try specFor(scratch, bad);
        try expect(res == .err);
        try string("invalid_request", res.err.code);
    }
}

test "git buildProcessSpec emits expected argv and path separators across subcommands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    {
        const spec = (try specFor(scratch, "{\"command\":\"status\",\"short\":true,\"paths\":[\"src/main.zig\"]}")).ok;
        try string("git", spec.program);
        try string("status", spec.args[0]);
        try string("--short", spec.args[1]);
        try string("--", spec.args[2]);
        try string("src/main.zig", spec.args[3]);
    }

    {
        const spec = (try specFor(scratch, "{\"command\":\"branch\",\"operation\":\"create\",\"branch\":\"feat/git\",\"start_point\":\"main\"}")).ok;
        try string("branch", spec.args[0]);
        try string("feat/git", spec.args[1]);
        try string("main", spec.args[2]);
    }

    {
        const spec = (try specFor(scratch, "{\"command\":\"worktree\",\"operation\":\"add\",\"path\":\"../wt\",\"create_branch\":true,\"branch\":\"wt-branch\",\"start_point\":\"HEAD\"}")).ok;
        try string("worktree", spec.args[0]);
        try string("add", spec.args[1]);
        try string("-b", spec.args[2]);
        try string("wt-branch", spec.args[3]);
        try string("../wt", spec.args[4]);
        try string("HEAD", spec.args[5]);
    }

    {
        const spec = (try specFor(scratch, "{\"command\":\"commit\",\"amend\":true,\"all\":true}")).ok;
        try string("commit", spec.args[0]);
        try string("--all", spec.args[1]);
        try string("--amend", spec.args[2]);
        try string("--no-edit", spec.args[3]);
    }

    {
        const spec = (try specFor(scratch, "{\"command\":\"init\",\"branch\":\"main\"}")).ok;
        try string("init", spec.args[0]);
        try string("--initial-branch", spec.args[1]);
        try string("main", spec.args[2]);
    }

    {
        const spec = (try specFor(scratch, "{\"command\":\"blame\",\"path\":\"a.zig\",\"line_range\":\"10,+5\"}")).ok;
        try string("blame", spec.args[0]);
        try string("-L", spec.args[1]);
        try string("10,+5", spec.args[2]);
        try string("--", spec.args[3]);
        try string("a.zig", spec.args[4]);
    }
}

test "git env disables terminal prompts and defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const parsed = git.parseArgs(scratch, "{\"command\":\"fetch\",\"prune\":true}").ok;
    try equal(@as(u64, git.default_yield_ms), parsed.yield_ms.value);
    const spec = (try git.buildProcessSpec(scratch, parsed)).ok;
    try equal(@as(usize, 2), spec.env.len);
    try string("GIT_TERMINAL_PROMPT", spec.env[0].key);
    try string("0", spec.env[0].value);
}
