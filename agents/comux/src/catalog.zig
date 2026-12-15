//! Capability-driven CoMux metadata, flat multiplexer tool schemas, permissions, and persona.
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

pub const mux_tools = [_][]const u8{
    "mux_create_session",
    "mux_close_session",
    "mux_list_panes",
    "mux_snapshot",
    "mux_run_command",
    "mux_send_input",
    "mux_wait_for",
    "mux_manage_layout",
};

pub fn isMuxTool(name: []const u8) bool {
    for (mux_tools) |t| {
        if (eq(name, t)) return true;
    }
    return false;
}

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
    const reserved = [_][]const u8{ "job", "delegate", "sleep", "switch_mode", "expand" };
    for (reserved) |collision| {
        if (eq(name, collision)) return false;
    }
    if (isMuxTool(name)) return false;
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
    try list.appendSlice(&mux_tools);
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

const deny_self_delegate = [_]Predicate{.{
    .pointer = "/target",
    .matcher = .{ .kind = .exact, .value = "comux" },
}};

const wait_config_props =
    \\      "type": "object",
    \\      "properties": {
    \\        "mode": {
    \\          "type": "string",
    \\          "enum": ["none", "fixed_ms", "change", "idle", "match"],
    \\          "default": "idle",
    \\          "description": "Wait strategy: none (immediate snapshot), fixed_ms (sleep fixed_ms), change (first screen refresh), idle (quiet for idle_ms), match (regex or contains)."
    \\        },
    \\        "fixed_ms": { "type": "integer", "minimum": 0, "maximum": 30000 },
    \\        "idle_ms": { "type": "integer", "minimum": 100, "maximum": 10000, "default": 500 },
    \\        "regex": { "type": "string", "minLength": 1, "maxLength": 512, "description": "Lightweight regex (literals, ., *, +, ?, ^, $, |, (), [...], \\d/\\w/\\s) for mode='match'." },
    \\        "contains": { "type": "string", "minLength": 1, "maxLength": 512, "description": "Literal substring for mode='match' (mutually exclusive with regex)." },
    \\        "case_insensitive": { "type": "boolean", "default": false },
    \\        "timeout_ms": { "type": "integer", "minimum": 500, "maximum": 60000, "default": 10000 },
    \\        "check_initial": { "type": "boolean", "description": "If true, match against the initial screen before polling; defaults to false for run_command/send_input and true for wait_for." }
    \\      },
    \\      "additionalProperties": false
;

const wait_for_config_props =
    \\      "type": "object",
    \\      "properties": {
    \\        "mode": {
    \\          "type": "string",
    \\          "enum": ["fixed_ms", "change", "idle", "match"],
    \\          "description": "Passive wait strategy: fixed_ms, change (wait for screen refresh), idle (quiet for idle_ms), or match (regex or contains)."
    \\        },
    \\        "fixed_ms": { "type": "integer", "minimum": 0, "maximum": 30000 },
    \\        "idle_ms": { "type": "integer", "minimum": 100, "maximum": 10000, "default": 500 },
    \\        "regex": { "type": "string", "minLength": 1, "maxLength": 512, "description": "Lightweight regex for mode='match'." },
    \\        "contains": { "type": "string", "minLength": 1, "maxLength": 512, "description": "Literal substring for mode='match' (mutually exclusive with regex)." },
    \\        "case_insensitive": { "type": "boolean", "default": false },
    \\        "timeout_ms": { "type": "integer", "minimum": 500, "maximum": 60000, "default": 10000 },
    \\        "check_initial": { "type": "boolean", "default": true }
    \\      },
    \\      "required": ["mode"],
    \\      "additionalProperties": false
;

const mux_create_session_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_name": { "type": "string", "minLength": 1, "maxLength": 48, "description": "Optional ASCII slug (auto-generated comux-<hex> if omitted)." },
    \\    "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "layout": { "type": "string", "minLength": 1, "maxLength": 4096, "description": "Optional multiplexer layout name/path (supported on zellij)." },
    \\    "command": { "type": "string", "minLength": 1, "maxLength": 65536, "description": "Optional initial executable (omit to launch the default interactive shell)." },
    \\    "recreate_if_missing": { "type": "boolean", "default": false, "description": "Allow creating a replacement session if the previously bound session is no longer running." }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const mux_session_ref_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48, "description": "Must strictly match the comux_session_id created in this session." }
    \\  },
    \\  "required": ["session_id"],
    \\  "additionalProperties": false
    \\}
