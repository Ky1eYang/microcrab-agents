//! Orchestrator `mcp_*` decision-support tool handlers using `microcrab:mcp/client@0.1.0`.
const std = @import("std");
const abi = @import("orchestrator_abi");
const topology = @import("topology.zig");
const rhai = @import("rhai_emit.zig");
const types = abi.types;
const invocation = abi.invocation;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const inline_return_threshold = 8192;
const preview_bytes = 1024;

fn fail(code: []const u8, message: []const u8) types.ToolFailure {
    return .{ .kind = .failed, .code = code, .message = message, .retryable = false };
}

fn mapMcpError(scratch: Allocator, err: types.McpError) types.ToolFailure {
    const kind: @TypeOf(@as(types.ToolFailure, undefined).kind) = switch (err.code) {
        .cancelled => .cancelled,
        .timeout => .timeout,
        else => .failed,
    };
    const msg = if (err.code == .closed)
        std.fmt.allocPrint(scratch, "{s} (connection closed; call mcp_connect to reconnect)", .{err.message}) catch err.message
    else
        err.message;
    return .{
        .kind = kind,
        .code = @tagName(err.code),
        .message = msg,
        .retryable = err.retryable,
    };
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

fn optU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

const ResolvedConn = struct {
    alias: ?[]const u8,
    connection_id: []const u8,
};

fn resolveConnection(scratch: Allocator, obj: std.json.ObjectMap) types.Result(ResolvedConn, types.ToolFailure) {
    const alias = optString(obj, "alias");
    if (optString(obj, "connection_id")) |cid| {
        if (cid.len == 0) return .{ .err = fail("invalid_request", "connection_id must be nonempty.") };
        return .{ .ok = .{ .alias = alias, .connection_id = cid } };
    }
    const target_alias = alias orelse {
        return .{ .err = fail("invalid_request", "Specify alias or connection_id.") };
    };
    const raw = switch (abi.session.eval(scratch, rhai.mcp_read_script, null)) {
        .ok => |json| json,
        .err => |e| return .{ .err = fail(@tagName(e.code), e.message) },
    };
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw, .{}) catch {
        return .{ .err = fail("state_corrupt", "Invalid orchestrator_mcp state.") };
    };
    if (parsed != .object) {
        return .{ .err = fail("mcp_not_connected", "No active MCP connections; call mcp_connect first.") };
    }
    const entry = parsed.object.get(target_alias) orelse {
        return .{ .err = fail("mcp_not_connected", "MCP alias is not connected; call mcp_connect first.") };
    };
    if (entry != .object) {
        return .{ .err = fail("mcp_not_connected", "Malformed MCP alias entry; call mcp_connect to reconnect.") };
    }
    const cid = optString(entry.object, "connection_id") orelse {
        return .{ .err = fail("mcp_not_connected", "Missing connection_id for MCP alias; call mcp_connect to reconnect.") };
    };
    return .{ .ok = .{ .alias = target_alias, .connection_id = cid } };
}

fn findAliasByConnectionId(scratch: Allocator, connection_id: []const u8) ?[]const u8 {
    const raw = switch (abi.session.eval(scratch, rhai.mcp_read_script, null)) {
        .ok => |json| json,
        .err => return null,
    };
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw, .{}) catch return null;
    if (parsed != .object) return null;
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* == .object) {
            if (optString(kv.value_ptr.*.object, "connection_id")) |cid| {
                if (std.mem.eql(u8, cid, connection_id)) return kv.key_ptr.*;
            }
        }
    }
    return null;
}

