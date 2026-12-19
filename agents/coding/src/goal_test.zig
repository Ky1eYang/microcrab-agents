const std = @import("std");
const goal = @import("goal.zig");
const abi = @import("coding_abi");
const types = abi.types;

const MockSession = struct {
    next_response: []const u8 = "{\"status\":\"direct\",\"message\":\"No active Coding goal.\"}",
    next_error: ?types.SessionError = null,
    calls: usize = 0,
    last_args: []const u8 = "",

    pub fn eval(self: *MockSession, scratch: std.mem.Allocator, script: []const u8, args_json: ?[]const u8) types.Result([]const u8, types.SessionError) {
        _ = script;
        self.calls += 1;
        self.last_args = if (args_json) |a| (scratch.dupe(u8, a) catch "") else "";
        if (self.next_error) |err| {
            return .{ .err = err };
        }
        return .{ .ok = self.next_response };
    }
};

test "validateSlashInput enforces command name and idle-only boundary without keyword shortcuts" {
    try std.testing.expect(goal.validateSlashInput("goal", false) == null);
    try std.testing.expect(goal.validateSlashInput("other", false) != null);
    try std.testing.expect(goal.validateSlashInput("goal", true) != null);
}

test "catalog_specs retires fixed management keywords and uses neutral instruction arg" {
    try std.testing.expectEqual(@as(usize, 1), goal.catalog_specs.len);
    const spec = goal.catalog_specs[0];
    try std.testing.expectEqualStrings("goal", spec.name);
    try std.testing.expect(std.mem.indexOf(u8, spec.usage, "pause") == null);
    try std.testing.expect(std.mem.indexOf(u8, spec.usage, "resume") == null);
    try std.testing.expect(std.mem.indexOf(u8, spec.usage, "clear") == null);
    try std.testing.expect(std.mem.indexOf(u8, spec.usage, "status") == null);
    try std.testing.expect(!spec.allow_while_busy);
}

test "executeSlashWithSession passes batch coordinates and uses neutral directive phrasing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mock = MockSession{};
    const empty = goal.executeSlashWithSession(a, &mock, "goal", "", 1, 1, false, 0);
    try std.testing.expectEqualStrings("No active Coding goal.", empty.direct_ephemeral);

    mock.next_response =
        \\{"status":"continue","goal":{"id":"g_1234","status":"active","objective":"Analyze auth flow","constraints":["Read-only analysis"]}}
    ;
    const cont = goal.executeSlashWithSession(a, &mock, "goal", "Analyze auth flow", 2, 5, false, 1);
    try std.testing.expect(std.mem.indexOf(u8, cont.continue_llm.prompt, "[g_1234]") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, cont.continue_llm.prompt, "Analyze auth flow"));
    try std.testing.expect(std.mem.indexOf(u8, cont.continue_llm.prompt, "Read-only analysis") != null);
    try std.testing.expect(std.mem.indexOf(u8, cont.continue_llm.prompt, "file changes") == null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"batch_index\":1") != null);
}

test "handleTurnEnded forwards outcome code cleanly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mock = MockSession{ .next_response = "{\"action\":\"fenced_paused\"}" };
    const ok_res = goal.handleTurnEnded(a, &mock, 1);
    try std.testing.expect(ok_res == .ok);
    try std.testing.expectEqual(@as(usize, 1), mock.calls);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"outcome\":1") != null);

    var err_mock = MockSession{
        .next_error = .{ .code = .script_error, .message = "persist failed" },
    };
    const err_res = goal.handleTurnEnded(a, &err_mock, 1);
    try std.testing.expect(err_res == .err);
    const ev_fail = goal.recordToolEvidence(a, &err_mock, .{
        .tool = "read",
        .kind = "inspect",
        .scope = "a.txt",
        .outcome = "ok",
    });
    try std.testing.expect(ev_fail != null);
    try std.testing.expectEqualStrings("goal_evidence_failed", ev_fail.?.code);

    const secondary_only = goal.mergeToolFailure(a, null, ev_fail);
    try std.testing.expectEqualStrings("goal_evidence_failed", secondary_only.?.code);
    const primary: types.ToolFailure = .{ .kind = .failed, .code = "exec_failed", .message = "boom", .retryable = false };
    const primary_only = goal.mergeToolFailure(a, primary, null);
    try std.testing.expectEqualStrings("boom", primary_only.?.message);
    const merged = goal.mergeToolFailure(a, primary, ev_fail).?;
    try std.testing.expectEqualStrings("exec_failed", merged.code);
    try std.testing.expect(std.mem.indexOf(u8, merged.message, "goal_evidence_failed") != null);
}

test "sanitizeBoundedUtf8 respects UTF-8 codepoint boundaries and removes control chars" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try goal.sanitizeBoundedUtf8(a, "hello\x00world中文测试", 14);
    try std.testing.expect(out.len <= 14);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    try std.testing.expect(std.mem.indexOfScalar(u8, out, 0) == null);
}

test "recordTextToolEvidence sanitizes arguments and extracts scope and short hash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var mock = MockSession{ .next_response = "{\"recorded\":true}" };
    const r1_err = goal.recordTextToolEvidence(
        a,
        &mock,
        "read",
        "{\"path\":\"src/secret_ignored_arg_check.rs\",\"offset_line\":1}",
        "{\"content\":\"secret file content should not leak\",\"file_hash\":\"fv_0123456789abcdef\"}",
        null,
    );
    try std.testing.expect(r1_err == null);
    try std.testing.expectEqual(@as(usize, 1), mock.calls);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"kind\":\"inspect\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"scope\":\"src/secret_ignored_arg_check.rs\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"resource_version\":\"fv_0123456789abcdef\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "secret file content") == null);

    const r2_err = goal.recordTextToolEvidence(
        a,
        &mock,
        "apply_patch",
        "{\"patch\":\"huge body\"}",
        "{\"complete\":false,\"receipts\":[{\"paths\":[\"a.txt\"],\"status\":\"failed\"}]}",
        null,
    );
    try std.testing.expect(r2_err == null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"kind\":\"mutate\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "\"outcome\":\"failed\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.last_args, "huge body") == null);
}

test "goal starts directly and asks only for completion at turn end" {
    try std.testing.expect(std.mem.indexOf(u8, goal.slash_script, "session::decision") == null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, goal.eval_script, "session::decision("));
    try std.testing.expect(std.mem.indexOf(u8, goal.eval_script, "goal_intent") == null);
    inline for (.{ "completed", "incomplete" }) |label| {
        try std.testing.expect(std.mem.indexOf(u8, goal.eval_script, "label: \"" ++ label ++ "\"") != null);
    }
}
