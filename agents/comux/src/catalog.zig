//! Capability-driven CoMux metadata, tool schemas, and human-in-the-loop persona.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const BackendKind = enum {
    zellij,
    rmux,
    tmux,
    degraded_shell,

    pub fn isMultiplexer(self: BackendKind) bool {
        return self != .degraded_shell;
    }
};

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
        for (self.capabilities) |capability| {
            if (eq(capability, required)) return true;
        }
        return false;
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn parseHost(scratch: Allocator, canonical: []const u8) !HostInfo {
    return try std.json.parseFromSliceLeaky(HostInfo, scratch, canonical, .{ .ignore_unknown_fields = true });
}

fn validToolSlug(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    const reserved = [_][]const u8{ "job", "delegate", "sleep", "switch_mode", "expand", "zellij", "rmux", "tmux" };
    for (reserved) |collision| {
        if (eq(name, collision)) return false;
    }
    return true;
}

pub fn candidateShells(scratch: Allocator, host: HostInfo) ![]const []const u8 {
    if (!host.linked("process")) return &.{};
    return switch (host.os_family) {
        .unix => try scratch.dupe([]const u8, &.{ "bash", "sh" }),
        .windows => try scratch.dupe([]const u8, &.{ "pwsh", "powershell", "cmd" }),
        .other => blk: {
            const base = std.fs.path.basename(host.shell);
            if (validToolSlug(base)) {
                break :blk try scratch.dupe([]const u8, &.{base});
            }
            break :blk try scratch.dupe([]const u8, &.{"sh"});
        },
    };
}

pub fn candidateTools(scratch: Allocator, host: HostInfo) ![]const []const u8 {
    if (!host.linked("process")) return &.{};
    var list = std.ArrayList([]const u8).init(scratch);
    try list.appendSlice(&.{ "zellij", "rmux", "tmux" });
    const shells = try candidateShells(scratch, host);
    try list.appendSlice(shells);
    return list.items;
}

const Tool = struct { name: []const u8, description: []const u8, parameters: Value };
const Rule = struct { name: []const u8, description: []const u8 };
const Variables = struct { description: []const u8, rules: []const Rule, hints: []const Rule };
const Role = enum { main_agent, both };
const Matcher = struct { kind: enum { exact, regex }, value: []const u8 };
const Predicate = struct { pointer: []const u8, matcher: Matcher };
const Permission = struct {
    agent: []const u8,
    mode: []const u8,
    tool: Matcher,
    args: []const Predicate = &.{},
    action: enum { allow, ask, deny },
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

const mux_read_actions = [_]Predicate{.{
    .pointer = "/action",
    .matcher = .{ .kind = .regex, .value = "list_panes|capture_pane|dump_screen|pane_snapshot" },
}};

const zellij_schema_json =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "action": {
    \\      "type": "string",
    \\      "enum": ["create", "list_panes", "new_tab", "new_pane", "write_chars", "write_bytes", "dump_screen", "focus_pane", "close_pane", "close_tab", "delete_session"],
    \\      "description": "Zellij operation to execute inside this CoMux session."
    \\    },
    \\    "session_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 48,
    \\      "description": "Required for all actions except create. Must strictly match the comux_session_id created in this session."
    \\    },
    \\    "tab_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target Zellij tab index or name."
    \\    },
    \\    "pane_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target Zellij pane identifier."
    \\    },
    \\    "session_name": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 48,
    \\      "description": "Optional slug for action=create (auto-generated comux-<id> if omitted)."
    \\    },
    \\    "recreate_if_missing": {
    \\      "type": "boolean",
    \\      "default": false,
    \\      "description": "For action=create after recovery if the previous session is no longer alive, permit creating a replacement session."
    \\    },
    \\    "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "tab_name": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "layout": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "direction": { "type": "string", "enum": ["right", "down", "left", "up"] },
    \\    "floating": { "type": "boolean", "default": false },
    \\    "chars": { "type": "string", "maxLength": 65536 },
    \\    "bytes": {
    \\      "type": "array",
    \\      "items": { "type": "integer", "minimum": 0, "maximum": 255 },
    \\      "maxItems": 4096
    \\    },
    \\    "full": { "type": "boolean", "default": false },
    \\    "command": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 65536,
    \\      "description": "Optional executable name for create or new_pane (omit to launch the default interactive shell, then run complex commands with write_chars)."
    \\    }
    \\  },
    \\  "required": ["action"],
    \\  "additionalProperties": false
    \\}
;

