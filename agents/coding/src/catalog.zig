//! Capability-shaped Coding metadata. Core/Host retain all policy and linkage authority.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const HostInfo = struct {
    os_family: enum { unix, windows, other },
    os: []const u8,
    arch: []const u8,
    shell: []const u8,
    path_separator: []const u8,
    newline: []const u8,
    capabilities: []const []const u8,
    resources: ?struct {
        platform: []const u8,
        features: struct {
            process_pty: bool,
            process_kill_tree: bool,
            fs_watch: bool,
            fs_symlink: bool,
            net_listen: bool,
            net_udp: bool,
        },
    } = null,
    virtual_shell: ?struct {
        engine: []const u8,
        python: ?struct { implementation: []const u8, version: ?[]const u8 = null } = null,
    } = null,
    description: ?[]const u8 = null,

    pub fn linked(self: HostInfo, required: []const u8) bool {
        for (self.capabilities) |capability| if (eq(capability, required)) return true;
        return false;
    }

    pub fn shellName(self: HostInfo) ?[]const u8 {
        if (!self.linked("process")) return null;
        const name = switch (self.os_family) {
            .windows => "pwsh",
            .unix => "bash",
            .other => self.shell,
        };
        if (name.len == 0 or name.len > 64) return null;
        for (name) |ch| {
            if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return null;
        }
        // Keep the removed tool name reserved so a Host shell cannot reintroduce it.
        // The Runtime independently reserves built-in names.
        const reserved = [_][]const u8{ "read", "read_image", "write", "edit", "patch", "apply_patch", "switch_mode", "glob", "grep", "rg", "git", "job", "delegate", "sleep", "expand" };
        for (reserved) |collision| if (eq(name, collision)) return null;
        return name;
    }

    pub fn offers(self: HostInfo, name: []const u8) bool {
        const fs_read = self.linked("filesystem.stat") and self.linked("filesystem.open") and self.linked("filesystem.read") and self.linked("filesystem.close");
        const fs_write = fs_read and self.linked("filesystem.atomic-write");
        if (eq(name, "read")) return fs_read;
        if (eq(name, "glob")) return self.linked("filesystem.list");
        if (eq(name, "grep")) return self.linked("filesystem.list") and fs_read;
        if (eq(name, "rg") or eq(name, "git")) return self.linked("process");
        if (eq(name, "write") or eq(name, "edit") or eq(name, "patch")) return fs_write;
        if (eq(name, "apply_patch")) return fs_write and self.linked("filesystem.remove") and self.linked("filesystem.rename");
        return if (self.shellName()) |shell| eq(shell, name) else false;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn parseHost(scratch: Allocator, canonical: []const u8) !HostInfo {
    return try std.json.parseFromSliceLeaky(HostInfo, scratch, canonical, .{});
}

const Tool = struct { name: []const u8, description: []const u8, parameters: Value };
const Rule = struct { name: []const u8, description: []const u8 };
const Variables = struct { description: []const u8, rules: []const Rule, hints: []const Rule };
const Role = enum { main_agent, both };
const ModeBase = struct { name: []const u8, description: []const u8, prompt: []const u8, role: Role };
const Shell = struct { descriptions: struct { unix: []const u8, windows: []const u8, other: []const u8 }, parameters: Value };
const Baseline = struct {
    name: []const u8,
    modes: []const ModeBase,
    tools: []const Tool,
    variables: Variables,
    shell: Shell,
};
const Matcher = struct { kind: enum { exact, regex }, value: []const u8 };
const Predicate = struct { pointer: []const u8, matcher: Matcher };
const Permission = struct {
    agent: []const u8,
    mode: []const u8,
    tool: Matcher,
    args: []const Predicate = &.{},
    action: enum { allow, ask, deny },
};
// Core anchors argument regexes to the full input string.
const markdown = [_]Predicate{.{ .pointer = "/path", .matcher = .{ .kind = .regex, .value = "(?s:.*)\\.md" } }};
const git_plan_read_cmds = [_]Predicate{.{ .pointer = "/command", .matcher = .{ .kind = .regex, .value = "status|diff|log|show|blame|rev_parse|ls_files" } }};
const git_list_cmds = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .regex, .value = "branch|worktree|tag|stash|remote" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .exact, .value = "list" } },
};
const git_build_allow_cmds = [_]Predicate{.{ .pointer = "/command", .matcher = .{ .kind = .regex, .value = "status|diff|log|show|blame|rev_parse|ls_files|add|restore|commit|switch|merge|cherry_pick|fetch" } }};
const git_build_branch = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .exact, .value = "branch" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .regex, .value = "list|create|rename" } },
};
const git_build_worktree = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .exact, .value = "worktree" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .regex, .value = "list|add|lock|unlock" } },
};
const git_build_stash = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .exact, .value = "stash" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .regex, .value = "list|push|pop|apply" } },
};
const git_build_tag = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .exact, .value = "tag" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .regex, .value = "list|create" } },
};
const git_build_remote = [_]Predicate{
    .{ .pointer = "/command", .matcher = .{ .kind = .exact, .value = "remote" } },
    .{ .pointer = "/operation", .matcher = .{ .kind = .exact, .value = "list" } },
};
const Mode = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    role: Role,
    permissions: []const Permission,
};
const Agent = struct {
    name: []const u8,
    modes: []const Mode,
    tools: []const Tool,
    variables: Variables,
};

