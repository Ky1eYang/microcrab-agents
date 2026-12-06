const std = @import("std");
const guard = @import("guard.zig");

test "guard enforces single-session containment and explicit coordinates" {
    try std.testing.expect(guard.validateSessionSlug("comux-12ab34cd"));
    try std.testing.expect(!guard.validateSessionSlug("-bad"));
    try std.testing.expect(!guard.validateSessionSlug("bad:session"));
    try std.testing.expect(!guard.validateSessionSlug("bad.session"));
    try std.testing.expect(guard.validateCoord("0"));
    try std.testing.expect(guard.validateCoord("%12"));
    try std.testing.expect(!guard.validateCoord("-t"));
    try std.testing.expect(!guard.validateCoord("0:1"));

    // Create passes even without bound session.
    const c = guard.checkActionBoundary("create", null, null, null, null);
    try std.testing.expect(c == .create);

    // Non-create without bound session -> session_not_created.
    const no_sess = guard.checkActionBoundary("send_keys", "comux-1", "0", "0", null);
    try std.testing.expectEqualStrings("session_not_created", no_sess.err.code);

    // Cross-session attempt -> cross_session_denied.
    const cross = guard.checkActionBoundary("send_keys", "other-sess", "0", "0", "comux-1");
    try std.testing.expectEqualStrings("cross_session_denied", cross.err.code);

    // Missing tab_id or pane_id -> invalid_request.
    const no_tab = guard.checkActionBoundary("send_keys", "comux-1", null, "0", "comux-1");
    try std.testing.expectEqualStrings("invalid_request", no_tab.err.code);
    const no_pane = guard.checkActionBoundary("send_keys", "comux-1", "0", null, "comux-1");
    try std.testing.expectEqualStrings("invalid_request", no_pane.err.code);

    // Valid matching session and coordinates -> ok.
    const ok = guard.checkActionBoundary("send_keys", "comux-1", "0", "1", "comux-1");
    try std.testing.expectEqualStrings("comux-1", ok.ok.session_id);
    try std.testing.expectEqualStrings("0", ok.ok.tab_id);
    try std.testing.expectEqualStrings("1", ok.ok.pane_id);
}
