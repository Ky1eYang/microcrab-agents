const std = @import("std");
const patch = @import("apply_patch.zig");
const fs_tools = @import("fs_tools.zig");
const t = @import("coding_abi").types;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const file_bytes = 1_048_576;
const HostCategory = @TypeOf(@as(t.HostError, undefined).category);

const Input = struct { path: []const u8, expected: Expected };
const Expected = union(enum) {
    missing: void,
    version: []const u8,

    pub fn jsonStringify(self: Expected, json: anytype) !void {
        switch (self) {
            .missing => try json.write("missing"),
            .version => |v| try json.write(v),
        }
    }
};

const Event = union(enum) {
    read: []const u8,
    write: []const u8,
    rename: struct { from: []const u8, to: []const u8 },
    remove: []const u8,
};

const Mock = struct {
    allocator: Allocator,
    files: std.StringHashMap([]const u8),
    open_files: std.AutoHashMap(u64, []const u8),
    events: std.BoundedArray(Event, 256) = .{},
    next_id: u64 = 1,
    mutation_count: usize = 0,
    read_error: ?t.HostError = null,
    fail_mutation: ?struct { index: usize, category: HostCategory } = null,
    partial_move: bool = false,
    mutation_message: []const u8 = "admitted mutation error",

    fn init(allocator: Allocator) Mock {
        return .{
            .allocator = allocator,
            .files = std.StringHashMap([]const u8).init(allocator),
            .open_files = std.AutoHashMap(u64, []const u8).init(allocator),
        };
    }

    fn set(self: *Mock, path: []const u8, content: []const u8) ![]const u8 {
        const norm = try fs_tools.normalizeSlashPath(self.allocator, path);
        const dup_path = try self.allocator.dupe(u8, norm);
        const dup_content = try self.allocator.dupe(u8, content);
        try self.files.put(dup_path, dup_content);
        return try fs_tools.sha256Hex(self.allocator, dup_content);
    }

    pub fn stat(self: *Mock, scratch: Allocator, path: []const u8) t.Result(t.FileMeta, t.HostError) {
        if (self.read_error) |err| return .{ .err = err };
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        if (self.files.get(norm)) |bytes| {
            return .{ .ok = .{ .kind = .file, .size = bytes.len, .modified_ms = 1 } };
        }
        return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
    }

    pub fn list(self: *Mock, scratch: Allocator, _: []const u8, _: t.ListOptions) t.Result([]const t.DirEntry, t.HostError) {
        var out = std.ArrayList(t.DirEntry).init(scratch);
        var it = self.files.iterator();
        while (it.next()) |kv| {
            out.append(.{ .name = kv.key_ptr.*, .kind = .file }) catch unreachable;
        }
        return .{ .ok = out.toOwnedSlice() catch unreachable };
    }

    pub fn open(self: *Mock, scratch: Allocator, path: []const u8, _: t.OpenFlags) t.Result(t.FileHandle, t.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        self.events.appendAssumeCapacity(.{ .read = norm });
        if (self.read_error) |err| return .{ .err = err };
        const bytes = self.files.get(norm) orelse return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        const id = self.next_id;
        self.next_id += 1;
        self.open_files.put(id, bytes) catch unreachable;
        return .{ .ok = .{ .id = id } };
    }

    pub fn read(self: *Mock, _: Allocator, h: t.FileHandle, offset: u64, len: u32) t.Result([]const u8, t.HostError) {
        if (self.read_error) |err| return .{ .err = err };
        const bytes = self.open_files.get(h.id) orelse return .{ .err = .{ .category = .permission, .retryable = false, .message = "closed" } };
        if (offset >= bytes.len) return .{ .ok = &.{} };
        const start: usize = @intCast(offset);
        return .{ .ok = bytes[start..@min(bytes.len, start + len)] };
    }

    pub fn close(self: *Mock, _: Allocator, h: t.FileHandle) t.Result(void, t.HostError) {
        _ = self.open_files.remove(h.id);
        return .{ .ok = {} };
    }

    pub fn atomicWrite(self: *Mock, scratch: Allocator, path: []const u8, data: []const u8) t.Result(void, t.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        self.events.appendAssumeCapacity(.{ .write = self.allocator.dupe(u8, norm) catch unreachable });
        self.mutation_count += 1;
        if (self.fail_mutation) |fault| if (fault.index == self.mutation_count) {
            return .{ .err = .{ .category = fault.category, .retryable = false, .message = self.mutation_message } };
        };
        const dup_path = self.allocator.dupe(u8, norm) catch unreachable;
        const dup_data = self.allocator.dupe(u8, data) catch unreachable;
        self.files.put(dup_path, dup_data) catch unreachable;
        return .{ .ok = {} };
    }

    pub fn rename(self: *Mock, scratch: Allocator, from: []const u8, to: []const u8) t.Result(void, t.HostError) {
        const norm_from = fs_tools.normalizeSlashPath(scratch, from) catch unreachable;
        const norm_to = fs_tools.normalizeSlashPath(scratch, to) catch unreachable;
        self.events.appendAssumeCapacity(.{
            .rename = .{
                .from = self.allocator.dupe(u8, norm_from) catch unreachable,
                .to = self.allocator.dupe(u8, norm_to) catch unreachable,
            },
        });
        self.mutation_count += 1;
        if (self.fail_mutation) |fault| if (fault.index == self.mutation_count) {
            return .{ .err = .{ .category = fault.category, .retryable = false, .message = self.mutation_message } };
        };
        const entry = self.files.fetchRemove(norm_from) orelse {
            return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        };
        self.files.put(self.allocator.dupe(u8, norm_to) catch unreachable, entry.value) catch unreachable;
        return .{ .ok = {} };
    }

    pub fn remove(self: *Mock, scratch: Allocator, path: []const u8, _: bool) t.Result(void, t.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        self.events.appendAssumeCapacity(.{ .remove = self.allocator.dupe(u8, norm) catch unreachable });
        if (self.partial_move) {
            return .{ .err = .{ .category = .io, .retryable = false, .message = "could not remove source" } };
        }
        self.mutation_count += 1;
        if (self.fail_mutation) |fault| if (fault.index == self.mutation_count) {
            return .{ .err = .{ .category = fault.category, .retryable = false, .message = self.mutation_message } };
        };
        if (self.files.remove(norm)) return .{ .ok = {} };
        return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
    }
};

