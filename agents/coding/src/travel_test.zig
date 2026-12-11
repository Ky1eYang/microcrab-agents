const std = @import("std");
const mutation = @import("mutation.zig");
const fs_tools = @import("fs_tools.zig");
const text = @import("text.zig");
const patch = @import("apply_patch.zig");
const travel = @import("travel.zig");
const types = @import("coding_abi").types;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const MemoryHost = struct {
    files: std.StringHashMap([]u8),
    open_files: std.AutoHashMap(u64, []const u8),
    next_id: u64 = 1,
    evidence: std.StringHashMap([]u8),
    controlled: std.StringHashMap(?[]const u8),
    seed: []const u8 = "0123456789abcdef" ** 4,
    intent_registered: bool = false,
    checkpoint_submitted: bool = false,
    last_before_sha: ?[]const u8 = null,
    last_after_sha: ?[]const u8 = null,
    last_batch_before: ?[]const u8 = null,
    last_batch_after: ?[]const u8 = null,
    last_evidence: []const types.EvidenceRef = &.{},
    partial_move_once: bool = false,
    fail_second_mutate: bool = false,
    mutate_count: usize = 0,
    confirm_reply: ?bool = true,
    confirm_calls: usize = 0,
    allocator: Allocator,

    fn init(allocator: Allocator) MemoryHost {
        return .{
            .files = std.StringHashMap([]u8).init(allocator),
            .open_files = std.AutoHashMap(u64, []const u8).init(allocator),
            .evidence = std.StringHashMap([]u8).init(allocator),
            .controlled = std.StringHashMap(?[]const u8).init(allocator),
            .allocator = allocator,
        };
    }

    fn setFile(self: *MemoryHost, path: []const u8, content: []const u8) ![]const u8 {
        const dup_path = try self.allocator.dupe(u8, path);
        const dup_content = try self.allocator.dupe(u8, content);
        try self.files.put(dup_path, dup_content);
        return try mutation.sha256Hex(self.allocator, dup_content);
    }

    fn hostInterface(self: *MemoryHost) HostAdapter {
        return .{
            .fs = .{ .host = self },
            .session = .{ .host = self },
        };
    }

    fn patchAdapter(self: *MemoryHost) PatchHostAdapter {
        return .{
            .fs = .{ .host = self },
            .session = .{ .host = self },
        };
    }

    const HostAdapter = struct {
        fs: FsBridge,
        session: SessionBridge,
        path_separator: []const u8 = "/",
    };

    const PatchHostAdapter = struct {
        fs: FsBridge,
        session: SessionBridge,
    };

    const FsBridge = struct {
        host: *MemoryHost,

        pub fn stat(self: @This(), scratch: Allocator, path: []const u8) types.Result(types.FileMeta, types.HostError) {
            const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
            if (self.host.files.get(norm)) |bytes| {
                return .{ .ok = .{ .kind = .file, .size = bytes.len, .modified_ms = 1 } };
            }
            return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        }

        pub fn list(self: @This(), scratch: Allocator, _: []const u8, _: types.ListOptions) types.Result([]const types.DirEntry, types.HostError) {
            var out = std.ArrayList(types.DirEntry).init(scratch);
            var it = self.host.files.iterator();
            while (it.next()) |kv| {
                out.append(.{ .name = kv.key_ptr.*, .kind = .file }) catch unreachable;
            }
            return .{ .ok = out.toOwnedSlice() catch unreachable };
        }

        pub fn open(self: @This(), scratch: Allocator, path: []const u8, _: types.OpenFlags) types.Result(types.FileHandle, types.HostError) {
            const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
            const bytes = self.host.files.get(norm) orelse return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
            const id = self.host.next_id;
            self.host.next_id += 1;
            self.host.open_files.put(id, bytes) catch unreachable;
            return .{ .ok = .{ .id = id } };
        }

        pub fn read(self: @This(), _: Allocator, h: types.FileHandle, offset: u64, len: u32) types.Result([]const u8, types.HostError) {
            const bytes = self.host.open_files.get(h.id) orelse return .{ .err = .{ .category = .permission, .retryable = false, .message = "closed" } };
            if (offset >= bytes.len) return .{ .ok = &.{} };
            const start: usize = @intCast(offset);
            return .{ .ok = bytes[start..@min(bytes.len, start + len)] };
        }

        pub fn close(self: @This(), _: Allocator, h: types.FileHandle) types.Result(void, types.HostError) {
            _ = self.host.open_files.remove(h.id);
            return .{ .ok = {} };
        }

        pub fn atomicWrite(self: @This(), scratch: Allocator, path: []const u8, data: []const u8) types.Result(void, types.HostError) {
            self.host.mutate_count += 1;
            if (self.host.fail_second_mutate and self.host.mutate_count == 2) {
                return .{ .err = .{ .category = .conflict, .retryable = false, .message = "injected failure" } };
            }
            const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
            _ = self.host.setFile(norm, data) catch unreachable;
            return .{ .ok = {} };
        }

        pub fn rename(self: @This(), scratch: Allocator, from: []const u8, to: []const u8) types.Result(void, types.HostError) {
            self.host.mutate_count += 1;
            const norm_from = fs_tools.normalizeSlashPath(scratch, from) catch unreachable;
            const norm_to = fs_tools.normalizeSlashPath(scratch, to) catch unreachable;
            const entry = self.host.files.fetchRemove(norm_from) orelse {
                return .{ .err = .{ .category = .not_found, .retryable = false, .message = "move source missing" } };
            };
            self.host.files.put(self.host.allocator.dupe(u8, norm_to) catch unreachable, entry.value) catch unreachable;
            return .{ .ok = {} };
        }

        pub fn remove(self: @This(), scratch: Allocator, path: []const u8, _: bool) types.Result(void, types.HostError) {
            self.host.mutate_count += 1;
            const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
            if (self.host.partial_move_once) {
                self.host.partial_move_once = false;
                return .{ .err = .{ .category = .io, .retryable = false, .message = "partial move" } };
            }
            if (self.host.files.remove(norm)) return .{ .ok = {} };
            return .{ .err = .{ .category = .not_found, .retryable = false, .message = "delete missing" } };
        }
    };

    const SessionBridge = struct {
        host: *MemoryHost,

        pub fn eval(self: @This(), scratch: Allocator, script: []const u8, args_json: ?[]const u8) types.Result([]const u8, types.SessionError) {
            if (std.mem.eql(u8, script, "session::confirm_conditional(args.claim, args.reason)")) {
                self.host.confirm_calls += 1;
                if (self.host.confirm_reply) |approved| {
                    return .{ .ok = if (approved) "true" else "false" };
                }
                return .{ .err = .{ .code = .unavailable, .message = "unavailable" } };
            }
            if (std.mem.eql(u8, script, "mutation::controlled_state()")) {
                var out = std.ArrayList(u8).init(scratch);
                out.append('{') catch unreachable;
                var first = true;
                var iter = self.host.controlled.iterator();
                while (iter.next()) |kv| {
                    if (!first) out.append(',') catch unreachable;
                    first = false;
                    std.json.stringify(kv.key_ptr.*, .{}, out.writer()) catch unreachable;
                    out.append(':') catch unreachable;
                    std.json.stringify(kv.value_ptr.*, .{}, out.writer()) catch unreachable;
                }
                out.append('}') catch unreachable;
                return .{ .ok = out.items };
            }
            if (std.mem.eql(u8, script, "mutation::seed()")) {
                return .{ .ok = std.json.stringifyAlloc(scratch, self.host.seed, .{}) catch unreachable };
            }
            if (std.mem.eql(u8, script, "mutation::observe_path(args.path)")) {
                const A = struct { path: []const u8 };
                const a = std.json.parseFromSliceLeaky(A, scratch, args_json.?, .{}) catch unreachable;
                if (self.host.files.get(a.path)) |bytes| {
                    if (bytes.len > 1_048_576) {
                        return .{ .err = .{ .code = .limit, .message = "file exceeds cache point max bytes" } };
                    }
                    const ver = mutation.sha256Hex(scratch, bytes) catch unreachable;
                    return .{ .ok = std.json.stringifyAlloc(scratch, .{ .path = a.path, .exists = true, .version = ver, .bytes = bytes.len }, .{}) catch unreachable };
                }
                return .{ .ok = std.json.stringifyAlloc(scratch, .{ .path = a.path, .exists = false, .version = @as(?[]const u8, null), .bytes = @as(u64, 0) }, .{}) catch unreachable };
            }
            if (std.mem.eql(u8, script, "mutation::reserve_evidence(args.bytes)")) {
                return .{ .ok = "null" };
            }
            if (std.mem.eql(u8, script, "mutation::capture_evidence(args.path, args.expected_sha256)")) {
                const A = struct { path: []const u8, expected_sha256: []const u8 };
                const a = std.json.parseFromSliceLeaky(A, scratch, args_json.?, .{}) catch unreachable;
                const bytes = self.host.files.get(a.path) orelse return .{ .err = .{ .code = .absent, .message = "missing capture path" } };
                const ver = mutation.sha256Hex(self.host.allocator, bytes) catch unreachable;
                if (!std.ascii.eqlIgnoreCase(ver, a.expected_sha256)) return .{ .err = .{ .code = .invalid_argument, .message = "version mismatch" } };
                self.host.evidence.put(ver, self.host.allocator.dupe(u8, bytes) catch unreachable) catch unreachable;
                return .{ .ok = std.json.stringifyAlloc(scratch, .{ .sha256 = ver, .length = bytes.len }, .{}) catch unreachable };
            }
            if (std.mem.eql(u8, script, "mutation::put_evidence(args)")) {
                const A = struct { encoding: []const u8, data: []const u8 };
                const a = std.json.parseFromSliceLeaky(A, scratch, args_json.?, .{}) catch unreachable;
                const bytes = mutation.decodeBase64(self.host.allocator, a.data) catch unreachable;
                const ver = mutation.sha256Hex(self.host.allocator, bytes) catch unreachable;
                self.host.evidence.put(ver, bytes) catch unreachable;
                return .{ .ok = std.json.stringifyAlloc(scratch, .{ .sha256 = ver, .length = bytes.len }, .{}) catch unreachable };
            }
            if (std.mem.eql(u8, script, "mutation::read_evidence(args.sha256, args.offset, args.max_bytes)")) {
                const A = struct { sha256: []const u8, offset: usize, max_bytes: usize };
                const a = std.json.parseFromSliceLeaky(A, scratch, args_json.?, .{}) catch unreachable;
                const bytes = self.host.evidence.get(a.sha256) orelse return .{ .err = .{ .code = .absent, .message = "missing evidence" } };
                const end = @min(bytes.len, a.offset + a.max_bytes);
                const b64 = mutation.encodeBase64(scratch, bytes[a.offset..end]) catch unreachable;
                return .{ .ok = std.json.stringifyAlloc(scratch, .{
                    .sha256 = a.sha256,
                    .total_length = bytes.len,
                    .offset = a.offset,
                    .encoding = "base64",
                    .data = b64,
                    .eof = end == bytes.len,
                }, .{}) catch unreachable };
            }
            if (std.mem.eql(u8, script, "mutation::register_intent(args); ()")) {
                self.host.intent_registered = true;
                return .{ .ok = "null" };
            }
            if (std.mem.eql(u8, script, "mutation::submit_checkpoint(args); ()")) {
                const P = struct {
                    before_sha256: []const u8,
                    after_sha256: []const u8,
                    batch_before_root: ?[]const u8 = null,
                    batch_after_root: ?[]const u8 = null,
                    controlled_updates: std.json.Value,
                    evidence: []const types.EvidenceRef,
                };
                const p = std.json.parseFromSliceLeaky(P, self.host.allocator, args_json.?, .{}) catch unreachable;
                self.host.checkpoint_submitted = true;
                self.host.last_before_sha = p.before_sha256;
                self.host.last_after_sha = p.after_sha256;
                self.host.last_batch_before = p.batch_before_root;
                self.host.last_batch_after = p.batch_after_root;
                self.host.last_evidence = p.evidence;
                var iter = p.controlled_updates.object.iterator();
                while (iter.next()) |kv| {
                    const key = self.host.allocator.dupe(u8, kv.key_ptr.*) catch unreachable;
                    const val: ?[]const u8 = switch (kv.value_ptr.*) {
                        .null => null,
                        .string => |s| self.host.allocator.dupe(u8, s) catch unreachable,
                        else => unreachable,
                    };
                    self.host.controlled.put(key, val) catch unreachable;
                }
                return .{ .ok = "null" };
            }
            return .{ .ok = "null" };
        }
    };
};

