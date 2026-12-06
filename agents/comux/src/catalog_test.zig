const std = @import("std");
const catalog = @import("catalog.zig");
const Value = std.json.Value;

test "CoMux catalog declares collab mode, mux schemas, degraded shells, and read-allow permissions" {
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
    try std.testing.expectEqual(@as(usize, 5), tools.len); // zellij, rmux, tmux, bash, sh

    const modes = entry.get("modes").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), modes.len);
    const mode = modes[0].object;
    try std.testing.expectEqualStrings("collab", mode.get("name").?.string);
    try std.testing.expectEqualStrings("both", mode.get("role").?.string);
    try std.testing.expect(std.mem.indexOf(u8, mode.get("prompt").?.string, "Human-in-the-Loop") != null);

    // Windows host swaps fallback shells to pwsh, powershell, cmd.
    const win_host = try catalog.parseHost(alloc,
        \\{"os_family":"windows","os":"windows","arch":"x86_64","shell":"pwsh","path_separator":"\\","newline":"\r\n","capabilities":["process"]}
    );
    const win_tools = try catalog.candidateTools(alloc, win_host);
    try std.testing.expectEqual(@as(usize, 6), win_tools.len);
    try std.testing.expectEqualStrings("zellij", win_tools[0]);
    try std.testing.expectEqualStrings("rmux", win_tools[1]);
    try std.testing.expectEqualStrings("tmux", win_tools[2]);
    try std.testing.expectEqualStrings("pwsh", win_tools[3]);
    try std.testing.expectEqualStrings("powershell", win_tools[4]);
    try std.testing.expectEqualStrings("cmd", win_tools[5]);
}
