//! Strict single-session containment and per-tool coordinate validation for CoMux.
const std = @import("std");
const abi = @import("comux_abi");
const types = abi.types;

pub const SessionDecision = union(enum) {
    ok: []const u8,
    err: types.ToolFailure,
};

pub const PaneDecision = union(enum) {
    ok: struct {
        session_id: []const u8,
        tab_id: ?[]const u8,
        pane_id: []const u8,
    },
    err: types.ToolFailure,
};

pub const LayoutDecision = union(enum) {
    ok: struct {
        session_id: []const u8,
        tab_id: ?[]const u8,
        pane_id: ?[]const u8,
    },
    err: types.ToolFailure,
};

pub fn validateSessionSlug(name: []const u8) bool {
    if (name.len == 0 or name.len > 48) return false;
    if (!std.ascii.isAlphanumeric(name[0])) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

pub fn validateCoord(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    if (value[0] == '-') return false;
    if (value[0] == '%') {
        if (value.len == 1) return false;
        for (value[1..]) |ch| {
            if (!std.ascii.isDigit(ch)) return false;
        }
        return true;
    }
    for (value) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

fn fail(code: []const u8, message: []const u8) types.ToolFailure {
    return .{
        .kind = .failed,
        .code = code,
        .message = message,
        .retryable = false,
    };
}

pub fn checkSessionOnly(
    args_session_id: ?[]const u8,
    bound_session_id: ?[]const u8,
) SessionDecision {
    const bound = bound_session_id orelse return .{
        .err = fail("session_not_created", "No CoMux session has been created yet; call mux_create_session first."),
    };
    if (bound.len == 0) {
        return .{
            .err = fail("session_not_created", "No CoMux session has been created yet; call mux_create_session first."),
        };
    }

    const sid = args_session_id orelse return .{
        .err = fail("invalid_request", "session_id is required."),
    };
    if (!validateSessionSlug(sid)) {
        return .{
            .err = fail("invalid_request", "session_id must be 1..=48 ASCII [A-Za-z0-9_-] starting with an alphanumeric character."),
        };
    }
    if (!std.mem.eql(u8, sid, bound)) {
        return .{
            .err = fail("cross_session_denied", "CoMux cannot cross session boundaries; session_id must match the confirmed session created by this Agent."),
        };
    }
    return .{ .ok = sid };
}

pub fn checkPaneBound(
    args_session_id: ?[]const u8,
    args_tab_id: ?[]const u8,
    args_pane_id: ?[]const u8,
    bound_session_id: ?[]const u8,
) PaneDecision {
    const sid = switch (checkSessionOnly(args_session_id, bound_session_id)) {
        .ok => |s| s,
        .err => |f| return .{ .err = f },
    };

    if (args_tab_id) |tid| {
        if (!validateCoord(tid)) {
            return .{ .err = fail("invalid_request", "tab_id contains invalid or disallowed characters.") };
        }
    }

    const pid = args_pane_id orelse return .{
        .err = fail("invalid_request", "pane_id is required."),
    };
    if (!validateCoord(pid)) {
        return .{ .err = fail("invalid_request", "pane_id contains invalid or disallowed characters.") };
    }

    return .{ .ok = .{
        .session_id = sid,
        .tab_id = args_tab_id,
        .pane_id = pid,
    } };
}

pub fn checkLayoutBoundary(
    op: []const u8,
    args_session_id: ?[]const u8,
    args_tab_id: ?[]const u8,
    args_pane_id: ?[]const u8,
    direction: ?[]const u8,
    bound_session_id: ?[]const u8,
) LayoutDecision {
    const sid = switch (checkSessionOnly(args_session_id, bound_session_id)) {
        .ok => |s| s,
        .err => |f| return .{ .err = f },
    };

    if (args_tab_id) |tid| {
        if (!validateCoord(tid)) {
            return .{ .err = fail("invalid_request", "tab_id contains invalid or disallowed characters.") };
        }
    }
    if (args_pane_id) |pid| {
        if (!validateCoord(pid)) {
            return .{ .err = fail("invalid_request", "pane_id contains invalid or disallowed characters.") };
        }
    }

    if (std.mem.eql(u8, op, "close_tab") or std.mem.eql(u8, op, "rename_tab")) {
        if (args_tab_id == null) {
            return .{ .err = fail("invalid_request", "tab_id is required for close_tab and rename_tab.") };
        }
    } else if (std.mem.eql(u8, op, "close_pane") or std.mem.eql(u8, op, "rename_pane") or std.mem.eql(u8, op, "resize_pane")) {
        if (args_pane_id == null) {
            return .{ .err = fail("invalid_request", "pane_id is required for close_pane, rename_pane, and resize_pane.") };
        }
    } else if (std.mem.eql(u8, op, "focus_pane")) {
        if (args_pane_id == null and direction == null) {
            return .{ .err = fail("invalid_request", "focus_pane requires pane_id or direction.") };
        }
    } else if (!std.mem.eql(u8, op, "new_tab") and !std.mem.eql(u8, op, "new_pane")) {
        return .{ .err = fail("invalid_request", "Unknown mux_manage_layout op.") };
    }

    return .{ .ok = .{
        .session_id = sid,
        .tab_id = args_tab_id,
        .pane_id = args_pane_id,
    } };
}
