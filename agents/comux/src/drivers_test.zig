const std = @import("std");
const catalog = @import("catalog.zig");
const drivers = @import("drivers.zig");

test "tmux and rmux drivers build session-scoped targets and native flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const create_spec = try drivers.buildTmuxRmuxCommand(alloc, "tmux", false, .{
        .action = "create",
        .cwd = "/workspace",
        .window_name = "main",
    }, "comux-1234");
    try std.testing.expectEqualStrings("tmux", create_spec.program);
    try std.testing.expectEqualStrings("new-session", create_spec.args[0]);
    try std.testing.expectEqualStrings("comux-1234", create_spec.args[3]);

    const send_spec = try drivers.buildTmuxRmuxCommand(alloc, "rmux", true, .{
        .action = "send_keys",
        .session_id = "comux-1234",
        .tab_id = "0",
        .pane_id = "1",
        .keys = "ls -la",
        .enter = true,
    }, "comux-1234");
    try std.testing.expectEqualStrings("rmux", send_spec.program);
    try std.testing.expectEqualStrings("send-keys", send_spec.args[0]);
    try std.testing.expectEqualStrings("comux-1234:0.1", send_spec.args[2]);
    try std.testing.expectEqualStrings("ls -la", send_spec.args[3]);
    try std.testing.expectEqualStrings("Enter", send_spec.args[4]);

    const wait_spec = try drivers.buildTmuxRmuxCommand(alloc, "rmux", true, .{
        .action = "wait_pane",
        .session_id = "comux-1234",
        .tab_id = "0",
        .pane_id = "0",
        .match = "READY",
        .timeout_ms = 5000,
    }, "comux-1234");
    try std.testing.expectEqualStrings("wait-pane", wait_spec.args[0]);
    try std.testing.expectEqualStrings("comux-1234:0.0", wait_spec.args[2]);
    try std.testing.expectEqualStrings("--timeout", wait_spec.args[3]);

    // wait_pane is rejected on plain tmux.
    try std.testing.expectError(error.UnsupportedAction, drivers.buildTmuxRmuxCommand(alloc, "tmux", false, .{
        .action = "wait_pane",
        .session_id = "comux-1234",
        .tab_id = "0",
        .pane_id = "0",
    }, "comux-1234"));
}

test "zellij driver always passes explicit --session and supports write/dump/delete" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const create_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "create",
    }, "comux-abcd");
    try std.testing.expectEqualStrings("attach", create_spec.args[0]);
    try std.testing.expectEqualStrings("--create-background", create_spec.args[1]);
    try std.testing.expectEqualStrings("comux-abcd", create_spec.args[2]);

    const write_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "write_chars",
        .session_id = "comux-abcd",
        .tab_id = "0",
        .pane_id = "0",
        .chars = "echo hi\n",
    }, "comux-abcd");
    try std.testing.expectEqualStrings("--session", write_spec.args[0]);
    try std.testing.expectEqualStrings("comux-abcd", write_spec.args[1]);
    try std.testing.expectEqualStrings("action", write_spec.args[2]);
    try std.testing.expectEqualStrings("write-chars", write_spec.args[3]);

    const attach_cmd = try drivers.attachCommand(alloc, .zellij, "zellij", "comux-abcd");
    try std.testing.expectEqualStrings("zellij attach comux-abcd", attach_cmd);
    try std.testing.expect(drivers.isSessionMissingOutput(.tmux, "can't find session: comux-abcd"));
}
