const std = @import("std");
const catalog = @import("catalog.zig");
const Value = std.json.Value;

fn equal(a: Value, b: Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |value| value == b.bool,
        .integer => |value| value == b.integer,
        .float => |value| value == b.float,
        .number_string => |value| std.mem.eql(u8, value, b.number_string),
        .string => |value| std.mem.eql(u8, value, b.string),
        .array => |value| blk: {
            if (value.items.len != b.array.items.len) break :blk false;
            for (value.items, b.array.items) |left, right| if (!equal(left, right)) break :blk false;
            break :blk true;
        },
        .object => |value| blk: {
            if (value.count() != b.object.count()) break :blk false;
            var it = value.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse break :blk false;
                if (!equal(entry.value_ptr.*, other)) break :blk false;
            }
            break :blk true;
        },
    };
}

fn rewriteAction(rule: *Value, from: []const u8, to: []const u8) !void {
    try std.testing.expectEqualStrings(from, rule.object.get("action").?.string);
    try rule.object.put("action", .{ .string = to });
}

fn argRule(a: std.mem.Allocator, original: Value, action: []const u8, pointer: []const u8, pattern: []const u8) !Value {
    const source = try std.json.stringifyAlloc(a, .{ .action = action, .args = .{.{ .pointer = pointer, .matcher = .{ .kind = "regex", .value = pattern } }} }, .{});
    var rule = try std.json.parseFromSliceLeaky(Value, a, source, .{});
    for ([_][]const u8{ "agent", "mode", "tool" }) |key| try rule.object.put(key, original.object.get(key).?);
    return rule;
}

// The witness is historical; remove exactly the retired tool, its media
// budget, and its permission in each mode before comparing with the guest.
fn removeImage(agent: *Value) !void {
    const name = "read_image";
    const tools = &agent.object.getPtr("tools").?.array;
    for (tools.items, 0..) |tool, i| {
        if (!std.mem.eql(u8, tool.object.get("name").?.string, name)) continue;
        _ = tools.orderedRemove(i);
        const media = agent.object.get("tool_media_output_bytes").?.object;
        try std.testing.expectEqual(@as(usize, 1), media.count());
        try std.testing.expectEqual(@as(i64, 20 * 1024 * 1024), media.get(name).?.integer);
        try std.testing.expect(agent.object.orderedRemove("tool_media_output_bytes"));
        for (agent.object.getPtr("modes").?.array.items) |*mode| {
            const permissions = &mode.object.getPtr("permissions").?.array;
            for (permissions.items, 0..) |rule, j| {
                const matcher = rule.object.get("tool").?.object;
                if (!std.mem.eql(u8, matcher.get("value").?.string, name)) continue;
                try std.testing.expectEqualStrings("exact", matcher.get("kind").?.string);
                try std.testing.expectEqualStrings("allow", rule.object.get("action").?.string);
                _ = permissions.orderedRemove(j);
                break;
            } else return error.MissingHistoricalPermission;
        }
        return;
    }
    try std.testing.expect(agent.object.get("tool_media_output_bytes") == null);
}

