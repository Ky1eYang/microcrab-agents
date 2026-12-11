//! Pure CLI command builders and normalized output parsers for zellij, rmux, tmux, and degraded shells.
const std = @import("std");
const abi = @import("comux_abi");
const catalog = @import("catalog.zig");
const types = abi.types;
const Allocator = std.mem.Allocator;

pub const BuildError = error{
    InvalidArgument,
    UnsupportedByBackend,
    OutOfMemory,
};

pub const PaneCoords = struct {
    tab_id: []const u8,
    pane_id: []const u8,
};

pub const PaneInfo = struct {
    tab_id: []const u8,
    tab_name: []const u8 = "",
    pane_id: []const u8,
    title: []const u8 = "",
    command: []const u8 = "",
    is_focused: bool = false,
    is_floating: bool = false,
    exited: bool = false,
    exit_status: ?i64 = null,
};

pub const LayoutArgs = struct {
    op: []const u8,
    tab_id: ?[]const u8 = null,
    pane_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    direction: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    command: ?[]const u8 = null,
    layout: ?[]const u8 = null,
    floating: bool = false,
    no_focus: bool = true,
    width: ?u32 = null,
    height: ?u32 = null,
};

fn formatTmuxTarget(scratch: Allocator, session_id: []const u8, tab_id: ?[]const u8, pane_id: []const u8) ![]const u8 {
    if (pane_id.len > 0 and pane_id[0] == '%') {
        return pane_id;
    }
    const tid = tab_id orelse "0";
    return std.fmt.allocPrint(scratch, "{s}:{s}.{s}", .{ session_id, tid, pane_id });
}

fn checkSafeSlugOrName(val: []const u8) bool {
    if (val.len == 0 or val.len > 4096) return false;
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

pub fn buildLivenessCheck(scratch: Allocator, backend: catalog.BackendKind, binary: []const u8, session_id: []const u8) BuildError!types.ProcessSpec {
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
        .degraded_shell => BuildError.UnsupportedByBackend,
    };
}

pub fn buildZellijDeleteSpec(scratch: Allocator, binary: []const u8, session_id: []const u8) BuildError!types.ProcessSpec {
    return .{
        .program = binary,
        .args = try scratch.dupe([]const u8, &.{ "delete-session", "--force", session_id }),
        .capture = .pipes,
    };
}

pub fn buildCreateSession(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    cwd: ?[]const u8,
    layout: ?[]const u8,
    command: ?[]const u8,
) BuildError!types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);
    switch (backend) {
        .zellij => {
            try argv.appendSlice(&.{ "attach", "--create-background", session_id });
            if (layout) |l| {
                if (!checkSafeSlugOrName(l)) return BuildError.InvalidArgument;
                try argv.appendSlice(&.{ "options", "--default-layout", l });
            } else if (command) |cmd| {
                try argv.appendSlice(&.{ "--", cmd });
            }
            return .{ .program = binary, .args = argv.items, .cwd = cwd, .capture = .pipes, .detach_descendants = true };
        },
        .tmux, .rmux => {
            try argv.appendSlice(&.{ "new-session", "-d", "-s", session_id });
            if (cwd) |c| {
                if (!checkSafeSlugOrName(c)) return BuildError.InvalidArgument;
                try argv.appendSlice(&.{ "-c", c });
            }
            try argv.appendSlice(&.{ "-P", "-F", "#{session_name}\t#{window_index}\t#{pane_id}" });
            if (command) |cmd| {
                try argv.append(cmd);
            }
            return .{ .program = binary, .args = argv.items, .cwd = cwd, .capture = .pipes, .detach_descendants = true };
        },
        .degraded_shell => return BuildError.UnsupportedByBackend,
    }
}

pub fn buildCloseSession(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
) BuildError!types.ProcessSpec {
    return switch (backend) {
        .zellij => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "delete-session", "--force", session_id }),
            .capture = .pipes,
        },
        .tmux, .rmux => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "kill-session", "-t", session_id }),
            .capture = .pipes,
        },
        .degraded_shell => BuildError.UnsupportedByBackend,
    };
}

