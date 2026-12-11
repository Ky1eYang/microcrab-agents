const std = @import("std");
const rhai = @import("rhai_emit.zig");

test "Orchestrator static Rhai workflows exclude disallowed reflection symbols and cover required APIs" {
    const scripts = [_][]const u8{
        rhai.init_script,
        rhai.deploy_topology_script,
        rhai.link_script,
        rhai.dispatch_script,
        rhai.status_script,
        rhai.wait_script,
        rhai.close_script,
        rhai.mcp_read_script,
        rhai.mcp_put_script,
        rhai.mcp_remove_script,
        rhai.mount_inline_ref_script,
    };
    for (scripts) |script| {
        try std.testing.expect(script.len > 0);
        try std.testing.expect(std.mem.indexOf(u8, script, "eval(") == null);
        try std.testing.expect(std.mem.indexOf(u8, script, "print(") == null);
        try std.testing.expect(std.mem.indexOf(u8, script, "debug(") == null);
    }

    try std.testing.expect(std.mem.indexOf(u8, rhai.deploy_topology_script, "session::delegate(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.deploy_topology_script, "vars::set_scoped(\"orchestrator_topology\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.dispatch_script, "session::send_message(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.status_script, "session::job(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.wait_script, "session::sleep(") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.close_script, "action: \"release\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.mcp_put_script, "vars::set_scoped(\"orchestrator_mcp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.mcp_put_script, "\"visible\", \"persisted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rhai.mount_inline_ref_script, "refs::mount_inline(") != null);
}