fn invoke(scratch: Allocator, host: *Mock, text: []const u8, conditions: []const Input) !patch.Result {
    const args = try std.json.stringifyAlloc(scratch, .{ .patch = text, .preconditions = conditions }, .{});
    return patch.invokeWith(scratch, args, .{ .fs = host });
}

fn failure(result: patch.Result, code: []const u8, contains: []const u8) !t.ToolFailure {
    if (result != .err) {
        std.debug.print("expected error; got {s}\n", .{result.ok});
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(code, result.err.code);
    try testing.expect(!result.err.retryable);
    try testing.expect(std.mem.indexOf(u8, result.err.message, contains) != null);
    return result.err;
}

fn success(scratch: Allocator, result: patch.Result) !std.json.Value {
    if (result != .ok) {
        std.debug.print("unexpected {s}: {s}\n", .{ result.err.code, result.err.message });
        return error.TestUnexpectedResult;
    }
    return std.json.parseFromSliceLeaky(std.json.Value, scratch, result.ok, .{});
}

fn field(value: std.json.Value, key: []const u8) std.json.Value {
    return value.object.get(key).?;
}

fn expectStatus(receipts: []const std.json.Value, index: usize, status: []const u8, paths: []const []const u8) !void {
    const item = receipts[index];
    try testing.expectEqual(@as(i64, @intCast(index + 1)), field(item, "operation").integer);
    try testing.expectEqualStrings(status, field(item, "status").string);
    const found_paths = field(item, "paths").array.items;
    try testing.expectEqual(paths.len, found_paths.len);
    for (paths, found_paths) |expected, actual| try testing.expectEqualStrings(expected, actual.string);
}

const add_a = "*** Begin Patch\n*** Add File: a\n+x\n*** End Patch";
const add_conditions = [_]Input{.{ .path = "a", .expected = .missing }};
const triple = "*** Begin Patch\n*** Add File: a\n+x\n*** Add File: b\n+y\n*** Add File: c\n+z\n*** End Patch\n";
const triple_conditions = [_]Input{
    .{ .path = "a", .expected = .missing }, .{ .path = "b", .expected = .missing }, .{ .path = "c", .expected = .missing },
};

test "JSON patch arguments require exact keys, string types, and expected tags" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var host = Mock.init(arena.allocator());
    for ([_][]const u8{
        "null",                                                                    "[]",                                                                         "{}",                                                                                     "{\"patch\":\"a\",\"patch\":\"b\",\"preconditions\":[]}",
        "{\"patch\":[],\"preconditions\":[]}",                                     "{\"patch\":\"abc\",\"preconditions\":{}}",                                   "{\"patch\":\"abc\",\"preconditions\":[],\"extra\":1}",                                   "{\"patch\":\"abc\",\"preconditions\":[{\"path\":\"a\",\"expected\":{\"missing\":{}}}]}",
        "{\"patch\":\"abc\",\"preconditions\":[{\"path\":\"a\",\"expected\":2}]}", "{\"patch\":\"abc\",\"preconditions\":[{\"path\":\"a\",\"expected\":null}]}", "{\"patch\":\"abc\",\"preconditions\":[{\"path\":\"a\",\"expected\":{\"version\":[]}}]}", "{\"patch\":\"abc\",\"preconditions\":[{\"path\":\"a\",\"expected\":{\"version\":\"a\",\"version\":\"b\"}}]}",
    }) |args| _ = try failure(patch.invokeWith(arena.allocator(), args, .{ .fs = &host }), "invalid_request", "invalid patch arguments");
    try testing.expectEqual(@as(usize, 0), host.events.len);
}