;

const mux_snapshot_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "pane_id": { "type": "string", "minLength": 1, "maxLength": 64, "description": "Target terminal pane ID (e.g. terminal_0 on zellij, %0 or 0 on tmux/rmux)." },
    \\    "tab_id": { "type": "string", "minLength": 1, "maxLength": 64, "description": "Optional tab/window ID (required on tmux/rmux when pane_id is a numeric index rather than %id)." },
    \\    "lines": { "type": "integer", "minimum": 1, "maximum": 10000, "description": "Optional max trailing lines to return from scrollback + viewport." },
    \\    "full": { "type": "boolean", "default": false, "description": "Include full scrollback history." },
    \\    "include_ansi": { "type": "boolean", "default": false, "description": "Preserve ANSI escape sequences when supported by the backend." }
    \\  },
    \\  "required": ["session_id", "pane_id"],
    \\  "additionalProperties": false
    \\}
;

const mux_run_command_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "pane_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "tab_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "command": { "type": "string", "minLength": 1, "maxLength": 65536, "description": "Command to execute visibly in the target pane (Enter is appended automatically)." },
    \\    "capture_exit_code": { "type": "boolean", "default": false, "description": "Append a lightweight exit-code marker to populate exit_code. Only enable at an interactive shell prompt, not inside a TUI/REPL." },
    \\    "shell_syntax": { "type": "string", "enum": ["auto", "posix", "powershell", "cmd"], "default": "auto", "description": "Shell syntax for capture_exit_code marker; auto resolves from comux_env (os_family + host_shell)." },
    \\    "wait": {
++ wait_config_props ++
    \\    }
    \\  },
    \\  "required": ["session_id", "pane_id", "command"],
    \\  "additionalProperties": false
    \\}
;

const mux_send_input_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "pane_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "tab_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "text": { "type": "string", "maxLength": 65536, "description": "Raw UTF-8 text written without an implicit newline. At least one of text or keys is required." },
    \\    "keys": {
    \\      "type": "array",
    \\      "items": { "type": "string", "minLength": 1, "maxLength": 32 },
    \\      "maxItems": 256,
    \\      "description": "Ordered key names (e.g. Ctrl+c, Enter, Tab, Shift+Tab, Esc, Up, Down, Left, Right, Backspace, Delete, Home, End, PageUp, PageDown, F1..F12, Alt+x)."
    \\    },
    \\    "wait": {
++ wait_config_props ++
    \\    }
    \\  },
    \\  "required": ["session_id", "pane_id"],
    \\  "additionalProperties": false
    \\}
;

const mux_wait_for_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "pane_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "tab_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "wait": {
++ wait_for_config_props ++
    \\    }
    \\  },
    \\  "required": ["session_id", "pane_id", "wait"],
    \\  "additionalProperties": false
    \\}
;

const mux_manage_layout_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "session_id": { "type": "string", "minLength": 1, "maxLength": 48 },
    \\    "op": {
    \\      "type": "string",
    \\      "enum": ["new_tab", "close_tab", "new_pane", "close_pane", "rename_pane", "rename_tab", "focus_pane", "resize_pane"],
    \\      "description": "Generic multiplexer layout operation."
    \\    },
    \\    "tab_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "pane_id": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "name": { "type": "string", "minLength": 1, "maxLength": 64, "description": "Human-readable title for rename_pane, rename_tab, new_pane, or new_tab." },
    \\    "direction": { "type": "string", "enum": ["right", "down", "left", "up"] },
    \\    "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "command": { "type": "string", "minLength": 1, "maxLength": 65536 },
    \\    "layout": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "floating": { "type": "boolean", "default": false },
    \\    "no_focus": { "type": "boolean", "default": true, "description": "For new_pane, avoid stealing human focus when supported by the backend." },
    \\    "width": { "type": "integer", "minimum": 1, "maximum": 2000 },
    \\    "height": { "type": "integer", "minimum": 1, "maximum": 1000 }
    \\  },
    \\  "required": ["session_id", "op"],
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
    "You are CoMux, a collaborative human-in-the-loop Agent operating through shared terminal multiplexer sessions. " ++
    "Check comux_env in SessionState first: it reports backend (zellij/rmux/tmux/degraded_shell), os_family, os, arch, host_shell, and degraded. " ++
    "If degraded is true, explicitly inform the user that this Host lacks zellij, rmux, and tmux before running degraded fallback commands. " ++
    "When the flat mux_* toolset is active: " ++
    "(1) Shared-Screen Awareness: Call mux_create_session first, then immediately show the user the returned attach_command so they can attach and observe live. " ++
    "(2) Single-Session Containment: Every subsequent mux_* call must pass the exact comux_session_id created in this session; never touch other sessions. " ++
    "(3) Observable Execution & Wait: Prefer mux_run_command (with built-in wait and optional capture_exit_code matched to comux_env.host_shell/os_family) for foreground shell commands, mux_send_input (text/keys) for interactive TUIs/REPLs/Ctrl+c, mux_wait_for (change/idle/match/fixed_ms) for passive waiting, and mux_list_panes/mux_snapshot to inspect state before acting. " ++
    "(4) Human-in-the-Loop: The human may type, edit, or take control of any pane at any time. Name new panes/tabs clearly via mux_manage_layout and pause to confirm whenever unexpected human input or prompts appear. " ++
    "(5) Delegation Boundary: CoMux as MainAgent never delegates to another comux SubAgent.";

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

