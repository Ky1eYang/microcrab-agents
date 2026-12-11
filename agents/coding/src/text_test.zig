const std = @import("std");
const text = @import("text.zig");
const fs_tools = @import("fs_tools.zig");
const types = @import("coding_abi").types;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Result = types.Result;

const build: types.CallFacts = .{ .session_id = "session-a", .admitted_mode = "build", .observed_at_unix_ms = 1000 };
const plan: types.CallFacts = .{ .session_id = "session-a", .admitted_mode = "plan", .observed_at_unix_ms = 1000 };

const MemoryFsFixture = struct {
    files: std.StringHashMap([]const u8),
    dirs: std.StringHashMap(void),
    open_files: std.AutoHashMap(u64, []const u8),
    next_id: u64 = 1,
    writes: usize = 0,
    last_written: ?[]const u8 = null,
    fail_on_write: ?usize = null,
    write_error: types.HostError = .{ .category = .conflict, .retryable = false, .message = "conflict" },
    fail_on_stat: bool = false,
    stat_error: types.HostError = .{ .category = .cancelled, .retryable = false, .message = "Host cancelled" },
    session_error: ?types.SessionError = .{ .code = .unavailable, .message = "detached" },
    confirm_reply: ?bool = null,
    confirm_calls: usize = 0,
    last_confirm_args: ?[]const u8 = null,
    allocator: Allocator,

    fn init(allocator: Allocator) MemoryFsFixture {
        return .{
            .files = std.StringHashMap([]const u8).init(allocator),
            .dirs = std.StringHashMap(void).init(allocator),
            .open_files = std.AutoHashMap(u64, []const u8).init(allocator),
            .allocator = allocator,
        };
    }

    fn set(self: *MemoryFsFixture, path: []const u8, content: []const u8) ![]const u8 {
        const slash = try fs_tools.normalizeSlashPath(self.allocator, path);
        const dup = try self.allocator.dupe(u8, content);
        try self.files.put(slash, dup);
        return try fs_tools.sha256Hex(self.allocator, dup);
    }

    fn host(self: *MemoryFsFixture) struct { fs: *MemoryFsFixture, session: *MemoryFsFixture, path_separator: []const u8 } {
        return .{ .fs = self, .session = self, .path_separator = "/" };
    }

    fn run(self: *MemoryFsFixture, scratch: Allocator, name: []const u8, args: []const u8) Result([]const u8, types.ToolFailure) {
        return self.runWith(scratch, name, args, build);
    }

    fn runWith(self: *MemoryFsFixture, scratch: Allocator, name: []const u8, args: []const u8, facts: ?types.CallFacts) Result([]const u8, types.ToolFailure) {
        return text.invoke(scratch, name, args, self.host(), facts);
    }

    pub fn eval(self: *MemoryFsFixture, _: Allocator, script: []const u8, args_json: ?[]const u8) Result([]const u8, types.SessionError) {
        if (std.mem.eql(u8, script, "session::confirm_conditional(args.claim, args.reason)")) {
            self.confirm_calls += 1;
            self.last_confirm_args = if (args_json) |a| (self.allocator.dupe(u8, a) catch null) else null;
            if (self.confirm_reply) |approved| {
                return .{ .ok = if (approved) "true" else "false" };
            }
        }
        return .{ .err = self.session_error.? };
    }

    pub fn stat(self: *MemoryFsFixture, scratch: Allocator, path: []const u8) Result(types.FileMeta, types.HostError) {
        if (self.fail_on_stat) return .{ .err = self.stat_error };
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        if (self.files.get(norm)) |d| return .{ .ok = .{ .kind = .file, .size = d.len, .modified_ms = 1 } };
        if (std.mem.eql(u8, norm, ".") or self.dirs.contains(norm)) return .{ .ok = .{ .kind = .directory, .size = 0, .modified_ms = 1 } };
        return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
    }

    pub fn list(self: *MemoryFsFixture, scratch: Allocator, _: []const u8, opts: types.ListOptions) Result([]const types.DirEntry, types.HostError) {
        _ = opts;
        var out = std.ArrayList(types.DirEntry).init(scratch);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            out.append(.{ .name = kv.key_ptr.*, .kind = .file }) catch unreachable;
        }
        return .{ .ok = out.toOwnedSlice() catch unreachable };
    }

    pub fn open(self: *MemoryFsFixture, scratch: Allocator, path: []const u8, _: types.OpenFlags) Result(types.FileHandle, types.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        const d = self.files.get(norm) orelse return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        const id = self.next_id;
        self.next_id += 1;
        self.open_files.put(id, d) catch unreachable;
        return .{ .ok = .{ .id = id } };
    }

    pub fn read(self: *MemoryFsFixture, _: Allocator, h: types.FileHandle, offset: u64, len: u32) Result([]const u8, types.HostError) {
        const d = self.open_files.get(h.id) orelse return .{ .err = .{ .category = .permission, .retryable = false, .message = "closed" } };
        if (offset >= d.len) return .{ .ok = &.{} };
        const start: usize = @intCast(offset);
        return .{ .ok = d[start..@min(d.len, start + len)] };
    }

    pub fn close(self: *MemoryFsFixture, _: Allocator, h: types.FileHandle) Result(void, types.HostError) {
        _ = self.open_files.remove(h.id);
        return .{ .ok = {} };
    }

    pub fn atomicWrite(self: *MemoryFsFixture, scratch: Allocator, path: []const u8, data: []const u8) Result(void, types.HostError) {
        self.writes += 1;
        if (self.fail_on_write) |at| if (at == self.writes) return .{ .err = self.write_error };
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        const dup = self.allocator.dupe(u8, data) catch unreachable;
        self.files.put(self.allocator.dupe(u8, norm) catch unreachable, dup) catch unreachable;
        self.last_written = dup;
        return .{ .ok = {} };
    }
};