test "strict LF grammar permits CR payload and explicit EOF, rejects malformed patches" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const marker = "\\ No newline at end of file\n";
    var host = Mock.init(a);
    for ([_][]const u8{
        "*** Begin Patch\r\n*** Add File: a\n+x\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: a\n+x\n*** End Patch\r\n",
        "*** Begin Patch\n*** Add File: a\n+x\n*** End Patch\n\n",
        "*** Begin Patch\n*** Add File: a\n+\x00\n*** End Patch\n",
        "*** Begin Patch\n*** Add File: a\n+x\n" ++ marker ++ marker ++ "*** End Patch\n",
        "*** Begin Patch\n*** Add File: a\nbad\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: a\n@@ -1 +1 @@\n-a\n+b\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: a\n@@\n🦀bad\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: a\n@@\n+only\n*** End Patch\n",
        "*** Begin Patch\n*** Update File: a\n*** End Patch\n",
        "*** Begin Patch\n*** Delete File: a\n+x\n*** End Patch\n",
    }) |bad| _ = try failure(try invoke(a, &host, bad, &add_conditions), "invalid_request", "");
    try testing.expectEqual(@as(usize, 0), host.events.len);

    const ver = try host.set("a", "old\r\n");
    const text = "*** Begin Patch\n*** Update File: a\n@@\n-old\r\n+new\r\n" ++ marker ++ "*** End Patch";
    const out = try success(a, try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = ver } }}));
    try testing.expect(field(out, "complete").bool);
    try testing.expect(!field(out, "replay_safe").bool);
    try testing.expectEqualStrings("new\r", host.files.get("a").?);
}

test "bounds reject excess arguments, patch, operations, hunks, preconditions and per-file result" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const dummy_ver = try host.set("a", "old\n");
    const update_conditions = [_]Input{.{ .path = "a", .expected = .{ .version = dummy_ver } }};
    const oversized = try a.alloc(u8, 4_300_001);
    @memset(oversized, ' ');
    _ = try failure(patch.invokeWith(a, oversized, .{ .fs = &host }), "invalid_request", "argument byte limit");
    _ = try failure(try invoke(a, &host, oversized[0 .. 4 * file_bytes + 1], &add_conditions), "invalid_request", "4194304 bytes");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n" ++ ("*** Delete File: a\n" ** 33) ++ "*** End Patch\n", &update_conditions), "invalid_request", "32 operations");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n*** Update File: a\n" ++ ("@@\n-old\n+new\n" ** 65) ++ "*** End Patch\n", &update_conditions), "invalid_request", "64 hunks");
    _ = try failure(try invoke(a, &host, add_a, &([_]Input{add_conditions[0]} ** 65)), "invalid_request", "1..=64");
    const add = try std.fmt.allocPrint(a, "*** Begin Patch\n*** Add File: a\n+{s}\n*** End Patch\n", .{oversized[0..file_bytes]});
    _ = try failure(try invoke(a, &host, add, &add_conditions), "invalid_request", "1048576 bytes");
    try testing.expectEqual(@as(usize, 0), host.events.len);
}