pub const ToolFilter = union(enum) {
    all,
    mux_only,
    shell_only: []const u8,
};

const BuiltCatalog = struct {
    tools: []const Tool,
    permissions: []const Permission,
    variables: Variables,
};

fn buildCatalog(scratch: Allocator, host: HostInfo, filter: ToolFilter) !BuiltCatalog {
    var tools = std.ArrayList(Tool).init(scratch);
    var permissions = std.ArrayList(Permission).init(scratch);

    // Block CoMux from delegating to another CoMux SubAgent when acting as MainAgent.
    try permissions.append(.{
        .agent = "comux",
        .mode = "collab",
        .tool = .{ .kind = .exact, .value = "delegate" },
        .args = &deny_self_delegate,
        .action = .deny,
    });

    if (host.linked("process")) {
        const include_mux = filter == .all or filter == .mux_only;
        if (include_mux) {
            const create_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_create_session_schema, .{});
            const session_ref_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_session_ref_schema, .{});
            const snapshot_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_snapshot_schema, .{});
            const run_cmd_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_run_command_schema, .{});
            const send_input_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_send_input_schema, .{});
            const wait_for_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_wait_for_schema, .{});
            const layout_params = try std.json.parseFromSliceLeaky(Value, scratch, mux_manage_layout_schema, .{});

            try tools.appendSlice(&.{
                .{
                    .name = "mux_create_session",
                    .description = "Create the single bound shared-screen terminal multiplexer session (zellij/rmux/tmux) and return session_id, initial tab_id/pane_id, and human attach_command.",
                    .parameters = create_params,
                },
                .{
                    .name = "mux_close_session",
                    .description = "Terminate and unbind the active CoMux terminal multiplexer session.",
                    .parameters = session_ref_params,
                },
                .{
                    .name = "mux_list_panes",
                    .description = "Read-only normalized topology of all tabs and terminal panes (tab_id, tab_name, pane_id, title, command, is_focused, exited) in the bound session.",
                    .parameters = session_ref_params,
                },
                .{
                    .name = "mux_snapshot",
                    .description = "Read-only capture of a target pane's visible screen or scrollback text without stealing human focus.",
                    .parameters = snapshot_params,
                },
                .{
                    .name = "mux_run_command",
                    .description = "Run a shell command visibly in a target pane (appends Enter), wait using the configured strategy (default: idle), optionally capture exit_code, and return the updated pane snapshot.",
                    .parameters = run_cmd_params,
                },
                .{
                    .name = "mux_send_input",
                    .description = "Send raw UTF-8 text and/or named control/navigation keys (e.g. Ctrl+c, Enter, Up, Tab) to a target pane without implicit newline, then wait and return the updated pane snapshot.",
                    .parameters = send_input_params,
                },
                .{
                    .name = "mux_wait_for",
                    .description = "Passively wait on a target pane without sending input until screen refreshes (change), stabilizes (idle), matches a regex/substring (match), or reaches fixed_ms/timeout_ms, returning the latest snapshot.",
                    .parameters = wait_for_params,
                },
                .{
                    .name = "mux_manage_layout",
                    .description = "Manage tabs and panes in the bound session (new_tab, close_tab, new_pane, close_pane, rename_pane, rename_tab, focus_pane, resize_pane).",
                    .parameters = layout_params,
                },
            });

            for ([_][]const u8{ "mux_list_panes", "mux_snapshot", "mux_wait_for" }) |ro| {
                try permissions.append(.{
                    .agent = "comux",
                    .mode = "collab",
                    .tool = .{ .kind = .exact, .value = ro },
                    .action = .allow,
                });
            }
            for ([_][]const u8{ "mux_create_session", "mux_close_session", "mux_run_command", "mux_send_input", "mux_manage_layout" }) |rw| {
                try permissions.append(.{
                    .agent = "comux",
                    .mode = "collab",
                    .tool = .{ .kind = .exact, .value = rw },
                    .action = .ask,
                });
            }
        }

        if (filter == .all or filter == .shell_only) {
            const shell_params = try std.json.parseFromSliceLeaky(Value, scratch, degraded_shell_schema_json, .{});
            const shells = try candidateShells(scratch, host);
            for (shells) |sh| {
                if (filter == .shell_only and !eq(sh, filter.shell_only)) continue;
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
    }

    const rules = [_]Rule{
        .{
            .name = "single_session_only",
            .description = "CoMux may only operate inside the confirmed comux_session_id created by this Session; every post-create mux_* call must pass exact session_id.",
        },
        .{
            .name = "shared_screen_protocol",
            .description = "Print the human attach command immediately after mux_create_session, inspect pane output before sending follow-up input, and yield to the user whenever human intervention or interactive prompts appear.",
        },
        .{
            .name = "no_self_delegation",
            .description = "CoMux does not delegate to another comux SubAgent.",
        },
    };
    var hints = std.ArrayList(Rule).init(scratch);
    try hints.append(.{
        .name = "comux_env_and_session",
        .description = "resolve probes zellij > rmux > tmux > system shell to project active tools, and on-session-created records comux_env (backend, os_family, os, arch, host_shell, degraded) and comux_session_id in SessionState.",
    });
    if (host.description) |description| {
        try hints.append(.{ .name = "host_environment", .description = description });
    }

    return .{
        .tools = tools.items,
        .permissions = permissions.items,
        .variables = .{
            .description = "CoMux shared-terminal collaborative agent.",
            .rules = &rules,
            .hints = hints.items,
        },
    };
}

