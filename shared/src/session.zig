//! Shared Agent session & host-info imports.
const wire = @import("imports.zig");
const types = @import("agent_types.zig");
const std = @import("std");
const Scratch = std.mem.Allocator;
const session_module = "microcrab:session/session@0.6.0";

pub fn eval(scratch: Scratch, script: []const u8, args_json: ?[]const u8) types.Result([]const u8, types.SessionError) {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32) callconv(.C) void, session_module, "eval-rhai");
    const script_wire = wire.slice(script);
    const args_wire = wire.optionalSlice(args_json);
    return wire.call(
        types.Result([]const u8, types.SessionError),
        scratch,
        raw,
        .{ script_wire[0], script_wire[1], args_wire[0], args_wire[1], args_wire[2] },
    );
}

pub fn hostInfo(scratch: Scratch) types.Result([]const u8, types.CommunicationError) {
    const raw = wire.function(fn (u32) callconv(.C) void, "microcrab:host/host-info@0.2.0", "host-info");
    return wire.call(types.Result([]const u8, types.CommunicationError), scratch, raw, .{});
}
