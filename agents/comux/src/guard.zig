//! Strict single-session containment and coordinate validation for CoMux.
const std = @import("std");
const abi = @import("comux_abi");
const types = abi.types;

pub const BoundaryDecision = union(enum) {
    create: void,
    ok: struct {
        session_id: []const u8,
        tab_id: []const u8,
        pane_id: []const u8,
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

pub fn checkActionBoundary(
    action: []const u8,
    args_session_id: ?[]const u8,
    args_tab_id: ?[]const u8,
    args_pane_id: ?[]const u8,
    bound_session_id: ?[]const u8,
) BoundaryDecision {
    if (std.mem.eql(u8, action, "create")) {
        return .{ .create = {} };
    }

    const bound = bound_session_id orelse return .{
        .err = fail("session_not_created", "No CoMux session has been created yet; call action='create' first."),
    };
    if (bound.len == 0) {
        return .{
            .err = fail("session_not_created", "No CoMux session has been created yet; call action='create' first."),
        };
    }

    const sid = args_session_id orelse return .{
        .err = fail("invalid_request", "session_id is required for every CoMux action after create."),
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

    const tid = args_tab_id orelse return .{
        .err = fail("invalid_request", "tab_id is required for every CoMux action after create."),
    };
    if (!validateCoord(tid)) {
        return .{
            .err = fail("invalid_request", "tab_id contains invalid or disallowed characters."),
        };
    }

    const pid = args_pane_id orelse return .{
        .err = fail("invalid_request", "pane_id is required for every CoMux action after create."),
    };
    if (!validateCoord(pid)) {
        return .{
            .err = fail("invalid_request", "pane_id contains invalid or disallowed characters."),
        };
    }

    return .{ .ok = .{
        .session_id = sid,
        .tab_id = tid,
        .pane_id = pid,
    } };
}
