//! Pure-guest filesystem tools built over synchronous `microcrab:host/fs@0.2.0`:
//! bounded text reads + SHA-256/`fv_` short hashes, `.gitignore`/`.ignore` discovery,
//! globbing, regex/literal grep, and CAS write/delete/move helpers.
const std = @import("std");
const coding_abi = @import("coding_abi");
const types = coding_abi.types;
const fs_lister = coding_abi.fs_lister;
const Allocator = std.mem.Allocator;

pub const max_file_bytes: usize = 1_048_576;
pub const max_hash_file_bytes: usize = 16 * 1024 * 1024;
pub const max_file_lines: usize = 10_000;
pub const max_ignored_paths: usize = 4096;
const read_chunk_bytes: u32 = 262_144;

pub const ReadResult = struct {
    content: []const u8,
    raw_content: []const u8,
    start_line: u64,
    next_line: ?u64,
    truncated: bool,
    version: []const u8,
    file_hash: []const u8,
    total_bytes: usize,
};

pub fn hostError(err: types.HostError) types.OperationError {
    return .{
        .code = switch (err.category) {
            .permission => .denied,
            .conflict => .conflict,
            .unsupported => .unsupported,
            .timeout => .timeout,
            .cancelled => .cancelled,
            .not_found, .io => .io,
        },
        .message = err.message,
    };
}

pub fn formatShortHash(scratch: Allocator, full_hex: []const u8) Allocator.Error![]const u8 {
    if (full_hex.len < 16) return scratch.dupe(u8, full_hex);
    return std.fmt.allocPrint(scratch, "fv_{s}", .{full_hex[0..16]});
}

pub fn validExpectedHash(value: []const u8) bool {
    if (value.len == 64) {
        for (value) |ch| if (!std.ascii.isHex(ch)) return false;
        return true;
    }
    if (!std.mem.startsWith(u8, value, "fv_")) return false;
    const hex = value["fv_".len..];
    if (hex.len != 16 and hex.len != 20 and hex.len != 24) return false;
    for (hex) |ch| if (!std.ascii.isHex(ch)) return false;
    return true;
}

pub fn matchesExpectedHash(actual_full_hex: []const u8, expected: []const u8) bool {
    if (std.mem.startsWith(u8, expected, "fv_")) {
        const prefix = expected["fv_".len..];
        if (prefix.len == 0 or prefix.len > actual_full_hex.len) return false;
        return std.ascii.eqlIgnoreCase(actual_full_hex[0..prefix.len], prefix);
    }
    return std.ascii.eqlIgnoreCase(actual_full_hex, expected);
}

pub fn countLines(bytes: []const u8) usize {
    if (bytes.len == 0) return 0;
    return std.mem.count(u8, bytes, "\n") + @intFromBool(bytes[bytes.len - 1] != '\n');
}

pub fn sha256Hex(scratch: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return scratch.dupe(u8, &hex);
}

pub fn readRawFile(
    scratch: Allocator,
    fs: anytype,
    path: []const u8,
    max_bytes: usize,
) Allocator.Error!types.Result(struct { bytes: []const u8, version: []const u8, file_hash: []const u8 }, types.OperationError) {
    const meta = switch (fs.stat(scratch, path)) {
        .ok => |m| m,
        .err => |err| return .{ .err = hostError(err) },
    };
    if (meta.kind != .file) {
        return .{ .err = .{ .code = .conflict, .message = "target path is not an ordinary file" } };
    }
    if (meta.size > max_bytes) {
        return .{ .err = .{ .code = .limit, .message = "file exceeds bounded read byte limit" } };
    }
    const handle = switch (fs.open(scratch, path, .{ .read = true })) {
        .ok => |h| h,
        .err => |err| return .{ .err = hostError(err) },
    };
    defer _ = fs.close(scratch, handle);

    var buf = std.ArrayList(u8).init(scratch);
    try buf.ensureTotalCapacity(@intCast(@min(meta.size, max_bytes)));
    var offset: u64 = 0;
    while (true) {
        const chunk = switch (fs.read(scratch, handle, offset, read_chunk_bytes)) {
            .ok => |c| c,
            .err => |err| return .{ .err = hostError(err) },
        };
        if (chunk.len == 0) break;
        if (buf.items.len + chunk.len > max_bytes) {
            return .{ .err = .{ .code = .limit, .message = "file exceeds bounded read byte limit" } };
        }
        try buf.appendSlice(chunk);
        offset += chunk.len;
        if (offset >= meta.size and meta.size > 0) break;
    }
    const bytes = try buf.toOwnedSlice();
    const version = try sha256Hex(scratch, bytes);
    const short = try formatShortHash(scratch, version);
    return .{ .ok = .{ .bytes = bytes, .version = version, .file_hash = short } };
}