fn expectFailure(code: []const u8, actual: Result([]const u8, types.ToolFailure)) !types.ToolFailure {
    try testing.expect(actual == .err);
    try testing.expectEqualStrings(code, actual.err.code);
    try testing.expect(!actual.err.retryable);
    return actual.err;
}

test "read, edit, patch and write round-trip short fv_ hashes over fs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var host = MemoryFsFixture.init(s);

    const wres = host.run(s, "write", "{\"path\":\"a.txt\",\"content\":\"one\\r\\none\"}");
    try testing.expect(wres == .ok);
    const wjson = try std.json.parseFromSliceLeaky(std.json.Value, s, wres.ok, .{});
    const h1 = wjson.object.get("file_hash").?.string;
    try testing.expect(std.mem.startsWith(u8, h1, "fv_"));

    const rres = host.run(s, "read", "{\"path\":\"a.txt\"}");
    try testing.expect(rres == .ok);
    const rjson = try std.json.parseFromSliceLeaky(std.json.Value, s, rres.ok, .{});
    try testing.expectEqualStrings(h1, rjson.object.get("file_hash").?.string);
    try testing.expectEqualStrings("1\tone\r\n2\tone", rjson.object.get("content").?.string);

    const patch_args = try std.fmt.allocPrint(
        s,
        "{{\"path\":\"a.txt\",\"expected_hash\":\"{s}\",\"replacements\":[{{\"old_string\":\"one\",\"new_string\":\"two\",\"replace_all\":true}},{{\"old_string\":\"two\\r\\ntwo\",\"new_string\":\"done\\nmore\\n\"}}]}}",
        .{h1},
    );
    const pres = host.run(s, "patch", patch_args);
    try testing.expect(pres == .ok);
    const pjson = try std.json.parseFromSliceLeaky(std.json.Value, s, pres.ok, .{});
    try testing.expect(pjson.object.get("changed").?.bool);
    try testing.expectEqual(@as(i64, 4), pjson.object.get("lines_added").?.integer);
    try testing.expectEqualStrings("done\nmore\n", host.files.get("a.txt").?);

    // Stale hash conflict
    const stale_args = try std.fmt.allocPrint(
        s,
        "{{\"path\":\"a.txt\",\"expected_hash\":\"{s}\",\"old_string\":\"done\",\"new_string\":\"x\"}}",
        .{h1},
    );
    _ = try expectFailure("conflict", host.run(s, "edit", stale_args));
}

