//! Pure CLI command builders for tmux, rmux, zellij, and degraded system shells.
const std = @import("std");
const abi = @import("comux_abi");
const catalog = @import("catalog.zig");
const guard = @import("guard.zig");
const types = abi.types;
const Allocator = std.mem.Allocator;

pub const ActionArgs = struct {
    action: []const u8,
    session_id: ?[]const u8 = null,
    tab_id: ?[]const u8 = null,
    pane_id: ?[]const u8 = null,
    session_name: ?[]const u8 = null,
    recreate_if_missing: bool = false,
    cwd: ?[]const u8 = null,
    window_name: ?[]const u8 = null,
    tab_name: ?[]const u8 = null,
    layout: ?[]const u8 = null,
    direction: ?[]const u8 = null,
    floating: bool = false,
    split: ?[]const u8 = null,
    keys: ?[]const u8 = null,
    literal: bool = false,
    enter: bool = false,
    chars: ?[]const u8 = null,
    bytes: ?[]const u8 = null,
    full: bool = false,
    lines: ?u32 = null,
    width: ?u32 = null,
    height: ?u32 = null,
    match: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    command: ?[]const u8 = null,
};

pub const BuildError = error{
    InvalidArgument,
    UnsupportedAction,
    OutOfMemory,
};

fn formatTmuxTarget(scratch: Allocator, session_id: []const u8, tab_id: []const u8, pane_id: []const u8) ![]const u8 {
    if (pane_id.len > 0 and pane_id[0] == '%') {
        return pane_id;
    }
    return std.fmt.allocPrint(scratch, "{s}:{s}.{s}", .{ session_id, tab_id, pane_id });
}

fn checkSafeSlugOrName(val: []const u8) bool {
    if (val.len == 0 or val.len > 128) return false;
    if (val[0] == '-') return false;
    for (val) |ch| {
        if (ch == 0 or ch == '\r' or ch == '\n') return false;
    }
    return true;
}

fn isAsciiDigits(val: []const u8) bool {
    if (val.len == 0 or val.len > 32) return false;
    for (val) |ch| {
        if (!std.ascii.isDigit(ch)) return false;
    }
    return true;
}

pub const PaneCoords = struct {
    tab_id: []const u8,
    pane_id: []const u8,
};

pub fn buildLivenessCheck(scratch: Allocator, backend: catalog.BackendKind, binary: []const u8, session_id: []const u8) !types.ProcessSpec {
    return switch (backend) {
        .tmux, .rmux => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "has-session", "-t", session_id }),
            .capture = .pipes,
        },
        .zellij => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "--session", session_id, "action", "list-panes", "--json" }),
            .capture = .pipes,
        },
        .degraded_shell => BuildError.UnsupportedAction,
    };
}

pub fn buildZellijDeleteSpec(scratch: Allocator, binary: []const u8, session_id: []const u8) !types.ProcessSpec {
    return .{
        .program = binary,
        .args = try scratch.dupe([]const u8, &.{ "delete-session", "--force", session_id }),
        .capture = .pipes,
    };
}