pub fn readFilePaged(
    scratch: Allocator,
    fs: anytype,
    path: []const u8,
    offset_line: u64,
    max_lines: u64,
    max_bytes: u64,
) Allocator.Error!types.Result(ReadResult, types.OperationError) {
    const raw = switch (try readRawFile(scratch, fs, path, max_hash_file_bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    if (std.mem.indexOfScalar(u8, raw.bytes, 0) != null or !std.unicode.utf8ValidateSlice(raw.bytes)) {
        return .{ .err = .{ .code = .invalid_request, .message = "file contains NUL or is not valid UTF-8" } };
    }
    const bytes = raw.bytes;
    var cursor: usize = 0;
    var line_no: u64 = 1;
    while (line_no < offset_line and cursor < bytes.len) : (line_no += 1) {
        if (std.mem.indexOfScalarPos(u8, bytes, cursor, '\n')) |lf| {
            cursor = lf + 1;
        } else {
            cursor = bytes.len;
        }
    }
    const slice_start = cursor;
    var taken_lines: u64 = 0;
    const cap_bytes: usize = @intCast(@min(max_bytes, bytes.len - slice_start));
    while (cursor < bytes.len and taken_lines < max_lines) {
        const line_end = if (std.mem.indexOfScalarPos(u8, bytes, cursor, '\n')) |lf| lf + 1 else bytes.len;
        const proposed_len = line_end - slice_start;
        if (proposed_len > cap_bytes) {
            if (taken_lines == 0) {
                // Single long line exceeding max_bytes: slice cleanly along UTF-8 boundary.
                var end = slice_start + cap_bytes;
                while (end > slice_start and (bytes[end] & 0xC0) == 0x80) : (end -= 1) {}
                cursor = end;
            }
            break;
        }
        cursor = line_end;
        taken_lines += 1;
    }
    const has_more = cursor < bytes.len;
    const next_line: ?u64 = if (has_more) offset_line + taken_lines else null;
    return .{ .ok = .{
        .content = bytes[slice_start..cursor],
        .raw_content = bytes,
        .start_line = offset_line,
        .next_line = next_line,
        .truncated = has_more,
        .version = raw.version,
        .file_hash = raw.file_hash,
        .total_bytes = bytes.len,
    } };
}

pub fn readFileCompleteText(
    scratch: Allocator,
    fs: anytype,
    path: []const u8,
) Allocator.Error!types.Result(ReadResult, types.OperationError) {
    const paged = switch (try readFilePaged(scratch, fs, path, 1, max_file_lines, max_file_bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    if (paged.truncated or paged.next_line != null or paged.total_bytes > max_file_bytes or countLines(paged.raw_content) > max_file_lines) {
        return .{ .err = .{ .code = .invalid_request, .message = "file exceeds bounded edit limit (1 MiB / 10000 lines)" } };
    }
    return .{ .ok = paged };
}

pub fn statVersion(
    scratch: Allocator,
    fs: anytype,
    path: []const u8,
) Allocator.Error!types.Result(?struct { version: []const u8, bytes: u64 }, types.OperationError) {
    const meta = switch (fs.stat(scratch, path)) {
        .ok => |m| m,
        .err => |err| {
            if (err.category == .not_found) return .{ .ok = null };
            return .{ .err = hostError(err) };
        },
    };
    if (meta.kind != .file) {
        return .{ .err = .{ .code = .conflict, .message = "target path is not an ordinary file" } };
    }
    const raw = switch (try readRawFile(scratch, fs, path, max_hash_file_bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{ .version = raw.version, .bytes = raw.bytes.len } };
}

pub fn casWrite(
    scratch: Allocator,
    fs: anytype,
    request: types.WriteRequest,
) Allocator.Error!types.Result(types.WriteOutput, types.OperationError) {
    const current = switch (try statVersion(scratch, fs, request.path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    switch (request.precondition) {
        .missing => if (current != null) {
            return .{ .err = .{ .code = .conflict, .message = "target already exists" } };
        },
        .version => |expected| {
            const cur = current orelse return .{ .err = .{ .code = .conflict, .message = "target does not exist" } };
            if (!matchesExpectedHash(cur.version, expected)) {
                return .{ .err = .{ .code = .conflict, .message = "file content changed since expected version" } };
            }
        },
    }
    switch (fs.atomicWrite(scratch, request.path, request.content)) {
        .ok => {},
        .err => |err| return .{ .err = hostError(err) },
    }
    const version = try sha256Hex(scratch, request.content);
    return .{ .ok = .{ .version = version, .bytes = request.content.len } };
}

pub fn casDelete(
    scratch: Allocator,
    fs: anytype,
    path: []const u8,
    expected_version: []const u8,
) Allocator.Error!types.Result(types.MutationOutput, types.OperationError) {
    const current = switch (try statVersion(scratch, fs, path)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const cur = current orelse return .{ .err = .{ .code = .conflict, .message = "delete target does not exist" } };
    if (!matchesExpectedHash(cur.version, expected_version)) {
        return .{ .err = .{ .code = .conflict, .message = "delete target version mismatch" } };
    }
    switch (fs.remove(scratch, path, false)) {
        .ok => {},
        .err => |err| return .{ .err = hostError(err) },
    }
    return .{ .ok = .{
        .version = null,
        .bytes = 0,
        .source_removed = true,
        .destination_written = false,
        .diagnostic = null,
    } };
}

pub fn casMove(
    scratch: Allocator,
    fs: anytype,
    move: types.MoveRequest,
) Allocator.Error!types.Result(types.MutationOutput, types.OperationError) {
    const src = switch (try readRawFile(scratch, fs, move.path, max_file_bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    if (!matchesExpectedHash(src.version, move.expected_version)) {
        return .{ .err = .{ .code = .conflict, .message = "move source version mismatch" } };
    }
    const dst = switch (try statVersion(scratch, fs, move.destination)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    if (dst != null) {
        return .{ .err = .{ .code = .conflict, .message = "move destination already exists" } };
    }
    const version = try sha256Hex(scratch, move.content);
    if (std.mem.eql(u8, src.bytes, move.content)) {
        switch (fs.rename(scratch, move.path, move.destination)) {
            .ok => return .{ .ok = .{
                .version = version,
                .bytes = move.content.len,
                .source_removed = true,
                .destination_written = true,
                .diagnostic = null,
            } },
            .err => |err| return .{ .err = hostError(err) },
        }
    }
    switch (fs.atomicWrite(scratch, move.destination, move.content)) {
        .ok => {},
        .err => |err| return .{ .err = hostError(err) },
    }
    switch (fs.remove(scratch, move.path, false)) {
        .ok => return .{ .ok = .{
            .version = version,
            .bytes = move.content.len,
            .source_removed = true,
            .destination_written = true,
            .diagnostic = null,
        } },
        .err => |err| return .{ .ok = .{
            .version = version,
            .bytes = move.content.len,
            .source_removed = false,
            .destination_written = true,
            .diagnostic = err.message,
        } },
    }
}

// --- Path & Ignore Discovery & Globbing ---

pub fn normalizeSlashPath(scratch: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const replaced = try scratch.dupe(u8, raw);
    for (replaced) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    var view = replaced;
    while (std.mem.startsWith(u8, view, "./")) {
        view = view[2..];
    }
    while (view.len > 1 and view[view.len - 1] == '/') {
        view = view[0 .. view.len - 1];
    }
    if (view.len == 0) return ".";
    return view;
}

pub fn formatSeparatorPath(scratch: Allocator, slash_path: []const u8, sep: []const u8) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, sep, "\\")) return slash_path;
    const copy = try scratch.dupe(u8, slash_path);
    for (copy) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    return copy;
}

fn dirName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..slash];
}

fn baseName(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

const IgnoreRule = struct {
    dir_prefix: []const u8,
    pattern: []const u8,
    negate: bool,
    dir_only: bool,
    anchored: bool,
};

fn parseIgnoreFile(scratch: Allocator, dir_prefix: []const u8, bytes: []const u8, out: *std.ArrayList(IgnoreRule)) Allocator.Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const lf = std.mem.indexOfScalar(u8, rest, '\n');
        var line = if (lf) |i| rest[0..i] else rest;
        rest = if (lf) |i| rest[i + 1 ..] else &.{};
        if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
        // Trim unescaped trailing spaces.
        while (line.len > 0 and line[line.len - 1] == ' ') {
            if (line.len >= 2 and line[line.len - 2] == '\\') break;
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0 or line[0] == '#') continue;
        var negate = false;
        if (line[0] == '!') {
            negate = true;
            line = line[1..];
        } else if (std.mem.startsWith(u8, line, "\\#") or std.mem.startsWith(u8, line, "\\!")) {
            line = line[1..];
        }
        if (line.len == 0) continue;
        var dir_only = false;
        if (line[line.len - 1] == '/') {
            dir_only = true;
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0) continue;
        const had_leading_slash = line[0] == '/';
        if (had_leading_slash) line = line[1..];
        const anchored = had_leading_slash or (std.mem.indexOfScalar(u8, line, '/') != null);
        if (line.len == 0) continue;
        try out.append(.{
            .dir_prefix = dir_prefix,
            .pattern = try scratch.dupe(u8, line),
            .negate = negate,
            .dir_only = dir_only,
            .anchored = anchored,
        });
    }
}

fn ruleMatchesEntry(rule: IgnoreRule, path: []const u8, is_dir: bool) bool {
    if (rule.dir_only and !is_dir) return false;
    const rel = if (rule.dir_prefix.len == 0)
        path
    else if (std.mem.startsWith(u8, path, rule.dir_prefix) and
        path.len > rule.dir_prefix.len and
        path[rule.dir_prefix.len] == '/')
        path[rule.dir_prefix.len + 1 ..]
    else
        return false;
    if (rule.anchored) {
        return matchGlobRaw(rule.pattern, rel);
    }
    return matchGlobRaw(rule.pattern, baseName(rel));
}

pub const WorkspaceInitScan = struct {
    ignored: []const []const u8,
    agent_docs: []const []const u8,
};

const WaveItem = struct {
    root_index: u32,
    name: []const u8,
    kind: types.FileKind,
};

const WaveResult = struct {
    items: []const WaveItem,
    truncated: bool,
};

fn fsHasListBatch(comptime FsType: type) bool {
    return switch (@typeInfo(FsType)) {
        .Pointer => |ptr| @hasDecl(ptr.child, "listBatch"),
        else => @hasDecl(FsType, "listBatch"),
    };
}

fn listWaveDepthOne(
    scratch: Allocator,
    fs: anytype,
    roots: []const []const u8,
    include_hidden: bool,
    max_entries: u32,
    max_bytes: u32,
) Allocator.Error!types.Result(WaveResult, types.OperationError) {
    if (roots.len == 0) return .{ .ok = .{ .items = &.{}, .truncated = false } };

    const FsArgType = @TypeOf(fs);
    const has_batch = comptime (if (FsArgType == type) @hasDecl(fs, "listBatch") else fsHasListBatch(FsArgType));
    if (comptime has_batch) {
        const res = switch (fs.listBatch(scratch, .{
            .paths = roots,
            .recursive = false,
            .include_hidden = include_hidden,
            .depth = 1,
            .batch_size = 128,
            .max_entries = max_entries,
            .max_bytes = max_bytes,
        })) {
            .ok => |v| v,
            .err => |err| return .{ .err = hostError(err) },
        };
        var items = std.ArrayList(WaveItem).init(scratch);
        try items.ensureTotalCapacityPrecise(res.entries.len);
        for (res.entries) |entry| {
            if (entry.root_index >= roots.len) continue;
            const norm = try normalizeSlashPath(scratch, entry.name);
            if (norm.len == 0 or std.mem.eql(u8, norm, ".")) continue;
            if (!include_hidden and baseName(norm)[0] == '.') continue;
            try items.append(.{
                .root_index = entry.root_index,
                .name = norm,
                .kind = entry.kind,
            });
        }
        return .{ .ok = .{
            .items = try items.toOwnedSlice(),
            .truncated = res.truncated,
        } };
    }

    var items = std.ArrayList(WaveItem).init(scratch);
    var used_bytes: usize = 0;
    const entry_cap: usize = if (max_entries == 0) 32_768 else max_entries;
    const byte_cap: usize = if (max_bytes == 0) 4 * 1024 * 1024 else max_bytes;
    var truncated = false;
    for (roots, 0..) |root, root_idx| {
        const listed = switch (fs.list(scratch, root, .{ .recursive = false, .include_hidden = include_hidden })) {
            .ok => |v| v,
            .err => |err| return .{ .err = hostError(err) },
        };
        for (listed) |entry| {
            const norm = try normalizeSlashPath(scratch, entry.name);
            if (norm.len == 0 or std.mem.eql(u8, norm, ".")) continue;
            // Synchronous fallback hosts (such as MockFs) may ignore recursive=false;
            // keep only direct children for the current layer.
            if (std.mem.indexOfScalar(u8, norm, '/') != null) continue;
            if (!include_hidden and baseName(norm)[0] == '.') continue;
            const entry_bytes = norm.len + 16;
            if (items.items.len >= entry_cap or (items.items.len > 0 and used_bytes + entry_bytes > byte_cap)) {
                truncated = true;
                break;
            }
            used_bytes += entry_bytes;
            try items.append(.{
                .root_index = @intCast(root_idx),
                .name = norm,
                .kind = entry.kind,
            });
        }
        if (truncated) break;
    }
    return .{ .ok = .{
        .items = try items.toOwnedSlice(),
        .truncated = truncated,
    } };
}

fn extractLiteralPrefixSegments(scratch: Allocator, pattern: []const u8) Allocator.Error![]const []const u8 {
    var segments = std.ArrayList([]const u8).init(scratch);
    var rest = pattern;
    while (rest.len > 0) {
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const seg = if (slash) |idx| rest[0..idx] else rest;
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) {
            rest = if (slash) |idx| rest[idx + 1 ..] else &.{};
            continue;
        }
        if (std.mem.indexOfAny(u8, seg, "*?[{") != null) break;
        try segments.append(seg);
        if (slash == null) break;
        rest = rest[slash.? + 1 ..];
    }
    return try segments.toOwnedSlice();
}

const WaveEntry = struct {
    ws_path: []const u8,
    dir_prefix: []const u8,
    base: []const u8,
    kind: types.FileKind,
};

fn buildSortedWaveEntries(
    scratch: Allocator,
    frontier: []const []const u8,
    items: []const WaveItem,
) Allocator.Error![]const WaveEntry {
    var wave_entries = std.ArrayList(WaveEntry).init(scratch);
    try wave_entries.ensureTotalCapacityPrecise(items.len);
    for (items) |item| {
        const parent = frontier[item.root_index];
        const dir_prefix = if (std.mem.eql(u8, parent, ".")) "" else parent;
        const ws_path = try joinRootRel(scratch, parent, item.name);
        try wave_entries.append(.{
            .ws_path = ws_path,
            .dir_prefix = dir_prefix,
            .base = baseName(ws_path),
            .kind = item.kind,
        });
    }
    std.mem.sort(WaveEntry, wave_entries.items, {}, struct {
        fn less(_: void, lhs: WaveEntry, rhs: WaveEntry) bool {
            return std.mem.order(u8, lhs.ws_path, rhs.ws_path) == .lt;
        }
    }.less);
    return try wave_entries.toOwnedSlice();
}

fn loadWaveIgnoreRules(
    scratch: Allocator,
    fs: anytype,
    root_norm: []const u8,
    entries: []const WaveEntry,
    rules: *std.ArrayList(IgnoreRule),
) Allocator.Error!void {
    const IgnoreSource = struct { dir_prefix: []const u8, path: []const u8, order: u8 };
    var ignore_files = std.ArrayList(IgnoreSource).init(scratch);
    for (entries) |entry| {
        if (entry.kind != .file) continue;
        const order: u8 = if (std.mem.eql(u8, entry.base, ".gitignore"))
            0
        else if (std.mem.eql(u8, entry.base, ".ignore"))
            1
        else
            continue;
        try ignore_files.append(.{
            .dir_prefix = entry.dir_prefix,
            .path = try joinRootRel(scratch, root_norm, entry.ws_path),
            .order = order,
        });
    }
    std.mem.sort(IgnoreSource, ignore_files.items, {}, struct {
        fn less(_: void, lhs: IgnoreSource, rhs: IgnoreSource) bool {
            const c = std.mem.order(u8, lhs.dir_prefix, rhs.dir_prefix);
            if (c != .eq) return c == .lt;
            return lhs.order < rhs.order;
        }
    }.less);
    for (ignore_files.items) |src| {
        const raw = switch (try readRawFile(scratch, fs, src.path, 256 * 1024)) {
            .ok => |r| r.bytes,
            .err => continue,
        };
        try parseIgnoreFile(scratch, src.dir_prefix, raw, rules);
    }
}

fn matchesIgnoreRules(rules: []const IgnoreRule, path: []const u8, is_dir: bool) bool {
    var matched = false;
    for (rules) |rule| {
        if (ruleMatchesEntry(rule, path, is_dir)) {
            matched = !rule.negate;
        }
    }
    return matched;
}

pub fn discoverWorkspaceInit(
    scratch: Allocator,
    fs: anytype,
) Allocator.Error!types.Result(WorkspaceInitScan, types.OperationError) {
    const wave_max_entries: u32 = 32_768;
    const wave_max_bytes: u32 = 4 * 1024 * 1024;

    var frontier = std.ArrayList([]const u8).init(scratch);
    try frontier.append(".");

    var rules = std.ArrayList(IgnoreRule).init(scratch);
    var ignored = std.ArrayList([]const u8).init(scratch);
    var agent_docs = std.ArrayList([]const u8).init(scratch);

    while (frontier.items.len > 0) {
        const wave = switch (try listWaveDepthOne(scratch, fs, frontier.items, true, wave_max_entries, wave_max_bytes)) {
            .ok => |v| v,
            .err => |err| return .{ .err = err },
        };
        if (wave.truncated) {
            return .{ .err = .{ .code = .limit, .message = "workspace directory scan exceeded init budget" } };
        }

        const wave_entries = try buildSortedWaveEntries(scratch, frontier.items, wave.items);
        try loadWaveIgnoreRules(scratch, fs, ".", wave_entries, &rules);

        var next_frontier = std.ArrayList([]const u8).init(scratch);
        for (wave_entries) |entry| {
            const is_dir = entry.kind == .directory;
            const matched = (is_dir and std.mem.eql(u8, entry.base, ".git")) or
                matchesIgnoreRules(rules.items, entry.ws_path, is_dir);

            if (matched) {
                if (is_dir) {
                    const with_slash = try std.fmt.allocPrint(scratch, "{s}/", .{entry.ws_path});
                    try ignored.append(with_slash);
                } else {
                    try ignored.append(entry.ws_path);
                }
                if (ignored.items.len > max_ignored_paths) {
                    return .{ .err = .{ .code = .limit, .message = "ignored path set exceeds 4096 entries" } };
                }
                continue;
            }

            if (is_dir) {
                try next_frontier.append(entry.ws_path);
            } else if (entry.kind == .file and std.mem.eql(u8, entry.base, "AGENTS.md") and agent_docs.items.len < 256) {
                try agent_docs.append(entry.ws_path);
            }
        }
        frontier = next_frontier;
    }

    const sortStr = struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less;
    std.mem.sort([]const u8, ignored.items, {}, sortStr);
    std.mem.sort([]const u8, agent_docs.items, {}, sortStr);

    return .{ .ok = .{
        .ignored = try ignored.toOwnedSlice(),
        .agent_docs = try agent_docs.toOwnedSlice(),
    } };
}

pub fn discoverIgnoredPaths(
    scratch: Allocator,
    fs: anytype,
) Allocator.Error!types.Result([]const []const u8, types.OperationError) {
    return switch (try discoverWorkspaceInit(scratch, fs)) {
        .ok => |scan| .{ .ok = scan.ignored },
        .err => |err| .{ .err = err },
    };
}

pub fn discoverAgentDocs(
    scratch: Allocator,
    fs: anytype,
    ignored_paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    const out = switch (try runGlob(scratch, fs, .{
        .root = ".",
        .pattern = "**/AGENTS.md",
        .include_hidden = false,
        .include_directories = false,
        .max_results = 256,
    }, ignored_paths, "/")) {
        .ok => |v| v,
        .err => return &.{},
    };
    var docs = std.ArrayList([]const u8).init(scratch);
    for (out.entries) |entry| {
        if (entry.kind == .file) try docs.append(entry.path);
    }
    std.mem.sort([]const u8, docs.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less);
    return try docs.toOwnedSlice();
}

pub fn isPathIgnored(ws_path: []const u8, is_dir: bool, ignored_list: []const []const u8) bool {
    for (ignored_list) |rule| {
        if (rule.len == 0) continue;
        if (rule[rule.len - 1] == '/') {
            const dir_no_slash = rule[0 .. rule.len - 1];
            if ((is_dir and std.mem.eql(u8, ws_path, dir_no_slash)) or
                std.mem.startsWith(u8, ws_path, rule))
            {
                return true;
            }
        } else if (std.mem.eql(u8, ws_path, rule)) {
            return true;
        }
    }
    return false;
}

pub fn runGlob(
    scratch: Allocator,
    fs: anytype,
    request: types.GlobRequest,
    ignored_list: []const []const u8,
    path_separator: []const u8,
) Allocator.Error!types.Result(types.GlobOutput, types.OperationError) {
    const root_norm = try normalizeSlashPath(scratch, request.root);
    var norm_ignored = try scratch.alloc([]const u8, ignored_list.len);
    for (ignored_list, 0..) |raw, i| {
        if (raw.len > 0 and raw[raw.len - 1] == '/') {
            const stripped = try normalizeSlashPath(scratch, raw[0 .. raw.len - 1]);
            norm_ignored[i] = try std.fmt.allocPrint(scratch, "{s}/", .{stripped});
        } else {
            norm_ignored[i] = try normalizeSlashPath(scratch, raw);
        }
    }

    const literal_prefix = try extractLiteralPrefixSegments(scratch, request.pattern);
    var frontier = std.ArrayList([]const u8).init(scratch);
    try frontier.append(".");

    var matched = std.ArrayList(types.GlobEntry).init(scratch);
    const entry_limit = 16_384;
    const wave_bytes = 4 * 1024 * 1024;
    var remaining: usize = entry_limit;
    var incomplete: ?types.GlobScanIncomplete = null;
    var wave_depth: usize = 0;

    while (frontier.items.len > 0) : (wave_depth += 1) {
        var query_roots = try scratch.alloc([]const u8, frontier.items.len);
        for (frontier.items, 0..) |rel_dir, i| {
            query_roots[i] = try joinRootRel(scratch, root_norm, rel_dir);
        }

        const wave = switch (try listWaveDepthOne(
            scratch,
            fs,
            query_roots,
            request.include_hidden,
            // One lookahead distinguishes an exact fit from unexamined entries,
            // even if a previous wave exhausted the shared traversal budget.
            @intCast(remaining + 1),
            wave_bytes,
        )) {
            .ok => |v| v,
            .err => |err| return .{ .err = err },
        };
        if (wave.items.len > remaining) {
            incomplete = .{ .reason = .entries, .limit = entry_limit, .observed = entry_limit + 1 };
        } else if (wave.truncated) {
            // A short batch can also reach the independent listing byte cap.
            incomplete = .{ .reason = .bytes, .limit = wave_bytes, .observed = wave_bytes + 1 };
        }

        var next_frontier = std.ArrayList([]const u8).init(scratch);
        for (wave.items[0..@min(remaining, wave.items.len)]) |entry| {
            const rel_dir = frontier.items[entry.root_index];
            const rel = try joinRootRel(scratch, rel_dir, entry.name);
            const ws_path = try joinRootRel(scratch, root_norm, rel);
            const is_dir = entry.kind == .directory;
            const entry_base = baseName(rel);

            if (!request.include_hidden and entry_base[0] == '.') continue;
            if (is_dir and std.mem.eql(u8, entry_base, ".git")) continue;
            if (isPathIgnored(ws_path, is_dir, norm_ignored)) continue;

            if (is_dir) {
                if (wave_depth < literal_prefix.len) {
                    if (std.mem.eql(u8, entry_base, literal_prefix[wave_depth])) {
                        try next_frontier.append(rel);
                    }
                } else {
                    try next_frontier.append(rel);
                }
            }

            if (!request.include_directories and entry.kind != .file) continue;
            if (!try matchGlobPattern(scratch, request.pattern, rel)) continue;
            const out_kind: @TypeOf(@as(types.GlobEntry, undefined).kind) = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                .symlink => .symlink,
                .other => continue,
            };
            try matched.append(.{
                .path = try formatSeparatorPath(scratch, rel, path_separator),
                .kind = out_kind,
            });
        }
        if (incomplete != null) break;
        remaining -= wave.items.len;
        frontier = next_frontier;
    }

    std.mem.sort(types.GlobEntry, matched.items, {}, struct {
        fn less(_: void, lhs: types.GlobEntry, rhs: types.GlobEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);

    const limit: usize = @intCast(request.max_results);
    return .{ .ok = .{
        .entries = matched.items[0..@min(matched.items.len, limit)],
        .truncated = matched.items.len > limit,
        .scan_incomplete = incomplete,
    } };
}

pub fn matchGlobPattern(scratch: Allocator, pattern: []const u8, path: []const u8) Allocator.Error!bool {
    if (std.mem.indexOfScalar(u8, pattern, '{')) |open| {
        // Find matching '}' at same brace depth.
        var depth: usize = 0;
        var close_opt: ?usize = null;
        var i: usize = open;
        while (i < pattern.len) : (i += 1) {
            if (pattern[i] == '{') depth += 1 else if (pattern[i] == '}') {
                depth -= 1;
                if (depth == 0) {
                    close_opt = i;
                    break;
                }
            }
        }
        if (close_opt) |close| {
            const prefix = pattern[0..open];
            const inner = pattern[open + 1 .. close];
            const suffix = pattern[close + 1 ..];
            var start: usize = 0;
            var nested: usize = 0;
            for (inner, 0..) |ch, idx| {
                if (ch == '{') nested += 1 else if (ch == '}' and nested > 0) nested -= 1 else if (ch == ',' and nested == 0) {
                    const candidate = try std.mem.concat(scratch, u8, &.{ prefix, inner[start..idx], suffix });
                    if (try matchGlobPattern(scratch, candidate, path)) return true;
                    start = idx + 1;
                }
            }
            const last = try std.mem.concat(scratch, u8, &.{ prefix, inner[start..], suffix });
            return matchGlobPattern(scratch, last, path);
        }
    }
    return matchGlobRaw(pattern, path);
}

fn matchGlobRaw(pattern: []const u8, path: []const u8) bool {
    return matchGlobRec(pattern, path, 0);
}

fn matchGlobRec(pat: []const u8, path: []const u8, depth: usize) bool {
    if (depth > 64) return false;
    var pi: usize = 0;
    var si: usize = 0;
    while (pi < pat.len) {
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            while (pi < pat.len and pat[pi] == '*') pi += 1;
            if (pi < pat.len and pat[pi] == '/') {
                // `**/` matches 0 or more full directory segments.
                if (matchGlobRec(pat[pi + 1 ..], path[si..], depth + 1)) return true;
                var scan = si;
                while (scan < path.len) {
                    if (path[scan] == '/') {
                        if (matchGlobRec(pat[pi + 1 ..], path[scan + 1 ..], depth + 1)) return true;
                    }
                    scan += 1;
                }
                return false;
            }
            // Trailing `**`: matches any remainder including `/`.
            if (pi == pat.len) return true;
            var scan = si;
            while (scan <= path.len) : (scan += 1) {
                if (matchGlobRec(pat[pi..], path[scan..], depth + 1)) return true;
            }
            return false;
        }
        if (pat[pi] == '*') {
            while (pi < pat.len and pat[pi] == '*') pi += 1;
            var scan = si;
            while (true) {
                if (matchGlobRec(pat[pi..], path[scan..], depth + 1)) return true;
                if (scan == path.len or path[scan] == '/') break;
                scan += 1;
            }
            return false;
        }
        if (si == path.len) return false;
        if (pat[pi] == '?') {
            if (path[si] == '/') return false;
            pi += 1;
            si += 1;
        } else if (pat[pi] == '[') {
            if (path[si] == '/') return false;
            const end_bracket = std.mem.indexOfScalarPos(u8, pat, pi + 1, ']') orelse {
                if (pat[pi] != path[si]) return false;
                pi += 1;
                si += 1;
                continue;
            };
            const body = pat[pi + 1 .. end_bracket];
            const negate = body.len > 0 and (body[0] == '!' or body[0] == '^');
            const spec = if (negate) body[1..] else body;
            var matched = false;
            var k: usize = 0;
            while (k < spec.len) {
                if (k + 2 < spec.len and spec[k + 1] == '-') {
                    if (path[si] >= spec[k] and path[si] <= spec[k + 2]) matched = true;
                    k += 3;
                } else {
                    if (path[si] == spec[k]) matched = true;
                    k += 1;
                }
            }
            if (matched == negate) return false;
            pi = end_bracket + 1;
            si += 1;
        } else {
            if (pat[pi] != path[si]) return false;
            pi += 1;
            si += 1;
        }
    }
    return si == path.len;
}

// --- Grep + Bounded Thompson NFA Regex Engine ---

pub fn runGrep(
    scratch: Allocator,
    fs: anytype,
    request: types.GrepRequest,
    path_separator: []const u8,
) Allocator.Error!types.Result(types.GrepOutput, types.OperationError) {
    const compiled = if (!request.literal) blk: {
        break :blk RegexNfa.compile(scratch, request.pattern, request.case_sensitive) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .err = .{ .code = .invalid_request, .message = "invalid regular expression in grep pattern" } },
        };
    } else null;

    const root_norm = try normalizeSlashPath(scratch, request.root);
    const literal_prefix: []const []const u8 = if (request.include_glob) |glob_pat|
        try extractLiteralPrefixSegments(scratch, glob_pat)
    else
        &.{};
    var frontier = std.ArrayList([]const u8).init(scratch);
    try frontier.append(".");

    var rules = std.ArrayList(IgnoreRule).init(scratch);
    var files = std.ArrayList([]const u8).init(scratch);
    var wave_depth: usize = 0;
    while (frontier.items.len > 0) : (wave_depth += 1) {
        var query_roots = try scratch.alloc([]const u8, frontier.items.len);
        for (frontier.items, 0..) |rel_dir, i| {
            query_roots[i] = try joinRootRel(scratch, root_norm, rel_dir);
        }
        // Include hidden entries when listing waves so `.gitignore`/`.ignore` can
        // prune ignored directories immediately; hidden paths stay excluded below.
        const wave = switch (try listWaveDepthOne(
            scratch,
            fs,
            query_roots,
            true,
            32_768,
            4 * 1024 * 1024,
        )) {
            .ok => |v| v,
            .err => |err| return .{ .err = err },
        };
        const wave_entries = try buildSortedWaveEntries(scratch, frontier.items, wave.items);
        try loadWaveIgnoreRules(scratch, fs, root_norm, wave_entries, &rules);

        var next_frontier = std.ArrayList([]const u8).init(scratch);
        for (wave_entries) |entry| {
            if (entry.base[0] == '.') continue;
            const is_dir = entry.kind == .directory;
            if (matchesIgnoreRules(rules.items, entry.ws_path, is_dir)) continue;
            if (is_dir) {
                if (wave_depth < literal_prefix.len) {
                    if (std.mem.eql(u8, entry.base, literal_prefix[wave_depth])) {
                        try next_frontier.append(entry.ws_path);
                    }
                } else {
                    try next_frontier.append(entry.ws_path);
                }
                continue;
            }
            if (entry.kind != .file) continue;
            if (request.include_glob) |glob_pat| {
                if (!try matchGlobPattern(scratch, glob_pat, entry.ws_path)) continue;
            }
            try files.append(entry.ws_path);
        }
        frontier = next_frontier;
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn less(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.order(u8, lhs, rhs) == .lt;
        }
    }.less);

    var matches = std.ArrayList(types.GrepMatch).init(scratch);
    var total_bytes: usize = 0;
    var truncated = false;
    const max_matches: usize = @intCast(request.max_matches);
    const max_bytes: usize = @intCast(request.max_bytes);

    outer: for (files.items) |rel_path| {
        const meta = switch (fs.stat(scratch, rel_path)) {
            .ok => |m| m,
            .err => continue,
        };
        if (meta.kind != .file or meta.size > max_file_bytes) continue;
        const full_path = try joinRootRel(scratch, request.root, rel_path);
        const raw = switch (try readRawFile(scratch, fs, full_path, max_file_bytes)) {
            .ok => |r| r.bytes,
            .err => continue,
        };
        if (std.mem.indexOfScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) continue;

        const out_path = try formatSeparatorPath(scratch, rel_path, path_separator);
        var rest = raw;
        var line_no: u64 = 1;
        while (rest.len > 0) : (line_no += 1) {
            const lf = std.mem.indexOfScalar(u8, rest, '\n');
            var line = if (lf) |i| rest[0..i] else rest;
            rest = if (lf) |i| rest[i + 1 ..] else &.{};
            if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];

            const is_match = if (compiled) |*re|
                try re.matchesLine(scratch, line)
            else
                literalContains(line, request.pattern, request.case_sensitive);
            if (!is_match) continue;

            if (matches.items.len >= max_matches) {
                truncated = true;
                break :outer;
            }
            const entry_bytes = out_path.len + line.len;
            if (total_bytes + entry_bytes > max_bytes and matches.items.len > 0) {
                truncated = true;
                break :outer;
            }
            if (total_bytes + entry_bytes > max_bytes) {
                return .{ .err = .{ .code = .limit, .message = "matched grep line exceeds max_bytes" } };
            }
            total_bytes += entry_bytes;
            try matches.append(.{
                .path = out_path,
                .line = line_no,
                .text = line,
            });
        }
    }
    return .{ .ok = .{ .matches = try matches.toOwnedSlice(), .truncated = truncated } };
}