test "PLAN writes and edits maintain ownership metadata and reject invalid inputs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var host = MemoryFsFixture.init(s);

    const plan_body = "# Plan\r\n\r\nFirst line.\r\n";
    const supplied = "---\n'session_id': wrong\n\"edited_at_unix_ms\": 999999\nversion: v0.4.0\n---\n" ++ plan_body;
    const wargs = try std.json.stringifyAlloc(s, .{ .path = "plans/design.md", .content = supplied }, .{});
    try testing.expect(host.runWith(s, "write", wargs, plan) == .ok);
    const written_bytes = host.files.get("plans/design.md").?;
    try testing.expect(std.mem.indexOf(u8, written_bytes, "session_id: \"session-a\"") != null);
    try testing.expect(std.mem.indexOf(u8, written_bytes, "edited_at_unix_ms: \"1000\"") != null);

    // Equal timestamp overwrite rejected
    _ = try expectFailure("conflict", host.runWith(s, "write", wargs, plan));

    // Edit body with later timestamp succeeds
    const full_sha = try fs_tools.sha256Hex(s, written_bytes);
    const short_sha = try fs_tools.formatShortHash(s, full_sha);
    var later = plan;
    later.observed_at_unix_ms = 2000;
    const eargs = try std.json.stringifyAlloc(s, .{
        .path = "plans/design.md",
        .expected_hash = short_sha,
        .old_string = "First line.",
        .new_string = "Updated.",
    }, .{});
    try testing.expect(host.runWith(s, "edit", eargs, later) == .ok);
    try testing.expect(std.mem.indexOf(u8, host.files.get("plans/design.md").?, "edited_at_unix_ms: \"2000\"") != null);
    try testing.expect(std.mem.indexOf(u8, host.files.get("plans/design.md").?, "Updated.") != null);

    // Non-.md rejected
    _ = try expectFailure("denied", host.runWith(s, "write", "{\"path\":\"file.txt\",\"content\":\"x\"}", plan));

    // Partial write failure reports exact message
    var partial_host = MemoryFsFixture.init(s);
    const psha = try partial_host.set("plans/p.md", "---\nsession_id: \"session-a\"\nedited_at_unix_ms: \"1000\"\n---\nBody\n");
    partial_host.fail_on_write = 2;
    partial_host.write_error = .{ .category = .conflict, .retryable = false, .message = "intervening write" };
    const p_args = try std.json.stringifyAlloc(s, .{
        .path = "plans/p.md",
        .expected_hash = psha,
        .old_string = "Body",
        .new_string = "Next",
    }, .{});
    const partial = try expectFailure("conflict", partial_host.runWith(s, "edit", p_args, later));
    try testing.expectEqualStrings("content write succeeded; PLAN metadata refresh failed: intervening write", partial.message);
}

test "literal replacement detects overlaps before ambiguity and rejects expansion > 1 MiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var ws: text.LiteralWorkspace = .{};
    defer ws.deinit(s);
    var output: std.ArrayListUnmanaged(u8) = .{};
    defer output.deinit(s);
    const cases = [_]struct { content: []const u8, needle: []const u8 }{
        .{ .content = "ababa", .needle = "aba" },
        .{ .content = "ééé", .needle = "éé" },
        .{ .content = "éαéαé", .needle = "éαé" },
        .{ .content = "aaaaaa", .needle = "aaaaa" },
    };
    for (cases) |case| {
        const overlap = try ws.replace(s, case.content, case.needle, "x", false, &output);
        try testing.expectEqualStrings("old_string has overlapping matches; provide larger exact context", overlap.err);
    }
    const large = try s.alloc(u8, 1_048_576);
    @memset(large, 'b');
    const expansion = try ws.replace(s, "axa", "a", large, true, &output);
    try testing.expectEqualStrings("replacement exceeds the file byte limit", expansion.err);
}