test "aggregate source and result budgets are independent and enforced before mutation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const content = try a.alloc(u8, file_bytes);
    @memset(content, 'x');
    var host = Mock.init(a);
    const ver = try host.set("a", content);
    _ = try host.set("b", content);
    _ = try host.set("c", content);
    _ = try host.set("d", content);
    _ = try host.set("e", content);
    const deletes = "*** Begin Patch\n*** Delete File: a\n*** Delete File: b\n*** Delete File: c\n*** Delete File: d\n*** Delete File: e\n*** End Patch";
    const delete_conditions = [_]Input{
        .{ .path = "a", .expected = .{ .version = ver } },
        .{ .path = "b", .expected = .{ .version = ver } },
        .{ .path = "c", .expected = .{ .version = ver } },
        .{ .path = "d", .expected = .{ .version = ver } },
        .{ .path = "e", .expected = .{ .version = ver } },
    };
    _ = try failure(try invoke(a, &host, deletes, &delete_conditions), "invalid_request", "aggregate source bytes");
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
    for (host.events.constSlice()) |event| try testing.expect(event == .read);

    const moves = "*** Begin Patch\n*** Update File: a\n*** Move to: A\n*** Update File: b\n*** Move to: B\n*** Update File: c\n*** Move to: C\n*** Update File: d\n*** Move to: D\n";
    const move_conditions = delete_conditions[0..4].* ++ [_]Input{
        .{ .path = "A", .expected = .missing },
        .{ .path = "B", .expected = .missing },
        .{ .path = "C", .expected = .missing },
        .{ .path = "D", .expected = .missing },
    };
    host.events.len = 0;
    _ = try failure(try invoke(a, &host, moves ++ "*** Add File: five\n+new\n*** End Patch", &(move_conditions ++ [_]Input{.{ .path = "five", .expected = .missing }})), "invalid_request", "aggregate result bytes");
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
    for (host.events.constSlice()) |event| try testing.expect(event == .read);

    host.events.len = 0;
    const out = try success(a, try invoke(a, &host, moves ++ "*** End Patch", &move_conditions));
    try testing.expect(field(out, "complete").bool);
    try testing.expectEqual(@as(usize, 4), host.mutation_count);
}

test "all paths require specific and exactly consumed preconditions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const ver = try host.set("a", "old\n");
    const update_conditions = [_]Input{.{ .path = "a", .expected = .{ .version = ver } }};
    const add_b: Input = .{ .path = "b", .expected = .missing };
    const update_b: Input = .{ .path = "b", .expected = .{ .version = ver } };
    const move = "*** Begin Patch\n*** Update File: a\n*** Move to: b\n*** End Patch";
    _ = try failure(try invoke(a, &host, add_a, &update_conditions), "invalid_request", "require missing");
    _ = try failure(try invoke(a, &host, add_a, &.{add_b}), "invalid_request", "missing precondition for a");
    _ = try failure(try invoke(a, &host, add_a, &.{ add_conditions[0], add_b }), "invalid_request", "unused precondition");
    _ = try failure(try invoke(a, &host, add_a, &.{ add_conditions[0], add_conditions[0] }), "invalid_request", "duplicate precondition");
    _ = try failure(try invoke(a, &host, add_a, &.{.{ .path = "a", .expected = .{ .version = "g" ** 64 } }}), "invalid_request", "SHA-256");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n*** Delete File: a\n*** End Patch", &add_conditions), "invalid_request", "requires a file hash");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n*** Add File: a\n*** Add File: a\n*** End Patch", &add_conditions), "invalid_request", "duplicate patch source");
    try testing.expectEqual(@as(usize, 0), host.events.len);
    _ = try failure(try invoke(a, &host, move, &update_conditions), "invalid_request", "destination requires its own missing");
    _ = try failure(try invoke(a, &host, move, &.{ update_conditions[0], update_b }), "invalid_request", "destination requires its own missing");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n*** Add File: b\n*** Update File: a\n*** Move to: b\n*** End Patch", &.{ update_conditions[0], add_b }), "invalid_request", "destination collides");
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
}