const ModeIdentity = struct {
    name: []const u8,
    description: []const u8,
    prompt: []const u8,
    role: Role,
};
const AgentIdentity = struct {
    name: []const u8,
    modes: []const ModeIdentity,
};
const ModePermissions = struct {
    mode: []const u8,
    permissions: []const Permission,
};
pub const ResolvedCatalog = struct {
    resolved_json: []const u8,
    projection_json: []const u8,
};

pub const ProbeAvailability = struct {
    git: ?bool = null,
    rg: ?bool = null,
};

const BuiltCatalog = struct {
    modes: []const Mode,
    tools: []const Tool,
    variables: Variables,
};

fn buildCatalog(scratch: Allocator, host: HostInfo, agent_name: []const u8, probe: ProbeAvailability) !BuiltCatalog {
    const base = try std.json.parseFromSliceLeaky(Baseline, scratch, @embedFile("catalog-baseline.json"), .{ .max_value_len = 4096 });
    var tools = std.ArrayList(Tool).init(scratch);
    for (base.tools) |tool| {
        if (!host.offers(tool.name)) continue;
        if (eq(tool.name, "git") and probe.git == false) continue;
        if (eq(tool.name, "rg") and probe.rg == false) continue;
        if (eq(tool.name, "grep") and probe.rg == true) continue;
        try tools.append(tool);
    }
    const shell = host.shellName();
    if (shell) |name| {
        try tools.append(.{
            .name = name,
            .description = switch (host.os_family) {
                .unix => base.shell.descriptions.unix,
                .windows => base.shell.descriptions.windows,
                .other => base.shell.descriptions.other,
            },
            .parameters = base.shell.parameters,
        });
    }
    const modes = try scratch.alloc(Mode, base.modes.len);
    for (base.modes, modes) |mode, *out| {
        var permissions = try std.ArrayList(Permission).initCapacity(scratch, tools.items.len + 12);
        for (tools.items) |tool| {
            const name = tool.name;
            const plan_mode = eq(mode.name, "plan");
            if (eq(name, "git")) {
                var base_rule: Permission = .{
                    .agent = agent_name,
                    .mode = mode.name,
                    .tool = .{ .kind = .exact, .value = "git" },
                    .action = if (plan_mode) .deny else .ask,
                };
                permissions.appendAssumeCapacity(base_rule);
                // Core evaluates last match first, keeping fallback deny/ask above.
                if (plan_mode) {
                    base_rule.action = .allow;
                    base_rule.args = &git_plan_read_cmds;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_list_cmds;
                    permissions.appendAssumeCapacity(base_rule);
                } else {
                    base_rule.action = .allow;
                    base_rule.args = &git_build_allow_cmds;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_build_branch;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_build_worktree;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_build_stash;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_build_tag;
                    permissions.appendAssumeCapacity(base_rule);
                    base_rule.args = &git_build_remote;
                    permissions.appendAssumeCapacity(base_rule);
                }
                continue;
            }
            const read_only = eq(name, "read") or eq(name, "glob") or eq(name, "grep") or eq(name, "rg");
            const workspace_write = eq(name, "write") or eq(name, "edit") or eq(name, "patch") or eq(name, "apply_patch");
            const actual_shell = if (shell) |actual| eq(name, actual) else false;
            var rule: Permission = .{
                .agent = agent_name,
                .mode = mode.name,
                .tool = .{ .kind = .exact, .value = name },
                .action = if (read_only or (!plan_mode and workspace_write)) .allow else if (actual_shell or !plan_mode or eq(name, "patch")) .ask else .deny,
            };
            permissions.appendAssumeCapacity(rule);
            // Core evaluates last match first, with the deny as fallback.
            if (plan_mode and (eq(name, "write") or eq(name, "edit"))) {
                rule.action = .allow;
                rule.args = &markdown;
                permissions.appendAssumeCapacity(rule);
            }
        }
        out.* = .{ .name = mode.name, .description = mode.description, .prompt = mode.prompt, .role = mode.role, .permissions = permissions.items };
    }
    var variables = base.variables;
    if (host.description) |description| {
        const hints = try scratch.alloc(Rule, variables.hints.len + 1);
        @memcpy(hints[0..variables.hints.len], variables.hints);
        hints[variables.hints.len] = .{ .name = "host_environment", .description = description };
        variables.hints = hints;
    }
    return .{
        .modes = modes,
        .tools = tools.items,
        .variables = variables,
    };
}