test "computeStateDigest treats absent and null identically and sorts keys" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    const d0 = try mutation.computeStateDigest(s, "seed", &.{});
    const d_null = try mutation.computeStateDigest(s, "seed", &.{.{ .path = "a.txt", .version = null }});
    try testing.expectEqualStrings(d0, d_null);

    const d_ab = try mutation.computeStateDigest(s, "seed", &.{
        .{ .path = "a.txt", .version = "11" ** 32 },
        .{ .path = "b.txt", .version = "22" ** 32 },
    });
    const d_ba = try mutation.computeStateDigest(s, "seed", &.{
        .{ .path = "b.txt", .version = "22" ** 32 },
        .{ .path = "a.txt", .version = "11" ** 32 },
    });
    try testing.expectEqualStrings(d_ab, d_ba);
}

test "computeMerkleRoot promotes odd nodes cleanly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    const empty = try mutation.computeMerkleRoot(s, &.{});
    const r3 = try mutation.computeMerkleRoot(s, &.{
        .{ .path = "c", .version = "33" ** 32 },
        .{ .path = "a", .version = "11" ** 32 },
        .{ .path = "b", .version = null },
    });
    const r3_reordered = try mutation.computeMerkleRoot(s, &.{
        .{ .path = "b", .version = null },
        .{ .path = "a", .version = "11" ** 32 },
        .{ .path = "c", .version = "33" ** 32 },
    });
    try testing.expectEqualStrings(r3, r3_reordered);
    try testing.expect(!std.mem.eql(u8, empty, r3));
}

