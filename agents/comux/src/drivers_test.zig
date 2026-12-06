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
    try std.testing.expect(create_spec.detach_descendants);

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

test "zellij driver targets 0.46.1 flags, detached create, live RPC liveness, and pane JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const create_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "create",
        .cwd = "E:/MicroCrab",
        .command = "pwsh",
    }, "comux-abcd");
    try std.testing.expect(create_spec.detach_descendants);
    try std.testing.expectEqualStrings("attach", create_spec.args[0]);
    try std.testing.expectEqualStrings("--create-background", create_spec.args[1]);
    try std.testing.expectEqualStrings("comux-abcd", create_spec.args[2]);
    try std.testing.expectEqualStrings("--", create_spec.args[3]);
    try std.testing.expectEqualStrings("pwsh", create_spec.args[4]);

    const liveness = try drivers.buildLivenessCheck(alloc, .zellij, "zellij", "comux-abcd");
    try std.testing.expectEqualStrings("--session", liveness.args[0]);
    try std.testing.expectEqualStrings("comux-abcd", liveness.args[1]);
    try std.testing.expectEqualStrings("action", liveness.args[2]);
    try std.testing.expectEqualStrings("list-panes", liveness.args[3]);
    try std.testing.expectEqualStrings("--json", liveness.args[4]);

    const list_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "list_panes",
        .session_id = "comux-abcd",
        .tab_id = "0",
        .pane_id = "terminal_0",
    }, "comux-abcd");
    try std.testing.expectEqualStrings("list-panes", list_spec.args[3]);
    try std.testing.expectEqualStrings("--json", list_spec.args[7]);

    const dump_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "dump_screen",
        .session_id = "comux-abcd",
        .tab_id = "0",
        .pane_id = "terminal_1",
        .full = true,
    }, "comux-abcd");
    try std.testing.expectEqualStrings("dump-screen", dump_spec.args[3]);
    try std.testing.expectEqualStrings("--full", dump_spec.args[4]);
    try std.testing.expectEqualStrings("-p", dump_spec.args[5]);
    try std.testing.expectEqualStrings("terminal_1", dump_spec.args[6]);
    try std.testing.expectEqual(@as(usize, 7), dump_spec.args.len);

    const write_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "write_chars",
        .session_id = "comux-abcd",
        .tab_id = "0",
        .pane_id = "terminal_0",
        .chars = "echo hi\n",
    }, "comux-abcd");
    try std.testing.expectEqualStrings("--session", write_spec.args[0]);
    try std.testing.expectEqualStrings("comux-abcd", write_spec.args[1]);
    try std.testing.expectEqualStrings("action", write_spec.args[2]);
    try std.testing.expectEqualStrings("write-chars", write_spec.args[3]);
    try std.testing.expectEqualStrings("-p", write_spec.args[4]);
    try std.testing.expectEqualStrings("terminal_0", write_spec.args[5]);
    try std.testing.expectEqualStrings("echo hi\n", write_spec.args[6]);

    const focus_spec = try drivers.buildZellijCommand(alloc, "zellij", .{
        .action = "focus_pane",
        .session_id = "comux-abcd",
        .tab_id = "0",
        .pane_id = "terminal_2",
    }, "comux-abcd");
    try std.testing.expectEqualStrings("focus-pane-id", focus_spec.args[3]);
    try std.testing.expectEqualStrings("terminal_2", focus_spec.args[4]);

    const parsed = drivers.parseZellijFirstTerminalPane(
        alloc,
        "[{\"id\":4,\"is_plugin\":true,\"tab_id\":0},{\"id\":0,\"is_plugin\":false,\"tab_id\":1}]",
    ).?;
    try std.testing.expectEqualStrings("1", parsed.tab_id);
    try std.testing.expectEqualStrings("terminal_0", parsed.pane_id);

    const attach_cmd = try drivers.attachCommand(alloc, .zellij, "zellij", "comux-abcd");
    try std.testing.expectEqualStrings("zellij attach comux-abcd", attach_cmd);
    try std.testing.expect(drivers.isSessionMissingOutput(.tmux, "can't find session: comux-abcd"));
    try std.testing.expect(drivers.isSessionMissingOutput(.zellij, "Error: the session is not running\n"));
}
