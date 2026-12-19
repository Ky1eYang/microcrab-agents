//! Coding persistent `/goal` slash command, stop fence, and `before-turn-complete` evaluator.
const std = @import("std");
const abi = @import("coding_abi");
const types = abi.types;
const Allocator = std.mem.Allocator;

pub const common_script = @embedFile("scripts/goal_common.rhai");
pub const slash_script = common_script ++ "\n" ++ @embedFile("scripts/goal_slash.rhai");
pub const turn_ended_script = common_script ++ "\n" ++ @embedFile("scripts/goal_turn_ended.rhai");
pub const evidence_script = common_script ++ "\n" ++ @embedFile("scripts/goal_evidence.rhai");
pub const eval_script = common_script ++ "\n" ++ @embedFile("scripts/goal_eval.rhai");

pub const catalog_args = [_]types.SlashArgSpec{
    .{
        .name = "instruction",
        .description = "New objective to start or replace the current goal. Omit to view status.",
        .required = false,
    },
};

pub const catalog_specs = [_]types.SlashCommandSpec{
    .{
        .name = "goal",
        .description = "Start, replace or inspect the Session's persistent Coding goal.",
        .usage = "/goal [<objective>]",
        .args = &catalog_args,
        .allow_while_busy = false,
    },
};

pub const WakeDispositionSummary = struct {
    requested: bool = false,
    enqueued: bool = false,
    veto: ?[]const u8 = null,
    epoch_id: u64 = 0,
    turn_id: u64 = 0,
};

pub const GoalRecord = struct {
    id: []const u8,
    status: []const u8,
    objective: []const u8,
    constraints: []const []const u8 = &.{},
    reason: []const u8 = "",
    blocker: []const u8 = "",
    verified_progress: []const []const u8 = &.{},
    last_wake_disposition: ?WakeDispositionSummary = null,
};

pub const SlashEvalResult = struct {
    status: []const u8,
    message: ?[]const u8 = null,
    goal: ?GoalRecord = null,
};

pub const SlashOutcome = union(enum) {
    direct_ephemeral: []const u8,
    continue_llm: struct {
        prompt: []const u8,
        preamble: ?[]const u8 = null,
    },
    rejected: []const u8,
    err: []const u8,
};

fn trimAsciiAndControl(raw: []const u8) []const u8 {
    return std.mem.trim(u8, raw, " \t\r\n");
}

pub fn validateSlashInput(
    name: []const u8,
    session_busy: bool,
) ?[]const u8 {
    if (!std.mem.eql(u8, name, "goal")) {
        return "Unknown Coding slash command; only /goal is supported.";
    }
    if (session_busy) {
        return "/goal is idle-only; wait for the current turn to settle.";
    }
    return null;
}

pub fn sanitizeBoundedUtf8(scratch: Allocator, raw: []const u8, max_bytes: usize) ![]const u8 {
    var out = std.ArrayList(u8).init(scratch);
    var it = (std.unicode.Utf8View.init(raw) catch return try scratch.dupe(u8, "goal")).iterator();
    while (it.nextCodepointSlice()) |cp| {
        const c = std.unicode.utf8Decode(cp) catch continue;
        if (c < 0x20 or c == 0x7f) {
            if (out.items.len + 1 > max_bytes) break;
            try out.append(' ');
            continue;
        }
        if (out.items.len + cp.len > max_bytes) break;
        try out.appendSlice(cp);
    }
    return std.mem.trim(u8, out.items, " ");
}

pub fn formatStatus(scratch: Allocator, goal_opt: ?GoalRecord) ![]const u8 {
    const g = goal_opt orelse return try scratch.dupe(u8, "No active Coding goal.");
    var buf = std.ArrayList(u8).init(scratch);
    const w = buf.writer();
    try w.print("Coding goal [{s}] ({s})\nObjective: {s}", .{
        g.id,
        g.status,
        g.objective,
    });
    if (g.reason.len > 0) {
        try w.print("\nReason: {s}", .{g.reason});
    }
    if (g.blocker.len > 0) {
        try w.print("\nBlocker: {s}", .{g.blocker});
    }
    if (g.last_wake_disposition) |wake| {
        if (wake.veto) |veto| {
            try w.print("\nLast wake disposition: vetoed ({s})", .{veto});
        }
    }
    if (g.constraints.len > 0) {
        try w.print("\nConstraints:", .{});
        for (g.constraints) |c| {
            try w.print("\n- {s}", .{c});
        }
    }
    if (g.verified_progress.len > 0) {
        try w.print("\nVerified steps ({d}):", .{g.verified_progress.len});
        for (g.verified_progress) |step| {
            try w.print("\n- {s}", .{step});
        }
    }
    return buf.items;
}

pub fn formatDirective(scratch: Allocator, g: GoalRecord) ![]const u8 {
    var buf = std.ArrayList(u8).init(scratch);
    const w = buf.writer();
    try w.print("Start persistent Coding goal [{s}].\nObjective: {s}", .{
        g.id,
        g.objective,
    });
    if (g.constraints.len > 0) {
        try w.print("\nConstraints:", .{});
        for (g.constraints) |c| {
            try w.print("\n- {s}", .{c});
        }
    }
    try w.writeAll("\nRequirements: Follow the user's objective and constraints. Respect requested turn boundaries and give only this turn's reply. Use tools only when needed. Preserve unrelated work.");
    return buf.items;
}

