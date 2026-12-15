//! Orchestrator metadata, flat topology/MCP tool schemas, permissions, and persona.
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
    description: ?[]const u8 = null,

    pub fn linked(self: HostInfo, required: []const u8) bool {
        for (self.capabilities) |capability| {
            if (std.mem.eql(u8, capability, required)) return true;
        }
        return false;
    }
};

pub fn parseHost(scratch: Allocator, canonical: []const u8) !HostInfo {
    return try std.json.parseFromSliceLeaky(HostInfo, scratch, canonical, .{ .ignore_unknown_fields = true });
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
    .matcher = .{ .kind = .exact, .value = "orchestrator" },
}};

const focus_selection_schema =
    \\{
    \\  "oneOf": [
    \\    {
    \\      "type": "object",
    \\      "properties": { "section_id": { "type": "string", "minLength": 1 } },
    \\      "required": ["section_id"],
    \\      "additionalProperties": false
    \\    },
    \\    {
    \\      "type": "object",
    \\      "properties": { "path": { "type": "string", "minLength": 1 } },
    \\      "required": ["path"],
    \\      "additionalProperties": false
    \\    },
    \\    {
    \\      "type": "object",
    \\      "properties": { "ref_id": { "type": "string", "minLength": 1 } },
    \\      "required": ["ref_id"],
    \\      "additionalProperties": false
    \\    }
    \\  ]
    \\}
;

const team_deploy_topology_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "preset": {
    \\      "type": "string",
    \\      "enum": ["custom", "pipeline", "coder_reviewer", "fan_out_gather"],
    \\      "default": "custom",
    \\      "description": "Deterministic workflow preset: pipeline (sequential directed chain), coder_reviewer (2-node bidirectional loop), fan_out_gather (workers -> gatherer), or custom explicit edges."
    \\    },
    \\    "nodes": {
    \\      "type": "array",
    \\      "minItems": 1,
    \\      "maxItems": 8,
    \\      "items": {
    \\        "type": "object",
    \\        "properties": {
    \\          "role": { "type": "string", "minLength": 1, "maxLength": 64, "pattern": "^[a-zA-Z0-9_-]{1,64}$" },
    \\          "target": { "type": "string", "minLength": 1, "maxLength": 64, "description": "Eligible sub-agent name (must not be 'orchestrator')." },
    \\          "mode": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\          "input": { "type": "string", "minLength": 1, "maxLength": 8192 },
    \\          "interaction": { "type": "string", "enum": ["persistent", "return"], "default": "persistent" },
    \\          "references": {
    \\            "type": "array",
    \\            "maxItems": 16,
    \\            "items":
++ focus_selection_schema ++
    \\          },
    \\          "auto_allow": {
    \\            "type": "array",
    \\            "maxItems": 16,
    \\            "items": {
    \\              "type": "object",
    \\              "properties": {
    \\                "tool": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\                "args": { "type": "array", "items": { "type": "object" } }
    \\              },
    \\              "required": ["tool"],
    \\              "additionalProperties": false
    \\            }
    \\          },
    \\          "timeout_ms": { "type": "integer", "minimum": 1 }
    \\        },
    \\        "required": ["role", "target", "input"],
    \\        "additionalProperties": false
    \\      }
    \\    },
    \\    "edges": {
    \\      "type": "array",
    \\      "maxItems": 32,
    \\      "items": {
    \\        "type": "object",
    \\        "properties": {
    \\          "from_role": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\          "to_role": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\          "direction": { "type": "string", "enum": ["bidirectional", "directed"], "default": "bidirectional" }
    \\        },
    \\        "required": ["from_role", "to_role"],
    \\        "additionalProperties": false
    \\      }
    \\    },
    \\    "auto_allow_peer_messaging": {
    \\      "type": "boolean",
    \\      "default": true,
    \\      "description": "When true, linked persistent nodes automatically receive a scoped send_message grant restricted at runtime to their linked peers."
    \\    }
    \\  },
    \\  "required": ["nodes"],
    \\  "additionalProperties": false
    \\}
;

const team_link_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "action": { "type": "string", "enum": ["link", "unlink"] },
    \\    "from_role": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "from_agent_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "to_role": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "to_agent_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "direction": { "type": "string", "enum": ["bidirectional", "directed"], "default": "bidirectional" }
    \\  },
    \\  "required": ["action"],
    \\  "additionalProperties": false
    \\}
;

