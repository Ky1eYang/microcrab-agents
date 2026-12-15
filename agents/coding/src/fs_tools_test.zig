const std = @import("std");
const fs_tools = @import("fs_tools.zig");
const types = @import("coding_abi").types;
const Allocator = std.mem.Allocator;

pub const MockFs = struct {
    files: std.StringHashMapUnmanaged([]const u8) = .{},
    dirs: std.StringHashMapUnmanaged(void) = .{},
    symlinks: std.StringHashMapUnmanaged(void) = .{},
    open_files: std.AutoHashMapUnmanaged(u64, []const u8) = .{},
    next_id: u64 = 1,
    allocator: Allocator,

    pub fn init(allocator: Allocator) MockFs {
        return .{ .allocator = allocator };
    }

    pub fn putFile(self: *MockFs, path: []const u8, content: []const u8) !void {
        const slash = try fs_tools.normalizeSlashPath(self.allocator, path);
        try self.files.put(self.allocator, slash, try self.allocator.dupe(u8, content));
        // Ensure parent dirs exist.
        var cur = slash;
        while (std.mem.lastIndexOfScalar(u8, cur, '/')) |idx| {
            cur = cur[0..idx];
            try self.dirs.put(self.allocator, try self.allocator.dupe(u8, cur), {});
        }
    }

    pub fn addDir(self: *MockFs, path: []const u8) !void {
        const slash = try fs_tools.normalizeSlashPath(self.allocator, path);
        try self.dirs.put(self.allocator, slash, {});
    }

    pub fn addSymlink(self: *MockFs, path: []const u8) !void {
        const slash = try fs_tools.normalizeSlashPath(self.allocator, path);
        try self.symlinks.put(self.allocator, slash, {});
    }

    pub fn stat(self: *MockFs, scratch: Allocator, path: []const u8) types.Result(types.FileMeta, types.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };
        if (self.files.get(norm)) |data| {
            return .{ .ok = .{ .kind = .file, .size = data.len, .modified_ms = 1 } };
        }
        if (std.mem.eql(u8, norm, ".") or self.dirs.contains(norm)) {
            return .{ .ok = .{ .kind = .directory, .size = 0, .modified_ms = 1 } };
        }
        if (self.symlinks.contains(norm)) {
            return .{ .ok = .{ .kind = .symlink, .size = 0, .modified_ms = 1 } };
        }
        return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
    }

    pub fn list(self: *MockFs, scratch: Allocator, path: []const u8, opts: types.ListOptions) types.Result([]const types.DirEntry, types.HostError) {
        _ = opts.recursive;
        const root = fs_tools.normalizeSlashPath(scratch, path) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };
        var out = std.ArrayList(types.DirEntry).init(scratch);
        const prefix = if (std.mem.eql(u8, root, ".")) "" else std.fmt.allocPrint(scratch, "{s}/", .{root}) catch unreachable;

        var di = self.dirs.iterator();
        while (di.next()) |kv| {
            const p = kv.key_ptr.*;
            if (prefix.len > 0) {
                if (!std.mem.startsWith(u8, p, prefix)) continue;
            }
            const rel = p[prefix.len..];
            if (!opts.include_hidden and hasHiddenSegment(rel)) continue;
            out.append(.{ .name = rel, .kind = .directory }) catch unreachable;
        }
        var fi = self.files.iterator();
        while (fi.next()) |kv| {
            const p = kv.key_ptr.*;
            if (prefix.len > 0 and !std.mem.startsWith(u8, p, prefix)) continue;
            const rel = p[prefix.len..];
            if (!opts.include_hidden and hasHiddenSegment(rel)) continue;
            out.append(.{ .name = rel, .kind = .file }) catch unreachable;
        }
        var si = self.symlinks.iterator();
        while (si.next()) |kv| {
            const p = kv.key_ptr.*;
            if (prefix.len > 0 and !std.mem.startsWith(u8, p, prefix)) continue;
            const rel = p[prefix.len..];
            if (!opts.include_hidden and hasHiddenSegment(rel)) continue;
            out.append(.{ .name = rel, .kind = .symlink }) catch unreachable;
        }
        return .{ .ok = out.toOwnedSlice() catch unreachable };
    }

    fn hasHiddenSegment(rel: []const u8) bool {
        var it = std.mem.splitScalar(u8, rel, '/');
        while (it.next()) |seg| {
            if (seg.len > 0 and seg[0] == '.') return true;
        }
        return false;
    }

    pub fn open(self: *MockFs, scratch: Allocator, path: []const u8, _: types.OpenFlags) types.Result(types.FileHandle, types.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        const data = self.files.get(norm) orelse return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        const id = self.next_id;
        self.next_id += 1;
        self.open_files.put(self.allocator, id, data) catch unreachable;
        return .{ .ok = .{ .id = id } };
    }

    pub fn read(self: *MockFs, _: Allocator, handle: types.FileHandle, offset: u64, len: u32) types.Result([]const u8, types.HostError) {
        const data = self.open_files.get(handle.id) orelse return .{ .err = .{ .category = .permission, .retryable = false, .message = "bad handle" } };
        if (offset >= data.len) return .{ .ok = &.{} };
        const start: usize = @intCast(offset);
        const end: usize = @min(data.len, start + len);
        return .{ .ok = data[start..end] };
    }

    pub fn close(self: *MockFs, _: Allocator, handle: types.FileHandle) types.Result(void, types.HostError) {
        _ = self.open_files.remove(handle.id);
        return .{ .ok = {} };
    }

    pub fn atomicWrite(self: *MockFs, scratch: Allocator, path: []const u8, data: []const u8) types.Result(void, types.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        self.putFile(norm, data) catch unreachable;
        return .{ .ok = {} };
    }

    pub fn rename(self: *MockFs, scratch: Allocator, from: []const u8, to: []const u8) types.Result(void, types.HostError) {
        const f = fs_tools.normalizeSlashPath(scratch, from) catch unreachable;
        const t = fs_tools.normalizeSlashPath(scratch, to) catch unreachable;
        const data = self.files.get(f) orelse return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        _ = self.files.remove(f);
        self.putFile(t, data) catch unreachable;
        return .{ .ok = {} };
    }

    pub fn remove(self: *MockFs, scratch: Allocator, path: []const u8, _: bool) types.Result(void, types.HostError) {
        const norm = fs_tools.normalizeSlashPath(scratch, path) catch unreachable;
        if (!self.files.remove(norm)) return .{ .err = .{ .category = .not_found, .retryable = false, .message = "not found" } };
        return .{ .ok = {} };
    }
};