pub fn handleConnect(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const alias = optString(obj, "alias") orelse return output.returnFailure(fail("invalid_request", "mcp_connect requires alias."));
    if (!topology.validSlug(alias)) {
        return output.returnFailure(fail("invalid_request", "alias must match [a-zA-Z0-9_-]{1,64}."));
    }
    const transport_val = obj.get("transport") orelse return output.returnFailure(fail("invalid_request", "mcp_connect requires transport."));
    if (transport_val != .object) return output.returnFailure(fail("invalid_request", "transport must be an object."));
    const tobj = transport_val.object;
    const ttype = optString(tobj, "type") orelse return output.returnFailure(fail("invalid_request", "transport.type is required."));

    const default_timeout = optU32(obj, "timeout_ms");
    const default_max_bytes = optU32(obj, "max_response_bytes");

    const transport: types.TransportConfig = if (std.mem.eql(u8, ttype, "streamable_http")) blk: {
        const endpoint = optString(tobj, "endpoint") orelse return output.returnFailure(fail("invalid_request", "streamable_http transport requires endpoint."));
        break :blk .{ .streamable_http = .{
            .endpoint = endpoint,
            .protocol_version = optString(tobj, "protocol_version"),
            .timeout_ms = optU32(tobj, "timeout_ms") orelse default_timeout,
            .max_response_bytes = optU32(tobj, "max_response_bytes") orelse default_max_bytes,
        } };
    } else if (std.mem.eql(u8, ttype, "stdio")) blk: {
        const program = optString(tobj, "program") orelse return output.returnFailure(fail("invalid_request", "stdio transport requires program."));
        var args_list = std.ArrayList([]const u8).init(scratch);
        if (tobj.get("args")) |av| {
            if (av != .array) return output.returnFailure(fail("invalid_request", "transport.args must be an array of strings."));
            for (av.array.items) |item| {
                if (item != .string) return output.returnFailure(fail("invalid_request", "transport.args elements must be strings."));
                args_list.append(item.string) catch return output.returnFailure(fail("out_of_memory", "OOM"));
            }
        }
        var env_list = std.ArrayList(types.EnvEntry).init(scratch);
        if (tobj.get("env")) |ev| {
            if (ev != .array) return output.returnFailure(fail("invalid_request", "transport.env must be an array of {key, value}."));
            for (ev.array.items) |item| {
                if (item != .object) return output.returnFailure(fail("invalid_request", "transport.env entries must be objects."));
                const k = optString(item.object, "key") orelse return output.returnFailure(fail("invalid_request", "env entry requires key."));
                const v = optString(item.object, "value") orelse return output.returnFailure(fail("invalid_request", "env entry requires value."));
                env_list.append(.{ .key = k, .value = v }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
            }
        }
        break :blk .{ .stdio = .{
            .program = program,
            .args = args_list.items,
            .cwd = optString(tobj, "cwd"),
            .env = env_list.items,
            .timeout_ms = optU32(tobj, "timeout_ms") orelse default_timeout,
            .max_response_bytes = optU32(tobj, "max_response_bytes") orelse default_max_bytes,
        } };
    } else {
        return output.returnFailure(fail("invalid_request", "transport.type must be 'streamable_http' or 'stdio'."));
    };

    const auth: types.AuthConfig = if (obj.get("auth")) |auth_val| blk: {
        if (auth_val != .object) return output.returnFailure(fail("invalid_request", "auth must be an object."));
        const aobj = auth_val.object;
        const atype = optString(aobj, "type") orelse return output.returnFailure(fail("invalid_request", "auth.type is required."));
        if (std.mem.eql(u8, atype, "none")) {
            break :blk .{ .none = {} };
        } else if (std.mem.eql(u8, atype, "header_token")) {
            const header_name = optString(aobj, "header_name") orelse return output.returnFailure(fail("invalid_request", "header_token requires header_name."));
            const token = optString(aobj, "token") orelse return output.returnFailure(fail("invalid_request", "header_token requires token."));
            break :blk .{ .header_token = .{
                .header_name = header_name,
                .prefix = optString(aobj, "prefix"),
                .token = token,
            } };
        } else if (std.mem.eql(u8, atype, "oauth_client_credentials")) {
            const client_id = optString(aobj, "client_id") orelse return output.returnFailure(fail("invalid_request", "oauth_client_credentials requires client_id."));
            const client_secret = optString(aobj, "client_secret") orelse return output.returnFailure(fail("invalid_request", "oauth_client_credentials requires client_secret."));
            var scopes_list = std.ArrayList([]const u8).init(scratch);
            if (aobj.get("scopes")) |sv| {
                if (sv != .array) return output.returnFailure(fail("invalid_request", "auth.scopes must be an array of strings."));
                for (sv.array.items) |item| {
                    if (item != .string) return output.returnFailure(fail("invalid_request", "auth.scopes elements must be strings."));
                    scopes_list.append(item.string) catch return output.returnFailure(fail("out_of_memory", "OOM"));
                }
            }
            break :blk .{ .oauth_client_credentials = .{
                .client_id = client_id,
                .client_secret = client_secret,
                .token_endpoint = optString(aobj, "token_endpoint"),
                .scopes = scopes_list.items,
                .resource = optString(aobj, "resource"),
            } };
        } else {
            return output.returnFailure(fail("invalid_request", "auth.type must be none, header_token, or oauth_client_credentials."));
        }
    } else .{ .none = {} };

    const info = switch (abi.mcp_client.connect(scratch, .{
        .transport = transport,
        .auth = auth,
        .client_name = "microcrab-orchestrator",
        .client_version = "0.6.19",
    })) {
        .ok => |i| i,
        .err => |e| return output.returnFailure(mapMcpError(scratch, e)),
    };

    const server_info_val = std.json.parseFromSliceLeaky(Value, scratch, info.server_info_json, .{}) catch Value{ .string = info.server_info_json };
    const caps_val = std.json.parseFromSliceLeaky(Value, scratch, info.capabilities_json, .{}) catch Value{ .string = info.capabilities_json };

    // Record only non-secret connection metadata in SessionState (ephemeral).
    const state_args = std.json.stringifyAlloc(scratch, .{
        .alias = alias,
        .entry = .{
            .alias = alias,
            .connection_id = info.connection_id,
            .transport_type = ttype,
            .protocol_version = info.protocol_version,
            .mcp_session_id = info.mcp_session_id,
            .server_info = server_info_val,
            .capabilities = caps_val,
        },
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "OOM"));

    switch (abi.session.eval(scratch, rhai.mcp_put_script, state_args)) {
        .ok => |entry_json| output.returnInvokeFinal(entry_json),
        .err => |e| {
            _ = abi.mcp_client.close(scratch, info.connection_id);
            output.returnFailure(fail(@tagName(e.code), e.message));
        },
    }
}

pub fn handleList(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const conn = switch (resolveConnection(scratch, obj)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const kind = optString(obj, "kind") orelse "tools";
    const cursor = optString(obj, "cursor");

    const raw_res = if (std.mem.eql(u8, kind, "tools"))
        abi.mcp_client.listTools(scratch, conn.connection_id, cursor)
    else if (std.mem.eql(u8, kind, "resources"))
        abi.mcp_client.listResources(scratch, conn.connection_id, cursor)
    else if (std.mem.eql(u8, kind, "prompts"))
        abi.mcp_client.listPrompts(scratch, conn.connection_id, cursor)
    else
        return output.returnFailure(fail("invalid_request", "kind must be 'tools', 'resources', or 'prompts'."));

    switch (raw_res) {
        .ok => |payload| output.returnInvokeFinal(payload),
        .err => |e| output.returnFailure(mapMcpError(scratch, e)),
    }
}

pub fn handleCall(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const conn = switch (resolveConnection(scratch, obj)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const kind = optString(obj, "kind") orelse "tool";
    const mount_title = optString(obj, "mount_as_reference_title");

    const payload = if (std.mem.eql(u8, kind, "tool")) blk: {
        const name = optString(obj, "name") orelse return output.returnFailure(fail("invalid_request", "kind='tool' requires name."));
        const args_json = if (obj.get("arguments")) |av|
            std.json.stringifyAlloc(scratch, av, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"))
        else
            "{}";
        break :blk switch (abi.mcp_client.callTool(scratch, conn.connection_id, name, args_json)) {
            .ok => |p| p,
            .err => |e| return output.returnFailure(mapMcpError(scratch, e)),
        };
    } else if (std.mem.eql(u8, kind, "resource")) blk: {
        const uri = optString(obj, "uri") orelse return output.returnFailure(fail("invalid_request", "kind='resource' requires uri."));
        break :blk switch (abi.mcp_client.readResource(scratch, conn.connection_id, uri)) {
            .ok => |p| p,
            .err => |e| return output.returnFailure(mapMcpError(scratch, e)),
        };
    } else if (std.mem.eql(u8, kind, "prompt")) blk: {
        const name = optString(obj, "name") orelse return output.returnFailure(fail("invalid_request", "kind='prompt' requires name."));
        const args_json: ?[]const u8 = if (obj.get("arguments")) |av|
            std.json.stringifyAlloc(scratch, av, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"))
        else
            null;
        break :blk switch (abi.mcp_client.getPrompt(scratch, conn.connection_id, name, args_json)) {
            .ok => |p| p,
            .err => |e| return output.returnFailure(mapMcpError(scratch, e)),
        };
    } else {
        return output.returnFailure(fail("invalid_request", "kind must be 'tool', 'resource', or 'prompt'."));
    };

    if (mount_title) |title| {
        const trimmed = std.mem.trim(u8, title, " \t\r\n");
        if (trimmed.len == 0) {
            return output.returnFailure(fail("invalid_request", "mount_as_reference_title must be nonempty."));
        }
        const mount_args = std.json.stringifyAlloc(scratch, .{
            .title = trimmed,
            .media_type = "application/json",
            .content = payload,
            .format = "text",
        }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));

        const ref_json = switch (abi.session.eval(scratch, rhai.mount_inline_ref_script, mount_args)) {
            .ok => |rj| rj,
            .err => |e| return output.returnFailure(fail(@tagName(e.code), e.message)),
        };
        const ref_parsed = std.json.parseFromSliceLeaky(Value, scratch, ref_json, .{}) catch {
            return output.returnFailure(fail("mount_failed", "Invalid ref_id response from Session."));
        };
        const ref_id = optString(ref_parsed.object, "ref_id") orelse {
            return output.returnFailure(fail("mount_failed", "Missing ref_id from refs::mount_inline."));
        };
        const plen = @min(payload.len, preview_bytes);
        const include_full = payload.len <= inline_return_threshold;
        const parsed_payload: ?Value = if (include_full)
            std.json.parseFromSliceLeaky(Value, scratch, payload, .{}) catch Value{ .string = payload }
        else
            null;

        const out_json = std.json.stringifyAlloc(scratch, .{
            .alias = conn.alias,
            .connection_id = conn.connection_id,
            .kind = kind,
            .ref_id = ref_id,
            .mounted_title = trimmed,
            .byte_length = payload.len,
            .preview = payload[0..plen],
            .payload = parsed_payload,
        }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
        return output.returnInvokeFinal(out_json);
    }

    output.returnInvokeFinal(payload);
}

pub fn handleClose(output: invocation.Invocation, scratch: Allocator, raw_args: []const u8) void {
    const obj = switch (parseObject(scratch, raw_args)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const conn = switch (resolveConnection(scratch, obj)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const alias = conn.alias orelse findAliasByConnectionId(scratch, conn.connection_id);

    switch (abi.mcp_client.close(scratch, conn.connection_id)) {
        .ok => {},
        .err => |e| return output.returnFailure(mapMcpError(scratch, e)),
    }

    if (alias) |a| {
        const rem_args = std.json.stringifyAlloc(scratch, .{ .alias = a }, .{}) catch return output.returnFailure(fail("out_of_memory", "OOM"));
        switch (abi.session.eval(scratch, rhai.mcp_remove_script, rem_args)) {
            .ok => {},
            .err => |e| return output.returnFailure(fail(@tagName(e.code), e.message)),
        }
    }

    const out_json = std.json.stringifyAlloc(scratch, .{
        .closed = true,
        .alias = alias,
        .connection_id = conn.connection_id,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "OOM"));
    output.returnInvokeFinal(out_json);
}
