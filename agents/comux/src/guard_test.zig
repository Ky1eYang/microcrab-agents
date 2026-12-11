const std = @import("std");
const guard = @import("guard.zig");

test "guard enforces single-session containment and per-tool coordinate granularity" {
    try std.testing.expect(guard.validateSessionSlug("comux-12ab34cd"));
    try std.testing.expect(!guard.validateSessionSlug("-bad"));
    try std.testing.expect(!guard.validateSessionSlug("bad:session"));
    try std.testing.expect(guard.validateCoord("0"));
    try std.testing.expect(guard.validateCoord("%12"));
    try std.testing.expect(guard.validateCoord("terminal_0"));
    try std.testing.expect(!guard.validateCoord("-t"));
    try std.testing.expect(!guard.validateCoord("0:1"));

    // Session-only check without bound session -> session_not_created.
    const no_sess = guard.checkSessionOnly("comux-1", null);
    try std.testing.expectEqualStrings("session_not_created", no_sess.err.code);

    // Cross-session attempt -> cross_session_denied.
    const cross = guard.checkSessionOnly("other-sess", "comux-1");
    try std.testing.expectEqualStrings("cross_session_denied", cross.err.code);

    // Session-only succeeds for list_panes / close_session without tab_id or pane_id.
    const sess_ok = guard.checkSessionOnly("comux-1", "comux-1");
    try std.testing.expectEqualStrings("comux-1", sess_ok.ok);

    // Pane-bound requires pane_id, allows optional tab_id.
    const no_pane = guard.checkPaneBound("comux-1", null, null, "comux-1");
    try std.testing.expectEqualStrings("invalid_request", no_pane.err.code);
    const pane_ok = guard.checkPaneBound("comux-1", null, "terminal_0", "comux-1");
    try std.testing.expectEqualStrings("terminal_0", pane_ok.ok.pane_id);
    try std.testing.expect(pane_ok.ok.tab_id == null);

    // Layout op checks exact required coords.
    try std.testing.expect(guard.checkLayoutBoundary("new_tab", "comux-1", null, null, null, "comux-1") == .ok);
    try std.testing.expectEqualStrings("invalid_request", guard.checkLayoutBoundary("close_tab", "comux-1", null, null, null, "comux-1").err.code);
    try std.testing.expect(guard.checkLayoutBoundary("close_tab", "comux-1", "1", null, null, "comux-1") == .ok);
    try std.testing.expectEqualStrings("invalid_request", guard.checkLayoutBoundary("close_pane", "comux-1", "1", null, null, "comux-1").err.code);
    try std.testing.expect(guard.checkLayoutBoundary("focus_pane", "comux-1", null, null, "right", "comux-1") == .ok);
    try std.testing.expectEqualStrings("invalid_request", guard.checkLayoutBoundary("focus_pane", "comux-1", null, null, null, "comux-1").err.code);
}
