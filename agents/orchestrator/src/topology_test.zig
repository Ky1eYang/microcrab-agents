const std = @import("std");
const topology = @import("topology.zig");
const Value = std.json.Value;

test "coder_reviewer preset synthesizes bidirectional edge and injects send_message auto_allow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const input =
        \\{
        \\  "preset": "coder_reviewer",
        \\  "nodes": [
        \\    { "role": "coder", "target": "coding", "input": "Implement X" },
        \\    { "role": "reviewer", "target": "universal", "input": "Review X" }
        \\  ]
        \\}
    ;
    const compiled = switch (topology.compileDeployArgs(alloc, input)) {
        .ok => |s| s,
        .err => |e| std.debug.panic("unexpected error: {s}: {s}", .{ e.code, e.message }),
    };
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, compiled, .{});
    const edges = parsed.object.get("edges").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), edges.len);
    try std.testing.expectEqualStrings("coder", edges[0].object.get("from_role").?.string);
    try std.testing.expectEqualStrings("reviewer", edges[0].object.get("to_role").?.string);
    try std.testing.expectEqualStrings("bidirectional", edges[0].object.get("direction").?.string);

    const nodes = parsed.object.get("nodes").?.array.items;
    for (nodes) |n| {
        const aa = n.object.get("auto_allow").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), aa.len);
        try std.testing.expectEqualStrings("send_message", aa[0].object.get("tool").?.string);
    }
}

test "pipeline and fan_out_gather synthesize directed edges and respect auto_allow_peer_messaging false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const pipe_in =
        \\{
        \\  "preset": "pipeline",
        \\  "auto_allow_peer_messaging": false,
        \\  "nodes": [
        \\    { "role": "a", "target": "coding", "input": "Step 1" },
        \\    { "role": "b", "target": "coding", "input": "Step 2" },
        \\    { "role": "c", "target": "universal", "input": "Step 3" }
        \\  ]
        \\}
    ;
    const pipe_out = switch (topology.compileDeployArgs(alloc, pipe_in)) {
        .ok => |s| s,
        .err => |e| std.debug.panic("unexpected error: {s}: {s}", .{ e.code, e.message }),
    };
    const pipe = try std.json.parseFromSliceLeaky(Value, alloc, pipe_out, .{});
    const pedges = pipe.object.get("edges").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), pedges.len);
    try std.testing.expectEqualStrings("directed", pedges[0].object.get("direction").?.string);
    try std.testing.expect(pipe.object.get("nodes").?.array.items[0].object.get("auto_allow") == null);

    const fog_in =
        \\{
        \\  "preset": "fan_out_gather",
        \\  "nodes": [
        \\    { "role": "w1", "target": "universal", "input": "Research 1" },
        \\    { "role": "w2", "target": "universal", "input": "Research 2" },
        \\    { "role": "gather", "target": "universal", "input": "Synthesize" }
        \\  ]
        \\}
    ;
    const fog_out = switch (topology.compileDeployArgs(alloc, fog_in)) {
        .ok => |s| s,
        .err => |e| std.debug.panic("unexpected error: {s}: {s}", .{ e.code, e.message }),
    };
    const fog = try std.json.parseFromSliceLeaky(Value, alloc, fog_out, .{});
    const fedges = fog.object.get("edges").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), fedges.len);
    try std.testing.expectEqualStrings("gather", fedges[0].object.get("to_role").?.string);
    try std.testing.expectEqualStrings("gather", fedges[1].object.get("to_role").?.string);
}

test "topology rejects self-delegation, duplicate roles, unknown edge roles, and return-node peer edges" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const self_in =
        \\{ "nodes": [ { "role": "nested", "target": "Orchestrator", "input": "Hi" } ] }
    ;
    switch (topology.compileDeployArgs(alloc, self_in)) {
        .ok => @panic("expected self delegation error"),
        .err => |e| try std.testing.expectEqualStrings("self_delegation_denied", e.code),
    }

    const dup_in =
        \\{ "nodes": [ { "role": "a", "target": "coding", "input": "1" }, { "role": "a", "target": "coding", "input": "2" } ] }
    ;
    switch (topology.compileDeployArgs(alloc, dup_in)) {
        .ok => @panic("expected duplicate role error"),
        .err => |e| try std.testing.expectEqualStrings("duplicate_role", e.code),
    }

    const unknown_edge =
        \\{
        \\  "nodes": [ { "role": "a", "target": "coding", "input": "1" } ],
        \\  "edges": [ { "from_role": "a", "to_role": "ghost" } ]
        \\}
    ;
    switch (topology.compileDeployArgs(alloc, unknown_edge)) {
        .ok => @panic("expected unknown role error"),
        .err => |e| try std.testing.expectEqualStrings("unknown_role", e.code),
    }

    const return_edge =
        \\{
        \\  "preset": "coder_reviewer",
        \\  "nodes": [
        \\    { "role": "coder", "target": "coding", "input": "1", "interaction": "return" },
        \\    { "role": "reviewer", "target": "universal", "input": "2" }
        \\  ]
        \\}
    ;
    switch (topology.compileDeployArgs(alloc, return_edge)) {
        .ok => @panic("expected invalid edge error for return node"),
        .err => |e| try std.testing.expectEqualStrings("invalid_edge", e.code),
    }
}