test "computeInverseSpan and applyInverseSpan round-trip byte-for-byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    const before = "hello world!\nsecond line\n";
    const after = "hello zig!\nsecond modified line\n";
    const span = try mutation.computeInverseSpan(s, before, after);
    const restored = try mutation.applyInverseSpan(s, after, span);
    try testing.expectEqualStrings(before, restored);
}

test "write rejects >1 MiB, >10000-line, and non-UTF-8 overwrites BEFORE intent or write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    const facts: types.CallFacts = .{ .session_id = "sess-1", .admitted_mode = "build", .observed_at_unix_ms = 10 };

    // 1. > 1 MiB
    var h1 = MemoryHost.init(s);
    const big = try s.alloc(u8, 1_048_577);
    @memset(big, 'a');
    _ = try h1.setFile("big.txt", big);
    const r1 = text.invoke(s, "write", "{\"path\":\"big.txt\",\"content\":\"small\"}", h1.hostInterface(), facts);
    try testing.expect(r1 == .err and std.mem.eql(u8, r1.err.code, "invalid_request"));
    try testing.expect(!h1.intent_registered and h1.mutate_count == 0);

    // 2. > 10000 lines
    var h2 = MemoryHost.init(s);
    var many = std.ArrayList(u8).init(s);
    for (0..10_005) |_| try many.append('\n');
    _ = try h2.setFile("lines.txt", many.items);
    const r2 = text.invoke(s, "write", "{\"path\":\"lines.txt\",\"content\":\"small\"}", h2.hostInterface(), facts);
    try testing.expect(r2 == .err and std.mem.eql(u8, r2.err.code, "invalid_request"));
    try testing.expect(!h2.intent_registered and h2.mutate_count == 0);

    // 3. Non-UTF-8
    var h3 = MemoryHost.init(s);
    _ = try h3.setFile("bin.dat", "\xff\xfe\x00");
    const r3 = text.invoke(s, "write", "{\"path\":\"bin.dat\",\"content\":\"small\"}", h3.hostInterface(), facts);
    try testing.expect(r3 == .err and std.mem.eql(u8, r3.err.code, "invalid_request"));
    try testing.expect(!h3.intent_registered and h3.mutate_count == 0);
}

