//! Host environment probing (`zellij > rmux > tmux > system shell`) and backend selection.
const std = @import("std");
const catalog = @import("catalog.zig");
const Allocator = std.mem.Allocator;

pub const ProbeTarget = struct {
    tool_name: []const u8,
    binary: []const u8,
    args: []const []const u8,
    backend: catalog.BackendKind,
};

pub const ComuxEnv = struct {
    backend: []const u8,
    tool: []const u8,
    binary: []const u8,
    os_family: []const u8 = "other",
    os: []const u8 = "",
    arch: []const u8 = "",
    host_shell: []const u8 = "",
    degraded: bool,
    notice: []const u8,
};

pub const InitSelection = struct {
    comux_env: ComuxEnv,
    excluded_tools: []const []const u8,
};

pub fn probeOrder(scratch: Allocator, host: catalog.HostInfo) ![]const ProbeTarget {
    if (!host.linked("process")) return &.{};
    var targets = std.ArrayList(ProbeTarget).init(scratch);
    try targets.appendSlice(&.{
        .{
            .tool_name = "zellij",
            .binary = "zellij",
            .args = &.{"--version"},
            .backend = .zellij,
        },
        .{
            .tool_name = "rmux",
            .binary = "rmux",
            .args = &.{"-V"},
            .backend = .rmux,
        },
        .{
            .tool_name = "tmux",
            .binary = "tmux",
            .args = &.{"-V"},
            .backend = .tmux,
        },
    });

    const shells = try catalog.candidateShells(scratch, host);
    for (shells) |sh| {
        if (std.mem.eql(u8, sh, "pwsh")) {
            try targets.append(.{
                .tool_name = "pwsh",
                .binary = "pwsh",
                .args = &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "$PSVersionTable.PSVersion.ToString()" },
                .backend = .degraded_shell,
            });
        } else if (std.mem.eql(u8, sh, "powershell")) {
            try targets.append(.{
                .tool_name = "powershell",
                .binary = "powershell",
                .args = &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", "exit 0" },
                .backend = .degraded_shell,
            });
        } else if (std.mem.eql(u8, sh, "cmd")) {
            try targets.append(.{
                .tool_name = "cmd",
                .binary = "cmd",
                .args = &.{ "/c", "ver" },
                .backend = .degraded_shell,
            });
        } else if (std.mem.eql(u8, sh, "bash")) {
            try targets.append(.{
                .tool_name = "bash",
                .binary = "bash",
                .args = &.{"--version"},
                .backend = .degraded_shell,
            });
        } else {
            const binary = if (host.os_family == .other and host.shell.len > 0) host.shell else sh;
            try targets.append(.{
                .tool_name = sh,
                .binary = binary,
                .args = &.{ "-c", "exit 0" },
                .backend = .degraded_shell,
            });
        }
    }

    return targets.items;
}

pub fn selectBackend(
    scratch: Allocator,
    host: catalog.HostInfo,
    targets: []const ProbeTarget,
    passed: []const bool,
) !?InitSelection {
    std.debug.assert(targets.len == passed.len);
    var winner: ?ProbeTarget = null;
    for (targets, passed) |target, ok| {
        if (ok) {
            winner = target;
            break;
        }
    }
    const chosen = winner orelse return null;

    const degraded = !chosen.backend.isMultiplexer();
    const all_tools = try catalog.candidateTools(scratch, host);
    var excluded = std.ArrayList([]const u8).init(scratch);
    for (all_tools) |tool| {
        if (!degraded) {
            if (!catalog.isMuxTool(tool)) {
                try excluded.append(tool);
            }
        } else {
            if (!std.mem.eql(u8, tool, chosen.tool_name)) {
                try excluded.append(tool);
            }
        }
    }

    const os_family_str = @tagName(host.os_family);
    const notice = if (!degraded)
        try std.fmt.allocPrint(
            scratch,
            "Shared terminal multiplexer '{s}' detected and active on {s}/{s} (host_shell={s}).",
            .{ chosen.tool_name, host.os, host.arch, host.shell },
        )
    else
        try std.fmt.allocPrint(
            scratch,
            "Non-compliant CoMux environment on {s}/{s}: none of zellij, rmux, or tmux was found. Degraded to system shell '{s}' without shared-screen collaboration.",
            .{ host.os, host.arch, chosen.tool_name },
        );

    return .{
        .comux_env = .{
            .backend = @tagName(chosen.backend),
            .tool = if (!degraded) "mux" else chosen.tool_name,
            .binary = chosen.binary,
            .os_family = os_family_str,
            .os = host.os,
            .arch = host.arch,
            .host_shell = host.shell,
            .degraded = degraded,
            .notice = notice,
        },
        .excluded_tools = excluded.items,
    };
}