test "gitignore discovery and glob filtering match Core expectations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var mock = MockFs.init(scratch);
    try mock.putFile("sub/nested.png", "fixture");
    try mock.putFile("target/hello.png", "fixture");
    try mock.putFile("note.txt", "needle+[hit]\n");
    try mock.putFile(".gitignore", "target/\n");
    try mock.putFile("sub/.ignore", "*.png\n");
    try mock.putFile("AGENTS.md", "root doc");
    try mock.putFile("sub/AGENTS.md", "sub doc");
    try mock.putFile("target/AGENTS.md", "ignored doc");

    const ignored = switch (try fs_tools.discoverIgnoredPaths(scratch, &mock)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), ignored.len);
    try std.testing.expectEqualStrings("sub/nested.png", ignored[0]);
    try std.testing.expectEqualStrings("target/", ignored[1]);

    const docs = try fs_tools.discoverAgentDocs(scratch, &mock, ignored);
    try std.testing.expectEqual(@as(usize, 2), docs.len);
    try std.testing.expectEqualStrings("AGENTS.md", docs[0]);
    try std.testing.expectEqualStrings("sub/AGENTS.md", docs[1]);

    const win_glob = switch (try fs_tools.runGlob(scratch, &mock, .{
        .root = ".",
        .pattern = "**/*.png",
        .include_hidden = false,
        .include_directories = false,
        .max_results = 10,
    }, &.{}, "\\")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 2), win_glob.entries.len);
    try std.testing.expectEqualStrings("sub\\nested.png", win_glob.entries[0].path);
    try std.testing.expectEqualStrings("target\\hello.png", win_glob.entries[1].path);
}

test "grep supports literal search, brace include_glob, and NFA regexes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var mock = MockFs.init(scratch);
    try mock.putFile("a.md", "Alpha SessionState|visibility line\n");
    try mock.putFile("b.wit", "SessionState item 42\nother\n");
    try mock.putFile("c.txt", "needle+[hit]\n");

    const lit = switch (try fs_tools.runGrep(scratch, &mock, .{
        .root = ".",
        .pattern = "needle+[hit]",
        .include_glob = null,
        .case_sensitive = true,
        .literal = true,
        .max_matches = 10,
        .max_bytes = 4096,
    }, "/")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), lit.matches.len);
    try std.testing.expectEqualStrings("c.txt", lit.matches[0].path);

    const reg = switch (try fs_tools.runGrep(scratch, &mock, .{
        .root = ".",
        .pattern = "(SessionState|visibility).*\\d+$",
        .include_glob = "**/*.{md,wit}",
        .case_sensitive = false,
        .literal = false,
        .max_matches = 10,
        .max_bytes = 4096,
    }, "/")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(@as(usize, 1), reg.matches.len);
    try std.testing.expectEqualStrings("b.wit", reg.matches[0].path);
}

