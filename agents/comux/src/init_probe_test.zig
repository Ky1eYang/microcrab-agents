const std = @import("std");
const catalog = @import("catalog.zig");
const probe = @import("init_probe.zig");

test "probeOrder prioritizes zellij > rmux > tmux > system shells and populates full comux_env" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const win_host = try catalog.parseHost(alloc,
        \\{"os_family":"windows","os":"windows","arch":"x86_64","shell":"pwsh","path_separator":"\\","newline":"\r\n","capabilities":["process"]}
    );
    const targets = try probe.probeOrder(alloc, win_host);
    try std.testing.expectEqual(@as(usize, 6), targets.len);
    try std.testing.expectEqualStrings("zellij", targets[0].tool_name);
    try std.testing.expectEqualStrings("rmux", targets[1].tool_name);
    try std.testing.expectEqualStrings("tmux", targets[2].tool_name);

    // Case 1: zellij wins -> all 8 mux_* stay active, only the 3 degraded shells are excluded.
    const zj_sel = (try probe.selectBackend(alloc, win_host, targets, &.{ true, false, false, true, true, true })).?;
    try std.testing.expectEqualStrings("mux", zj_sel.comux_env.tool);
    try std.testing.expectEqualStrings("zellij", zj_sel.comux_env.backend);
    try std.testing.expectEqualStrings("windows", zj_sel.comux_env.os_family);
    try std.testing.expectEqualStrings("windows", zj_sel.comux_env.os);
    try std.testing.expectEqualStrings("x86_64", zj_sel.comux_env.arch);
    try std.testing.expectEqualStrings("pwsh", zj_sel.comux_env.host_shell);
    try std.testing.expect(!zj_sel.comux_env.degraded);
    try std.testing.expectEqual(@as(usize, 3), zj_sel.excluded_tools.len);

    // Case 2: all mux fail, pwsh passes -> all 8 mux_* + powershell + cmd (10 tools) excluded.
    const deg_sel = (try probe.selectBackend(alloc, win_host, targets, &.{ false, false, false, true, true, true })).?;
    try std.testing.expectEqualStrings("pwsh", deg_sel.comux_env.tool);
    try std.testing.expectEqualStrings("degraded_shell", deg_sel.comux_env.backend);
    try std.testing.expect(deg_sel.comux_env.degraded);
    try std.testing.expect(std.mem.indexOf(u8, deg_sel.comux_env.notice, "Non-compliant CoMux environment") != null);
    try std.testing.expectEqual(@as(usize, 10), deg_sel.excluded_tools.len);

    // Case 3: everything fails -> null.
    try std.testing.expect((try probe.selectBackend(alloc, win_host, targets, &.{ false, false, false, false, false, false })) == null);
}