pub fn buildListPanes(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
) BuildError!types.ProcessSpec {
    return switch (backend) {
        .zellij => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{ "--session", session_id, "action", "list-panes", "--tab", "--command", "--state", "--json" }),
            .capture = .pipes,
        },
        .tmux, .rmux => .{
            .program = binary,
            .args = try scratch.dupe([]const u8, &.{
                "list-panes",
                "-s",
                "-t",
                session_id,
                "-F",
                "#{window_index}\t#{window_name}\t#{pane_id}\t#{pane_title}\t#{pane_current_command}\t#{pane_active}\t#{pane_dead}",
            }),
            .capture = .pipes,
        },
        .degraded_shell => BuildError.UnsupportedByBackend,
    };
}

pub fn buildSnapshot(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    tab_id: ?[]const u8,
    pane_id: []const u8,
    lines: ?u32,
    full: bool,
    include_ansi: bool,
) BuildError!types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);
    switch (backend) {
        .zellij => {
            if (!checkSafeSlugOrName(pane_id)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--session", session_id, "action", "dump-screen", "-p", pane_id });
            if (full or lines != null) try argv.append("--full");
            if (include_ansi) try argv.append("--ansi");
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .tmux, .rmux => {
            const target = try formatTmuxTarget(scratch, session_id, tab_id, pane_id);
            try argv.appendSlice(&.{ "capture-pane", "-p", "-t", target });
            if (include_ansi) try argv.append("-e");
            if (full) {
                try argv.appendSlice(&.{ "-S", "-" });
            } else if (lines) |l| {
                if (l == 0 or l > 10_000) return BuildError.InvalidArgument;
                const start = try std.fmt.allocPrint(scratch, "-{d}", .{l});
                try argv.appendSlice(&.{ "-S", start });
            }
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .degraded_shell => return BuildError.UnsupportedByBackend,
    }
}

pub fn buildWriteText(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    tab_id: ?[]const u8,
    pane_id: []const u8,
    text: []const u8,
) BuildError!types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);
    switch (backend) {
        .zellij => {
            if (!checkSafeSlugOrName(pane_id)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--session", session_id, "action", "write-chars", "-p", pane_id, text });
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .tmux, .rmux => {
            const target = try formatTmuxTarget(scratch, session_id, tab_id, pane_id);
            try argv.appendSlice(&.{ "send-keys", "-t", target, "-l", "--", text });
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .degraded_shell => return BuildError.UnsupportedByBackend,
    }
}

pub fn buildWriteBytes(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    tab_id: ?[]const u8,
    pane_id: []const u8,
    bytes: []const u8,
) BuildError!types.ProcessSpec {
    if (bytes.len == 0) return BuildError.InvalidArgument;
    var argv = std.ArrayList([]const u8).init(scratch);
    switch (backend) {
        .zellij => {
            if (!checkSafeSlugOrName(pane_id)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--session", session_id, "action", "write", "-p", pane_id });
            for (bytes) |b| {
                const dec = try std.fmt.allocPrint(scratch, "{d}", .{b});
                try argv.append(dec);
            }
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .tmux, .rmux => {
            const target = try formatTmuxTarget(scratch, session_id, tab_id, pane_id);
            try argv.appendSlice(&.{ "send-keys", "-t", target, "-H" });
            for (bytes) |b| {
                const hex = try std.fmt.allocPrint(scratch, "{x:0>2}", .{b});
                try argv.append(hex);
            }
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        },
        .degraded_shell => return BuildError.UnsupportedByBackend,
    }
}

pub fn buildLayoutCommand(
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    args: LayoutArgs,
) BuildError!types.ProcessSpec {
    return switch (backend) {
        .zellij => buildZellijLayout(scratch, binary, session_id, args),
        .tmux, .rmux => buildTmuxLayout(scratch, binary, session_id, args),
        .degraded_shell => BuildError.UnsupportedByBackend,
    };
}

fn buildZellijLayout(
    scratch: Allocator,
    binary: []const u8,
    session_id: []const u8,
    args: LayoutArgs,
) BuildError!types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);
    try argv.appendSlice(&.{ "--session", session_id, "action" });

    if (std.mem.eql(u8, args.op, "new_tab")) {
        try argv.append("new-tab");
        if (args.name) |n| {
            if (!checkSafeSlugOrName(n)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--name", n });
        }
        if (args.cwd) |c| {
            if (!checkSafeSlugOrName(c)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--cwd", c });
        }
        if (args.layout) |l| {
            if (!checkSafeSlugOrName(l)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--layout", l });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "close_tab")) {
        const tid = args.tab_id orelse return BuildError.InvalidArgument;
        if (isAsciiDigits(tid)) {
            try argv.appendSlice(&.{ "close-tab-by-id", tid });
        } else {
            try argv.append("close-tab");
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "rename_tab")) {
        const tid = args.tab_id orelse return BuildError.InvalidArgument;
        const name = args.name orelse return BuildError.InvalidArgument;
        if (!checkSafeSlugOrName(name)) return BuildError.InvalidArgument;
        try argv.append("rename-tab");
        if (isAsciiDigits(tid)) {
            try argv.appendSlice(&.{ "--tab-id", tid });
        }
        try argv.append(name);
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "new_pane")) {
        try argv.append("new-pane");
        if (args.no_focus) try argv.append("--no-focus");
        if (args.tab_id) |tid| {
            if (isAsciiDigits(tid)) try argv.appendSlice(&.{ "--tab-id", tid });
        }
        if (args.direction) |dir| {
            if (std.mem.eql(u8, dir, "right") or std.mem.eql(u8, dir, "down")) {
                try argv.appendSlice(&.{ "--direction", dir });
            } else if (std.mem.eql(u8, dir, "left") or std.mem.eql(u8, dir, "up")) {
                return BuildError.UnsupportedByBackend;
            } else {
                return BuildError.InvalidArgument;
            }
        }
        if (args.floating) try argv.append("--floating");
        if (args.name) |n| {
            if (!checkSafeSlugOrName(n)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--name", n });
        }
        if (args.cwd) |c| {
            if (!checkSafeSlugOrName(c)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "--cwd", c });
        }
        if (args.command) |cmd| {
            try argv.appendSlice(&.{ "--", cmd });
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "close_pane")) {
        const pid = args.pane_id orelse return BuildError.InvalidArgument;
        if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
        try argv.appendSlice(&.{ "close-pane", "-p", pid });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "rename_pane")) {
        const pid = args.pane_id orelse return BuildError.InvalidArgument;
        const name = args.name orelse return BuildError.InvalidArgument;
        if (!checkSafeSlugOrName(pid) or !checkSafeSlugOrName(name)) return BuildError.InvalidArgument;
        try argv.appendSlice(&.{ "rename-pane", "-p", pid, name });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "focus_pane")) {
        if (args.pane_id) |pid| {
            if (!checkSafeSlugOrName(pid)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "focus-pane-id", pid });
        } else if (args.direction) |dir| {
            if (!std.mem.eql(u8, dir, "right") and !std.mem.eql(u8, dir, "down") and !std.mem.eql(u8, dir, "left") and !std.mem.eql(u8, dir, "up")) {
                return BuildError.InvalidArgument;
            }
            try argv.appendSlice(&.{ "move-focus", dir });
        } else {
            return BuildError.InvalidArgument;
        }
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "resize_pane")) {
        return BuildError.UnsupportedByBackend;
    }

    return BuildError.InvalidArgument;
}

fn buildTmuxLayout(
    scratch: Allocator,
    binary: []const u8,
    session_id: []const u8,
    args: LayoutArgs,
) BuildError!types.ProcessSpec {
    var argv = std.ArrayList([]const u8).init(scratch);

    if (std.mem.eql(u8, args.op, "new_tab")) {
        try argv.appendSlice(&.{ "new-window", "-t", session_id });
        if (args.name) |n| {
            if (!checkSafeSlugOrName(n)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-n", n });
        }
        if (args.cwd) |c| {
            if (!checkSafeSlugOrName(c)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-c", c });
        }
        try argv.appendSlice(&.{ "-P", "-F", "#{window_index}\t#{pane_id}" });
        if (args.command) |cmd| try argv.append(cmd);
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "close_tab")) {
        const tid = args.tab_id orelse return BuildError.InvalidArgument;
        const win_target = try std.fmt.allocPrint(scratch, "{s}:{s}", .{ session_id, tid });
        try argv.appendSlice(&.{ "kill-window", "-t", win_target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "rename_tab")) {
        const tid = args.tab_id orelse return BuildError.InvalidArgument;
        const name = args.name orelse return BuildError.InvalidArgument;
        if (!checkSafeSlugOrName(name)) return BuildError.InvalidArgument;
        const win_target = try std.fmt.allocPrint(scratch, "{s}:{s}", .{ session_id, tid });
        try argv.appendSlice(&.{ "rename-window", "-t", win_target, name });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "new_pane")) {
        if (args.floating) return BuildError.UnsupportedByBackend;
        const split_flag = if (args.direction) |dir| blk: {
            if (std.mem.eql(u8, dir, "right") or std.mem.eql(u8, dir, "left")) break :blk "-h";
            if (std.mem.eql(u8, dir, "down") or std.mem.eql(u8, dir, "up")) break :blk "-v";
            return BuildError.InvalidArgument;
        } else "-v";
        try argv.appendSlice(&.{ "split-window", split_flag });
        if (args.no_focus) try argv.append("-d");
        if (args.pane_id) |pid| {
            const target = try formatTmuxTarget(scratch, session_id, args.tab_id, pid);
            try argv.appendSlice(&.{ "-t", target });
        } else if (args.tab_id) |tid| {
            const win_target = try std.fmt.allocPrint(scratch, "{s}:{s}", .{ session_id, tid });
            try argv.appendSlice(&.{ "-t", win_target });
        } else {
            try argv.appendSlice(&.{ "-t", session_id });
        }
        if (args.cwd) |c| {
            if (!checkSafeSlugOrName(c)) return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "-c", c });
        }
        try argv.appendSlice(&.{ "-P", "-F", "#{window_index}\t#{pane_id}" });
        if (args.command) |cmd| try argv.append(cmd);
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "close_pane")) {
        const pid = args.pane_id orelse return BuildError.InvalidArgument;
        const target = try formatTmuxTarget(scratch, session_id, args.tab_id, pid);
        try argv.appendSlice(&.{ "kill-pane", "-t", target });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "rename_pane")) {
        const pid = args.pane_id orelse return BuildError.InvalidArgument;
        const name = args.name orelse return BuildError.InvalidArgument;
        if (!checkSafeSlugOrName(name)) return BuildError.InvalidArgument;
        const target = try formatTmuxTarget(scratch, session_id, args.tab_id, pid);
        try argv.appendSlice(&.{ "select-pane", "-t", target, "-T", name });
        return .{ .program = binary, .args = argv.items, .capture = .pipes };
    }

    if (std.mem.eql(u8, args.op, "focus_pane")) {
        if (args.pane_id) |pid| {
            const target = try formatTmuxTarget(scratch, session_id, args.tab_id, pid);
            try argv.appendSlice(&.{ "select-pane", "-t", target });
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        }
        if (args.direction) |dir| {
            const flag = if (std.mem.eql(u8, dir, "right"))
                "-R"
            else if (std.mem.eql(u8, dir, "left"))
                "-L"
            else if (std.mem.eql(u8, dir, "up"))
                "-U"
            else if (std.mem.eql(u8, dir, "down"))
                "-D"
            else
                return BuildError.InvalidArgument;
            try argv.appendSlice(&.{ "select-pane", "-t", session_id, flag });
            return .{ .program = binary, .args = argv.items, .capture = .pipes };
        }
        return BuildError.InvalidArgument;
    }

    if (std.mem.eql(u8, args.op, "resize_pane")) {
        const pid = args.pane_id orelse return BuildError.InvalidArgument;
        if (args.width == null and args.height == null) return BuildError.InvalidArgument;
        const target = try formatTmuxTarget(scratch, session_id, args.tab_id, pid);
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

    return BuildError.InvalidArgument;
}

