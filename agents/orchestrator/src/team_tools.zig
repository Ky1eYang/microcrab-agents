//! Orchestrator `subagent_*` tool handlers backed by deterministic Rhai topology scripts.
const std = @import("std");
const abi = @import("orchestrator_abi");
const topology = @import("topology.zig");
const rhai = @import("rhai_emit.zig");
const types = abi.types;
const invocation = abi.invocation;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn fail(code: []const u8, message: []const u8) types.ToolFailure {
    return .{ .kind = .failed, .code = code, .message = message, .retryable = false };
}

fn evalRhai(output: invocation.Invocation, scratch: Allocator, script: []const u8, args_json: ?[]const u8) void {
    switch (abi.session.eval(scratch, script, args_json)) {
        .ok => |result_json| output.returnInvokeFinal(result_json),
        .err => |err| {
            const kind: @TypeOf(@as(types.ToolFailure, undefined).kind) = switch (err.code) {
                .cancelled => .cancelled,
                else => .failed,
            };
            output.returnFailure(.{
                .kind = kind,
                .code = @tagName(err.code),
                .message = err.message,
                .retryable = false,
            });
        },
    }
}

fn parseObject(scratch: Allocator, raw: []const u8) types.Result(std.json.ObjectMap, types.ToolFailure) {
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw, .{}) catch {
        return .{ .err = fail("invalid_request", "Tool arguments must be valid JSON.") };
    };
    if (parsed != .object) return .{ .err = fail("invalid_request", "Tool arguments must be a JSON object.") };
    return .{ .ok = parsed.object };
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn optU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

pub fn handleDeployTopology(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const args_json = switch (topology.compileDeployArgs(scratch, raw_args)) {
        .ok => |json| json,
        .err => |err| return output.returnFailure(fail(err.code, err.message)),
    };
    evalRhai(output, scratch, rhai.deploy_topology_script, args_json);
}