test "Rust catalog parity with explicit Coding tool and policy changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { name: []const u8, host: catalog.HostInfo, catalog: Value };
    const cases = try std.json.parseFromSliceLeaky([]Case, a, @embedFile("fixtures/rust-v0_1_20.json"), .{ .max_value_len = 4096 });
    for (cases) |case| {
        if (std.mem.eql(u8, case.name, "partial")) continue;
        const agent = &case.catalog.array.items[0];
        try removeImage(agent);
        for (agent.object.getPtr("tools").?.array.items) |*tool| {
            const name = tool.object.get("name").?.string;
            if (std.mem.eql(u8, name, "grep")) {
                const properties = tool.object.getPtr("parameters").?.object.getPtr("properties").?;
                try tool.object.put("description", .{ .string = "Search file contents recursively. Returns structured matches, a path:line:text rendering, and a truncated flag." });
                try properties.object.getPtr("pattern").?.object.put("description", .{ .string = "Line-matching regular expression (for example, SessionState|visibility). Set literal: true to search for exact text instead. Nonempty, at most 1024 UTF-8 bytes, no NUL; null is invalid." });
                try properties.object.getPtr("include_glob").?.object.put("description", .{ .string = "Filter files by path relative to root. * does not cross /: *.md selects only direct children, while **/*.{md,wit} selects Markdown and WIT files at any depth. Omit to apply no path filter. Nonempty, at most 1024 UTF-8 bytes, no NUL; null is invalid." });
                continue;
            }
            if (!std.mem.eql(u8, name, "glob")) continue;
            const properties = tool.object.getPtr("parameters").?.object.getPtr("properties").?;
            try properties.object.getPtr("pattern").?.object.put("description", .{ .string = "Match paths relative to root. * does not cross /: *.md matches direct children only; **/*.md matches at any depth. Nonempty, <=1024 UTF-8 bytes, no NUL; null is invalid." });
            _ = properties.object.orderedRemove("include_ignored");
            const schema = try std.json.parseFromSliceLeaky(Value, a,
                \\{"type":"array","items":{"type":"string","minLength":1},"maxItems":4096,"default":"{{var:glob_ignored}}","description":"Concrete workspace-relative paths, not glob rules. A trailing slash excludes a directory subtree; other paths exclude exactly the named node. Omission uses the current visible glob_ignored State; an explicit list replaces it and [] disables filtering. If the default is unavailable or incomplete, supply an explicit list. Null is invalid. Host path restrictions still apply."}
            , .{});
            try properties.object.put("ignored_list", schema);
            try tool.object.put("description", .{ .string = "Find Host entries with a glob. Returns groups of kind (file, directory, symlink), each with a path array. Paths are workspace-relative inside the workspace and absolute outside it when explicit Host filesystem policy permits external access. Empty kinds are omitted. Links are listed without reading or traversing targets. truncated means matching output was omitted; scan_incomplete means a scan limit left part of the search unexamined. An empty incomplete result is not proof of absence." });
        }
        const plan = &agent.object.getPtr("modes").?.array.items[0];
        try std.testing.expectEqualStrings("plan", plan.object.get("name").?.string);
        const vars = agent.object.getPtr("variables").?;
        for (vars.object.getPtr("rules").?.array.items) |*rule| {
            if (std.mem.eql(u8, "plan_first", rule.object.get("name").?.string)) {
                try rule.object.put("description", .{ .string = "Inspect relevant code and form a concrete plan before implementation. In plan mode, use read/search and save or revise plans as Markdown. Runtime is the sole permission authority; never treat a tool schema or mode recommendation as approval." });
            }
        }
        const original = plan.object.get("permissions").?.array.items;
        var expected = std.json.Array.init(a);
        for (original) |original_rule| {
            var rule = original_rule;
            const tool = rule.object.get("tool").?.object.get("value").?.string;
            const actual_shell = if (case.host.shellName()) |name| std.mem.eql(u8, name, tool) else false;
            if (actual_shell or std.mem.eql(u8, "patch", tool)) try rewriteAction(&rule, "deny", "ask");
            try expected.append(rule);
            const write = std.mem.eql(u8, "write", tool);
            if (write or std.mem.eql(u8, "edit", tool)) {
                try std.testing.expectEqualStrings("deny", rule.object.get("action").?.string);
                try expected.append(try argRule(a, rule, "allow", "/path", "(?s:.*)\\.md"));
            }
        }
        try plan.object.put("permissions", .{ .array = expected });
        const build_mode = &agent.object.getPtr("modes").?.array.items[1];
        try std.testing.expectEqualStrings("build", build_mode.object.get("name").?.string);
        for (build_mode.object.getPtr("permissions").?.array.items) |*rule| {
            const tool = rule.object.get("tool").?.object.get("value").?.string;
            if (std.mem.eql(u8, "write", tool) or std.mem.eql(u8, "edit", tool) or std.mem.eql(u8, "patch", tool) or std.mem.eql(u8, "apply_patch", tool)) {
                try rewriteAction(rule, "ask", "allow");
            }
        }
        var supported = case.host;
        var cap_list = std.ArrayList([]const u8).init(a);
        try cap_list.appendSlice(supported.capabilities);
        for (supported.capabilities) |cap| {
            if (std.mem.eql(u8, cap, "glob")) try cap_list.append("filesystem.list");
            if (std.mem.eql(u8, cap, "write")) try cap_list.append("filesystem.atomic-write");
            if (std.mem.eql(u8, cap, "file_mutation")) {
                try cap_list.append("filesystem.rename");
                try cap_list.append("filesystem.remove");
            }
        }
        supported.capabilities = cap_list.items;
        const actual = try catalog.describe(a, supported);
        const decoded = try std.json.parseFromSliceLeaky(Value, a, actual, .{ .max_value_len = 4096 });
        {
            const dec_agent = &decoded.array.items[0];
            const dec_tools = &dec_agent.object.getPtr("tools").?.array;
            var ti: usize = dec_tools.items.len;
            while (ti > 0) {
                ti -= 1;
                const tname = dec_tools.items[ti].object.get("name").?.string;
                if (std.mem.eql(u8, tname, "rg") or std.mem.eql(u8, tname, "git")) {
                    _ = dec_tools.orderedRemove(ti);
                }
            }
            for (dec_agent.object.getPtr("modes").?.array.items) |*dmode| {
                const dperms = &dmode.object.getPtr("permissions").?.array;
                var pi: usize = dperms.items.len;
                while (pi > 0) {
                    pi -= 1;
                    const tname = dperms.items[pi].object.get("tool").?.object.get("value").?.string;
                    if (std.mem.eql(u8, tname, "rg") or std.mem.eql(u8, tname, "git")) {
                        _ = dperms.orderedRemove(pi);
                    }
                }
            }
        }
        // Compare all unchanged tool definitions and the complete policies. File
        // reference definitions are separately checked against the new grammar.
        const current = decoded.array.items[0].object.get("tools").?.array.items;
        const historical = agent.object.getPtr("tools").?.array.items;
        try std.testing.expectEqual(current.len, historical.len);
        for (historical, current) |*old, new| {
            const name = old.object.get("name").?.string;
            try std.testing.expectEqualStrings(name, new.object.get("name").?.string);
            if (std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "patch")) {
                const properties = new.object.get("parameters").?.object.get("properties").?;
                const replacement = if (std.mem.eql(u8, name, "patch"))
                    properties.object.get("replacements").?.object.get("items").?.object.get("properties").?
                else
                    properties;
                try std.testing.expectEqualStrings(
                    "UTF-8 text to match literally, not a regular expression. Nonempty, <=1048576 bytes, no NUL; null is invalid.",
                    replacement.object.get("old_string").?.object.get("description").?.string,
                );
            }
            if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "patch") or std.mem.eql(u8, name, "apply_patch")) {
                old.* = new;
            }
        }
        for (agent.object.getPtr("modes").?.array.items, decoded.array.items[0].object.get("modes").?.array.items) |*old, new| {
            try old.object.put("prompt", new.object.get("prompt").?);
        }
        for (vars.object.getPtr("rules").?.array.items, decoded.array.items[0].object.get("variables").?.object.get("rules").?.array.items) |*old, new| {
            if (std.mem.eql(u8, old.object.get("name").?.string, "safe_edits")) try old.object.put("description", new.object.get("description").?);
        }
        for (vars.object.getPtr("hints").?.array.items, decoded.array.items[0].object.get("variables").?.object.get("hints").?.array.items) |*old, new| {
            if (std.mem.eql(u8, old.object.get("name").?.string, "bounded_tools")) try old.object.put("description", new.object.get("description").?);
        }
        _ = agent.object.orderedRemove("tool_bindings");
        if (!equal(case.catalog, decoded)) std.debug.print("catalog differs for {s}\n", .{case.name});
        try std.testing.expect(equal(case.catalog, decoded));
    }
}