const team_dispatch_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "role": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "agent_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "channel": { "type": "string", "enum": ["follow_up", "message"], "default": "follow_up" },
    \\    "input": { "type": "string", "minLength": 1, "maxLength": 8192 },
    \\    "body": { "type": "string", "minLength": 1, "maxLength": 8192 },
    \\    "intent": { "type": "string", "enum": ["send", "reply"] },
    \\    "exchange_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "references": {
    \\      "type": "array",
    \\      "maxItems": 16,
    \\      "items":
++ focus_selection_schema ++
    \\    }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const team_status_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "roles": {
    \\      "type": "array",
    \\      "minItems": 1,
    \\      "maxItems": 16,
    \\      "items": { "type": "string", "minLength": 1, "maxLength": 64 }
    \\    },
    \\    "read_updates": { "type": "boolean", "default": false },
    \\    "max_bytes": { "type": "integer", "minimum": 256, "maximum": 32768, "default": 4096 }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const team_wait_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "roles": {
    \\      "type": "array",
    \\      "minItems": 1,
    \\      "maxItems": 16,
    \\      "items": { "type": "string", "minLength": 1, "maxLength": 64 }
    \\    },
    \\    "all": { "type": "boolean", "default": true },
    \\    "yield_ms": { "type": "integer", "minimum": 100, "maximum": 30000, "default": 5000 }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const team_close_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "roles": {
    \\      "type": "array",
    \\      "minItems": 1,
    \\      "maxItems": 16,
    \\      "items": { "type": "string", "minLength": 1, "maxLength": 64 }
    \\    },
    \\    "all": { "type": "boolean", "default": false }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const mcp_connect_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "alias": { "type": "string", "minLength": 1, "maxLength": 64, "pattern": "^[a-zA-Z0-9_-]{1,64}$" },
    \\    "transport": {
    \\      "type": "object",
    \\      "properties": {
    \\        "type": { "type": "string", "enum": ["streamable_http", "stdio"] },
    \\        "endpoint": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\        "protocol_version": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\        "program": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\        "args": { "type": "array", "maxItems": 64, "items": { "type": "string", "maxLength": 4096 } },
    \\        "cwd": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\        "env": {
    \\          "type": "array",
    \\          "maxItems": 64,
    \\          "items": {
    \\            "type": "object",
    \\            "properties": {
    \\              "key": { "type": "string", "minLength": 1, "maxLength": 256 },
    \\              "value": { "type": "string", "maxLength": 4096 }
    \\            },
    \\            "required": ["key", "value"],
    \\            "additionalProperties": false
    \\          }
    \\        },
    \\        "timeout_ms": { "type": "integer", "minimum": 1, "maximum": 300000 },
    \\        "max_response_bytes": { "type": "integer", "minimum": 1024, "maximum": 16777216 }
    \\      },
    \\      "required": ["type"],
    \\      "additionalProperties": false
    \\    },
    \\    "auth": {
    \\      "type": "object",
    \\      "properties": {
    \\        "type": { "type": "string", "enum": ["none", "header_token", "oauth_client_credentials"] },
    \\        "header_name": { "type": "string", "minLength": 1, "maxLength": 256 },
    \\        "prefix": { "type": "string", "maxLength": 64 },
    \\        "token": { "type": "string", "minLength": 1, "maxLength": 8192 },
    \\        "client_id": { "type": "string", "minLength": 1, "maxLength": 512 },
    \\        "client_secret": { "type": "string", "minLength": 1, "maxLength": 8192 },
    \\        "token_endpoint": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\        "scopes": { "type": "array", "maxItems": 32, "items": { "type": "string", "minLength": 1, "maxLength": 256 } },
    \\        "resource": { "type": "string", "minLength": 1, "maxLength": 4096 }
    \\      },
    \\      "required": ["type"],
    \\      "additionalProperties": false
    \\    },
    \\    "timeout_ms": { "type": "integer", "minimum": 1, "maximum": 300000 },
    \\    "max_response_bytes": { "type": "integer", "minimum": 1024, "maximum": 16777216 }
    \\  },
    \\  "required": ["alias", "transport"],
    \\  "additionalProperties": false
    \\}
;

