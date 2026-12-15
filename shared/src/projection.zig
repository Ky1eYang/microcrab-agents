//! Shared one-shot tool projection slot and bootstrap validator for resolve/project-tools.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("wasm_abi.zig");
const codec = @import("codec.zig");
const types = @import("agent_types.zig");

var pending_projection: ?[]u8 = null;

pub fn clear() void {
    if (pending_projection) |buf| {
        abi.allocator.free(buf);
        pending_projection = null;
    }
}

pub fn store(bytes: []const u8) !void {
    clear();
    pending_projection = try abi.allocator.dupe(u8, bytes);
}

pub fn validateBootstrapObject(scratch: std.mem.Allocator, bootstrap: []const u8) !void {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, scratch, bootstrap, .{});
    if (parsed != .object) return error.BootstrapNotObject;
}

pub fn entryProjectTools() u32 {
    if (builtin.cpu.arch != .wasm32) @compileError("project-tools wire entrypoint requires wasm32");
    const slice = pending_projection;
    pending_projection = null;
    const result: types.DescribeResult = if (slice) |proj|
        .{ .ok = proj }
    else
        .{ .err = "No unconsumed Resolve projection" };
    const out = codec.alloc(types.DescribeResult);
    codec.lower(types.DescribeResult, result, out);
    if (slice) |proj| abi.allocator.free(proj);
    return codec.pointer(out);
}

pub fn postProjectTools(address: u32) void {
    if (builtin.cpu.arch != .wasm32) @compileError("project-tools wire entrypoint requires wasm32");
    codec.release(types.DescribeResult, address);
}

test "bootstrap validation requires a JSON object" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try validateBootstrapObject(alloc, "{}");
    try validateBootstrapObject(alloc, "{\"vars\":{}}");
    try std.testing.expectError(error.BootstrapNotObject, validateBootstrapObject(alloc, "[]"));
    try std.testing.expectError(error.BootstrapNotObject, validateBootstrapObject(alloc, "\"text\""));
    try std.testing.expect(validateBootstrapObject(alloc, "{invalid") != error.BootstrapNotObject);
}