test "linked fs primitives expose short hash tools without legacy file_versions bindings" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = catalog.HostInfo{
        .os_family = .unix,
        .os = "linux",
        .arch = "x86",
        .shell = "bash",
        .path_separator = "/",
        .newline = "\n",
        .capabilities = &.{ "read", "write", "file_mutation", "file_versions_v1" },
    };
    for ([_][]const u8{ "read", "write", "edit", "patch", "apply_patch" }) |tool| try std.testing.expect(!host.offers(tool));
    host.capabilities = &.{
        "filesystem.stat",
        "filesystem.open",
        "filesystem.read",
        "filesystem.close",
        "filesystem.atomic-write",
        "filesystem.rename",
        "filesystem.remove",
    };
    const wire = try catalog.describe(a, host);
    const rendered = try std.json.parseFromSliceLeaky(Value, a, wire, .{});
    const tools = rendered.array.items[0].object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), tools.len);
    try std.testing.expect(std.mem.indexOf(u8, tools[0].object.get("description").?.string, "short SHA-256 file_hash") != null);
    const grammar = "^fv_[a-f0-9]{16}([a-f0-9]{4}){0,2}$";
    try std.testing.expect(tools[1].object.get("parameters").?.object.get("properties").?.object.get("expected_hash") == null);
    for (tools[2..4]) |tool| {
        const params = tool.object.get("parameters").?.object;
        try std.testing.expectEqualStrings(grammar, params.get("properties").?.object.get("expected_hash").?.object.get("pattern").?.string);
        const required = params.get("required").?.array.items;
        try std.testing.expectEqualStrings("expected_hash", required[1].string);
    }
    try std.testing.expect(rendered.array.items[0].object.get("tool_bindings") == null);
}