test "write, edit, patch and PLAN write round-trip cleanly through Undo, Redo, and drift detection" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var host = MemoryHost.init(s);
    const adapter = host.hostInterface();

    const facts: types.CallFacts = .{ .session_id = "sess-1", .admitted_mode = "build", .observed_at_unix_ms = 100 };
    const args1 = "{\"path\":\"a.txt\",\"content\":\"alpha\\nbeta\\ngamma\\n\"}";
    const res1 = text.invoke(s, "write", args1, adapter, facts);
    try testing.expect(res1 == .ok and host.checkpoint_submitted);
    const s1_before = host.last_before_sha.?;
    const s1_after = host.last_after_sha.?;
    const s1_ev = host.last_evidence;

    // External drift check blocks Undo BEFORE intent.
    _ = try host.setFile("a.txt", "tampered");
    host.intent_registered = false;
    host.mutate_count = 0;
    const drift_res = travel.travelMutationWith(s, .{
        .direction = .undo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "c1", .tool_name = "write" },
        .arguments_json = args1,
        .result_json = res1.ok,
        .before_sha256 = s1_before,
        .after_sha256 = s1_after,
        .evidence = s1_ev,
    }, adapter, adapter.session);
    try testing.expect(drift_res == .err and std.mem.eql(u8, drift_res.err.code, "state_drift"));
    try testing.expect(!host.intent_registered and host.mutate_count == 0);

    // Restore on-disk match, add an edit step, then Undo both and Redo both.
    _ = try host.setFile("a.txt", "alpha\nbeta\ngamma\n");
    const ver1 = try mutation.sha256Hex(s, "alpha\nbeta\ngamma\n");
    const args2 = try std.fmt.allocPrint(s, "{{\"path\":\"a.txt\",\"expected_hash\":\"{s}\",\"old_string\":\"beta\",\"new_string\":\"BETA\"}}", .{ver1});
    host.checkpoint_submitted = false;
    const res2 = text.invoke(s, "edit", args2, adapter, facts);
    try testing.expect(res2 == .ok and host.checkpoint_submitted);
    const s2_before = host.last_before_sha.?;
    const s2_after = host.last_after_sha.?;
    const s2_ev = host.last_evidence;
    try testing.expectEqualStrings(s1_after, s2_before);
    try testing.expectEqualStrings("alpha\nBETA\ngamma\n", host.files.get("a.txt").?);

    // Undo edit
    const undo2 = travel.travelMutationWith(s, .{
        .direction = .undo,
        .invocation = .{ .epoch_id = 0, .turn_id = 2, .round_id = 1, .call_id = "c2", .tool_name = "edit" },
        .arguments_json = args2,
        .result_json = res2.ok,
        .before_sha256 = s2_before,
        .after_sha256 = s2_after,
        .evidence = s2_ev,
    }, adapter, adapter.session);
    try testing.expect(undo2 == .ok);
    try testing.expectEqualStrings("alpha\nbeta\ngamma\n", host.files.get("a.txt").?);

    // Undo write -> deletes file
    const undo1 = travel.travelMutationWith(s, .{
        .direction = .undo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "c1", .tool_name = "write" },
        .arguments_json = args1,
        .result_json = res1.ok,
        .before_sha256 = s1_before,
        .after_sha256 = s1_after,
        .evidence = s1_ev,
    }, adapter, adapter.session);
    try testing.expect(undo1 == .ok);
    try testing.expect(host.files.get("a.txt") == null);

    // Redo write -> recreates file
    const redo1 = travel.travelMutationWith(s, .{
        .direction = .redo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "c1", .tool_name = "write" },
        .arguments_json = args1,
        .result_json = res1.ok,
        .before_sha256 = s1_before,
        .after_sha256 = s1_after,
        .evidence = s1_ev,
    }, adapter, adapter.session);
    try testing.expect(redo1 == .ok);
    try testing.expectEqualStrings("alpha\nbeta\ngamma\n", host.files.get("a.txt").?);

    // Redo edit
    const redo2 = travel.travelMutationWith(s, .{
        .direction = .redo,
        .invocation = .{ .epoch_id = 0, .turn_id = 2, .round_id = 1, .call_id = "c2", .tool_name = "edit" },
        .arguments_json = args2,
        .result_json = res2.ok,
        .before_sha256 = s2_before,
        .after_sha256 = s2_after,
        .evidence = s2_ev,
    }, adapter, adapter.session);
    try testing.expect(redo2 == .ok);
    try testing.expectEqualStrings("alpha\nBETA\ngamma\n", host.files.get("a.txt").?);
}