pub fn describe(scratch: Allocator, host: HostInfo) ![]const u8 {
    const built = try buildCatalog(scratch, host, .all);
    const mode = Mode{
        .name = "collab",
        .description = "Human-in-the-loop shared-screen terminal collaboration.",
        .prompt = collab_prompt,
        .role = .both,
        .permissions = built.permissions,
    };

    const agent = Agent{
        .name = "comux",
        .modes = &.{mode},
        .tools = built.tools,
        .variables = built.variables,
    };

    return std.json.stringifyAlloc(scratch, &[_]Agent{agent}, .{ .emit_null_optional_fields = false });
}

pub fn resolve(scratch: Allocator, host: HostInfo, agent_name: []const u8, mode_name: []const u8) !ResolvedCatalog {
    return resolveWithFilter(scratch, host, agent_name, mode_name, .all);
}

pub fn resolveWithFilter(
    scratch: Allocator,
    host: HostInfo,
    agent_name: []const u8,
    mode_name: []const u8,
    filter: ToolFilter,
) !ResolvedCatalog {
    const identities = try std.json.parseFromSliceLeaky([]const AgentIdentity, scratch, @embedFile("catalog.json"), .{ .max_value_len = 8192 });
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

    const built = try buildCatalog(scratch, host, filter);
    const mode_permissions = if (built.permissions.len > 0)
        &[_]ModePermissions{.{ .mode = "collab", .permissions = built.permissions }}
    else
        &[_]ModePermissions{};

    const resolved_json = try std.json.stringifyAlloc(scratch, .{
        .identity = identity,
        .mode = mode_name,
        .availability = "ready",
        .variables = built.variables,
    }, .{ .emit_null_optional_fields = false });
    const projection_json = try std.json.stringifyAlloc(scratch, .{
        .agent = identity.name,
        .mode = mode_name,
        .tools = built.tools,
        .permissions = mode_permissions,
    }, .{ .emit_null_optional_fields = false });
    return .{
        .resolved_json = resolved_json,
        .projection_json = projection_json,
    };
}