pub fn executeSlashWithSession(
    scratch: Allocator,
    session_impl: anytype,
    name: []const u8,
    raw_args: []const u8,
    epoch_id: u64,
    turn_id: u64,
    session_busy: bool,
    batch_index: u32,
) SlashOutcome {
    if (validateSlashInput(name, session_busy)) |reject_msg| {
        return .{ .rejected = reject_msg };
    }

    const args_json = std.json.stringifyAlloc(scratch, .{
        .raw_args = trimAsciiAndControl(raw_args),
        .epoch_id = epoch_id,
        .turn_id = turn_id,
        .batch_index = batch_index,
    }, .{}) catch |err| return .{ .err = @errorName(err) };

    const raw_reply = switch (session_impl.eval(scratch, slash_script, args_json)) {
        .ok => |ok| ok,
        .err => |failure| return .{ .err = failure.message },
    };

    const res = std.json.parseFromSliceLeaky(SlashEvalResult, scratch, raw_reply, .{ .ignore_unknown_fields = true }) catch |err| {
        return .{ .err = @errorName(err) };
    };

    if (std.mem.eql(u8, res.status, "summary")) {
        return .{ .direct_ephemeral = formatStatus(scratch, res.goal) catch |err| return .{ .err = @errorName(err) } };
    }
    if (std.mem.eql(u8, res.status, "direct")) {
        const message = res.message orelse return .{ .err = "missing direct goal message" };
        return .{ .direct_ephemeral = message };
    }
    if (std.mem.eql(u8, res.status, "continue")) {
        const g = res.goal orelse return .{ .err = "missing goal payload in script response" };
        return .{
            .continue_llm = .{
                .prompt = formatDirective(scratch, g) catch |err| return .{ .err = @errorName(err) },
                .preamble = null,
            },
        };
    }
    return .{ .err = "unknown slash script response status" };
}

pub fn mergeToolFailure(
    scratch: Allocator,
    primary: ?types.ToolFailure,
    secondary: ?types.ToolFailure,
) ?types.ToolFailure {
    const first = primary orelse return secondary;
    const second = secondary orelse return first;
    const msg = std.fmt.allocPrint(scratch, "{s} ({s}: {s})", .{ first.message, second.code, second.message }) catch first.message;
    return .{
        .kind = first.kind,
        .code = first.code,
        .message = msg,
        .retryable = first.retryable,
    };
}

pub fn handleTurnEnded(
    scratch: Allocator,
    session_impl: anytype,
    outcome: u32,
) types.Result(void, types.LifecycleFailure) {
    const payload = std.json.stringifyAlloc(scratch, .{
        .outcome = outcome,
    }, .{}) catch |err| return .{ .err = .{ .code = "goal_turn_ended_encode", .message = @errorName(err) } };
    return switch (session_impl.eval(scratch, turn_ended_script, payload)) {
        .ok => .{ .ok = {} },
        .err => |failure| .{ .err = .{ .code = @tagName(failure.code), .message = failure.message } },
    };
}

pub const ToolEvidenceInput = struct {
    tool: []const u8,
    kind: []const u8,
    scope: []const u8,
    outcome: []const u8,
    resource_version: ?[]const u8 = null,
    process_id: ?u64 = null,
    summary: []const u8 = "",
};

fn evidenceFailure(message: []const u8) types.ToolFailure {
    return .{
        .kind = .failed,
        .code = "goal_evidence_failed",
        .message = message,
        .retryable = false,
    };
}

pub fn recordToolEvidence(
    scratch: Allocator,
    session_impl: anytype,
    input: ToolEvidenceInput,
) ?types.ToolFailure {
    const clean_scope = sanitizeBoundedUtf8(scratch, if (input.scope.len > 0) input.scope else input.tool, 160) catch |err| {
        return evidenceFailure(@errorName(err));
    };
    const clean_summary = sanitizeBoundedUtf8(scratch, input.summary, 160) catch |err| {
        return evidenceFailure(@errorName(err));
    };
    const clean_version: ?[]const u8 = if (input.resource_version) |v|
        (if (v.len > 0) (sanitizeBoundedUtf8(scratch, v, 80) catch null) else null)
    else
        null;
    const payload = std.json.stringifyAlloc(scratch, .{
        .tool = input.tool,
        .kind = input.kind,
        .scope = clean_scope,
        .outcome = input.outcome,
        .resource_version = clean_version,
        .process_id = input.process_id,
        .summary = clean_summary,
    }, .{}) catch |err| {
        return evidenceFailure(@errorName(err));
    };
    switch (session_impl.eval(scratch, evidence_script, payload)) {
        .ok => return null,
        .err => |failure| return evidenceFailure(failure.message),
    }
}

