const std = @import("std");
const catalog = @import("catalog.zig");
const Value = std.json.Value;

test "Orchestrator catalog declares 10 flat subagent/mcp tools, MainAgent role, no fs/shell, and self-delegate deny" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const host = try catalog.parseHost(alloc,
        \\{"os_family":"unix","os":"linux","arch":"x86_64","shell":"/bin/bash","path_separator":"/","newline":"\n","capabilities":["net","process"]}
    );
    const json = try catalog.describe(alloc, host);
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, json, .{});
    const entry = parsed.array.items[0].object;

    try std.testing.expectEqualStrings("orchestrator", entry.get("name").?.string);
    const tools = entry.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), tools.len);

    var seen = std.StringHashMap(void).init(alloc);
    for (tools) |t| {
        const name = t.object.get("name").?.string;
        try seen.put(name, {});
        try std.testing.expect(!std.mem.eql(u8, name, "bash"));
        try std.testing.expect(!std.mem.eql(u8, name, "pwsh"));
        try std.testing.expect(!std.mem.eql(u8, name, "write_file"));
        try std.testing.expect(!std.mem.eql(u8, name, "apply_patch"));
    }
    for ([_][]const u8{
        "subagent_deploy_topology",
        "subagent_link",
        "subagent_dispatch",
        "subagent_status",
        "subagent_wait",
        "subagent_close",
        "mcp_connect",
        "mcp_list",
        "mcp_call",
        "mcp_close",
    }) |expected| {
        try std.testing.expect(seen.contains(expected));
    }

    const modes = entry.get("modes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), modes.len);
    const mode = modes[0].object;
    try std.testing.expectEqualStrings("orchestrate", mode.get("name").?.string);
    try std.testing.expectEqualStrings("main_agent", mode.get("role").?.string);
    try std.testing.expect(std.mem.indexOf(u8, mode.get("prompt").?.string, "reply_external_dialogue") != null);

    const perms = mode.get("permissions").?.array.items;
    var found_self_deny = false;
    var allow_count: usize = 0;
    var ask_count: usize = 0;
    for (perms) |p| {
        const pobj = p.object;
        const tool_val = pobj.get("tool").?.object.get("value").?.string;
        const act = pobj.get("action").?.string;
        if (std.mem.eql(u8, act, "allow")) allow_count += 1;
        if (std.mem.eql(u8, act, "ask")) ask_count += 1;
        if (std.mem.eql(u8, tool_val, "delegate") and std.mem.eql(u8, act, "deny")) {
            const args = pobj.get("args").?.array.items;
            if (args.len == 1 and
                std.mem.eql(u8, args[0].object.get("pointer").?.string, "/target") and
                std.mem.eql(u8, args[0].object.get("matcher").?.object.get("value").?.string, "orchestrator"))
            {
                found_self_deny = true;
            }
        }
    }
    try std.testing.expect(found_self_deny);
    try std.testing.expectEqual(@as(usize, 4), allow_count);
    try std.testing.expectEqual(@as(usize, 6), ask_count);

    const resolved = try catalog.resolve(alloc, host, "orchestrator", "orchestrate");
    const resolved_obj = (try std.json.parseFromSliceLeaky(Value, alloc, resolved.resolved_json, .{ .max_value_len = 8192 })).object;
    try std.testing.expectEqualStrings("orchestrator", resolved_obj.get("identity").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("orchestrate", resolved_obj.get("mode").?.string);
    const proj_obj = (try std.json.parseFromSliceLeaky(Value, alloc, resolved.projection_json, .{ .max_value_len = 8192 })).object;
    try std.testing.expectEqual(@as(usize, 10), proj_obj.get("tools").?.array.items.len);
    try std.testing.expectError(error.UnknownAgent, catalog.resolve(alloc, host, "other", "orchestrate"));
    try std.testing.expectError(error.UnknownMode, catalog.resolve(alloc, host, "orchestrator", "missing"));
}
