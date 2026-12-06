//! Deterministic workflow topology validator and normalizer for Orchestrator.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const ValidationError = struct {
    code: []const u8,
    message: []const u8,
};

pub fn Result(comptime T: type) type {
    return union(enum) {
        ok: T,
        err: ValidationError,
    };
}

pub fn validSlug(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

fn isSelfTarget(target: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, target, " \t\r\n"), "orchestrator");
}

fn validateFocusSelection(val: Value) bool {
    if (val != .object) return false;
    const map = val.object;
    if (map.count() != 1) return false;
    for ([_][]const u8{ "section_id", "path", "ref_id" }) |key| {
        if (map.get(key)) |v| {
            return v == .string and v.string.len > 0;
        }
    }
    return false;
}

fn validateAutoAllowEntry(val: Value) bool {
    if (val != .object) return false;
    const map = val.object;
    const tool_val = map.get("tool") orelse return false;
    if (tool_val != .string) return false;
    const tool = std.mem.trim(u8, tool_val.string, " \t\r\n");
    if (tool.len == 0 or tool.len > 64) return false;
    if (std.mem.eql(u8, tool, "delegate") or std.mem.eql(u8, tool, "escalate")) return false;
    if (map.get("args")) |args_val| {
        if (args_val != .array) return false;
    }
    return true;
}

const EdgeSpec = struct {
    from_role: []const u8,
    to_role: []const u8,
    direction: []const u8,
};

const NodeInfo = struct {
    role: []const u8,
    target: []const u8,
    mode: ?[]const u8,
    input: []const u8,
    interaction: []const u8,
    references: ?Value,
    auto_allow: std.json.Array,
    timeout_ms: ?u64,
    has_send_message_allow: bool,
    peer_eligible: bool,
};