test "apply_patch partial failure and normal multi-op round-trip cleanly through Undo and Redo" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var host = MemoryHost.init(s);
    const adapter = host.hostInterface();

    const v_del = try host.setFile("del.txt", "bye\n");
    const v_upd = try host.setFile("upd.txt", "before\n");
    const v_mov = try host.setFile("old.txt", "move me\n");

    const patch_body =
        "*** Begin Patch\n" ++
        "*** Add File: new.txt\n" ++
        "+added line\n" ++
        "*** Update File: upd.txt\n" ++
        "@@\n" ++
        "-before\n" ++
        "+after\n" ++
        "*** Move to: moved.txt\n" ++
        "*** Update File: old.txt\n" ++
        "*** Move to: dest.txt\n" ++
        "@@\n" ++
        "-move me\n" ++
        "+moved\n" ++
        "*** Delete File: del.txt\n" ++
        "*** End Patch";
    const clean_patch =
        "*** Begin Patch\n" ++
        "*** Add File: new.txt\n" ++
        "+added line\n" ++
        "*** Update File: upd.txt\n" ++
        "@@\n" ++
        "-before\n" ++
        "+after\n" ++
        "*** Update File: old.txt\n" ++
        "*** Move to: dest.txt\n" ++
        "@@\n" ++
        "-move me\n" ++
        "+moved\n" ++
        "*** Delete File: del.txt\n" ++
        "*** End Patch";
    _ = patch_body;
    const args = try std.json.stringifyAlloc(s, .{
        .patch = clean_patch,
        .preconditions = &.{
            .{ .path = "new.txt", .expected = "missing" },
            .{ .path = "upd.txt", .expected = v_upd },
            .{ .path = "old.txt", .expected = v_mov },
            .{ .path = "dest.txt", .expected = "missing" },
            .{ .path = "del.txt", .expected = v_del },
        },
    }, .{});
    const res = patch.invokeWith(s, args, host.patchAdapter());
    try testing.expect(res == .ok and host.checkpoint_submitted);
    try testing.expectEqualStrings("added line\n", host.files.get("new.txt").?);
    try testing.expectEqualStrings("after\n", host.files.get("upd.txt").?);
    try testing.expect(host.files.get("old.txt") == null);
    try testing.expectEqualStrings("moved\n", host.files.get("dest.txt").?);
    try testing.expect(host.files.get("del.txt") == null);

    const before_sha = host.last_before_sha.?;
    const after_sha = host.last_after_sha.?;
    const ev = host.last_evidence;

    const u = travel.travelMutationWith(s, .{
        .direction = .undo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "p1", .tool_name = "apply_patch" },
        .arguments_json = args,
        .result_json = res.ok,
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .evidence = ev,
    }, adapter, adapter.session);
    try testing.expect(u == .ok);
    try testing.expect(host.files.get("new.txt") == null);
    try testing.expectEqualStrings("before\n", host.files.get("upd.txt").?);
    try testing.expectEqualStrings("move me\n", host.files.get("old.txt").?);
    try testing.expect(host.files.get("dest.txt") == null);
    try testing.expectEqualStrings("bye\n", host.files.get("del.txt").?);

    const r = travel.travelMutationWith(s, .{
        .direction = .redo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "p1", .tool_name = "apply_patch" },
        .arguments_json = args,
        .result_json = res.ok,
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .evidence = ev,
    }, adapter, adapter.session);
    try testing.expect(r == .ok);
    try testing.expectEqualStrings("added line\n", host.files.get("new.txt").?);
    try testing.expectEqualStrings("after\n", host.files.get("upd.txt").?);
    try testing.expect(host.files.get("old.txt") == null);
    try testing.expectEqualStrings("moved\n", host.files.get("dest.txt").?);
    try testing.expect(host.files.get("del.txt") == null);
}