fn joinRootRel(scratch: Allocator, root: []const u8, rel: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, root, ".")) return rel;
    if (std.mem.endsWith(u8, root, "/") or std.mem.endsWith(u8, root, "\\")) {
        return std.fmt.allocPrint(scratch, "{s}{s}", .{ root, rel });
    }
    return std.fmt.allocPrint(scratch, "{s}/{s}", .{ root, rel });
}

fn literalContains(haystack: []const u8, needle: []const u8, case_sensitive: bool) bool {
    if (case_sensitive) return std.mem.indexOf(u8, haystack, needle) != null;
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Bounded Thompson NFA compiler/matcher for grep regexes.
pub const RegexNfa = struct {
    const max_states = 512;

    const ClassRange = struct { lo: u8, hi: u8 };
    const CharClass = struct {
        negate: bool,
        ranges: []const ClassRange,
        fn matches(self: CharClass, byte: u8, case_sensitive: bool) bool {
            var hit = false;
            const b = if (case_sensitive) byte else std.ascii.toLower(byte);
            for (self.ranges) |r| {
                const lo = if (case_sensitive) r.lo else std.ascii.toLower(r.lo);
                const hi = if (case_sensitive) r.hi else std.ascii.toLower(r.hi);
                if (b >= @min(lo, hi) and b <= @max(lo, hi)) {
                    hit = true;
                    break;
                }
            }
            return if (self.negate) !hit else hit;
        }
    };

    const NodeKind = union(enum) {
        match_state,
        literal: u8,
        any,
        anchor_start,
        anchor_end,
        digit: bool, // false=\d, true=\D
        word: bool, // false=\w, true=\W
        space: bool, // false=\s, true=\S
        class: CharClass,
        split: struct { a: u16, b: u16 },
        jump: u16,
    };

    const State = struct {
        kind: NodeKind,
        next: u16 = invalid_state,
    };

    const invalid_state: u16 = std.math.maxInt(u16);

    states: []State,
    start: u16,
    case_sensitive: bool,

    const Frag = struct {
        start: u16,
        outs: std.ArrayListUnmanaged(u16),
    };

    const Compiler = struct {
        scratch: Allocator,
        pattern: []const u8,
        pos: usize = 0,
        case_sensitive: bool,
        states: std.ArrayListUnmanaged(State) = .{},

        fn addState(self: *Compiler, kind: NodeKind, next: u16) !u16 {
            if (self.states.items.len >= max_states) return error.InvalidRegex;
            const id: u16 = @intCast(self.states.items.len);
            try self.states.append(self.scratch, .{ .kind = kind, .next = next });
            return id;
        }

        fn patch(self: *Compiler, list: []const u16, target: u16) void {
            for (list) |idx| {
                const s = &self.states.items[idx];
                switch (s.kind) {
                    .split => |*sp| {
                        if (sp.a == invalid_state) sp.a = target;
                        if (sp.b == invalid_state) sp.b = target;
                    },
                    else => s.next = target,
                }
            }
        }

        fn cloneFrag(self: *Compiler, src_pos: usize, end_pos: usize) (Allocator.Error || error{InvalidRegex})!Frag {
            const saved = self.pos;
            self.pos = src_pos;
            const frag = try self.parseConcat();
            if (self.pos != end_pos) return error.InvalidRegex;
            self.pos = saved;
            return frag;
        }

        fn parseAlt(self: *Compiler) (Allocator.Error || error{InvalidRegex})!Frag {
            var frag = try self.parseConcat();
            while (self.pos < self.pattern.len and self.pattern[self.pos] == '|') {
                self.pos += 1;
                const right = try self.parseConcat();
                const sp = try self.addState(.{ .split = .{ .a = frag.start, .b = right.start } }, invalid_state);
                try frag.outs.appendSlice(self.scratch, right.outs.items);
                frag.start = sp;
            }
            return frag;
        }

        fn parseConcat(self: *Compiler) (Allocator.Error || error{InvalidRegex})!Frag {
            if (self.pos >= self.pattern.len or self.pattern[self.pos] == '|' or self.pattern[self.pos] == ')') {
                const j = try self.addState(.{ .jump = invalid_state }, invalid_state);
                var outs = std.ArrayListUnmanaged(u16){};
                try outs.append(self.scratch, j);
                return .{ .start = j, .outs = outs };
            }
            var acc = try self.parseQuantified();
            while (self.pos < self.pattern.len and self.pattern[self.pos] != '|' and self.pattern[self.pos] != ')') {
                const next = try self.parseQuantified();
                self.patch(acc.outs.items, next.start);
                acc.outs = next.outs;
            }
            return acc;
        }

        fn parseQuantified(self: *Compiler) (Allocator.Error || error{InvalidRegex})!Frag {
            const atom_start = self.pos;
            var frag = try self.parseAtom();
            const atom_end = self.pos;
            while (self.pos < self.pattern.len) {
                switch (self.pattern[self.pos]) {
                    '*' => {
                        self.pos += 1;
                        if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') self.pos += 1;
                        const sp = try self.addState(.{ .split = .{ .a = frag.start, .b = invalid_state } }, invalid_state);
                        self.patch(frag.outs.items, sp);
                        frag.outs.clearRetainingCapacity();
                        try frag.outs.append(self.scratch, sp);
                        frag.start = sp;
                    },
                    '+' => {
                        self.pos += 1;
                        if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') self.pos += 1;
                        const sp = try self.addState(.{ .split = .{ .a = frag.start, .b = invalid_state } }, invalid_state);
                        self.patch(frag.outs.items, sp);
                        frag.outs.clearRetainingCapacity();
                        try frag.outs.append(self.scratch, sp);
                    },
                    '?' => {
                        self.pos += 1;
                        if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') self.pos += 1;
                        const sp = try self.addState(.{ .split = .{ .a = frag.start, .b = invalid_state } }, invalid_state);
                        try frag.outs.append(self.scratch, sp);
                        frag.start = sp;
                    },
                    '{' => {
                        const saved = self.pos;
                        if (self.parseBracedRepeat()) |rep| {
                            if (self.pos < self.pattern.len and self.pattern[self.pos] == '?') self.pos += 1;
                            if (rep.min > 64 or (rep.max != null and rep.max.? > 64)) return error.InvalidRegex;
                            var seq = if (rep.min == 0) blk: {
                                const j = try self.addState(.{ .jump = invalid_state }, invalid_state);
                                var outs = std.ArrayListUnmanaged(u16){};
                                try outs.append(self.scratch, j);
                                break :blk Frag{ .start = j, .outs = outs };
                            } else frag;
                            var idx: usize = if (rep.min == 0) 0 else 1;
                            while (idx < rep.min) : (idx += 1) {
                                const copy = try self.cloneAtom(atom_start, atom_end);
                                self.patch(seq.outs.items, copy.start);
                                seq.outs = copy.outs;
                            }
                            if (rep.max) |mx| {
                                while (idx < mx) : (idx += 1) {
                                    const copy = try self.cloneAtom(atom_start, atom_end);
                                    const sp = try self.addState(.{ .split = .{ .a = copy.start, .b = invalid_state } }, invalid_state);
                                    self.patch(seq.outs.items, sp);
                                    seq.outs = copy.outs;
                                    try seq.outs.append(self.scratch, sp);
                                }
                            } else {
                                const copy = try self.cloneAtom(atom_start, atom_end);
                                const sp = try self.addState(.{ .split = .{ .a = copy.start, .b = invalid_state } }, invalid_state);
                                self.patch(seq.outs.items, sp);
                                self.patch(copy.outs.items, sp);
                                seq.outs.clearRetainingCapacity();
                                try seq.outs.append(self.scratch, sp);
                            }
                            frag = seq;
                        } else {
                            self.pos = saved;
                            break;
                        }
                    },
                    else => break,
                }
            }
            return frag;
        }

        fn cloneAtom(self: *Compiler, start_pos: usize, end_pos: usize) (Allocator.Error || error{InvalidRegex})!Frag {
            const saved = self.pos;
            self.pos = start_pos;
            const frag = try self.parseAtom();
            if (self.pos != end_pos) return error.InvalidRegex;
            self.pos = saved;
            return frag;
        }

        fn parseBracedRepeat(self: *Compiler) ?struct { min: usize, max: ?usize } {
            if (self.pos >= self.pattern.len or self.pattern[self.pos] != '{') return null;
            var i = self.pos + 1;
            const n_start = i;
            while (i < self.pattern.len and std.ascii.isDigit(self.pattern[i])) : (i += 1) {}
            if (i == n_start or i >= self.pattern.len) return null;
            const min = std.fmt.parseInt(usize, self.pattern[n_start..i], 10) catch return null;
            var max: ?usize = min;
            if (self.pattern[i] == ',') {
                i += 1;
                const m_start = i;
                while (i < self.pattern.len and std.ascii.isDigit(self.pattern[i])) : (i += 1) {}
                if (i == m_start) {
                    max = null;
                } else {
                    max = std.fmt.parseInt(usize, self.pattern[m_start..i], 10) catch return null;
                    if (max.? < min) return null;
                }
            }
            if (i >= self.pattern.len or self.pattern[i] != '}') return null;
            self.pos = i + 1;
            return .{ .min = min, .max = max };
        }

        fn parseAtom(self: *Compiler) (Allocator.Error || error{InvalidRegex})!Frag {
            if (self.pos >= self.pattern.len) return error.InvalidRegex;
            const ch = self.pattern[self.pos];
            self.pos += 1;
            switch (ch) {
                '*', '+', '?', ')' => return error.InvalidRegex,
                '.' => return self.single(.any),
                '^' => return self.single(.anchor_start),
                '$' => return self.single(.anchor_end),
                '(' => {
                    if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '?' and self.pattern[self.pos + 1] == ':') {
                        self.pos += 2;
                    }
                    const inner = try self.parseAlt();
                    if (self.pos >= self.pattern.len or self.pattern[self.pos] != ')') return error.InvalidRegex;
                    self.pos += 1;
                    return inner;
                },
                '[' => return self.parseClass(),
                '\\' => {
                    if (self.pos >= self.pattern.len) return error.InvalidRegex;
                    const esc = self.pattern[self.pos];
                    self.pos += 1;
                    return switch (esc) {
                        'd' => self.single(.{ .digit = false }),
                        'D' => self.single(.{ .digit = true }),
                        'w' => self.single(.{ .word = false }),
                        'W' => self.single(.{ .word = true }),
                        's' => self.single(.{ .space = false }),
                        'S' => self.single(.{ .space = true }),
                        'n' => self.single(.{ .literal = '\n' }),
                        'r' => self.single(.{ .literal = '\r' }),
                        't' => self.single(.{ .literal = '\t' }),
                        else => self.single(.{ .literal = esc }),
                    };
                },
                else => return self.single(.{ .literal = ch }),
            }
        }

        fn parseClass(self: *Compiler) (Allocator.Error || error{InvalidRegex})!Frag {
            var negate = false;
            if (self.pos < self.pattern.len and self.pattern[self.pos] == '^') {
                negate = true;
                self.pos += 1;
            }
            var ranges = std.ArrayList(ClassRange).init(self.scratch);
            var first = true;
            while (self.pos < self.pattern.len) {
                if (!first and self.pattern[self.pos] == ']') {
                    self.pos += 1;
                    return self.single(.{ .class = .{ .negate = negate, .ranges = try ranges.toOwnedSlice() } });
                }
                first = false;
                const lo = try self.readClassChar();
                if (self.pos + 1 < self.pattern.len and self.pattern[self.pos] == '-' and self.pattern[self.pos + 1] != ']') {
                    self.pos += 1;
                    const hi = try self.readClassChar();
                    try ranges.append(.{ .lo = lo, .hi = hi });
                } else {
                    try ranges.append(.{ .lo = lo, .hi = lo });
                }
            }
            return error.InvalidRegex;
        }

        fn readClassChar(self: *Compiler) !u8 {
            if (self.pos >= self.pattern.len) return error.InvalidRegex;
            const c = self.pattern[self.pos];
            self.pos += 1;
            if (c == '\\') {
                if (self.pos >= self.pattern.len) return error.InvalidRegex;
                const e = self.pattern[self.pos];
                self.pos += 1;
                return switch (e) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    else => e,
                };
            }
            return c;
        }

        fn single(self: *Compiler, kind: NodeKind) (Allocator.Error || error{InvalidRegex})!Frag {
            const st = try self.addState(kind, invalid_state);
            var outs = std.ArrayListUnmanaged(u16){};
            try outs.append(self.scratch, st);
            return .{ .start = st, .outs = outs };
        }
    };

    pub fn compile(scratch: Allocator, pattern: []const u8, case_sensitive: bool) (Allocator.Error || error{InvalidRegex})!RegexNfa {
        var compiler = Compiler{ .scratch = scratch, .pattern = pattern, .case_sensitive = case_sensitive };
        const frag = try compiler.parseAlt();
        if (compiler.pos != pattern.len) return error.InvalidRegex;
        const m = try compiler.addState(.match_state, invalid_state);
        compiler.patch(frag.outs.items, m);
        return .{
            .states = try compiler.states.toOwnedSlice(scratch),
            .start = frag.start,
            .case_sensitive = case_sensitive,
        };
    }

    pub fn matchesLine(self: *const RegexNfa, scratch: Allocator, line: []const u8) Allocator.Error!bool {
        const gen = try scratch.alloc(u32, self.states.len);
        @memset(gen, 0);
        var cur = std.ArrayList(u16).init(scratch);
        var next_list = std.ArrayList(u16).init(scratch);
        var step_gen: u32 = 1;

        var start_pos: usize = 0;
        while (start_pos <= line.len) : (start_pos += 1) {
            cur.clearRetainingCapacity();
            step_gen += 1;
            if (try self.addEpsilon(&cur, gen, step_gen, self.start, line, start_pos)) return true;
            var pos = start_pos;
            while (pos < line.len and cur.items.len > 0) : (pos += 1) {
                const byte = line[pos];
                next_list.clearRetainingCapacity();
                step_gen += 1;
                for (cur.items) |sid| {
                    const st = self.states[sid];
                    const matched = switch (st.kind) {
                        .literal => |lit| if (self.case_sensitive) byte == lit else std.ascii.toLower(byte) == std.ascii.toLower(lit),
                        .any => byte != '\n',
                        .digit => |inv| std.ascii.isDigit(byte) != inv,
                        .word => |inv| (std.ascii.isAlphanumeric(byte) or byte == '_') != inv,
                        .space => |inv| std.ascii.isWhitespace(byte) != inv,
                        .class => |cls| cls.matches(byte, self.case_sensitive),
                        else => false,
                    };
                    if (matched and st.next != invalid_state) {
                        if (try self.addEpsilon(&next_list, gen, step_gen, st.next, line, pos + 1)) return true;
                    }
                }
                const tmp = cur;
                cur = next_list;
                next_list = tmp;
            }
            if (start_pos == line.len) break;
        }
        return false;
    }

    fn addEpsilon(
        self: *const RegexNfa,
        list: *std.ArrayList(u16),
        gen: []u32,
        step_gen: u32,
        sid: u16,
        line: []const u8,
        pos: usize,
    ) Allocator.Error!bool {
        var stack: [max_states]u16 = undefined;
        var sp_top: usize = 0;
        stack[sp_top] = sid;
        sp_top += 1;
        while (sp_top > 0) {
            sp_top -= 1;
            const id = stack[sp_top];
            if (id == invalid_state or gen[id] == step_gen) continue;
            gen[id] = step_gen;
            const st = self.states[id];
            switch (st.kind) {
                .match_state => return true,
                .jump => |target| if (target != invalid_state) {
                    stack[sp_top] = target;
                    sp_top += 1;
                },
                .split => |branch| {
                    if (branch.b != invalid_state) {
                        stack[sp_top] = branch.b;
                        sp_top += 1;
                    }
                    if (branch.a != invalid_state) {
                        stack[sp_top] = branch.a;
                        sp_top += 1;
                    }
                },
                .anchor_start => if (pos == 0 and st.next != invalid_state) {
                    stack[sp_top] = st.next;
                    sp_top += 1;
                },
                .anchor_end => if (pos == line.len and st.next != invalid_state) {
                    stack[sp_top] = st.next;
                    sp_top += 1;
                },
                else => try list.append(id),
            }
        }
        return false;
    }
};

test {
    _ = @import("fs_tools_test.zig");
}