test "retired read_image name cannot be advertised as a Host shell" {
    const host = catalog.HostInfo{
        .os_family = .other,
        .os = "other",
        .arch = "x86",
        .shell = "read_image",
        .path_separator = "/",
        .newline = "\n",
        .capabilities = &.{ "process", "filesystem.stat", "filesystem.open", "filesystem.read", "filesystem.close" },
    };
    try std.testing.expect(host.shellName() == null);
    try std.testing.expect(!host.offers("read_image"));
}

test "canonical HostInfo parses into HostInfo struct" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "{\"capabilities\":[],\"newline\":\"\\n\",\"path_separator\":\"/\",\"shell\":\"x\",\"arch\":\"x86\",\"os\":\"linux\",\"os_family\":\"unix\",\"description\":null}";
    const info = try catalog.parseHost(a, raw);
    try std.testing.expectEqualStrings("linux", info.os);
    try std.testing.expectEqualStrings("/", info.path_separator);
}

test "coding build mode defaults workspace writes and patches to allow while keeping shell ask and plan intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = catalog.HostInfo{
        .os_family = .unix,
        .os = "linux",
        .arch = "x86",
        .shell = "bash",
        .path_separator = "/",
        .newline = "\n",
        .capabilities = &.{
            "process",
            "filesystem.list",
            "filesystem.stat",
            "filesystem.open",
            "filesystem.read",
            "filesystem.close",
            "filesystem.atomic-write",
            "filesystem.rename",
            "filesystem.remove",
        },
    };
    const wire = try catalog.describe(a, host);
    const decoded = try std.json.parseFromSliceLeaky(Value, a, wire, .{ .max_value_len = 4096 });
    const modes = decoded.array.items[0].object.get("modes").?.array.items;
    const plan_perms = modes[0].object.get("permissions").?.array.items;
    const build_perms = modes[1].object.get("permissions").?.array.items;

    try std.testing.expectEqualStrings("plan", modes[0].object.get("name").?.string);
    try std.testing.expectEqualStrings("build", modes[1].object.get("name").?.string);

    for (build_perms) |rule| {
        const tool = rule.object.get("tool").?.object.get("value").?.string;
        const action = rule.object.get("action").?.string;
        if (std.mem.eql(u8, tool, "bash")) {
            try std.testing.expectEqualStrings("ask", action);
        } else if (std.mem.eql(u8, tool, "write") or std.mem.eql(u8, tool, "edit") or std.mem.eql(u8, tool, "patch") or std.mem.eql(u8, tool, "apply_patch") or std.mem.eql(u8, tool, "read") or std.mem.eql(u8, tool, "glob") or std.mem.eql(u8, tool, "grep")) {
            try std.testing.expectEqualStrings("allow", action);
        }
    }

    var saw_plan_bash_ask = false;
    var saw_plan_apply_patch_deny = false;
    for (plan_perms) |rule| {
        const tool = rule.object.get("tool").?.object.get("value").?.string;
        const action = rule.object.get("action").?.string;
        if (std.mem.eql(u8, tool, "bash") and std.mem.eql(u8, action, "ask")) saw_plan_bash_ask = true;
        if (std.mem.eql(u8, tool, "apply_patch") and std.mem.eql(u8, action, "deny")) saw_plan_apply_patch_deny = true;
    }
    try std.testing.expect(saw_plan_bash_ask);
    try std.testing.expect(saw_plan_apply_patch_deny);

    var saw_rg_tool = false;
    var saw_git_tool = false;
    for (decoded.array.items[0].object.get("tools").?.array.items) |tool| {
        const tname = tool.object.get("name").?.string;
        if (std.mem.eql(u8, tname, "rg")) saw_rg_tool = true;
        if (std.mem.eql(u8, tname, "git")) saw_git_tool = true;
    }
    try std.testing.expect(saw_rg_tool);
    try std.testing.expect(saw_git_tool);

    var plan_git_rules: usize = 0;
    for (plan_perms) |rule| {
        const tname = rule.object.get("tool").?.object.get("value").?.string;
        if (std.mem.eql(u8, tname, "rg")) try std.testing.expectEqualStrings("allow", rule.object.get("action").?.string);
        if (std.mem.eql(u8, tname, "git")) {
            plan_git_rules += 1;
            if (plan_git_rules == 1) try std.testing.expectEqualStrings("deny", rule.object.get("action").?.string);
            if (plan_git_rules > 1) try std.testing.expectEqualStrings("allow", rule.object.get("action").?.string);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), plan_git_rules);

    var build_git_rules: usize = 0;
    for (build_perms) |rule| {
        const tname = rule.object.get("tool").?.object.get("value").?.string;
        if (std.mem.eql(u8, tname, "rg")) try std.testing.expectEqualStrings("allow", rule.object.get("action").?.string);
        if (std.mem.eql(u8, tname, "git")) {
            build_git_rules += 1;
            if (build_git_rules == 1) try std.testing.expectEqualStrings("ask", rule.object.get("action").?.string);
            if (build_git_rules > 1) try std.testing.expectEqualStrings("allow", rule.object.get("action").?.string);
        }
    }
    try std.testing.expectEqual(@as(usize, 7), build_git_rules);

    const resolved = try catalog.resolve(a, host, "coding", "build");
    const resolved_obj = (try std.json.parseFromSliceLeaky(Value, a, resolved.resolved_json, .{ .max_value_len = 4096 })).object;
    try std.testing.expectEqualStrings("coding", resolved_obj.get("identity").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("build", resolved_obj.get("mode").?.string);
    const proj_obj = (try std.json.parseFromSliceLeaky(Value, a, resolved.projection_json, .{ .max_value_len = 4096 })).object;
    try std.testing.expectEqualStrings("coding", proj_obj.get("agent").?.string);
    try std.testing.expectEqualStrings("build", proj_obj.get("mode").?.string);
    try std.testing.expectEqual(@as(usize, 2), proj_obj.get("permissions").?.array.items.len);
    try std.testing.expectError(error.UnknownAgent, catalog.resolve(a, host, "other", "build"));
    try std.testing.expectError(error.UnknownMode, catalog.resolve(a, host, "coding", "missing"));
}