test "bounded reads, literal uniqueness, and stale versions stop before mutation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const over_bytes = try a.alloc(u8, file_bytes + 1);
    @memset(over_bytes, 'z');
    const over_ver = try host.set("a", over_bytes);
    const text = "*** Begin Patch\n*** Update File: a\n@@\n-old\n+new\n*** End Patch";
    _ = try failure(try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = over_ver } }}), "invalid_request", "exceeds bounded edit limit");

    _ = try host.set("a", "old\n");
    const stale_ver = "ba" ** 32;
    _ = try failure(try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = stale_ver } }}), "conflict", "stale source version");

    const absent_ver = try host.set("a", "absent\n");
    _ = try failure(try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = absent_ver } }}), "invalid_request", "zero literal matches");
    const two_ver = try host.set("a", "old\nold\n");
    _ = try failure(try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = two_ver } }}), "invalid_request", "ambiguous: 2 matches");
    const overlap_ver = try host.set("a", "ééé");
    _ = try failure(try invoke(a, &host, "*** Begin Patch\n*** Update File: a\n@@\n-éé\n\\ No newline at end of file\n+x\n*** End Patch", &.{.{ .path = "a", .expected = .{ .version = overlap_ver } }}), "invalid_request", "overlapping matches");
    host.read_error = .{ .category = .timeout, .retryable = false, .message = "operation deadline" };
    const result = try failure(try invoke(a, &host, text, &.{.{ .path = "a", .expected = .{ .version = overlap_ver } }}), "timeout", "operation deadline");
    try testing.expect(result.kind == .timeout);
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
}

test "late hunk failure and normalized alias collision cannot mutate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const ver = try host.set("a", "old\n");
    const text = "*** Begin Patch\n*** Add File: b\n+x\n*** Update File: a\n@@\n-not present\n+new\n*** End Patch";
    _ = try failure(try invoke(a, &host, text, &.{ .{ .path = "b", .expected = .missing }, .{ .path = "a", .expected = .{ .version = ver } } }), "invalid_request", "operation 2, hunk 1");
    try testing.expectEqual(@as(usize, 0), host.mutation_count);

    const collision = "*** Begin Patch\n*** Add File: x\n+one\n*** Add File: ./x\n+two\n*** End Patch";
    _ = try failure(try invoke(a, &host, collision, &.{ .{ .path = "x", .expected = .missing }, .{ .path = "./x", .expected = .missing } }), "conflict", "alias collision");
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
}

test "ordered mixed patch normalizes paths, accepts short fv_ and uppercase hashes, and emits short file_hash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const v_upd = try host.set("updated", "old\n");
    const v_del = try host.set("deleted", "old\n");
    const v_mov = try host.set("moved", "old\n");
    const v_upd_upper = try std.ascii.allocUpperString(a, v_upd);
    const v_mov_short = try fs_tools.formatShortHash(a, v_mov);

    const text = "*** Begin Patch\n*** Add File: ./added\n+new\n*** Update File: updated\n@@\n-old\n+step\n@@\n-step\n+updated\n+extra\n*** Delete File: deleted\n*** Update File: moved\n*** Move to: destination\n@@\n-old\n+moved\n*** End Patch\n";
    const args = [_]Input{
        .{ .path = "./added", .expected = .missing },
        .{ .path = "updated", .expected = .{ .version = v_upd_upper } },
        .{ .path = "deleted", .expected = .{ .version = v_del } },
        .{ .path = "moved", .expected = .{ .version = v_mov_short } },
        .{ .path = "destination", .expected = .missing },
    };
    const out = try success(a, try invoke(a, &host, text, &args));
    try testing.expect(field(out, "complete").bool);
    try testing.expect(!field(out, "replay_safe").bool);
    const receipts = field(out, "receipts").array.items;
    try expectStatus(receipts, 0, "committed", &.{"added"});
    try expectStatus(receipts, 1, "committed", &.{"updated"});
    try expectStatus(receipts, 2, "committed", &.{"deleted"});
    try expectStatus(receipts, 3, "committed", &.{ "moved", "destination" });
    try testing.expect(std.mem.startsWith(u8, field(field(receipts[0], "outcome"), "file_hash").string, "fv_"));
    try testing.expectEqual(@as(i64, 1), field(field(receipts[1], "line_counts"), "before_lines").integer);
    try testing.expectEqual(@as(i64, 2), field(field(receipts[1], "line_counts"), "after_lines").integer);
    try testing.expect(field(field(receipts[2], "outcome"), "file_hash") == .null);
    try testing.expect(field(field(receipts[2], "outcome"), "diagnostic") == .null);
    try testing.expectEqual(@as(usize, 0), field(receipts[3], "evidence_errors").array.items.len);
    try testing.expectEqualStrings("new\n", host.files.get("added").?);
    try testing.expectEqualStrings("updated\nextra\n", host.files.get("updated").?);
    try testing.expect(host.files.get("deleted") == null);
    try testing.expect(host.files.get("moved") == null);
    try testing.expectEqualStrings("moved\n", host.files.get("destination").?);
}