const rmux_schema_json =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "action": {
    \\      "type": "string",
    \\      "enum": ["create", "list_panes", "new_window", "split_pane", "send_keys", "capture_pane", "resize_pane", "select_pane", "kill_pane", "kill_window", "kill_session", "wait_pane", "pane_snapshot"],
    \\      "description": "rmux operation (tmux-compatible plus rmux wait_pane/pane_snapshot) inside this CoMux session."
    \\    },
    \\    "session_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 48,
    \\      "description": "Required for all actions except create. Must strictly match the comux_session_id created in this session."
    \\    },
    \\    "tab_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target window index/id."
    \\    },
    \\    "pane_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target pane index/id."
    \\    },
    \\    "session_name": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "recreate_if_missing": { "type": "boolean", "default": false },
    \\    "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "window_name": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "command": { "type": "string", "minLength": 1, "maxLength": 65536 },
    \\    "split": { "type": "string", "enum": ["horizontal", "vertical"] },
    \\    "keys": { "type": "string", "maxLength": 65536 },
    \\    "literal": { "type": "boolean", "default": false },
    \\    "enter": { "type": "boolean", "default": false },
    \\    "lines": { "type": "integer", "minimum": 1, "maximum": 10000, "default": 200 },
    \\    "width": { "type": "integer", "minimum": 1, "maximum": 2000 },
    \\    "height": { "type": "integer", "minimum": 1, "maximum": 1000 },
    \\    "match": { "type": "string", "minLength": 1, "maxLength": 1024 },
    \\    "timeout_ms": { "type": "integer", "minimum": 1, "maximum": 60000 }
    \\  },
    \\  "required": ["action"],
    \\  "additionalProperties": false
    \\}
;

const tmux_schema_json =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "action": {
    \\      "type": "string",
    \\      "enum": ["create", "list_panes", "new_window", "split_pane", "send_keys", "capture_pane", "resize_pane", "select_pane", "kill_pane", "kill_window", "kill_session"],
    \\      "description": "tmux operation inside this CoMux session."
    \\    },
    \\    "session_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 48,
    \\      "description": "Required for all actions except create. Must strictly match the comux_session_id created in this session."
    \\    },
    \\    "tab_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target tmux window index/id."
    \\    },
    \\    "pane_id": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 64,
    \\      "description": "Required for all actions except create. Target tmux pane index/id."
    \\    },
    \\    "session_name": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "recreate_if_missing": { "type": "boolean", "default": false },
    \\    "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "window_name": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "command": { "type": "string", "minLength": 1, "maxLength": 65536 },
    \\    "split": { "type": "string", "enum": ["horizontal", "vertical"] },
    \\    "keys": { "type": "string", "maxLength": 65536 },
    \\    "literal": { "type": "boolean", "default": false },
    \\    "enter": { "type": "boolean", "default": false },
    \\    "lines": { "type": "integer", "minimum": 1, "maximum": 10000, "default": 200 },
    \\    "width": { "type": "integer", "minimum": 1, "maximum": 2000 },
    \\    "height": { "type": "integer", "minimum": 1, "maximum": 1000 }
    \\  },
    \\  "required": ["action"],
    \\  "additionalProperties": false
    \\}
;

const degraded_shell_schema_json =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "command": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 65536,
    \\      "description": "Degraded shell command: nonempty, <=65536 UTF-8 bytes, no NUL."
    \\    },
    \\    "cwd": {
    \\      "type": "string",
    \\      "minLength": 1,
    \\      "maxLength": 4096,
    \\      "description": "Working directory on the Host."
    \\    },
    \\    "yield_ms": {
    \\      "type": "integer",
    \\      "minimum": 0,
    \\      "maximum": 60000,
    \\      "default": 1000
    \\    }
    \\  },
    \\  "required": ["command"],
    \\  "additionalProperties": false
    \\}
;

const collab_prompt =
    "You are CoMux, a collaborative human-in-the-loop Agent operating exclusively through shared terminal pages. " ++
    "Check comux_env in SessionState first: if degraded is true, explicitly inform the user that this Host lacks zellij, rmux, and tmux and does not meet CoMux's shared-screen runtime environment before running degraded fallback commands. " ++
    "When a multiplexer tool (zellij, rmux, or tmux) is active: " ++
    "(1) Shared-Screen Session Awareness: Call action='create' first, then immediately show the user the returned attach_command so they can attach and observe live. " ++
    "(2) Single-Session Containment: Every subsequent action must pass explicit session_id, tab_id, and pane_id and may only target the confirmed comux_session_id created in this session; never touch other sessions. " ++
    "(3) Human-in-the-Loop & Interactive: The human may type, edit, or take control of any pane at any time. Always capture/inspect pane output (capture_pane, dump_screen, pane_snapshot, list_panes) before sending state-dependent input, prefer small observable commands over opaque mega-scripts, and pause to confirm with the user whenever unexpected human input, prompts, or takeover occurs.";