pub fn compileDeployArgs(scratch: Allocator, raw_args_json: []const u8) Result([]const u8) {
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw_args_json, .{}) catch {
        return .{ .err = .{ .code = "invalid_request", .message = "Tool arguments must be valid JSON." } };
    };
    if (parsed != .object) {
        return .{ .err = .{ .code = "invalid_request", .message = "Tool arguments must be a JSON object." } };
    }
    const obj = parsed.object;

    const preset: []const u8 = if (obj.get("preset")) |pv| switch (pv) {
        .string => |s| s,
        else => return .{ .err = .{ .code = "invalid_request", .message = "preset must be a string." } },
    } else "custom";

    if (!std.mem.eql(u8, preset, "custom") and
        !std.mem.eql(u8, preset, "pipeline") and
        !std.mem.eql(u8, preset, "coder_reviewer") and
        !std.mem.eql(u8, preset, "fan_out_gather"))
    {
        return .{ .err = .{ .code = "invalid_request", .message = "preset must be custom, pipeline, coder_reviewer, or fan_out_gather." } };
    }

    const auto_allow_peers: bool = if (obj.get("auto_allow_peer_messaging")) |apv| switch (apv) {
        .bool => |b| b,
        else => return .{ .err = .{ .code = "invalid_request", .message = "auto_allow_peer_messaging must be a boolean." } },
    } else true;

    const nodes_val = obj.get("nodes") orelse {
        return .{ .err = .{ .code = "invalid_request", .message = "nodes array is required." } };
    };
    if (nodes_val != .array) {
        return .{ .err = .{ .code = "invalid_request", .message = "nodes must be an array." } };
    }
    const raw_nodes = nodes_val.array.items;
    if (raw_nodes.len == 0 or raw_nodes.len > 8) {
        return .{ .err = .{ .code = "invalid_request", .message = "nodes must contain between 1 and 8 entries." } };
    }

    var nodes = std.ArrayList(NodeInfo).init(scratch);
    var role_index = std.StringHashMap(usize).init(scratch);

    for (raw_nodes, 0..) |nv, idx| {
        if (nv != .object) {
            return .{ .err = .{ .code = "invalid_request", .message = "Each node entry must be an object." } };
        }
        const nobj = nv.object;
        const role_v = nobj.get("role") orelse return .{ .err = .{ .code = "invalid_request", .message = "Each node requires a role." } };
        if (role_v != .string or !validSlug(role_v.string)) {
            return .{ .err = .{ .code = "invalid_request", .message = "Node role must match [a-zA-Z0-9_-]{1,64}." } };
        }
        if (role_index.contains(role_v.string)) {
            return .{ .err = .{ .code = "duplicate_role", .message = "Duplicate role in topology nodes." } };
        }
        tryPut(&role_index, role_v.string, idx) catch {
            return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory indexing topology roles." } };
        };

        const target_v = nobj.get("target") orelse return .{ .err = .{ .code = "invalid_request", .message = "Each node requires a target agent." } };
        if (target_v != .string or std.mem.trim(u8, target_v.string, " \t\r\n").len == 0) {
            return .{ .err = .{ .code = "invalid_request", .message = "Node target must be a nonempty string." } };
        }
        if (isSelfTarget(target_v.string)) {
            return .{ .err = .{ .code = "self_delegation_denied", .message = "Orchestrator cannot delegate to target 'orchestrator'." } };
        }

        const input_v = nobj.get("input") orelse return .{ .err = .{ .code = "invalid_request", .message = "Each node requires input." } };
        if (input_v != .string or std.mem.trim(u8, input_v.string, " \t\r\n").len == 0 or input_v.string.len > 8192 or !std.unicode.utf8ValidateSlice(input_v.string)) {
            return .{ .err = .{ .code = "invalid_request", .message = "Node input must be nonempty valid UTF-8 <= 8192 bytes." } };
        }

        const mode: ?[]const u8 = if (nobj.get("mode")) |mv| switch (mv) {
            .string => |s| blk: {
                const t = std.mem.trim(u8, s, " \t\r\n");
                break :blk if (t.len > 0) t else null;
            },
            .null => null,
            else => return .{ .err = .{ .code = "invalid_request", .message = "Node mode must be a string." } },
        } else null;

        const interaction: []const u8 = if (nobj.get("interaction")) |iv| switch (iv) {
            .string => |s| blk: {
                if (!std.mem.eql(u8, s, "persistent") and !std.mem.eql(u8, s, "return")) {
                    return .{ .err = .{ .code = "invalid_request", .message = "Node interaction must be 'persistent' or 'return'." } };
                }
                break :blk s;
            },
            else => return .{ .err = .{ .code = "invalid_request", .message = "Node interaction must be a string." } },
        } else "persistent";

        const refs_val: ?Value = if (nobj.get("references")) |rv| blk: {
            if (rv != .array or rv.array.items.len > 16) {
                return .{ .err = .{ .code = "invalid_request", .message = "Node references must be an array of at most 16 selections." } };
            }
            for (rv.array.items) |sel| {
                if (!validateFocusSelection(sel)) {
                    return .{ .err = .{ .code = "invalid_request", .message = "Each reference must specify exactly one of section_id, path, or ref_id." } };
                }
            }
            break :blk if (rv.array.items.len > 0) rv else null;
        } else null;

        var aa_list = std.json.Array.init(scratch);
        var has_send = false;
        if (nobj.get("auto_allow")) |aav| {
            if (aav != .array or aav.array.items.len > 16) {
                return .{ .err = .{ .code = "invalid_request", .message = "Node auto_allow must be an array of at most 16 rules." } };
            }
            for (aav.array.items) |rule| {
                if (!validateAutoAllowEntry(rule)) {
                    return .{ .err = .{ .code = "invalid_request", .message = "Invalid auto_allow rule (delegate and escalate are forbidden)." } };
                }
                if (std.mem.eql(u8, rule.object.get("tool").?.string, "send_message")) {
                    has_send = true;
                }
                aa_list.append(rule) catch {
                    return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory collecting auto_allow." } };
                };
            }
        }

        const timeout_ms: ?u64 = if (nobj.get("timeout_ms")) |tv| switch (tv) {
            .integer => |n| if (n > 0) @intCast(n) else return .{ .err = .{ .code = "invalid_request", .message = "Node timeout_ms must be positive." } },
            .null => null,
            else => return .{ .err = .{ .code = "invalid_request", .message = "Node timeout_ms must be a positive integer." } },
        } else null;

        nodes.append(.{
            .role = role_v.string,
            .target = target_v.string,
            .mode = mode,
            .input = input_v.string,
            .interaction = interaction,
            .references = refs_val,
            .auto_allow = aa_list,
            .timeout_ms = timeout_ms,
            .has_send_message_allow = has_send,
            .peer_eligible = false,
        }) catch {
            return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory storing node." } };
        };
    }

    var edges = std.ArrayList(EdgeSpec).init(scratch);
    const has_explicit_edges = if (obj.get("edges")) |ev| blk: {
        if (ev != .array) {
            return .{ .err = .{ .code = "invalid_request", .message = "edges must be an array." } };
        }
        if (ev.array.items.len > 32) {
            return .{ .err = .{ .code = "invalid_request", .message = "edges exceeds 32 entries." } };
        }
        break :blk ev.array.items.len > 0;
    } else false;

    if (has_explicit_edges) {
        const raw_edges = obj.get("edges").?.array.items;
        for (raw_edges) |ev| {
            if (ev != .object) {
                return .{ .err = .{ .code = "invalid_request", .message = "Each edge must be an object." } };
            }
            const eobj = ev.object;
            const from_v = eobj.get("from_role") orelse return .{ .err = .{ .code = "invalid_request", .message = "Edge requires from_role." } };
            const to_v = eobj.get("to_role") orelse return .{ .err = .{ .code = "invalid_request", .message = "Edge requires to_role." } };
            if (from_v != .string or to_v != .string) {
                return .{ .err = .{ .code = "invalid_request", .message = "Edge roles must be strings." } };
            }
            if (!role_index.contains(from_v.string) or !role_index.contains(to_v.string)) {
                return .{ .err = .{ .code = "unknown_role", .message = "Edge references an undeclared role." } };
            }
            if (std.mem.eql(u8, from_v.string, to_v.string)) {
                return .{ .err = .{ .code = "invalid_edge", .message = "Self-loop peer edges are invalid." } };
            }
            const dir: []const u8 = if (eobj.get("direction")) |dv| switch (dv) {
                .string => |s| blk: {
                    if (!std.mem.eql(u8, s, "bidirectional") and !std.mem.eql(u8, s, "directed")) {
                        return .{ .err = .{ .code = "invalid_request", .message = "Edge direction must be 'bidirectional' or 'directed'." } };
                    }
                    break :blk s;
                },
                else => return .{ .err = .{ .code = "invalid_request", .message = "Edge direction must be a string." } },
            } else "bidirectional";
            appendUniqueEdge(&edges, .{ .from_role = from_v.string, .to_role = to_v.string, .direction = dir }) catch {
                return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory recording edges." } };
            };
        }
    } else if (std.mem.eql(u8, preset, "pipeline")) {
        if (nodes.items.len < 2) {
            return .{ .err = .{ .code = "invalid_preset", .message = "pipeline preset requires at least 2 nodes." } };
        }
        for (0..nodes.items.len - 1) |i| {
            appendUniqueEdge(&edges, .{
                .from_role = nodes.items[i].role,
                .to_role = nodes.items[i + 1].role,
                .direction = "directed",
            }) catch return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory building pipeline edges." } };
        }
    } else if (std.mem.eql(u8, preset, "coder_reviewer")) {
        if (nodes.items.len != 2) {
            return .{ .err = .{ .code = "invalid_preset", .message = "coder_reviewer preset requires exactly 2 nodes." } };
        }
        appendUniqueEdge(&edges, .{
            .from_role = nodes.items[0].role,
            .to_role = nodes.items[1].role,
            .direction = "bidirectional",
        }) catch return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory building coder_reviewer edge." } };
    } else if (std.mem.eql(u8, preset, "fan_out_gather")) {
        if (nodes.items.len < 2) {
            return .{ .err = .{ .code = "invalid_preset", .message = "fan_out_gather preset requires at least 2 nodes (workers + gatherer)." } };
        }
        const gather_idx = nodes.items.len - 1;
        for (0..gather_idx) |i| {
            appendUniqueEdge(&edges, .{
                .from_role = nodes.items[i].role,
                .to_role = nodes.items[gather_idx].role,
                .direction = "directed",
            }) catch return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory building fan_out_gather edges." } };
        }
    }

    for (edges.items) |edge| {
        const from_idx = role_index.get(edge.from_role).?;
        const to_idx = role_index.get(edge.to_role).?;
        if (!std.mem.eql(u8, nodes.items[from_idx].interaction, "persistent") or
            !std.mem.eql(u8, nodes.items[to_idx].interaction, "persistent"))
        {
            return .{ .err = .{ .code = "invalid_edge", .message = "Peer edges require persistent interaction on both endpoint nodes." } };
        }
        nodes.items[from_idx].peer_eligible = true;
        if (std.mem.eql(u8, edge.direction, "bidirectional")) {
            nodes.items[to_idx].peer_eligible = true;
        }
    }

    if (auto_allow_peers) {
        for (nodes.items) |*node| {
            if (node.peer_eligible and std.mem.eql(u8, node.interaction, "persistent") and !node.has_send_message_allow) {
                if (node.auto_allow.items.len >= 16) {
                    return .{ .err = .{ .code = "invalid_request", .message = "auto_allow exceeds 16 rules after peer messaging injection." } };
                }
                var send_rule = std.json.ObjectMap.init(scratch);
                send_rule.put("tool", Value{ .string = "send_message" }) catch {
                    return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory building peer rule." } };
                };
                node.auto_allow.append(Value{ .object = send_rule }) catch {
                    return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory appending peer rule." } };
                };
            }
        }
    }

    var out_nodes = std.json.Array.init(scratch);
    for (nodes.items) |node| {
        var map = std.json.ObjectMap.init(scratch);
        putField(&map, "role", Value{ .string = node.role }) catch return oom();
        putField(&map, "target", Value{ .string = node.target }) catch return oom();
        if (node.mode) |m| putField(&map, "mode", Value{ .string = m }) catch return oom();
        putField(&map, "input", Value{ .string = node.input }) catch return oom();
        putField(&map, "interaction", Value{ .string = node.interaction }) catch return oom();
        if (node.references) |r| putField(&map, "references", r) catch return oom();
        if (node.auto_allow.items.len > 0) putField(&map, "auto_allow", Value{ .array = node.auto_allow }) catch return oom();
        if (node.timeout_ms) |t| putField(&map, "timeout_ms", Value{ .integer = @intCast(t) }) catch return oom();
        out_nodes.append(Value{ .object = map }) catch return oom();
    }

    var out_edges = std.json.Array.init(scratch);
    for (edges.items) |edge| {
        var emap = std.json.ObjectMap.init(scratch);
        putField(&emap, "from_role", Value{ .string = edge.from_role }) catch return oom();
        putField(&emap, "to_role", Value{ .string = edge.to_role }) catch return oom();
        putField(&emap, "direction", Value{ .string = edge.direction }) catch return oom();
        out_edges.append(Value{ .object = emap }) catch return oom();
    }

    var root = std.json.ObjectMap.init(scratch);
    putField(&root, "preset", Value{ .string = preset }) catch return oom();
    putField(&root, "nodes", Value{ .array = out_nodes }) catch return oom();
    putField(&root, "edges", Value{ .array = out_edges }) catch return oom();

    const encoded = std.json.stringifyAlloc(scratch, Value{ .object = root }, .{ .emit_null_optional_fields = false }) catch return oom();
    return .{ .ok = encoded };
}

fn oom() Result([]const u8) {
    return .{ .err = .{ .code = "out_of_memory", .message = "Out of memory building compiled topology." } };
}

fn tryPut(map: *std.StringHashMap(usize), key: []const u8, val: usize) !void {
    try map.put(key, val);
}

fn putField(map: *std.json.ObjectMap, key: []const u8, val: Value) !void {
    try map.put(key, val);
}

fn appendUniqueEdge(list: *std.ArrayList(EdgeSpec), edge: EdgeSpec) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing.from_role, edge.from_role) and
            std.mem.eql(u8, existing.to_role, edge.to_role) and
            std.mem.eql(u8, existing.direction, edge.direction))
        {
            return;
        }
    }
    try list.append(edge);
}
