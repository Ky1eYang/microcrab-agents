//! `microcrab:auxiliary/fs-lister@0.12.0` ABI wrapper for batched, budgeted directory listing.
const std = @import("std");
const agent_abi = @import("agent_abi");
const types = @import("types.zig");
const wire = agent_abi.imports;
const codec = agent_abi.codec;
const layout = agent_abi.layout;
const Allocator = std.mem.Allocator;

const lister_module = "microcrab:auxiliary/fs-lister@0.12.0";

pub const ListedEntry = struct {
    root_index: u32,
    name: []const u8,
    kind: types.FileKind,
};

pub const ListBatchResult = struct {
    entries: []const ListedEntry,
    truncated: bool,
};

pub const ListBatchRequest = struct {
    paths: []const []const u8,
    recursive: bool = false,
    include_hidden: bool = false,
    depth: ?u32 = null,
    batch_size: ?u32 = null,
    max_entries: u32 = 32_768,
    max_bytes: u32 = 4 * 1024 * 1024,
};

pub fn listBatch(
    scratch: Allocator,
    req: ListBatchRequest,
) types.Result(ListBatchResult, types.HostError) {
    const raw = wire.function(
        fn (u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32) callconv(.C) void,
        lister_module,
        "list-batch",
    );
    const paths_layout = comptime layout.of([]const []const u8);
    var paths_bytes: [paths_layout.size]u8 align(paths_layout.alignment) = undefined;
    codec.lowerScratch([]const []const u8, scratch, req.paths, &paths_bytes);
    const paths_ptr = std.mem.readInt(u32, paths_bytes[0..4], .little);
    const paths_len = std.mem.readInt(u32, paths_bytes[4..8], .little);
    const has_depth: u32 = @intFromBool(req.depth != null);
    const depth_val: u32 = req.depth orelse 0;
    const has_batch: u32 = @intFromBool(req.batch_size != null);
    const batch_val: u32 = req.batch_size orelse 0;
    return wire.call(
        types.Result(ListBatchResult, types.HostError),
        scratch,
        raw,
        .{
            paths_ptr,
            paths_len,
            @as(u32, @intFromBool(req.recursive)),
            @as(u32, @intFromBool(req.include_hidden)),
            has_depth,
            depth_val,
            has_batch,
            batch_val,
            req.max_entries,
            req.max_bytes,
        },
    );
}

test "Coding fs-lister records match wasm32 canonical ABI layout" {
    const expect = agent_abi.layout.expect;
    try expect(ListedEntry, 16, 4);
    try expect(ListBatchResult, 12, 4);
    try expect(types.Result(ListBatchResult, types.HostError), 16, 4);
}