pub fn describe(scratch: Allocator, host: HostInfo) ![]const u8 {
    const built = try buildCatalog(scratch, host, "coding", .{});
    const agent = Agent{
        .name = "coding",
        .modes = built.modes,
        .tools = built.tools,
        .variables = built.variables,
    };
    return std.json.stringifyAlloc(scratch, &[_]Agent{agent}, .{ .emit_null_optional_fields = false });
}

pub fn resolve(scratch: Allocator, host: HostInfo, agent_name: []const u8, mode_name: []const u8) !ResolvedCatalog {
    return resolveWithProbe(scratch, host, agent_name, mode_name, .{});
}

pub fn resolveWithProbe(
    scratch: Allocator,
    host: HostInfo,
    agent_name: []const u8,
    mode_name: []const u8,
    probe: ProbeAvailability,
) !ResolvedCatalog {
    const identities = try std.json.parseFromSliceLeaky([]const AgentIdentity, scratch, @embedFile("catalog.json"), .{ .max_value_len = 4096 });
    if (identities.len != 1 or !eq(agent_name, identities[0].name)) {
        return error.UnknownAgent;
    }
    const identity = identities[0];
    var found_mode = false;
    for (identity.modes) |mode| {
        if (eq(mode_name, mode.name)) {
            found_mode = true;
            break;
        }
    }
    if (!found_mode) return error.UnknownMode;

    const built = try buildCatalog(scratch, host, identity.name, probe);
    var mode_permissions = std.ArrayList(ModePermissions).init(scratch);
    for (built.modes) |mode| {
        if (mode.permissions.len > 0) {
            try mode_permissions.append(.{
                .mode = mode.name,
                .permissions = mode.permissions,
            });
        }
    }
    const resolved_json = try std.json.stringifyAlloc(scratch, .{
        .identity = identity,
        .mode = mode_name,
        .availability = "ready",
        .variables = built.variables,
        .lifecycle_events = &[_][]const u8{ "on-turn-ended", "before-turn-complete" },
    }, .{ .emit_null_optional_fields = false });
    const projection_json = try std.json.stringifyAlloc(scratch, .{
        .agent = identity.name,
        .mode = mode_name,
        .tools = built.tools,
        .permissions = mode_permissions.items,
    }, .{ .emit_null_optional_fields = false });
    return .{
        .resolved_json = resolved_json,
        .projection_json = projection_json,
    };
}