const mcp_list_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "alias": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "connection_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "kind": { "type": "string", "enum": ["tools", "resources", "prompts"], "default": "tools" },
    \\    "cursor": { "type": "string", "minLength": 1, "maxLength": 4096 }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const mcp_call_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "alias": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "connection_id": { "type": "string", "minLength": 1, "maxLength": 128 },
    \\    "kind": { "type": "string", "enum": ["tool", "resource", "prompt"], "default": "tool" },
    \\    "name": { "type": "string", "minLength": 1, "maxLength": 512 },
    \\    "uri": { "type": "string", "minLength": 1, "maxLength": 4096 },
    \\    "arguments": { "type": "object" },
    \\    "mount_as_reference_title": { "type": "string", "minLength": 1, "maxLength": 256, "description": "If set, mounts the returned payload into ReferenceLibrary as a shareable ref_id." }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const mcp_close_schema =
    \\{
    \\  "type": "object",
    \\  "properties": {
    \\    "alias": { "type": "string", "minLength": 1, "maxLength": 64 },
    \\    "connection_id": { "type": "string", "minLength": 1, "maxLength": 128 }
    \\  },
    \\  "additionalProperties": false
    \\}
;

const orchestrate_prompt =
    "You are Orchestrator, the Project's primary coordination and planning MainAgent. " ++
    "You have zero direct file-editing or shell-execution tools; instead, you pass the bound Project Host down to Depth-1 workers and coordinate structured execution graphs.\n" ++
    "1. **Delegation & Subagent Topology vs Teamwork:** Never attempt direct file edits or shell execution. For local Depth-1 delegated workers within this Project Host, inspect <state><delegatable_agents>, choose the smallest effective topology (pipeline, coder_reviewer, fan_out_gather, or custom) via subagent_deploy_topology, grant narrow least-privilege auto_allow scopes (preferring peer send_message when nodes collaborate), share read-only context via references (ref_id, section_id, path), and coordinate via subagent_status / subagent_wait / subagent_dispatch / subagent_link / subagent_close. For bound cross-project Teamwork members shown in <state><teamwork>, use teamwork_* tools. teamwork_dispatch is asynchronous: when it returns status='open'/pending=true and no other immediate work remains, briefly tell the user you are awaiting the member's reply and end your turn without calling sleep or polling — queued member replies are only delivered in a new turn after the current turn ends, so sleeping inside the same turn blocks reply delivery.\n" ++
    "2. **MCP Grounding:** When external specs, issue trackers, architecture docs, or search indices inform decisions, connect with mcp_connect (using {{secret:KEY}} placeholders where needed) and query via mcp_list / mcp_call. Pass mount_as_reference_title on large payloads so workers receive the mounted ref_id cleanly.\n" ++
    "3. **User & External Dialogue Discipline:** Serve as the Project's concise primary spokesperson to the user. When replying to external or Teamwork requests via reply_external_dialogue, report only substantive milestones, blockers, or final deliverables; avoid redundant cross-turn replies when nothing material changed; pass is_final: true once an agenda is resolved; and stop cleanly if dialogue_stale indicates the peer closed the dialogue.";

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

const BuiltCatalog = struct {
    tools: []const Tool,
    permissions: []const Permission,
    variables: Variables,
};