pub fn buildDegradedShellCommand(
    scratch: Allocator,
    binary: []const u8,
    command: []const u8,
    cwd: ?[]const u8,
) BuildError!types.ProcessSpec {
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

pub fn parseZellijPanes(scratch: Allocator, stdout: []const u8) ![]const PaneInfo {
    var list = std.ArrayList(PaneInfo).init(scratch);
    const start = std.mem.indexOfScalar(u8, stdout, '[') orelse return list.items;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, stdout[start..], .{ .ignore_unknown_fields = true }) catch return list.items;
    if (parsed != .array) return list.items;

    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        const is_plugin = if (obj.get("is_plugin")) |v| switch (v) {
            .bool => |b| b,
            else => false,
        } else false;
        if (is_plugin) continue;

        const pane_num = if (obj.get("id")) |v| switch (v) {
            .integer => |n| if (n >= 0) n else continue,
            else => continue,
        } else continue;

        const tab_num: i64 = if (obj.get("tab_id")) |v| switch (v) {
            .integer => |n| if (n >= 0) n else 0,
            else => 0,
        } else 0;

        try list.append(.{
            .tab_id = try std.fmt.allocPrint(scratch, "{d}", .{tab_num}),
            .tab_name = jsonOptStr(obj, "tab_name") orelse "",
            .pane_id = try std.fmt.allocPrint(scratch, "terminal_{d}", .{pane_num}),
            .title = jsonOptStr(obj, "title") orelse "",
            .command = jsonOptStr(obj, "terminal_command") orelse jsonOptStr(obj, "command") orelse "",
            .is_focused = jsonOptBool(obj, "is_focused") orelse false,
            .is_floating = jsonOptBool(obj, "is_floating") orelse false,
            .exited = jsonOptBool(obj, "exited") orelse false,
            .exit_status = jsonOptI64(obj, "exit_status"),
        });
    }
    return list.items;
}