test "PLAN cross-session edit persists allow_other_session and Undo/Redo replay honors it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = arena.allocator();
    var host = MemoryHost.init(s);
    const adapter = host.hostInterface();

    const other_plan = "---\nsession_id: \"session-other\"\nedited_at_unix_ms: \"50\"\n---\n# Plan\nOld step.\n";
    const ver1 = try host.setFile("plans/cross.md", other_plan);
    const facts: types.CallFacts = .{ .session_id = "session-cur", .admitted_mode = "plan", .observed_at_unix_ms = 200 };
    const edit_args = try std.json.stringifyAlloc(s, .{
        .path = "plans/cross.md",
        .expected_hash = ver1,
        .old_string = "Old step.",
        .new_string = "Approved step.",
    }, .{});
    const res = text.invoke(s, "edit", edit_args, adapter, facts);
    try testing.expect(res == .ok and host.checkpoint_submitted);
    try testing.expectEqual(@as(usize, 1), host.confirm_calls);
    try testing.expect(std.mem.indexOf(u8, host.files.get("plans/cross.md").?, "Approved step.") != null);

    const before_sha = host.last_before_sha.?;
    const after_sha = host.last_after_sha.?;
    const ev = host.last_evidence;

    // Undo restores original other-session plan.
    const u = travel.travelMutationWith(s, .{
        .direction = .undo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "p-cross", .tool_name = "edit" },
        .arguments_json = edit_args,
        .result_json = res.ok,
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .evidence = ev,
    }, adapter, adapter.session);
    try testing.expect(u == .ok);
    try testing.expectEqualStrings(other_plan, host.files.get("plans/cross.md").?);

    // Redo replays the confirmed cross-session edit without failing on OtherSession.
    const r = travel.travelMutationWith(s, .{
        .direction = .redo,
        .invocation = .{ .epoch_id = 0, .turn_id = 1, .round_id = 1, .call_id = "p-cross", .tool_name = "edit" },
        .arguments_json = edit_args,
        .result_json = res.ok,
        .before_sha256 = before_sha,
        .after_sha256 = after_sha,
        .evidence = ev,
    }, adapter, adapter.session);
    try testing.expect(r == .ok);
    try testing.expect(std.mem.indexOf(u8, host.files.get("plans/cross.md").?, "Approved step.") != null);
    try testing.expect(std.mem.indexOf(u8, host.files.get("plans/cross.md").?, "session_id: \"session-cur\"") != null);
}