test "PLAN cross-session edit and write invoke confirm_conditional and isolate malformed headers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();

    const other_plan = "---\nsession_id: \"session-other\"\nedited_at_unix_ms: \"500\"\n---\n# Plan\nOriginal step.\n";
    const malformed = "# Not frontmatter\n";

    // 1. Same-session edit never invokes confirm_conditional.
    var same_host = MemoryFsFixture.init(s);
    const same_sha = try same_host.set("plans/same.md", "---\nsession_id: \"session-a\"\nedited_at_unix_ms: \"500\"\n---\n# Plan\nOriginal step.\n");
    const same_edit = try std.json.stringifyAlloc(s, .{
        .path = "plans/same.md",
        .expected_hash = same_sha,
        .old_string = "Original step.",
        .new_string = "Mine.",
    }, .{});
    try testing.expect(same_host.runWith(s, "edit", same_edit, plan) == .ok);
    try testing.expectEqual(@as(usize, 0), same_host.confirm_calls);

    // 2. Malformed frontmatter stays local denial without calling confirm_conditional.
    var bad_host = MemoryFsFixture.init(s);
    bad_host.confirm_reply = true;
    const bad_sha = try bad_host.set("plans/bad.md", malformed);
    const bad_edit = try std.json.stringifyAlloc(s, .{
        .path = "plans/bad.md",
        .expected_hash = bad_sha,
        .old_string = "Not",
        .new_string = "Still",
    }, .{});
    _ = try expectFailure("denied", bad_host.runWith(s, "edit", bad_edit, plan));
    try testing.expectEqual(@as(usize, 0), bad_host.confirm_calls);

    // 3. Cross-session edit denied -> no write.
    var deny_host = MemoryFsFixture.init(s);
    deny_host.confirm_reply = false;
    const deny_sha = try deny_host.set("plans/other.md", other_plan);
    const edit_args = try std.json.stringifyAlloc(s, .{
        .path = "plans/other.md",
        .expected_hash = deny_sha,
        .old_string = "Original step.",
        .new_string = "Edited.",
    }, .{});
    _ = try expectFailure("denied", deny_host.runWith(s, "edit", edit_args, plan));
    try testing.expectEqual(@as(usize, 1), deny_host.confirm_calls);
    try testing.expectEqual(@as(usize, 0), deny_host.writes);
    try testing.expectEqualStrings(other_plan, deny_host.files.get("plans/other.md").?);

    // 4. Cross-session edit approved -> writes and updates session_id/edited_at_unix_ms.
    var allow_host = MemoryFsFixture.init(s);
    allow_host.confirm_reply = true;
    const allow_sha = try allow_host.set("plans/other.md", other_plan);
    const allow_args = try std.json.stringifyAlloc(s, .{
        .path = "plans/other.md",
        .expected_hash = allow_sha,
        .old_string = "Original step.",
        .new_string = "Edited.",
    }, .{});
    try testing.expect(allow_host.runWith(s, "edit", allow_args, plan) == .ok);
    try testing.expectEqual(@as(usize, 1), allow_host.confirm_calls);
    const confirmed_json = allow_host.last_confirm_args.?;
    try testing.expect(std.mem.indexOf(u8, confirmed_json, "coding.plan.other-session") != null);
    try testing.expect(std.mem.indexOf(u8, confirmed_json, "plans/other.md") != null);
    try testing.expect(std.mem.indexOf(u8, confirmed_json, "session-other") != null);
    try testing.expect(std.mem.indexOf(u8, allow_host.files.get("plans/other.md").?, "Edited.") != null);
    try testing.expect(std.mem.indexOf(u8, allow_host.files.get("plans/other.md").?, "session_id: \"session-a\"") != null);

    // 5. Cross-session write denied vs approved, and cancelled/unavailable surfaces concrete code.
    var write_deny = MemoryFsFixture.init(s);
    write_deny.confirm_reply = false;
    _ = try write_deny.set("plans/w.md", other_plan);
    const wargs = try std.json.stringifyAlloc(s, .{ .path = "plans/w.md", .content = "# New\nBody.\n" }, .{});
    _ = try expectFailure("denied", write_deny.runWith(s, "write", wargs, plan));
    try testing.expectEqual(@as(usize, 0), write_deny.writes);

    var write_cancel = MemoryFsFixture.init(s);
    write_cancel.session_error = .{ .code = .cancelled, .message = "user cancelled" };
    _ = try write_cancel.set("plans/w.md", other_plan);
    _ = try expectFailure("cancelled", write_cancel.runWith(s, "write", wargs, plan));
    try testing.expectEqual(@as(usize, 0), write_cancel.writes);

    var write_allow = MemoryFsFixture.init(s);
    write_allow.confirm_reply = true;
    _ = try write_allow.set("plans/w.md", other_plan);
    try testing.expect(write_allow.runWith(s, "write", wargs, plan) == .ok);
    try testing.expect(std.mem.indexOf(u8, write_allow.files.get("plans/w.md").?, "session_id: \"session-a\"") != null);
}