pub fn buildTmuxRmuxCommand(
    scratch: Allocator,
    binary: []const u8,
    is_rmux: bool,
    args: ActionArgs,
    session_id: []const u8,
) !types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);

    if (std.mem.eql(u8, args.action, "create")) {
        try argv.appendSlice(&.{ "new-session", "-d", "-s", session_id });
        if (args.cwd) |cwd| {
            if (!checkSafeSlugOrName(cwd)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-c", cwd });
        }
        if (args.window_name) |wn| {
            if (!checkSafeSlugOrName(wn)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-n", wn });
        }
        try argv.appendSlice(&.{ "-P", "-F", "#{session_name}\t#{window_index}\t#{pane_index}" });
        if (args.command) |cmd| {
            try argv.append(cmd);
        }
        return .{ .program = binary, .args = argv.items, .cwd = args.cwd, .capture = .pipes, .detach_descendants = true };
    }

    if (std.mem.eql(u8, args.action, "list_panes")) {
        try argv.appendSlice(&.{
            "list-panes",
            "-s",
            "-t",
            session_id,
            "-F",
            "#{window_index}\t#{window_name}\t#{pane_index}\t#{pane_id}\t#{pane_active}\t#{pane_current_command}",
        });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "new_window")) {
        try argv.appendSlice(&.{ "new-window", "-t", session_id });
        if (args.window_name) |wn| {
            if (!checkSafeSlugOrName(wn)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-n", wn });
        }
        if (args.cwd) |cwd| {
            if (!checkSafeSlugOrName(cwd)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-c", cwd });
        }
        try argv.appendSlice(&.{ "-P", "-F", "#{window_index}\t#{pane_index}" });
        if (args.command) |cmd| {
            try argv.append(cmd);
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    const tab_id = args.tab_id orelse return BuildError.InvalidArgument;
    const pane_id = args.pane_id orelse return BuildError.InvalidArgument;
    const target = try formatTmuxTarget(scratch, session_id, tab_id, pane_id);

    if (std.mem.eql(u8, args.action, "split_pane")) {
        const split_flag = if (args.split) |s| blk: {
            if (std.mem.eql(u8, s, "horizontal")) break :blk "-h";
            if (std.mem.eql(u8, s, "vertical")) break :blk "-v";
            return BuildError.InvalidArgument;
        } else "-v";
        try argv.appendSlice(&.{ "split-window", split_flag, "-t", target });
        if (args.cwd) |cwd| {
            if (!checkSafeSlugOrName(cwd)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-c", cwd });
        }
        try argv.appendSlice(&.{ "-P", "-F", "#{window_index}\t#{pane_index}" });
        if (args.command) |cmd| {
            try argv.append(cmd);
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "send_keys")) {
        const keys = args.keys orelse return BuildError.InvalidArgument;
        try argv.appendSlice(&.{ "send-keys", "-t", target });
        if (args.literal) try argv.append("-l");
        try argv.append(keys);
        if (args.enter) try argv.append("Enter");
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "capture_pane")) {
        const lines = args.lines orelse 200;
        if (lines == 0 or lines > 10_000) return BuildError.InvalidArgument;
        const start = try std.fmt.allocPrint(scratch, "-{d}", .{lines});
        try argv.appendSlice(&.{ "capture-pane", "-p", "-t", target, "-S", start });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "resize_pane")) {
        if (args.width == null and args.height == null) return BuildError.InvalidArgument;
        try argv.appendSlice(&.{ "resize-pane", "-t", target });
        if (args.width) |w| {
            const ws = try std.fmt.allocPrint(scratch, "{d}", .{w});
            try argv.appendSlice(&.{ "-x", ws });
        }
        if (args.height) |h| {
            const hs = try std.fmt.allocPrint(scratch, "{d}", .{h});
            try argv.appendSlice(&.{ "-y", hs });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "select_pane")) {
        try argv.appendSlice(&.{ "select-pane", "-t", target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "kill_pane")) {
        try argv.appendSlice(&.{ "kill-pane", "-t", target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "kill_window")) {
        const win_target = try std.fmt.allocPrint(scratch, "{s}:{s}", .{ session_id, tab_id });
        try argv.appendSlice(&.{ "kill-window", "-t", win_target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "kill_session")) {
        try argv.appendSlice(&.{ "kill-session", "-t", session_id });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (is_rmux and std.mem.eql(u8, args.action, "wait_pane")) {
        try argv.appendSlice(&.{ "wait-pane", "-t", target });
        if (args.timeout_ms) |ms| {
            const ms_str = try std.fmt.allocPrint(scratch, "{d}", .{ms});
            try argv.appendSlice(&.{ "--timeout", ms_str });
        }
        if (args.match) |m| {
            try argv.append(m);
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (is_rmux and std.mem.eql(u8, args.action, "pane_snapshot")) {
        try argv.appendSlice(&.{ "pane-snapshot", "-t", target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    return BuildError.UnsupportedAction;
}

pub fn buildZellijCommand(
    scratch: Allocator,
    binary: []const u8,
    args: ActionArgs,
    session_id: []const u8,
) !types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);

    if (std.mem.eql(u8, args.action, "create")) {
        try argv.appendSlice(&.{ "attach", "--create-background", session_id });
        if (args.layout) |layout| {
            if (!checkSafeSlugOrName(layout)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "options", "--default-layout", layout });
        } else if (args.command) |cmd| {
            try argv.appendSlice(&.{ "--", cmd });
        }
        return .{ .program = binary, .args = argv.items, .cwd = args.cwd, .capture = .pipes, .detach_descendants = true };
    }

    if (std.mem.eql(u8, args.action, "delete_session")) {
        try argv.appendSlice(&.{ "delete-session", "--force", session_id });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    try argv.appendSlice(&.{ "--session", session_id, "action" });

    if (std.mem.eql(u8, args.action, "list_panes")) {
        try argv.appendSlice(&.{ "list-panes", "--tab", "--command", "--state", "--json" });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "new_tab")) {
        try argv.append("new-tab");
        if (args.tab_name) |tn| {
            if (!checkSafeSlugOrName(tn)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--name", tn });
        }
        if (args.cwd) |cwd| {
            if (!checkSafeSlugOrName(cwd)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--cwd", cwd });
        }
        if (args.layout) |layout| {
            if (!checkSafeSlugOrName(layout)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--layout", layout });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "new_pane")) {
        try argv.append("new-pane");
        if (args.tab_id) |tid| {
            if (isAsciiDigits(tid)) {
                try argv.appendSlice(&.{ "--tab-id", tid });
            }
        }
        if (args.direction) |dir| {
            if (!std.mem.eql(u8, dir, "right") and !std.mem.eql(u8, dir, "down") and !std.mem.eql(u8, dir, "left") and !std.mem.eql(u8, dir, "up")) {
                return BuildError.InvalidArgument;
            }
            try argv.appendSlice(&.{ "--direction", dir });
        }
        if (args.floating) try argv.append("--floating");
        if (args.cwd) |cwd| {
            if (!checkSafeSlugOrName(cwd)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--cwd", cwd });
        }
        if (args.command) |cmd| {
            try argv.appendSlice(&.{ "--", cmd });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "write_chars")) {
        const chars = args.chars orelse return BuildError.InvalidArgument;
        try argv.append("write-chars");
        if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-p", pid });
        }
        try argv.append(chars);
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "write_bytes")) {
        const byte_list = args.bytes orelse return BuildError.InvalidArgument;
        if (byte_list.len == 0) return BuildError.InvalidArgument;
        try argv.append("write");
        if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-p", pid });
        }
        for (byte_list) |b| {
            const dec = try std.fmt.allocPrint(scratch, "{d}", .{b});
            try argv.append(dec);
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "dump_screen")) {
        try argv.append("dump-screen");
        if (args.full) try argv.append("--full");
        if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-p", pid });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "focus_pane")) {
        if (args.direction) |dir| {
            if (!std.mem.eql(u8, dir, "right") and !std.mem.eql(u8, dir, "down") and !std.mem.eql(u8, dir, "left") and !std.mem.eql(u8, dir, "up")) {
                return BuildError.InvalidArgument;
            }
            try argv.appendSlice(&.{ "move-focus", dir });
        } else if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "focus-pane-id", pid });
        } else {
            try argv.append("focus-next-pane");
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "close_pane")) {
        try argv.append("close-pane");
        if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-p", pid });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.action, "close_tab")) {
        if (args.tab_id) |tid| {
            if (isAsciiDigits(tid)) {
                try argv.appendSlice(&.{ "close-tab-by-id", tid });
                return .{ .program = binary, .args = argv.items, .capture = .pipes };
            }
        }
        try argv.append("close-tab");
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    return BuildError.UnsupportedAction;
}

pub fn buildDegradedShellCommand(
    scratch: Allocator,
    binary: []const u8,
    command: []const u8,
    cwd: ?[]const u8,
) !types.ProcessSpec {
    if (command.len == 0) return BuildError.InvalidArgument;
    if (std.mem.eql(u8, binary, "pwsh") or std.mem.eql(u8, binary, "powershell")) {
        const wrapped = try std.mem.concat(scratch, u8, &.{
            "[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false); [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); $OutputEncoding = [Console]::OutputEncoding;\n",
            command,
        });
        return .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", wrapped }),
            .cwd = cwd,
            .capture = .pipes,
        };
    }
    if (std.mem.eql(u8, binary, "cmd")) {
        return .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "/c", command }),
            .cwd = cwd,
            .capture = .pipes,
        };
    }
    return .{
        .program = binary,
        .args = try scratch.dupe([]const u8, &.{ "-c", command }),
        .cwd = cwd,
        .capture = .pipes,
    };
}

pub fn attachCommand(scratch: Allocator, backend: catalog.BackendKind, binary: []const u8, session_id: []const u8) ![]const u8 {
    return switch (backend) {
        .zellij => std.fmt.allocPrint(scratch, "{s} attach {s}", .{ binary, session_id }),
        .rmux, .tmux => std.fmt.allocPrint(scratch, "{s} attach -t {s}", .{ binary, session_id }),
        .degraded_shell => "",
    };
}

pub fn isSessionMissingOutput(backend: catalog.BackendKind, stderr: []const u8) bool {
    _ = guard;
    return switch (backend) {
        .tmux, .rmux => std.mem.indexOf(u8, stderr, "can't find session") != null or
            std.mem.indexOf(u8, stderr, "session not found") != null or
            std.mem.indexOf(u8, stderr, "no server running") != null or
            std.mem.indexOf(u8, stderr, "No such file or directory") != null,
        .zellij => std.mem.indexOf(u8, stderr, "the session is not running") != null or
            std.mem.indexOf(u8, stderr, "not found") != null or
            std.mem.indexOf(u8, stderr, "No active session") != null or
            std.mem.indexOf(u8, stderr, "cannot find session") != null,
        .degraded_shell => false,
    };
}

pub fn parseZellijFirstTerminalPane(scratch: Allocator, stdout: []const u8) ?PaneCoords {
    const start = std.mem.indexOfScalar(u8, stdout, '[') orelse return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, stdout[start..], .{ .ignore_unknown_fields = true }) catch return null;
    if (parsed != .array) return null;
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const is_plugin = switch (item.object.get("is_plugin") orelse continue) {
            .bool => |b| b,
            else => continue,
        };
        if (is_plugin) continue;
        const pane_num = switch (item.object.get("id") orelse continue) {
            .integer => |n| if (n >= 0) n else continue,
            else => continue,
        };
        const tab_num: i64 = if (item.object.get("tab_id")) |tv| switch (tv) {
            .integer => |n| if (n >= 0) n else 0,
            else => 0,
        } else 0;
        const tab_id = std.fmt.allocPrint(scratch, "{d}", .{tab_num}) catch return null;
        const pane_id = std.fmt.allocPrint(scratch, "terminal_{d}", .{pane_num}) catch return null;
        return .{ .tab_id = tab_id, .pane_id = pane_id };
    }
    return null;
}
