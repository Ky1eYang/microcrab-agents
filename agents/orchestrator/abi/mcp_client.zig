//! Component Model client binding for `microcrab:auxiliary/mcp@0.12.0`.
const std = @import("std");
const agent_abi = @import("agent_abi");
const types = @import("types.zig");
const codec = agent_abi.codec;
const layout = agent_abi.layout;
const wire = agent_abi.imports;
const Allocator = std.mem.Allocator;

const mcp_module = "microcrab:auxiliary/mcp@0.12.0";

pub fn connect(scratch: Allocator, spec: types.ConnectSpec) types.Result(types.SessionInfo, types.McpError) {
    const raw = wire.function(fn (u32, u32) callconv(.C) void, mcp_module, "connect");
    const spec_layout = comptime layout.of(types.ConnectSpec);
    const spec_bytes = scratch.alignedAlloc(u8, @intCast(spec_layout.alignment), spec_layout.size) catch @trap();
    codec.lowerScratch(types.ConnectSpec, scratch, spec, spec_bytes);
    return wire.call(types.Result(types.SessionInfo, types.McpError), scratch, raw, .{codec.pointer(spec_bytes)});
}

pub fn listTools(scratch: Allocator, connection_id: []const u8, cursor: ?[]const u8) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "list-tools");
    return wire.call(types.Result([]const u8, types.McpError), scratch, raw, wire.slice(connection_id) ++ wire.optionalSlice(cursor));
}

pub fn callTool(
    scratch: Allocator,
    connection_id: []const u8,
    name: []const u8,
    arguments_json: []const u8,
) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "call-tool");
    return wire.call(
        types.Result([]const u8, types.McpError),
        scratch,
        raw,
        wire.slice(connection_id) ++ wire.slice(name) ++ wire.slice(arguments_json),
    );
}

pub fn listResources(scratch: Allocator, connection_id: []const u8, cursor: ?[]const u8) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "list-resources");
    return wire.call(types.Result([]const u8, types.McpError), scratch, raw, wire.slice(connection_id) ++ wire.optionalSlice(cursor));
}

pub fn readResource(scratch: Allocator, connection_id: []const u8, uri: []const u8) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "read-resource");
    return wire.call(types.Result([]const u8, types.McpError), scratch, raw, wire.slice(connection_id) ++ wire.slice(uri));
}

pub fn listPrompts(scratch: Allocator, connection_id: []const u8, cursor: ?[]const u8) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "list-prompts");
    return wire.call(types.Result([]const u8, types.McpError), scratch, raw, wire.slice(connection_id) ++ wire.optionalSlice(cursor));
}

pub fn getPrompt(
    scratch: Allocator,
    connection_id: []const u8,
    name: []const u8,
    arguments_json: ?[]const u8,
) types.Result([]const u8, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32, u32, u32) callconv(.C) void, mcp_module, "get-prompt");
    return wire.call(
        types.Result([]const u8, types.McpError),
        scratch,
        raw,
        wire.slice(connection_id) ++ wire.slice(name) ++ wire.optionalSlice(arguments_json),
    );
}

pub fn ping(scratch: Allocator, connection_id: []const u8) types.Result(void, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, mcp_module, "ping");
    return wire.call(types.Result(void, types.McpError), scratch, raw, wire.slice(connection_id));
}

pub fn close(scratch: Allocator, connection_id: []const u8) types.Result(void, types.McpError) {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, mcp_module, "close");
    return wire.call(types.Result(void, types.McpError), scratch, raw, wire.slice(connection_id));
}