test "paged read produces fv_ short hash and full SHA-256 CAS matching" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var mock = MockFs.init(scratch);
    try mock.putFile("note.txt", "one\ntwo\nthree\n");

    const p1 = switch (try fs_tools.readFilePaged(scratch, &mock, "note.txt", 2, 1, 1024)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("two\n", p1.content);
    try std.testing.expectEqual(@as(?u64, 3), p1.next_line);
    try std.testing.expect(p1.truncated);
    try std.testing.expect(std.mem.startsWith(u8, p1.file_hash, "fv_"));
    try std.testing.expect(fs_tools.validExpectedHash(p1.file_hash));
    try std.testing.expect(fs_tools.matchesExpectedHash(p1.version, p1.file_hash));
    try std.testing.expect(fs_tools.matchesExpectedHash(p1.version, p1.version));
}

const BatchMockFs = struct {
    inner: *MockFs,
    allocator: Allocator,
    recorded_waves: std.ArrayList([]const []const u8),

    fn init(allocator: Allocator, inner: *MockFs) BatchMockFs {
        return .{
            .inner = inner,
            .allocator = allocator,
            .recorded_waves = std.ArrayList([]const []const u8).init(allocator),
        };
    }

    pub fn stat(self: *BatchMockFs, scratch: Allocator, path: []const u8) types.Result(types.FileMeta, types.HostError) {
        return self.inner.stat(scratch, path);
    }

    pub fn open(self: *BatchMockFs, scratch: Allocator, path: []const u8, flags: types.OpenFlags) types.Result(types.FileHandle, types.HostError) {
        return self.inner.open(scratch, path, flags);
    }

    pub fn read(self: *BatchMockFs, scratch: Allocator, handle: types.FileHandle, offset: u64, len: u32) types.Result([]const u8, types.HostError) {
        return self.inner.read(scratch, handle, offset, len);
    }

    pub fn close(self: *BatchMockFs, scratch: Allocator, handle: types.FileHandle) types.Result(void, types.HostError) {
        return self.inner.close(scratch, handle);
    }

    pub fn list(self: *BatchMockFs, scratch: Allocator, path: []const u8, opts: types.ListOptions) types.Result([]const types.DirEntry, types.HostError) {
        return self.inner.list(scratch, path, opts);
    }

    pub fn listBatch(
        self: *BatchMockFs,
        scratch: Allocator,
        req: @import("coding_abi").fs_lister.ListBatchRequest,
    ) types.Result(@import("coding_abi").fs_lister.ListBatchResult, types.HostError) {
        var wave_copy = self.allocator.alloc([]const u8, req.paths.len) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };
        for (req.paths, 0..) |p, idx| {
            wave_copy[idx] = self.allocator.dupe(u8, p) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };
        }
        self.recorded_waves.append(wave_copy) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };

        var entries = std.ArrayList(@import("coding_abi").fs_lister.ListedEntry).init(scratch);
        var used_bytes: usize = 0;
        var truncated = false;
        const entry_cap: usize = if (req.max_entries == 0) 32_768 else req.max_entries;
        const byte_cap: usize = if (req.max_bytes == 0) 4 * 1024 * 1024 else req.max_bytes;

        for (req.paths, 0..) |root, root_idx| {
            const listed = switch (self.inner.list(scratch, root, .{ .recursive = false, .include_hidden = req.include_hidden })) {
                .ok => |v| v,
                .err => |err| return .{ .err = err },
            };
            for (listed) |entry| {
                const norm = fs_tools.normalizeSlashPath(scratch, entry.name) catch unreachable;
                if (std.mem.indexOfScalar(u8, norm, '/') != null) continue;
                const entry_bytes = norm.len + 16;
                if (entries.items.len >= entry_cap or (entries.items.len > 0 and used_bytes + entry_bytes > byte_cap)) {
                    truncated = true;
                    break;
                }
                used_bytes += entry_bytes;
                entries.append(.{
                    .root_index = @intCast(root_idx),
                    .name = norm,
                    .kind = entry.kind,
                }) catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } };
            }
            if (truncated) break;
        }
        return .{ .ok = .{
            .entries = entries.toOwnedSlice() catch return .{ .err = .{ .category = .io, .retryable = false, .message = "oom" } },
            .truncated = truncated,
        } };
    }
};

fn expectStringSlicesEqual(expected: []const []const u8, actual: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |exp, act| {
        try std.testing.expectEqualStrings(exp, act);
    }
}