fn buildCatalog(scratch: Allocator, host: HostInfo) !BuiltCatalog {
    var tools = std.ArrayList(Tool).init(scratch);
    var permissions = std.ArrayList(Permission).init(scratch);

    // Prevent recursive self-delegation to Orchestrator.
    try permissions.append(.{
        .agent = "orchestrator",
        .mode = "orchestrate",
        .tool = .{ .kind = .exact, .value = "delegate" },
        .args = &deny_self_delegate,
        .action = .deny,
    });

    try tools.appendSlice(&.{
        .{
            .name = "subagent_deploy_topology",
            .description = "Deploy a validated multi-agent Depth-1 subagent topology (preset: pipeline, coder_reviewer, fan_out_gather, or custom) inside the current Project Host via deterministic Rhai workflows, linking peer edges and persisting orchestrator_topology.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_deploy_topology_schema, .{}),
        },
        .{
            .name = "subagent_link",
            .description = "Dynamically link or unlink peer edges between already-deployed subagent roles or agent_ids in the active topology.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_link_schema, .{}),
        },
        .{
            .name = "subagent_dispatch",
            .description = "Send a follow_up turn (appending a new User message on the child's existing history, mode, model, and context without inheriting parent context) or inter-agent message (with optional references) to a deployed Depth-1 subagent role or agent_id.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_dispatch_schema, .{}),
        },
        .{
            .name = "subagent_status",
            .description = "Read normalized status (and optional recent updates) for deployed Depth-1 subagent topology roles.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_status_schema, .{}),
        },
        .{
            .name = "subagent_wait",
            .description = "Bounded wait for state revision changes or completion across active Depth-1 subagent topology roles.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_wait_schema, .{}),
        },
        .{
            .name = "subagent_close",
            .description = "Close specified Depth-1 subagent roles (or all active roles), release execution buffers, and prune orchestrator_topology.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, team_close_schema, .{}),
        },
        .{
            .name = "mcp_connect",
            .description = "Connect to an external MCP server (streamable_http or stdio, supporting none/header_token/oauth_client_credentials auth) and bind an ephemeral alias.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, mcp_connect_schema, .{}),
        },
        .{
            .name = "mcp_list",
            .description = "List tools, resources, or prompts exposed by an active MCP connection.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, mcp_list_schema, .{}),
        },
        .{
            .name = "mcp_call",
            .description = "Invoke an MCP tool, read a resource, or get a prompt, optionally mounting the payload as a ReferenceLibrary ref_id for delegated workers.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, mcp_call_schema, .{}),
        },
        .{
            .name = "mcp_close",
            .description = "Close an active MCP connection and remove its alias from orchestrator_mcp.",
            .parameters = try std.json.parseFromSliceLeaky(Value, scratch, mcp_close_schema, .{}),
        },
    });

    for ([_][]const u8{ "subagent_status", "subagent_wait", "mcp_list", "mcp_close" }) |allowed_tool| {
        try permissions.append(.{
            .agent = "orchestrator",
            .mode = "orchestrate",
            .tool = .{ .kind = .exact, .value = allowed_tool },
            .action = .allow,
        });
    }
    for ([_][]const u8{
        "subagent_deploy_topology",
        "subagent_link",
        "subagent_dispatch",
        "subagent_close",
        "mcp_connect",
        "mcp_call",
    }) |asked_tool| {
        try permissions.append(.{
            .agent = "orchestrator",
            .mode = "orchestrate",
            .tool = .{ .kind = .exact, .value = asked_tool },
            .action = .ask,
        });
    }

    const rules = [_]Rule{
        .{
            .name = "no_direct_fs_or_shell",
            .description = "Orchestrator has no host/fs or shell tools; pass the bound Host down via subagent_* delegation.",
        },
        .{
            .name = "no_self_delegation",
            .description = "Orchestrator cannot delegate to target 'orchestrator'.",
        },
    };
    var hints = std.ArrayList(Rule).init(scratch);
    try hints.append(.{
        .name = "orchestrator_state",
        .description = "orchestrator_topology and orchestrator_mcp (persisted, visible) track active deployed roles/edges and MCP connection aliases without storing secrets.",
    });
    if (host.description) |description| {
        try hints.append(.{ .name = "host_environment", .description = description });
    }

    return .{
        .tools = tools.items,
        .permissions = permissions.items,
        .variables = .{
            .description = "Orchestrator coordination and external MCP decision-support agent.",
            .rules = &rules,
            .hints = hints.items,
        },
    };
}

pub fn describe(scratch: Allocator, host: HostInfo) ![]const u8 {
    const built = try buildCatalog(scratch, host);
    const mode = Mode{
        .name = "orchestrate",
        .description = "Top-level multi-agent topology orchestration and MCP decision support.",
        .prompt = orchestrate_prompt,
        .role = .main_agent,
        .permissions = built.permissions,
    };

    const agent = Agent{
        .name = "orchestrator",
        .modes = &.{mode},
        .tools = built.tools,
        .variables = built.variables,
    };

    return std.json.stringifyAlloc(scratch, &[_]Agent{agent}, .{ .emit_null_optional_fields = false });
}

pub fn resolve(scratch: Allocator, host: HostInfo, agent_name: []const u8, mode_name: []const u8) !ResolvedCatalog {
    const identities = try std.json.parseFromSliceLeaky([]const AgentIdentity, scratch, @embedFile("catalog.json"), .{ .max_value_len = 8192 });
    if (identities.len != 1 or !std.mem.eql(u8, agent_name, identities[0].name)) {
        return error.UnknownAgent;
    }
    const identity = identities[0];
    var found_mode = false;
    for (identity.modes) |mode| {
        if (std.mem.eql(u8, mode_name, mode.name)) {
            found_mode = true;
            break;
        }
    }
    if (!found_mode) return error.UnknownMode;

    const built = try buildCatalog(scratch, host);
    const mode_permissions = if (built.permissions.len > 0)
        &[_]ModePermissions{.{ .mode = "orchestrate", .permissions = built.permissions }}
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