test "unchanged write normalizes path and does not mutate" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const ver = try host.set("a", "old\n");
    const text = "*** Begin Patch\n*** Update File: ./a\n@@\n old\n*** End Patch";
    const out = try success(a, try invoke(a, &host, text, &.{.{ .path = "./a", .expected = .{ .version = ver } }}));
    const receipts = field(out, "receipts").array.items;
    try expectStatus(receipts, 0, "unchanged", &.{"a"});
    try testing.expect(field(out, "complete").bool);
    try testing.expectEqual(@as(usize, 3), receipts[0].object.count());
    try testing.expectEqual(@as(usize, 0), host.mutation_count);
}

test "commit prefix retains exact typed failure or uncertainty, without replay" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(HostCategory)) |category| {
        const message = "🦀" ** 513;
        var host = Mock.init(a);
        host.fail_mutation = .{ .index = 2, .category = category };
        host.mutation_message = message;
        const out = try success(a, try invoke(a, &host, triple, &triple_conditions));
        try testing.expect(!field(out, "complete").bool);
        try testing.expect(!field(out, "replay_safe").bool);
        const receipts = field(out, "receipts").array.items;
        try expectStatus(receipts, 0, "committed", &.{"a"});
        const expected_code: []const u8 = switch (category) {
            .permission => "denied",
            .conflict => "conflict",
            .unsupported => "unsupported",
            .timeout => "timeout",
            .cancelled => "cancelled",
            .not_found, .io => "io",
        };
        const status = switch (category) {
            .permission, .conflict, .unsupported => "failed",
            .not_found, .io, .timeout, .cancelled => "uncertain",
        };
        try expectStatus(receipts, 1, status, &.{"b"});
        try expectStatus(receipts, 2, "not_started", &.{"c"});
        const err = field(receipts[1], "error");
        try testing.expectEqualStrings(expected_code, field(err, "code").string);
        try testing.expectEqualStrings("🦀" ** 512, field(err, "message").string);
        try testing.expectEqual(@as(usize, 2), host.mutation_count);
    }
}

test "partial move retains receipt and diagnostic and stops suffix" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var host = Mock.init(a);
    const v_a = try host.set("a", "old\n");
    const v_later = try host.set("later", "stay\n");
    host.partial_move = true;
    const text = "*** Begin Patch\n*** Update File: a\n*** Move to: target\n@@\n-old\n+moved\n*** Delete File: later\n*** End Patch\n";
    const args = [_]Input{
        .{ .path = "a", .expected = .{ .version = v_a } },
        .{ .path = "target", .expected = .missing },
        .{ .path = "later", .expected = .{ .version = v_later } },
    };
    const moved = try success(a, try invoke(a, &host, text, &args));
    const move_receipts = field(moved, "receipts").array.items;
    try expectStatus(move_receipts, 0, "committed", &.{ "a", "target" });
    try expectStatus(move_receipts, 1, "not_started", &.{"later"});
    const move = field(move_receipts[0], "outcome");
    try testing.expect(field(move, "destination_written").bool);
    try testing.expect(!field(move, "source_removed").bool);
    try testing.expectEqualStrings("could not remove source", field(move, "diagnostic").string);
    try testing.expectEqualStrings("stay\n", host.files.get("later").?);
    try testing.expect(!field(moved, "complete").bool);
}
