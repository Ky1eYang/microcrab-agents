const std = @import("std");
const catalog = @import("catalog.zig");
const Value = std.json.Value;

test "CoMux catalog declares flat mux tools, degraded shells, read-allow, and self-delegate deny" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const unix_host = try catalog.parseHost(alloc,
        \\{"os_family":"unix","os":"linux","arch":"x86_64","shell":"/bin/bash","path_separator":"/","newline":"\n","capabilities":["process"]}
    );
    const json = try catalog.describe(alloc, unix_host);
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, json, .{});
    const entry = parsed.array.items[0].object;

    try std.testing.expectEqualStrings("comux", entry.get("name").?.string);
    const tools = entry.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 10), tools.len); // 8 mux_* + bash + sh

    // Old backend-named aggregate tools must be absent.
    for (tools) |t| {
        const name = t.object.get("name").?.string;
        try std.testing.expect(!std.mem.eql(u8, name, "zellij"));
        try std.testing.expect(!std.mem.eql(u8, name, "rmux"));
        try std.testing.expect(!std.mem.eql(u8, name, "tmux"));
    }

    const modes = entry.get("modes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), modes.len);
    const mode = modes[0].object;
    try std.testing.expectEqualStrings("collab", mode.get("name").?.string);
    try std.testing.expectEqualStrings("both", mode.get("role").?.string);
    try std.testing.expect(std.mem.indexOf(u8, mode.get("prompt").?.string, "Human-in-the-Loop") != null);

    // Verify self-delegation deny rule on delegate /target == comux.
    const perms = mode.get("permissions").?.array.items;
    var found_self_deny = false;
    for (perms) |p| {
        const pobj = p.object;
        const tool_val = pobj.get("tool").?.object.get("value").?.string;
        const act = pobj.get("action").?.string;
        if (std.mem.eql(u8, tool_val, "delegate") and std.mem.eql(u8, act, "deny")) {
            const args = pobj.get("args").?.array.items;
            if (args.len == 1 and
                std.mem.eql(u8, args[0].object.get("pointer").?.string, "/target") and
                std.mem.eql(u8, args[0].object.get("matcher").?.object.get("value").?.string, "comux"))
            {
                found_self_deny = true;
            }
        }
    }
    try std.testing.expect(found_self_deny);

    // Windows host exposes 8 mux_* + pwsh + powershell + cmd = 11 candidate tools.
    const win_host = try catalog.parseHost(alloc,
        \\{"os_family":"windows","os":"windows","arch":"x86_64","shell":"pwsh","path_separator":"\\","newline":"\r\n","capabilities":["process"]}
    );
    const win_tools = try catalog.candidateTools(alloc, win_host);
    try std.testing.expectEqual(@as(usize, 11), win_tools.len);
    try std.testing.expectEqualStrings("mux_create_session", win_tools[0]);
    try std.testing.expectEqualStrings("mux_manage_layout", win_tools[7]);
    try std.testing.expectEqualStrings("pwsh", win_tools[8]);
    try std.testing.expectEqualStrings("powershell", win_tools[9]);
    try std.testing.expectEqualStrings("cmd", win_tools[10]);
}