test "layered workspace init collapses ignored dirs with unrelated negation and skips .git" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var mock = MockFs.init(scratch);
    try mock.putFile(".gitignore", "target/\n*.log\n!keep.log\n");
    try mock.putFile("target/heavy/a.txt", "heavy");
    try mock.putFile("target/AGENTS.md", "ignored doc");
    try mock.putFile(".git/objects/00/deadbeef", "obj");
    try mock.putFile("sub/.gitignore", "*.tmp\n");
    try mock.putFile("sub/.git/HEAD", "ref: refs/heads/main\n");
    try mock.putFile("sub/ignored.tmp", "temp");
    try mock.putFile("sub/keep.rs", "pub fn ok() {}\n");
    try mock.putFile("sub/AGENTS.md", "sub doc");
    try mock.putFile("AGENTS.md", "root doc");
    try mock.putFile("keep.log", "keep");
    try mock.putFile("drop.log", "drop");

    var batch = BatchMockFs.init(scratch, &mock);
    const scan = switch (try fs_tools.discoverWorkspaceInit(scratch, &batch)) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };

    try expectStringSlicesEqual(&.{
        ".git/",
        "drop.log",
        "sub/.git/",
        "sub/ignored.tmp",
        "target/",
    }, scan.ignored);
    try expectStringSlicesEqual(&.{ "AGENTS.md", "sub/AGENTS.md" }, scan.agent_docs);

    // Layer 0 scans ".", Layer 1 scans only unpruned "sub" (never "target" or ".git").
    try std.testing.expectEqual(@as(usize, 2), batch.recorded_waves.items.len);
    try expectStringSlicesEqual(&.{"."}, batch.recorded_waves.items[0]);
    try expectStringSlicesEqual(&.{"sub"}, batch.recorded_waves.items[1]);
}

test "layered runGlob narrows literal prefixes before wildcards" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var mock = MockFs.init(scratch);
    try mock.putFile("apps/skip.rs", "fn skip() {}");
    try mock.putFile("crates/session/lib.rs", "pub fn ok() {}");
    try mock.putFile("crates/other/no.rs", "fn no() {}");
    try mock.putFile("target/build.rs", "fn target() {}");

    var batch = BatchMockFs.init(scratch, &mock);
    const out = switch (try fs_tools.runGlob(scratch, &batch, .{
        .root = ".",
        .pattern = "crates/session/**/*.rs",
        .include_hidden = false,
        .include_directories = false,
        .max_results = 32,
    }, &.{"target/"}, "/")) {
        .ok => |v| v,
        .err => return error.TestUnexpectedResult,
    };

    try std.testing.expectEqual(@as(usize, 1), out.entries.len);
    try std.testing.expectEqualStrings("crates/session/lib.rs", out.entries[0].path);
    try std.testing.expectEqual(@as(usize, 3), batch.recorded_waves.items.len);
    try expectStringSlicesEqual(&.{"."}, batch.recorded_waves.items[0]);
    try expectStringSlicesEqual(&.{"crates"}, batch.recorded_waves.items[1]);
    try expectStringSlicesEqual(&.{"crates/session"}, batch.recorded_waves.items[2]);
}

test "glob keeps its traversal budget across waves and reports match overflow separately" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var mock = MockFs.init(scratch);
    // The root directory contains one entry. The next wave exactly fills the budget.
    for (0..16_383) |i| try mock.putFile(try std.fmt.allocPrint(scratch, "wide/{d}.txt", .{i}), "");
    var batch = BatchMockFs.init(scratch, &mock);
    var request = types.GlobRequest{
        .root = ".",
        .pattern = "wide/*.txt",
        .include_hidden = false,
        .include_directories = false,
        .max_results = 1,
    };
    const exact = (try fs_tools.runGlob(scratch, &batch, request, &.{}, "/")).ok;
    try std.testing.expectEqual(1, exact.entries.len);
    try std.testing.expect(exact.truncated);
    try std.testing.expect(exact.scan_incomplete == null);

    try mock.putFile("wide/extra.txt", "");
    const both = (try fs_tools.runGlob(scratch, &batch, request, &.{}, "/")).ok;
    try std.testing.expect(both.truncated);
    try std.testing.expect(both.scan_incomplete.?.reason == .entries);
    try std.testing.expectEqual(16_384, both.scan_incomplete.?.limit);
    try std.testing.expectEqual(16_385, both.scan_incomplete.?.observed);

    request.pattern = "wide/*.missing";
    const partial = (try fs_tools.runGlob(scratch, &mock, request, &.{}, "/")).ok;
    try std.testing.expectEqual(0, partial.entries.len);
    try std.testing.expect(!partial.truncated);
    try std.testing.expect(partial.scan_incomplete.?.reason == .entries);
}