pub fn describe(scratch: Allocator, host: HostInfo) ![]const u8 {
    var tools = std.ArrayList(Tool).init(scratch);
    var permissions = std.ArrayList(Permission).init(scratch);

    if (host.linked("process")) {
        const zellij_params = try std.json.parseFromSliceLeaky(Value, scratch, zellij_schema_json, .{});
        const rmux_params = try std.json.parseFromSliceLeaky(Value, scratch, rmux_schema_json, .{});
        const tmux_params = try std.json.parseFromSliceLeaky(Value, scratch, tmux_schema_json, .{});
        const shell_params = try std.json.parseFromSliceLeaky(Value, scratch, degraded_shell_schema_json, .{});

        try tools.append(.{
            .name = "zellij",
            .description = "Shared-screen collaborative terminal control via zellij. Call action='create' first, then pass explicit session_id, tab_id, and pane_id for every operation within the bound session.",
            .parameters = zellij_params,
        });
        try tools.append(.{
            .name = "rmux",
            .description = "Shared-screen collaborative terminal control via rmux (tmux-compatible plus wait_pane/pane_snapshot). Call action='create' first, then pass explicit session_id, tab_id, and pane_id for every operation within the bound session.",
            .parameters = rmux_params,
        });
        try tools.append(.{
            .name = "tmux",
            .description = "Shared-screen collaborative terminal control via tmux. Call action='create' first, then pass explicit session_id, tab_id, and pane_id for every operation within the bound session.",
            .parameters = tmux_params,
        });

        for ([_][]const u8{ "zellij", "rmux", "tmux" }) |mux| {
            try permissions.append(.{
                .agent = "comux",
                .mode = "collab",
                .tool = .{ .kind = .exact, .value = mux },
                .action = .ask,
            });
            try permissions.append(.{
                .agent = "comux",
                .mode = "collab",
                .tool = .{ .kind = .exact, .value = mux },
                .args = &mux_read_actions,
                .action = .allow,
            });
        }

        const shells = try candidateShells(scratch, host);
        for (shells) |sh| {
            const desc = try std.fmt.allocPrint(
                scratch,
                "DEGRADED FALLBACK SHELL ({s}): Non-compliant CoMux environment (no zellij/rmux/tmux found). Runs isolated commands without shared-screen collaboration.",
                .{sh},
            );
            try tools.append(.{
                .name = sh,
                .description = desc,
                .parameters = shell_params,
            });
            try permissions.append(.{
                .agent = "comux",
                .mode = "collab",
                .tool = .{ .kind = .exact, .value = sh },
                .action = .ask,
            });
        }
    }

    const rules = [_]Rule{
        .{
            .name = "single_session_only",
            .description = "CoMux may only operate inside the confirmed comux_session_id created by this Session; every non-create action must pass explicit session_id, tab_id, and pane_id.",
        },
        .{
            .name = "shared_screen_protocol",
            .description = "Print the human attach command immediately after create, inspect pane output before sending follow-up input, and yield to the user whenever human intervention or interactive prompts appear.",
        },
    };
    var hints = std.ArrayList(Rule).init(scratch);
    try hints.append(.{
        .name = "comux_env_and_session",
        .description = "init probes zellij > rmux > tmux > system shell, excludes inactive tools, and records comux_env and comux_session_id in SessionState.",
    });
    if (host.description) |description| {
        try hints.append(.{ .name = "host_environment", .description = description });
    }

    const mode = Mode{
        .name = "collab",
        .description = "Human-in-the-loop shared-screen terminal collaboration.",
        .prompt = collab_prompt,
        .role = .both,
        .permissions = permissions.items,
    };

    const agent = Agent{
        .name = "comux",
        .modes = &.{mode},
        .tools = tools.items,
        .variables = .{
            .description = "CoMux shared-terminal collaborative agent.",
            .rules = &rules,
            .hints = hints.items,
        },
    };

    return std.json.stringifyAlloc(scratch, &[_]Agent{agent}, .{ .emit_null_optional_fields = false });
}
