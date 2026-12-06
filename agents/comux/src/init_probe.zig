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

    const all_tools = try catalog.candidateTools(scratch, host);
    var excluded = std.ArrayList([]const u8).init(scratch);
    for (all_tools) |tool| {
        if (!std.mem.eql(u8, tool, chosen.tool_name)) {
            try excluded.append(tool);
        }
    }

    const degraded = !chosen.backend.isMultiplexer();
    const notice = if (!degraded)
        try std.fmt.allocPrint(
            scratch,
            "Shared terminal multiplexer '{s}' detected and active.",
            .{chosen.tool_name},
        )
    else
        try std.fmt.allocPrint(
            scratch,
            "Non-compliant CoMux environment: none of zellij, rmux, or tmux was found. Degraded to system shell '{s}' without shared-screen collaboration.",
            .{chosen.tool_name},
        );

    return .{
        .comux_env = .{
            .backend = @tagName(chosen.backend),
            .tool = chosen.tool_name,
            .binary = chosen.binary,
            .degraded = degraded,
            .notice = notice,
        },
        .excluded_tools = excluded.items,
    };
}