pub fn parseTmuxPanes(scratch: Allocator, stdout: []const u8) ![]const PaneInfo {
    var list = std.ArrayList(PaneInfo).init(scratch);
    var lines = std.mem.splitScalar(u8, stdout, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const tab_id = cols.next() orelse continue;
        const tab_name = cols.next() orelse "";
        const pane_id = cols.next() orelse continue;
        const title = cols.next() orelse "";
        const cmd = cols.next() orelse "";
        const active = cols.next() orelse "0";
        const dead = cols.next() orelse "0";
        try list.append(.{
            .tab_id = tab_id,
            .tab_name = tab_name,
            .pane_id = pane_id,
            .title = title,
            .command = cmd,
            .is_focused = std.mem.eql(u8, active, "1"),
            .is_floating = false,
            .exited = std.mem.eql(u8, dead, "1"),
            .exit_status = null,
        });
    }
    return list.items;
}

pub fn parseZellijFirstTerminalPane(scratch: Allocator, stdout: []const u8) ?PaneCoords {
    const panes = parseZellijPanes(scratch, stdout) catch return null;
    if (panes.len == 0) return null;
    return .{ .tab_id = panes[0].tab_id, .pane_id = panes[0].pane_id };
}

pub fn parseZellijStartupAboutPlugin(scratch: Allocator, stdout: []const u8) ?[]const u8 {
    const start = std.mem.indexOfScalar(u8, stdout, '[') orelse return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, stdout[start..], .{ .ignore_unknown_fields = true }) catch return null;
    if (parsed != .array) return null;
    for (parsed.array.items) |item| {
        if (item != .object) continue;
        const obj = item.object;
        if (!(jsonOptBool(obj, "is_plugin") orelse false)) continue;
        if (!(jsonOptBool(obj, "is_floating") orelse false)) continue;
        const title = jsonOptStr(obj, "title") orelse continue;
        if (!std.mem.eql(u8, title, "about")) continue;
        const id = jsonOptI64(obj, "id") orelse continue;
        if (id < 0) continue;
        return std.fmt.allocPrint(scratch, "plugin_{d}", .{id}) catch return null;
    }
    return null;
}

pub fn parseZellijCreatedPaneId(stdout: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    if (std.mem.startsWith(u8, trimmed, "terminal_") and trimmed.len > "terminal_".len) {
        return trimmed;
    }
    return null;
}

pub fn trimTrailingLines(scratch: Allocator, text: []const u8, max_lines: ?u32) ![]const u8 {
    var list = std.ArrayList([]const u8).init(scratch);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        try list.append(std.mem.trimRight(u8, raw, " \t\r"));
    }
    while (list.items.len > 0 and list.items[list.items.len - 1].len == 0) {
        _ = list.pop();
    }
    if (max_lines) |limit| {
        const lim: usize = @intCast(limit);
        if (list.items.len > lim) {
            return std.mem.join(scratch, "\n", list.items[list.items.len - lim ..]);
        }
    }
    return std.mem.join(scratch, "\n", list.items);
}

fn jsonOptStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonOptBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn jsonOptI64(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| n,
        else => null,
    };
}