pub fn handleLink(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const action = optString(obj, "action") orelse return output.returnFailure(fail("invalid_request", "action ('link' or 'unlink') is required."));
    if (!std.mem.eql(u8, action, "link") and !std.mem.eql(u8, action, "unlink")) {
        return output.returnFailure(fail("invalid_request", "action must be 'link' or 'unlink'."));
    }
    const direction = optString(obj, "direction") orelse "bidirectional";
    if (!std.mem.eql(u8, direction, "bidirectional") and !std.mem.eql(u8, direction, "directed")) {
        return output.returnFailure(fail("invalid_request", "direction must be 'bidirectional' or 'directed'."));
    }
    const from_role = optString(obj, "from_role");
    const from_agent_id = optString(obj, "from_agent_id");
    const to_role = optString(obj, "to_role");
    const to_agent_id = optString(obj, "to_agent_id");
    if ((from_role == null and from_agent_id == null) or (to_role == null and to_agent_id == null)) {
        return output.returnFailure(fail("invalid_request", "Provide from_role/from_agent_id and to_role/to_agent_id."));
    }
    const encoded = std.json.stringifyAlloc(scratch, .{
        .action = action,
        .from_role = from_role,
        .from_agent_id = from_agent_id,
        .to_role = to_role,
        .to_agent_id = to_agent_id,
        .direction = direction,
    }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory encoding link args."));
    evalRhai(output, scratch, rhai.link_script, encoded);
}

pub fn handleDispatch(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const role = optString(obj, "role");
    const agent_id = optString(obj, "agent_id");
    if (role == null and agent_id == null) {
        return output.returnFailure(fail("invalid_request", "subagent_dispatch requires role or agent_id."));
    }
    const channel = optString(obj, "channel") orelse "follow_up";
    if (!std.mem.eql(u8, channel, "follow_up") and !std.mem.eql(u8, channel, "message")) {
        return output.returnFailure(fail("invalid_request", "channel must be 'follow_up' or 'message'."));
    }
    const text = optString(obj, "input") orelse optString(obj, "body") orelse {
        return output.returnFailure(fail("invalid_request", "subagent_dispatch requires input or body."));
    };
    if (std.mem.trim(u8, text, " \t\r\n").len == 0 or text.len > 8192) {
        return output.returnFailure(fail("invalid_request", "Dispatch text must be nonempty and <= 8192 bytes."));
    }
    const intent = optString(obj, "intent") orelse "send";
    if (!std.mem.eql(u8, intent, "send") and !std.mem.eql(u8, intent, "reply")) {
        return output.returnFailure(fail("invalid_request", "intent must be 'send' or 'reply'."));
    }
    const exchange_id = optString(obj, "exchange_id");
    if (std.mem.eql(u8, intent, "reply") and (exchange_id == null or exchange_id.?.len == 0)) {
        return output.returnFailure(fail("invalid_request", "intent='reply' requires exchange_id."));
    }
    const references = obj.get("references");

    var map = std.json.ObjectMap.init(scratch);
    if (role) |r| map.put("role", Value{ .string = r }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    if (agent_id) |a| map.put("agent_id", Value{ .string = a }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("channel", Value{ .string = channel }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("text", Value{ .string = text }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("intent", Value{ .string = intent }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    if (exchange_id) |ex| map.put("exchange_id", Value{ .string = ex }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    if (references) |refs| map.put("references", refs) catch return output.returnFailure(fail("out_of_memory", "OOM"));

    const encoded = std.json.stringifyAlloc(scratch, Value{ .object = map }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    evalRhai(output, scratch, rhai.dispatch_script, encoded);
}

pub fn handleStatus(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const roles_val = obj.get("roles");
    if (roles_val) |rv| {
        if (rv != .array or rv.array.items.len == 0) {
            return output.returnFailure(fail("invalid_request", "roles must be a nonempty array of role names."));
        }
    }
    const read_updates = optBool(obj, "read_updates") orelse false;
    const max_bytes = optU32(obj, "max_bytes") orelse 4096;

    var map = std.json.ObjectMap.init(scratch);
    if (roles_val) |rv| map.put("roles", rv) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("read_updates", Value{ .bool = read_updates }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("max_bytes", Value{ .integer = @intCast(@min(@max(max_bytes, 256), 32768)) }) catch return output.returnFailure(fail("out_of_memory", "OOM"));

    const encoded = std.json.stringifyAlloc(scratch, Value{ .object = map }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    evalRhai(output, scratch, rhai.status_script, encoded);
}

pub fn handleWait(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const roles_val = obj.get("roles");
    const all = optBool(obj, "all") orelse (roles_val == null);
    if (roles_val) |rv| {
        if (rv != .array or rv.array.items.len == 0) {
            return output.returnFailure(fail("invalid_request", "roles must be nonempty when supplied."));
        }
    } else if (!all) {
        return output.returnFailure(fail("invalid_request", "subagent_wait requires roles or all=true."));
    }
    const yield_ms = @min(@max(optU32(obj, "yield_ms") orelse 5000, 100), 30000);

    var map = std.json.ObjectMap.init(scratch);
    if (roles_val) |rv| map.put("roles", rv) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("all", Value{ .bool = all }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("yield_ms", Value{ .integer = @intCast(yield_ms) }) catch return output.returnFailure(fail("out_of_memory", "OOM"));

    const encoded = std.json.stringifyAlloc(scratch, Value{ .object = map }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    evalRhai(output, scratch, rhai.wait_script, encoded);
}

pub fn handleClose(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const roles_val = obj.get("roles");
    const all = optBool(obj, "all") orelse false;
    if (!all and (roles_val == null or roles_val.? != .array or roles_val.?.array.items.len == 0)) {
        return output.returnFailure(fail("invalid_request", "subagent_close requires nonempty roles or all=true."));
    }
    var map = std.json.ObjectMap.init(scratch);
    if (roles_val) |rv| map.put("roles", rv) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    map.put("all", Value{ .bool = all }) catch return output.returnFailure(fail("out_of_memory", "OOM"));

    const encoded = std.json.stringifyAlloc(scratch, Value{ .object = map }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    evalRhai(output, scratch, rhai.close_script, encoded);
}