fn collectProjectedNames(alloc: std.mem.Allocator, resolved: catalog.ResolvedCatalog) !struct {
    tools: std.StringHashMap(void),
    perm_tools: std.StringHashMap(void),
} {
    const parsed = try std.json.parseFromSliceLeaky(Value, alloc, resolved.projection_json, .{ .max_value_len = 4096 });
    var tools = std.StringHashMap(void).init(alloc);
    for (parsed.object.get("tools").?.array.items) |tool| {
        try tools.put(tool.object.get("name").?.string, {});
    }
    var perm_tools = std.StringHashMap(void).init(alloc);
    for (parsed.object.get("permissions").?.array.items) |mode_entry| {
        for (mode_entry.object.get("permissions").?.array.items) |rule| {
            try perm_tools.put(rule.object.get("tool").?.object.get("value").?.string, {});
        }
    }
    return .{ .tools = tools, .perm_tools = perm_tools };
}

test "coding resolveWithProbe filters git, rg, and grep consistently across tools and permissions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host = catalog.HostInfo{
        .os_family = .unix,
        .os = "linux",
        .arch = "x86",
        .shell = "bash",
        .path_separator = "/",
        .newline = "\n",
        .capabilities = &.{
            "process",
            "filesystem.list",
            "filesystem.stat",
            "filesystem.open",
            "filesystem.read",
            "filesystem.close",
            "filesystem.atomic-write",
        },
    };

    const with_tools = try collectProjectedNames(a, try catalog.resolveWithProbe(a, host, "coding", "plan", .{ .git = true, .rg = true }));
    try std.testing.expect(with_tools.tools.contains("git"));
    try std.testing.expect(with_tools.tools.contains("rg"));
    try std.testing.expect(!with_tools.tools.contains("grep"));
    try std.testing.expect(with_tools.perm_tools.contains("git"));
    try std.testing.expect(with_tools.perm_tools.contains("rg"));
    try std.testing.expect(!with_tools.perm_tools.contains("grep"));

    const fallback = try collectProjectedNames(a, try catalog.resolveWithProbe(a, host, "coding", "plan", .{ .git = false, .rg = false }));
    try std.testing.expect(!fallback.tools.contains("git"));
    try std.testing.expect(!fallback.tools.contains("rg"));
    try std.testing.expect(fallback.tools.contains("grep"));
    try std.testing.expect(!fallback.perm_tools.contains("git"));
    try std.testing.expect(!fallback.perm_tools.contains("rg"));
    try std.testing.expect(fallback.perm_tools.contains("grep"));

    const unadmitted = try collectProjectedNames(a, try catalog.resolveWithProbe(a, host, "coding", "plan", .{}));
    try std.testing.expect(unadmitted.tools.contains("git"));
    try std.testing.expect(unadmitted.tools.contains("rg"));
    try std.testing.expect(unadmitted.tools.contains("grep"));

    const resolved = try catalog.resolve(a, host, "coding", "build");
    const parsed_resolved = try std.json.parseFromSliceLeaky(Value, a, resolved.resolved_json, .{ .max_value_len = 4096 });
    const events = parsed_resolved.object.get("lifecycle_events").?.array;
    try std.testing.expectEqual(@as(usize, 2), events.items.len);
    try std.testing.expectEqualStrings("on-turn-ended", events.items[0].string);
    try std.testing.expectEqualStrings("before-turn-complete", events.items[1].string);
}
