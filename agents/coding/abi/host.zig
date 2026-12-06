//! Synchronous `host/fs@0.2.0` & `host/host-info@0.2.0` adapters plus `[async-lower]` `host/process@0.2.0` bindings.
const builtin = @import("builtin");
const std = @import("std");
const agent_abi = @import("agent_abi");
const types = @import("types.zig");
const wire = agent_abi.imports;
const Scratch = std.mem.Allocator;
const Result = types.Result;

pub const hostInfo = agent_abi.session.hostInfo;

pub const fs = struct {
    const module = "microcrab:host/fs@0.2.0";

    pub fn stat(scratch: Scratch, path: []const u8) Host(types.FileMeta) {
        const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, module, "stat");
        return wire.call(Host(types.FileMeta), scratch, raw, wire.slice(path));
    }

    pub fn list(scratch: Scratch, path: []const u8, opts: types.ListOptions) Host([]const types.DirEntry) {
        const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, module, "list");
        return wire.call(
            Host([]const types.DirEntry),
            scratch,
            raw,
            wire.slice(path) ++ .{ @as(u32, @intFromBool(opts.recursive)), @as(u32, @intFromBool(opts.include_hidden)) },
        );
    }

    pub fn open(scratch: Scratch, path: []const u8, flags: types.OpenFlags) Host(types.FileHandle) {
        const raw = wire.function(fn (u32, u32, u32, u32) callconv(.C) void, module, "open");
        return wire.call(Host(types.FileHandle), scratch, raw, wire.slice(path) ++ .{flags.bits()});
    }

    pub fn read(scratch: Scratch, handle: types.FileHandle, offset: u64, len: u32) Host([]const u8) {
        const raw = wire.function(fn (u64, u64, u32, u32) callconv(.C) void, module, "read");
        return wire.call(Host([]const u8), scratch, raw, .{ handle.id, offset, len });
    }

    pub fn write(scratch: Scratch, handle: types.FileHandle, offset: u64, data: []const u8) Host(u32) {
        const raw = wire.function(fn (u64, u64, u32, u32, u32) callconv(.C) void, module, "write");
        return wire.call(Host(u32), scratch, raw, .{ handle.id, offset } ++ wire.slice(data));
    }

    pub fn fsync(scratch: Scratch, handle: types.FileHandle) Host(void) {
        const raw = wire.function(fn (u64, u32) callconv(.C) void, module, "fsync");
        return wire.call(Host(void), scratch, raw, .{handle.id});
    }

    pub fn close(scratch: Scratch, handle: types.FileHandle) Host(void) {
        const raw = wire.function(fn (u64, u32) callconv(.C) void, module, "close");
        return wire.call(Host(void), scratch, raw, .{handle.id});
    }

    pub fn mkdir(scratch: Scratch, path: []const u8, recursive: bool) Host(void) {
        const raw = wire.function(fn (u32, u32, u32, u32) callconv(.C) void, module, "mkdir");
        return wire.call(Host(void), scratch, raw, wire.slice(path) ++ .{@as(u32, @intFromBool(recursive))});
    }

    pub fn rename(scratch: Scratch, from: []const u8, to: []const u8) Host(void) {
        const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, module, "rename");
        return wire.call(Host(void), scratch, raw, wire.slice(from) ++ wire.slice(to));
    }

    pub fn remove(scratch: Scratch, path: []const u8, recursive: bool) Host(void) {
        const raw = wire.function(fn (u32, u32, u32, u32) callconv(.C) void, module, "remove");
        return wire.call(Host(void), scratch, raw, wire.slice(path) ++ .{@as(u32, @intFromBool(recursive))});
    }

    pub fn atomicWrite(scratch: Scratch, path: []const u8, data: []const u8) Host(void) {
        const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, module, "atomic-write");
        return wire.call(Host(void), scratch, raw, wire.slice(path) ++ wire.slice(data));
    }
};

pub const process_async = if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]spawn"(spec_ptr: u32, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]wait-for-state"(id: u64, has_pid: u32, pid: u32, yield_ms: u64, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]read-stdout"(id: u64, has_pid: u32, pid: u32, max: u32, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]read-stderr"(id: u64, has_pid: u32, pid: u32, max: u32, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]release"(id: u64, has_pid: u32, pid: u32, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]kill-tree"(id: u64, has_pid: u32, pid: u32, force: u32, ret_ptr: u32) callconv(.C) u32;
    pub extern "microcrab:host/process@0.2.0" fn @"[async-lower]status"(id: u64, has_pid: u32, pid: u32, ret_ptr: u32) callconv(.C) u32;
} else struct {};

fn Host(comptime T: type) type {
    return Result(T, types.HostError);
}
