const std = @import("std");
const catalog = @import("catalog.zig");
const drivers = @import("drivers.zig");

test "tmux and rmux drivers build flat commands and parse TSV panes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const create_spec = try drivers.buildCreateSession(alloc, .tmux, "tmux", "comux-1234", "/workspace", null, null);
    try std.testing.expectEqualStrings("tmux", create_spec.program);
    try std.testing.expectEqualStrings("new-session", create_spec.args[0]);
    try std.testing.expect(create_spec.detach_descendants);

    const write_text = try drivers.buildWriteText(alloc, .rmux, "rmux", "comux-1234", "0", "1", "ls -la");
    try std.testing.expectEqualStrings("send-keys", write_text.args[0]);
    try std.testing.expectEqualStrings("comux-1234:0.1", write_text.args[2]);
    try std.testing.expectEqualStrings("-l", write_text.args[3]);

    const write_bytes = try drivers.buildWriteBytes(alloc, .tmux, "tmux", "comux-1234", "0", "%2", "\x03\r");
    try std.testing.expectEqualStrings("send-keys", write_bytes.args[0]);
    try std.testing.expectEqualStrings("%2", write_bytes.args[2]);
    try std.testing.expectEqualStrings("-H", write_bytes.args[3]);
    try std.testing.expectEqualStrings("03", write_bytes.args[4]);
    try std.testing.expectEqualStrings("0d", write_bytes.args[5]);

    const split_spec = try drivers.buildLayoutCommand(alloc, .tmux, "tmux", "comux-1234", .{
        .op = "new_pane",
        .tab_id = "0",
        .pane_id = "%2",
        .direction = "right",
        .no_focus = true,
    });
    try std.testing.expectEqualStrings("split-window", split_spec.args[0]);
    try std.testing.expectEqualStrings("-h", split_spec.args[1]);
    try std.testing.expectEqualStrings("-d", split_spec.args[2]);

    const panes = try drivers.parseTmuxPanes(alloc, "0\tmain\t%0\tbuild\tbash\t1\t0\n");
    try std.testing.expectEqual(@as(usize, 1), panes.len);
    try std.testing.expectEqualStrings("0", panes[0].tab_id);
    try std.testing.expectEqualStrings("%0", panes[0].pane_id);
    try std.testing.expect(panes[0].is_focused);
}

test "zellij driver builds 0.46.1 flags, focus-free new_pane, rename, and normalized panes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const create_spec = try drivers.buildCreateSession(alloc, .zellij, "zellij", "comux-abcd", "E:/MicroCrab", null, "pwsh");
    try std.testing.expect(create_spec.detach_descendants);
    try std.testing.expectEqualStrings("attach", create_spec.args[0]);
    try std.testing.expectEqualStrings("--create-background", create_spec.args[1]);
    try std.testing.expectEqualStrings("comux-abcd", create_spec.args[2]);

    const snap_spec = try drivers.buildSnapshot(alloc, .zellij, "zellij", "comux-abcd", "0", "terminal_1", 50, false, true);
    try std.testing.expectEqualStrings("dump-screen", snap_spec.args[3]);
    try std.testing.expectEqualStrings("-p", snap_spec.args[4]);
    try std.testing.expectEqualStrings("terminal_1", snap_spec.args[5]);
    try std.testing.expectEqualStrings("--full", snap_spec.args[6]);
    try std.testing.expectEqualStrings("--ansi", snap_spec.args[7]);

    const new_pane = try drivers.buildLayoutCommand(alloc, .zellij, "zellij", "comux-abcd", .{
        .op = "new_pane",
        .tab_id = "0",
        .direction = "right",
        .name = "tests",
        .no_focus = true,
    });
    try std.testing.expectEqualStrings("new-pane", new_pane.args[3]);
    try std.testing.expectEqualStrings("--no-focus", new_pane.args[4]);

    const rename_pane = try drivers.buildLayoutCommand(alloc, .zellij, "zellij", "comux-abcd", .{
        .op = "rename_pane",
        .pane_id = "terminal_1",
        .name = "tests",
    });
    try std.testing.expectEqualStrings("rename-pane", rename_pane.args[3]);
    try std.testing.expectEqualStrings("-p", rename_pane.args[4]);
    try std.testing.expectEqualStrings("terminal_1", rename_pane.args[5]);
    try std.testing.expectEqualStrings("tests", rename_pane.args[6]);

    try std.testing.expectError(
        error.UnsupportedByBackend,
        drivers.buildLayoutCommand(alloc, .zellij, "zellij", "comux-abcd", .{ .op = "resize_pane", .pane_id = "terminal_0", .width = 100 }),
    );

    const panes = try drivers.parseZellijPanes(
        alloc,
        "[{\"id\":4,\"is_plugin\":true,\"tab_id\":0},{\"id\":0,\"is_plugin\":false,\"tab_id\":1,\"tab_name\":\"Tab #1\",\"title\":\"pwsh\",\"command\":\"pwsh\",\"is_focused\":true,\"exited\":false}]",
    );
    try std.testing.expectEqual(@as(usize, 1), panes.len);
    try std.testing.expectEqualStrings("1", panes[0].tab_id);
    try std.testing.expectEqualStrings("terminal_0", panes[0].pane_id);
    try std.testing.expect(panes[0].is_focused);

    try std.testing.expectEqualStrings("terminal_3", drivers.parseZellijCreatedPaneId("terminal_3\r\n").?);
    const trimmed = try drivers.trimTrailingLines(alloc, "a\nb\nc\nd\n\n", 2);
    try std.testing.expectEqualStrings("c\nd", trimmed);
}