fn parseJsonObject(scratch: Allocator, json_text: []const u8) ?std.json.ObjectMap {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, json_text, .{}) catch return null;
    return switch (parsed) {
        .object => |obj| obj,
        else => null,
    };
}

fn objectFieldString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn objectFieldBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

fn summarizeApplyPatchOutcome(
    scratch: Allocator,
    ok_content: ?[]const u8,
    failure_code: ?[]const u8,
) struct { scope: []const u8, outcome: []const u8, version: ?[]const u8, summary: []const u8 } {
    if (failure_code) |code| {
        return .{ .scope = "apply_patch", .outcome = "failed", .version = null, .summary = code };
    }
    const content = ok_content orelse return .{ .scope = "apply_patch", .outcome = "ok", .version = null, .summary = "ok" };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, content, .{}) catch {
        return .{ .scope = "apply_patch", .outcome = "ok", .version = null, .summary = "ok" };
    };
    if (parsed != .object) return .{ .scope = "apply_patch", .outcome = "ok", .version = null, .summary = "ok" };
    const complete = if (parsed.object.get("complete")) |v| (v == .bool and v.bool) else true;
    var scopes = std.ArrayList(u8).init(scratch);
    var last_hash: ?[]const u8 = null;
    var has_failed_receipt = false;
    var count: usize = 0;
    if (parsed.object.get("receipts")) |r_val| {
        if (r_val == .array) {
            for (r_val.array.items) |item| {
                if (item != .object) continue;
                if (item.object.get("status")) |st| {
                    if (st == .string and (std.mem.eql(u8, st.string, "failed") or std.mem.eql(u8, st.string, "uncertain"))) {
                        has_failed_receipt = true;
                    }
                }
                if (item.object.get("outcome")) |out_v| {
                    if (out_v == .object) {
                        if (out_v.object.get("file_hash")) |fh| {
                            if (fh == .string) last_hash = fh.string;
                        }
                    }
                }
                if (item.object.get("paths")) |p_arr| {
                    if (p_arr == .array and p_arr.array.items.len > 0 and p_arr.array.items[0] == .string and count < 3) {
                        if (scopes.items.len > 0) scopes.appendSlice(", ") catch {};
                        scopes.appendSlice(p_arr.array.items[0].string) catch {};
                        count += 1;
                    }
                }
            }
        }
    }
    const scope = if (scopes.items.len > 0) scopes.items else "apply_patch";
    if (!complete or has_failed_receipt) {
        return .{ .scope = scope, .outcome = "failed", .version = last_hash, .summary = "partial_or_failed" };
    }
    return .{ .scope = scope, .outcome = "ok", .version = last_hash, .summary = "complete" };
}

pub fn recordTextToolEvidence(
    scratch: Allocator,
    session_impl: anytype,
    name: []const u8,
    arguments: []const u8,
    ok_content: ?[]const u8,
    failure_code: ?[]const u8,
) ?types.ToolFailure {
    if (std.mem.eql(u8, name, "apply_patch")) {
        const patch = summarizeApplyPatchOutcome(scratch, ok_content, failure_code);
        return recordToolEvidence(scratch, session_impl, .{
            .tool = name,
            .kind = "mutate",
            .scope = patch.scope,
            .outcome = patch.outcome,
            .resource_version = patch.version,
            .summary = patch.summary,
        });
    }

    const kind: []const u8 = if (std.mem.eql(u8, name, "read"))
        "inspect"
    else if (std.mem.eql(u8, name, "glob") or std.mem.eql(u8, name, "grep"))
        "search"
    else if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "patch"))
        "mutate"
    else
        "execute";

    const args_obj = parseJsonObject(scratch, arguments);
    const scope = if (args_obj) |obj|
        objectFieldString(obj, "path") orelse objectFieldString(obj, "root") orelse name
    else
        name;

    if (failure_code) |code| {
        return recordToolEvidence(scratch, session_impl, .{
            .tool = name,
            .kind = kind,
            .scope = scope,
            .outcome = "failed",
            .summary = code,
        });
    }

    const ok_obj = if (ok_content) |c| parseJsonObject(scratch, c) else null;
    const version = if (ok_obj) |obj| objectFieldString(obj, "file_hash") else null;
    const summary: []const u8 = if (ok_obj) |obj| blk: {
        if (objectFieldBool(obj, "changed") == false) break :blk "unchanged";
        if (objectFieldBool(obj, "truncated") == true) break :blk "ok_truncated";
        break :blk "ok";
    } else "ok";

    return recordToolEvidence(scratch, session_impl, .{
        .tool = name,
        .kind = kind,
        .scope = scope,
        .outcome = "ok",
        .resource_version = version,
        .summary = summary,
    });
}

pub fn evaluateBeforeTurnComplete(
    scratch: Allocator,
    session_impl: anytype,
) types.Result(void, types.LifecycleFailure) {
    return switch (session_impl.eval(scratch, eval_script, null)) {
        .ok => .{ .ok = {} },
        .err => |failure| .{ .err = .{ .code = @tagName(failure.code), .message = failure.message } },
    };
}
