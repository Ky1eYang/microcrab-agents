//! Bounded multi-file patch planning and ordered receipts. Only the Host can
//! resolve path aliases, reserve evidence, or perform a file mutation.
const std = @import("std");
const abi = @import("coding_abi");
const fs_tools = @import("fs_tools.zig");
const mutation = @import("mutation.zig");
const t = abi.types;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const starts = std.mem.startsWith;

const file_bytes = 1_048_576;
const total_bytes = 4 * file_bytes;
const argument_bytes = 4_300_000;
const max_lines = 10_000;
const operations = 32;
const max_hunks = 64;
const max_preconditions = 2 * operations;

pub const Result = t.Result([]const u8, t.ToolFailure);

const ImportedHost = struct {
    fs: @TypeOf(abi.host.fs) = abi.host.fs,
};

pub fn invoke(scratch: Allocator, arguments: []const u8) Result {
    return invokeWith(scratch, arguments, ImportedHost{});
}

/// Recompute the expected forward result bytes for one entry from the original
/// `apply_patch` `arguments_json` using the canonical grammar and hunk matcher.
pub fn replayEntryContent(
    scratch: Allocator,
    arguments_json: []const u8,
    entry_index: usize,
    original_content: ?[]const u8,
) ![]const u8 {
    var dummy_err: t.OperationError = undefined;
    const p: Planner = .{ .scratch = scratch, .failure = &dummy_err };
    const args = try std.json.parseFromSliceLeaky(Arguments, scratch, arguments_json, .{});
    const entries = p.grammar(args.patch.value) catch return error.ReplayPatchFailed;
    if (entry_index >= entries.len) return error.ReplayPatchFailed;
    var matcher: Matcher = .{ .prefix = std.ArrayList(u32).init(scratch) };
    defer matcher.prefix.deinit();
    const entry = entries.constSlice()[entry_index];
    return switch (entry.change) {
        .add => |content| content,
        .update => |update| blk: {
            const orig = original_content orelse return error.ReplayPatchFailed;
            var buffer = std.ArrayList(u8).init(scratch);
            try buffer.appendSlice(orig);
            for (update.hunks) |h| {
                if (try matcher.replace(&buffer, h)) |_| return error.ReplayPatchFailed;
            }
            break :blk try buffer.toOwnedSlice();
        },
        .delete => return error.ReplayPatchFailed,
    };
}

/// The adapter uses the same requests and tagged replies as `abi.host`. Use an
/// allocator scoped to this call for parser data, Host results, and the reply.
pub fn invokeWith(scratch: Allocator, arguments: []const u8, host: anytype) Result {
    var failure: t.OperationError = undefined;
    const content = run(scratch, arguments, host, &failure) catch |err| return .{ .err = switch (err) {
        error.Rejected => .{
            .kind = switch (failure.code) {
                .cancelled => .cancelled,
                .timeout => .timeout,
                else => .failed,
            },
            .code = @tagName(failure.code),
            .message = failure.message,
            .retryable = false,
        },
        error.OutOfMemory => .{
            .kind = .failed,
            .code = "failed",
            .message = "out of memory while processing patch",
            .retryable = false,
        },
    } };
    return .{ .ok = content };
}

// Zig's default []const u8 parser also accepts arrays of numbers. Require
// actual JSON strings, including for fields inside the external-tag enum.
const JsonString = struct {
    value: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !JsonString {
        if (try source.peekNextTokenType() != .string) return error.UnexpectedToken;
        return .{ .value = try std.json.innerParse([]const u8, allocator, source, options) };
    }
};

const Expected = union(enum) {
    missing: void,
    version: JsonString,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Expected {
        const supplied = try std.json.innerParse(JsonString, allocator, source, options);
        return if (eq(u8, supplied.value, "missing")) .missing else .{ .version = supplied };
    }
};
const Precondition = struct { path: JsonString, expected: Expected };
const Preconditions = struct {
    items: std.BoundedArray(Precondition, max_preconditions) = .{},

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) !Preconditions {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var list: Preconditions = .{};
        while (try source.peekNextTokenType() != .array_end) {
            if (list.items.len == max_preconditions) return error.Overflow;
            list.items.appendAssumeCapacity(try std.json.innerParse(Precondition, allocator, source, options));
        }
        _ = try source.next();
        return list;
    }
};
const Arguments = struct { patch: JsonString, preconditions: Preconditions };

const Hunk = struct { old: []const u8, new: []const u8 };
const Change = union(enum) {
    add: []const u8,
    update: struct { destination: ?[]const u8, hunks: []const Hunk },
    delete: void,
};
const Entry = struct { path: []const u8, change: Change };
const Entries = std.BoundedArray(Entry, operations);
const Error = Allocator.Error || error{Rejected};

const Planner = struct {
    scratch: Allocator,
    failure: *t.OperationError,

    fn reject(self: Planner, err: t.OperationError) error{Rejected} {
        self.failure.* = err;
        return error.Rejected;
    }

    fn invalid(self: Planner, message: []const u8) error{Rejected} {
        return self.reject(.{ .code = .invalid_request, .message = message });
    }

    fn invalidFmt(self: Planner, comptime format: []const u8, args: anytype) Error {
        return self.invalid(try std.fmt.allocPrint(self.scratch, format, args));
    }

    fn unwrap(self: Planner, comptime T: type, result: t.Result(T, t.OperationError)) error{Rejected}!T {
        return switch (result) {
            .ok => |value| value,
            .err => |err| self.reject(err),
        };
    }

    fn text(self: Planner, value: []const u8, comptime max: usize, nonempty: bool) error{Rejected}!void {
        if (value.len > max) return self.invalid(std.fmt.comptimePrint("string exceeds maximum {d} bytes", .{max}));
        if (std.mem.indexOfScalar(u8, value, 0) != null) return self.invalid("string contains NUL");
        if (nonempty and value.len == 0) return self.invalid("string must not be empty");
    }

    fn grammar(self: Planner, patch: []const u8) Error!Entries {
        try self.text(patch, total_bytes, true);
        var lines: Lines = .{ .rest = patch };
        if (!eq(u8, header(lines.take()), "*** Begin Patch")) {
            return self.invalid("patch must start with *** Begin Patch on its own LF-delimited line");
        }
        var entries: Entries = .{};
        while (lines.rest.len != 0 and !eq(u8, header(lines.peek()), "*** End Patch")) {
            if (entries.len == operations) return self.invalid("patch exceeds 32 operations");
            const line = header(lines.take());
            const entry = if (stripPrefix(line, "*** Add File: ")) |path| blk: {
                try self.text(path, 4096, true);
                break :blk Entry{ .path = path, .change = .{ .add = try self.addPayload(&lines) } };
            } else if (stripPrefix(line, "*** Update File: ")) |path| blk: {
                try self.text(path, 4096, true);
                break :blk Entry{ .path = path, .change = try self.updatePayload(&lines) };
            } else if (stripPrefix(line, "*** Delete File: ")) |path| blk: {
                try self.text(path, 4096, true);
                break :blk Entry{ .path = path, .change = .delete };
            } else return self.invalidFmt("unsupported patch header at line {d}", .{lines.consumed});
            entries.appendAssumeCapacity(entry);
        }
        if (entries.len == 0 or !eq(u8, header(lines.take()), "*** End Patch") or lines.rest.len != 0) {
            return self.invalid("patch requires 1..=32 operations and one final *** End Patch line without trailing material");
        }
        return entries;
    }

    fn addPayload(self: Planner, lines: *Lines) Error![]const u8 {
        var content = std.ArrayList(u8).init(self.scratch);
        var previous = false;
        while (lines.isPayload()) {
            const line = lines.take();
            if (eq(u8, header(line), no_newline)) {
                if (!previous or !removeLf(&content)) return self.invalid(marker_requires_payload);
                previous = false;
            } else {
                const payload = stripPrefix(line, "+") orelse return self.invalid("add file payload lines must start with +");
                try content.appendSlice(payload);
                previous = true;
            }
        }
        return content.items;
    }

    fn updatePayload(self: Planner, lines: *Lines) Error!Change {
        const destination = stripPrefix(header(lines.peek()), "*** Move to: ");
        if (destination) |path| {
            try self.text(path, 4096, true);
            _ = lines.take();
        }
        var hunks = std.ArrayList(Hunk).init(self.scratch);
        while (lines.isPayload()) {
            if (!eq(u8, header(lines.take()), "@@")) {
                return self.invalid("update hunks must begin with an exact @@ line; numbered/fuzzy hunks are unsupported");
            }
            try hunks.append(try self.hunk(lines));
            if (hunks.items.len > max_hunks) return self.invalid("update exceeds 64 hunks");
        }
        if (hunks.items.len == 0 and destination == null) return self.invalid("update requires hunks or Move to");
        return .{ .update = .{ .destination = destination, .hunks = hunks.items } };
    }

    fn hunk(self: Planner, lines: *Lines) Error!Hunk {
        var old = std.ArrayList(u8).init(self.scratch);
        var new = std.ArrayList(u8).init(self.scratch);
        var previous: ?u8 = null;
        while (lines.isPayload() and !eq(u8, header(lines.peek()), "@@")) {
            const line = lines.take();
            if (eq(u8, header(line), no_newline)) {
                switch (previous orelse return self.invalid(marker_requires_payload)) {
                    ' ' => if (!removeLf(&old) or !removeLf(&new)) return self.invalid("invalid no-newline context marker"),
                    '-' => if (!removeLf(&old)) return self.invalid("invalid no-newline deletion marker"),
                    '+' => if (!removeLf(&new)) return self.invalid("invalid no-newline addition marker"),
                    else => unreachable, // Payload prefixes are checked before assignment.
                }
                previous = null;
            } else {
                switch (line[0]) {
                    ' ' => {
                        try old.appendSlice(line[1..]);
                        try new.appendSlice(line[1..]);
                    },
                    '-' => try old.appendSlice(line[1..]),
                    '+' => try new.appendSlice(line[1..]),
                    else => return self.invalid("hunk payload requires an ASCII space, - or + prefix"),
                }
                previous = line[0];
            }
        }
        if (old.items.len == 0) return self.invalid("update hunks require nonempty exact source context");
        return .{ .old = old.items, .new = new.items };
    }

    fn existing(self: Planner, host: anytype, path: []const u8, expected: Expected, total: *usize) Error!struct { content: []const u8, version: []const u8 } {
        const version = switch (expected) {
            .version => |s| s.value,
            .missing => return self.invalidFmt("existing source {s} requires a file hash", .{path}),
        };
        const read = try self.unwrap(fs_tools.ReadResult, try fs_tools.readFileCompleteText(self.scratch, host.fs, path));
        if (!fs_tools.matchesExpectedHash(read.version, version)) return self.reject(.{
            .code = .conflict,
            .message = try std.fmt.allocPrint(self.scratch, "{s}: stale source version; reread before applying patch", .{path}),
        });
        total.* += read.content.len;
        if (total.* > total_bytes) return self.invalid("aggregate source bytes exceed 4194304");
        return .{ .content = read.content, .version = read.version };
    }
};

const no_newline = "\\ No newline at end of file";
const marker_requires_payload = "no-newline marker requires a preceding payload line";

// Split inclusively at LF, never at CR or a Unicode line separator. A final LF
// does not create an empty line; EOF without LF is allowed for the End header.
const Lines = struct {
    rest: []const u8,
    consumed: usize = 0,

    fn peek(self: Lines) []const u8 {
        return if (std.mem.indexOfScalar(u8, self.rest, '\n')) |at| self.rest[0 .. at + 1] else self.rest;
    }

    fn take(self: *Lines) []const u8 {
        const line = self.peek();
        self.rest = self.rest[line.len..];
        self.consumed += 1;
        return line;
    }

    fn isPayload(self: Lines) bool {
        return self.rest.len != 0 and !starts(u8, self.rest, "*** ");
    }
};

fn stripPrefix(s: []const u8, prefix: []const u8) ?[]const u8 {
    return if (starts(u8, s, prefix)) s[prefix.len..] else null;
}

fn header(line: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, line, "\n")) line[0 .. line.len - 1] else line;
}

fn removeLf(content: *std.ArrayList(u8)) bool {
    if (!std.mem.endsWith(u8, content.items, "\n")) return false;
    _ = content.pop();
    return true;
}

fn lineCount(content: []const u8) usize {
    if (content.len == 0) return 0;
    return std.mem.count(u8, content, "\n") + @intFromBool(content[content.len - 1] != '\n');
}

// KMP finds overlapping and non-overlapping occurrences in one linear scan.
// Use a reusable prefix table and edit a reusable buffer within each file;
// retaining all intermediate files in the call arena can cost 64x per file.
const Matcher = struct {
    prefix: std.ArrayList(u32),

    fn replace(self: *Matcher, content: *std.ArrayList(u8), h: Hunk) Allocator.Error!?[]const u8 {
        const bytes = content.items;
        const old = h.old; // Nonempty by grammar.
        if (old.len > bytes.len) return "old_string was not found (zero literal matches)";
        try self.prefix.resize(old.len);
        const prefix = self.prefix.items;
        prefix[0] = 0;
        var matched: u32 = 0;
        for (old[1..], 1..) |byte, i| {
            while (matched > 0 and byte != old[matched]) matched = prefix[matched - 1];
            if (byte == old[matched]) matched += 1;
            prefix[i] = matched;
        }
        matched = 0;
        var first: usize = undefined;
        var last_end: usize = 0;
        var count: usize = 0;
        for (bytes, 1..) |byte, end| {
            while (matched > 0 and byte != old[matched]) matched = prefix[matched - 1];
            if (byte == old[matched]) matched += 1;
            if (matched == old.len) {
                const at = end - old.len;
                if (at < last_end) return "old_string has overlapping matches; provide larger exact context";
                if (count == 0) first = at;
                count += 1;
                last_end = end;
                matched = prefix[matched - 1];
            }
        }
        if (count == 0) return "old_string was not found (zero literal matches)";
        if (count != 1) return try std.fmt.allocPrint(content.allocator, "old_string is ambiguous: {d} matches; provide unique context or set replace_all=true", .{count});
        if (bytes.len - old.len + h.new.len > file_bytes) return "replacement exceeds the file byte limit";
        try content.replaceRange(first, old.len, h.new);
        return null;
    }
};

const PreconditionEntry = struct { expected: Expected, used: bool = false };
const LineCounts = struct { before_lines: usize = 0, after_lines: usize = 0 };

fn hasField(comptime T: type, comptime field_name: []const u8) bool {
    const info = @typeInfo(T);
    const base = if (info == .Pointer) info.Pointer.child else T;
    return @typeInfo(base) == .Struct and @hasField(base, field_name);
}

fn run(scratch: Allocator, arguments: []const u8, host: anytype, failure: *t.OperationError) Error![]const u8 {
    const p: Planner = .{ .scratch = scratch, .failure = failure };
    if (arguments.len > argument_bytes) return p.invalid("argument byte limit exceeded");
    const has_session = comptime (@TypeOf(host) == ImportedHost or hasField(@TypeOf(host), "session"));
    const bridge = if (comptime hasField(@TypeOf(host), "session")) host.session else mutation.LiveSession{};
    const mctx: ?mutation.SessionContext = if (comptime has_session)
        try p.unwrap(?mutation.SessionContext, mutation.probeSession(scratch, bridge))
    else
        null;
    const args = std.json.parseFromSliceLeaky(Arguments, scratch, arguments, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // No numeric fields are parsed; Overflow denotes the bounded list.
        error.Overflow => p.invalid("preconditions requires 1..=64 exact path entries"),
        // Report parser causes without echoing rejected values or the input body.
        else => p.invalidFmt("invalid patch arguments: {s}", .{@errorName(err)}),
    };
    const entries = try p.grammar(args.patch.value);
    if (args.preconditions.items.len == 0) return p.invalid("preconditions requires 1..=64 exact path entries");
    var table: std.StringHashMapUnmanaged(PreconditionEntry) = .{};
    for (args.preconditions.items.constSlice()) |item| {
        try p.text(item.path.value, 4096, true);
        if (item.expected == .version) {
            const version = item.expected.version.value;
            if (!fs_tools.validExpectedHash(version)) return p.invalid("expected file hash must resolve to a SHA-256 digest");
        }
        const found = try table.getOrPut(scratch, item.path.value);
        if (found.found_existing) return p.invalid("duplicate precondition path");
        found.value_ptr.* = .{ .expected = item.expected };
    }

    var requests: [operations]t.FileMutation = undefined;
    var unchanged = [_]bool{false} ** operations;
    var counts = [_]LineCounts{.{}} ** operations;
    var before_contents = [_]?[]const u8{null} ** operations;
    var before_hashes = [_]?[]const u8{null} ** operations;
    var after_hashes = [_]?[]const u8{null} ** operations;
    var source_bytes: usize = 0;
    var result_bytes: usize = 0;
    var used: usize = 0;
    var matcher: Matcher = .{ .prefix = std.ArrayList(u32).init(scratch) };
    defer matcher.prefix.deinit();
    for (entries.constSlice(), 0..) |entry, index| {
        const condition = table.getPtr(entry.path) orelse return p.invalidFmt("missing precondition for {s}", .{entry.path});
        if (condition.used) return p.invalid("duplicate patch source path");
        condition.used = true;
        used += 1;
        requests[index] = switch (entry.change) {
            .add => |content| blk: {
                if (condition.expected != .missing) return p.invalid("add destination must require missing");
                try p.text(content, file_bytes, false);
                result_bytes += content.len;
                counts[index].after_lines = lineCount(content);
                after_hashes[index] = try mutation.sha256Hex(scratch, content);
                break :blk .{ .write = .{ .path = entry.path, .content = content, .precondition = .missing } };
            },
            .delete => blk: {
                const original = try p.existing(host, entry.path, condition.expected, &source_bytes);
                counts[index].before_lines = lineCount(original.content);
                before_contents[index] = original.content;
                before_hashes[index] = original.version;
                break :blk .{ .delete = .{ .path = entry.path, .expected_version = original.version } };
            },
            .update => |update| blk: {
                const original = try p.existing(host, entry.path, condition.expected, &source_bytes);
                var buffer = std.ArrayList(u8).init(scratch);
                var content = original.content;
                if (update.hunks.len != 0) {
                    try buffer.appendSlice(original.content);
                    for (update.hunks, 1..) |h, step| {
                        if (try matcher.replace(&buffer, h)) |reason| {
                            return p.invalidFmt("operation {d}, hunk {d} ({s}): {s}", .{ index + 1, step, entry.path, reason });
                        }
                    }
                    content = buffer.items;
                }
                try p.text(content, file_bytes, false);
                counts[index] = .{ .before_lines = lineCount(original.content), .after_lines = lineCount(content) };
                result_bytes += content.len;
                before_contents[index] = original.content;
                before_hashes[index] = original.version;
                after_hashes[index] = try mutation.sha256Hex(scratch, content);
                if (update.destination) |destination| {
                    const target = table.getPtr(destination) orelse return p.invalid("move destination requires its own missing precondition");
                    if (target.used) return p.invalid("move destination collides with another patch path");
                    if (target.expected != .missing) return p.invalid("move destination requires its own missing precondition");
                    target.used = true;
                    used += 1;
                    break :blk .{ .move = .{
                        .path = entry.path,
                        .destination = destination,
                        .expected_version = original.version,
                        .content = content,
                    } };
                }
                unchanged[index] = eq(u8, content, original.content);
                break :blk .{ .write = .{ .path = entry.path, .content = content, .precondition = .{ .version = original.version } } };
            },
        };
        if (result_bytes > total_bytes) return p.invalid("aggregate result bytes exceed 4194304");
    }
    if (used != table.count()) return p.invalid("unused precondition entries are not allowed");

    const normalized = try scratch.dupe(t.FileMutation, requests[0..entries.len]);
    var seen_paths: std.StringHashMapUnmanaged(void) = .{};
    for (normalized) |*req| {
        switch (req.*) {
            .write => |*w| {
                w.path = try fs_tools.normalizeSlashPath(scratch, w.path);
                if ((try seen_paths.getOrPut(scratch, w.path)).found_existing) {
                    return p.reject(.{ .code = .conflict, .message = "alias collision" });
                }
            },
            .delete => |*d| {
                d.path = try fs_tools.normalizeSlashPath(scratch, d.path);
                if ((try seen_paths.getOrPut(scratch, d.path)).found_existing) {
                    return p.reject(.{ .code = .conflict, .message = "alias collision" });
                }
            },
            .move => |*m| {
                m.path = try fs_tools.normalizeSlashPath(scratch, m.path);
                if ((try seen_paths.getOrPut(scratch, m.path)).found_existing) {
                    return p.reject(.{ .code = .conflict, .message = "alias collision" });
                }
                m.destination = try fs_tools.normalizeSlashPath(scratch, m.destination);
                if ((try seen_paths.getOrPut(scratch, m.destination)).found_existing) {
                    return p.reject(.{ .code = .conflict, .message = "alias collision" });
                }
            },
        }
    }

    var intent_paths = std.ArrayList([]const u8).init(scratch);
    var pre_leaves = std.ArrayList(mutation.ControlledEntry).init(scratch);
    var pre_evidence = std.ArrayList(t.EvidenceRef).init(scratch);
    var op_before_blobs = [_]?t.EvidenceRef{null} ** operations;
    var op_inverse_spans = [_]?mutation.InverseSpan{null} ** operations;
    var intent_before_sha: ?[]const u8 = null;
    var batch_before_root: ?[]const u8 = null;

    if (mctx) |ctx| {
        for (normalized, unchanged[0..normalized.len], 0..) |*request, noop, idx| {
            if (noop) continue;
            switch (request.*) {
                .write => |*w| {
                    const obs = try p.unwrap(mutation.ObservedPath, mutation.observePath(scratch, bridge, w.path));
                    w.path = obs.path;
                    switch (w.precondition) {
                        .missing => {
                            if (obs.exists) return p.reject(.{ .code = .conflict, .message = try std.fmt.allocPrint(scratch, "{s}: target already exists", .{w.path}) });
                            try intent_paths.append(obs.path);
                            try pre_leaves.append(.{ .path = obs.path, .version = null });
                        },
                        .version => |v| {
                            if (!obs.exists or obs.version == null or !std.ascii.eqlIgnoreCase(obs.version.?, v)) {
                                return p.reject(.{ .code = .conflict, .message = try std.fmt.allocPrint(scratch, "{s}: stale source version", .{w.path}) });
                            }
                            try intent_paths.append(obs.path);
                            try pre_leaves.append(.{ .path = obs.path, .version = obs.version.? });
                        },
                    }
                },
                .delete => |*d| {
                    const obs = try p.unwrap(mutation.ObservedPath, mutation.observePath(scratch, bridge, d.path));
                    d.path = obs.path;
                    if (!obs.exists or obs.version == null or !std.ascii.eqlIgnoreCase(obs.version.?, d.expected_version)) {
                        return p.reject(.{ .code = .conflict, .message = try std.fmt.allocPrint(scratch, "{s}: stale delete target", .{d.path}) });
                    }
                    try intent_paths.append(obs.path);
                    try pre_leaves.append(.{ .path = obs.path, .version = obs.version.? });
                },
                .move => |*m| {
                    const obs_src = try p.unwrap(mutation.ObservedPath, mutation.observePath(scratch, bridge, m.path));
                    m.path = obs_src.path;
                    if (!obs_src.exists or obs_src.version == null or !std.ascii.eqlIgnoreCase(obs_src.version.?, m.expected_version)) {
                        return p.reject(.{ .code = .conflict, .message = try std.fmt.allocPrint(scratch, "{s}: stale move source", .{m.path}) });
                    }
                    const obs_dst = try p.unwrap(mutation.ObservedPath, mutation.observePath(scratch, bridge, m.destination));
                    m.destination = obs_dst.path;
                    if (obs_dst.exists) {
                        return p.reject(.{ .code = .conflict, .message = try std.fmt.allocPrint(scratch, "{s}: move destination exists", .{m.destination}) });
                    }
                    try intent_paths.append(obs_src.path);
                    try intent_paths.append(obs_dst.path);
                    try pre_leaves.append(.{ .path = obs_src.path, .version = obs_src.version.? });
                    try pre_leaves.append(.{ .path = obs_dst.path, .version = null });
                },
            }
            if (before_contents[idx]) |before_bytes| {
                const is_update_or_move = switch (request.*) {
                    .write => |w| w.precondition != .missing,
                    .move => true,
                    .delete => false,
                };
                if (is_update_or_move) {
                    const after_bytes = switch (request.*) {
                        .write => |w| w.content,
                        .move => |m| m.content,
                        .delete => unreachable,
                    };
                    const span = try mutation.computeInverseSpan(scratch, before_bytes, after_bytes);
                    if (span.before_b64.len <= mutation.inline_span_limit) {
                        op_inverse_spans[idx] = span;
                    }
                }
            }
        }

        if (intent_paths.items.len > 0) {
            const reserve_bytes: u64 = @as(u64, @intCast(source_bytes)) + 65536;
            try p.unwrap(void, mutation.reserveEvidence(scratch, bridge, reserve_bytes));
            for (normalized, unchanged[0..normalized.len], 0..) |request, noop, idx| {
                if (noop) continue;
                switch (request) {
                    .delete => |d| {
                        const blob = try p.unwrap(t.EvidenceRef, mutation.captureEvidence(scratch, bridge, d.path, d.expected_version));
                        op_before_blobs[idx] = blob;
                        try pre_evidence.append(blob);
                    },
                    .write => |w| if (w.precondition != .missing and op_inverse_spans[idx] == null) {
                        const blob = try p.unwrap(t.EvidenceRef, mutation.captureEvidence(scratch, bridge, w.path, before_hashes[idx].?));
                        op_before_blobs[idx] = blob;
                        try pre_evidence.append(blob);
                    },
                    .move => |m| if (op_inverse_spans[idx] == null) {
                        const blob = try p.unwrap(t.EvidenceRef, mutation.captureEvidence(scratch, bridge, m.path, m.expected_version));
                        op_before_blobs[idx] = blob;
                        try pre_evidence.append(blob);
                    },
                }
            }
            const before_sha = try mutation.computeStateDigest(scratch, ctx.seed, ctx.controlled);
            const batch_before = try mutation.computeMerkleRoot(scratch, pre_leaves.items);
            intent_before_sha = before_sha;
            batch_before_root = batch_before;
            try p.unwrap(void, mutation.registerIntent(scratch, bridge, intent_paths.items, before_sha, batch_before, pre_evidence.items));
        }
    }

    var receipts: [operations]Receipt = undefined;
    var stopped = false;
    var has_uncertain = false;
    var has_committed_or_partial = false;
    for (normalized, unchanged[0..normalized.len], counts[0..normalized.len], 0..) |request, noop, lines, index| {
        const paths = mutationPaths(request);
        const state: Receipt.State = blk: {
            if (stopped) break :blk .not_started;
            if (noop) break :blk .unchanged;
            const mut_res: t.Result(t.MutationOutput, t.OperationError) = switch (request) {
                .write => |w| switch (try fs_tools.casWrite(scratch, host.fs, w)) {
                    .ok => |v| .{ .ok = .{
                        .version = v.version,
                        .bytes = v.bytes,
                        .source_removed = false,
                        .destination_written = true,
                        .diagnostic = null,
                    } },
                    .err => |err| .{ .err = err },
                },
                .delete => |d| try fs_tools.casDelete(scratch, host.fs, d.path, d.expected_version),
                .move => |m| try fs_tools.casMove(scratch, host.fs, m),
            };
            switch (mut_res) {
                .ok => |outcome| {
                    const short_hash: ?[]const u8 = if (outcome.version) |v| try fs_tools.formatShortHash(scratch, v) else null;
                    stopped = outcome.diagnostic != null;
                    if (outcome.source_removed or outcome.destination_written or request == .write or request == .delete) {
                        has_committed_or_partial = true;
                    }
                    break :blk .{ .committed = .{ .line_counts = lines, .outcome = outcome, .short_hash = short_hash, .evidence_errors = .{} } };
                },
                .err => |err| {
                    stopped = true;
                    // These are the only typed errors that prove rejection. An
                    // IO, timeout, or cancellation may hide admitted effects.
                    break :blk switch (err.code) {
                        .conflict, .invalid_request, .unsupported, .denied, .limit => .{ .failed = boundedError(err) },
                        .io, .timeout, .cancelled => blk_uncertain: {
                            has_uncertain = true;
                            break :blk_uncertain .{ .uncertain = boundedError(err) };
                        },
                    };
                },
            }
        };
        receipts[index] = .{ .operation = index + 1, .paths = paths, .state = state };
    }

    if (mctx) |ctx| {
        if (intent_paths.items.len > 0 and has_committed_or_partial and !has_uncertain) {
            var settled_ops = std.ArrayList(mutation.PatchOpRecord).init(scratch);
            var post_leaf_updates = std.ArrayList(mutation.ControlledEntry).init(scratch);
            var prev_controlled = std.ArrayList(mutation.ControlledEntry).init(scratch);
            var post_controlled = std.ArrayList(mutation.ControlledEntry).init(scratch);

            for (normalized, receipts[0..normalized.len], 0..) |request, rec, idx| {
                const committed = switch (rec.state) {
                    .committed => |c| c,
                    else => continue,
                };
                switch (request) {
                    .write => |w| {
                        if (!committed.outcome.destination_written) continue;
                        const prev_c = mutation.lookupControlled(ctx.controlled, w.path);
                        try prev_controlled.append(.{ .path = w.path, .version = prev_c });
                        try post_controlled.append(.{ .path = w.path, .version = after_hashes[idx].? });
                        try post_leaf_updates.append(.{ .path = w.path, .version = after_hashes[idx].? });
                        try settled_ops.append(.{
                            .entry_index = idx,
                            .kind = if (w.precondition == .missing) .add else .update,
                            .path = w.path,
                            .before_version = before_hashes[idx],
                            .after_version = after_hashes[idx].?,
                            .destination_written = true,
                            .inverse_span = op_inverse_spans[idx],
                            .before_blob = op_before_blobs[idx],
                        });
                    },
                    .delete => |d| {
                        if (!committed.outcome.source_removed) continue;
                        const prev_c = mutation.lookupControlled(ctx.controlled, d.path);
                        try prev_controlled.append(.{ .path = d.path, .version = prev_c });
                        try post_controlled.append(.{ .path = d.path, .version = null });
                        try post_leaf_updates.append(.{ .path = d.path, .version = null });
                        try settled_ops.append(.{
                            .entry_index = idx,
                            .kind = .delete,
                            .path = d.path,
                            .before_version = d.expected_version,
                            .source_removed = true,
                            .before_blob = op_before_blobs[idx],
                        });
                    },
                    .move => |m| {
                        if (!committed.outcome.source_removed and !committed.outcome.destination_written) continue;
                        const src_prev_c = mutation.lookupControlled(ctx.controlled, m.path);
                        const dst_prev_c = mutation.lookupControlled(ctx.controlled, m.destination);
                        const src_post_v: ?[]const u8 = if (committed.outcome.source_removed) null else m.expected_version;
                        const dst_post_v: ?[]const u8 = if (committed.outcome.destination_written) after_hashes[idx].? else null;
                        try prev_controlled.append(.{ .path = m.path, .version = src_prev_c });
                        try prev_controlled.append(.{ .path = m.destination, .version = dst_prev_c });
                        try post_controlled.append(.{ .path = m.path, .version = src_post_v });
                        try post_controlled.append(.{ .path = m.destination, .version = dst_post_v });
                        try post_leaf_updates.append(.{ .path = m.path, .version = src_post_v });
                        try post_leaf_updates.append(.{ .path = m.destination, .version = dst_post_v });
                        try settled_ops.append(.{
                            .entry_index = idx,
                            .kind = .move,
                            .path = m.path,
                            .destination = m.destination,
                            .before_version = m.expected_version,
                            .after_version = if (committed.outcome.destination_written) after_hashes[idx].? else null,
                            .source_removed = committed.outcome.source_removed,
                            .destination_written = committed.outcome.destination_written,
                            .inverse_span = op_inverse_spans[idx],
                            .before_blob = op_before_blobs[idx],
                        });
                    },
                }
            }

            if (settled_ops.items.len > 0) {
                const post_leaves = try mutation.mergeControlled(scratch, pre_leaves.items, post_leaf_updates.items);
                const batch_after = try mutation.computeMerkleRoot(scratch, post_leaves);
                const next_controlled = try mutation.mergeControlled(scratch, ctx.controlled, post_controlled.items);
                const after_sha = try mutation.computeStateDigest(scratch, ctx.seed, next_controlled);

                mutation.sortEntries(prev_controlled.items);
                mutation.sortEntries(post_controlled.items);
                const manifest_bytes = try std.json.stringifyAlloc(scratch, mutation.ApplyPatchManifest{
                    .ops = settled_ops.items,
                    .prev_controlled = prev_controlled.items,
                    .post_controlled = post_controlled.items,
                    .batch_before_root = batch_before_root.?,
                    .batch_after_root = batch_after,
                }, .{});
                const manifest_ref = try p.unwrap(t.EvidenceRef, mutation.putEvidence(scratch, bridge, manifest_bytes));
                var all_evidence = std.ArrayList(t.EvidenceRef).init(scratch);
                try all_evidence.appendSlice(pre_evidence.items);
                try all_evidence.append(manifest_ref);
                try p.unwrap(void, mutation.submitCheckpoint(
                    scratch,
                    bridge,
                    intent_before_sha.?,
                    after_sha,
                    batch_before_root.?,
                    batch_after,
                    post_controlled.items,
                    all_evidence.items,
                ));
            }
        }
    }

    return std.json.stringifyAlloc(scratch, .{
        .complete = !stopped,
        .receipts = receipts[0..normalized.len],
        .replay_safe = false,
    }, .{});
}

const Paths = std.BoundedArray([]const u8, 2);
const Evidence = std.BoundedArray(t.OperationError, 2);

fn mutationPaths(request: t.FileMutation) Paths {
    return switch (request) {
        .write => |r| .{ .buffer = .{ r.path, undefined }, .len = 1 },
        .delete => |r| .{ .buffer = .{ r.path, undefined }, .len = 1 },
        .move => |r| .{ .buffer = .{ r.path, r.destination }, .len = 2 },
    };
}

fn boundedError(err: t.OperationError) t.OperationError {
    // WIT error messages are UTF-8 strings. Count scalars, not bytes.
    const utf8 = std.unicode.Utf8View.initUnchecked(err.message);
    var iter = utf8.iterator();
    var remaining: usize = 512;
    while (remaining != 0) : (remaining -= 1) {
        if (iter.nextCodepointSlice() == null) break;
    }
    return .{ .code = err.code, .message = err.message[0..iter.i] };
}

const Receipt = struct {
    operation: usize,
    paths: Paths,
    state: State,

    const State = union(enum) {
        not_started: void,
        unchanged: void,
        committed: struct {
            line_counts: LineCounts,
            outcome: t.MutationOutput,
            short_hash: ?[]const u8,
            evidence_errors: Evidence,
        },
        failed: t.OperationError,
        uncertain: t.OperationError,
    };

    pub fn jsonStringify(self: Receipt, json: anytype) !void {
        try json.beginObject();
        try json.objectField("operation");
        try json.write(self.operation);
        try json.objectField("paths");
        try json.write(self.paths.constSlice());
        try json.objectField("status");
        try json.write(@tagName(self.state));
        switch (self.state) {
            .not_started, .unchanged => {},
            .committed => |committed| {
                try json.objectField("line_counts");
                try json.write(committed.line_counts);
                try json.objectField("outcome");
                try json.write(.{
                    .file_hash = committed.short_hash,
                    .bytes = committed.outcome.bytes,
                    .source_removed = committed.outcome.source_removed,
                    .destination_written = committed.outcome.destination_written,
                    .diagnostic = committed.outcome.diagnostic,
                });
                try json.objectField("evidence_errors");
                try json.write(committed.evidence_errors.constSlice());
            },
            .failed, .uncertain => |err| {
                try json.objectField("error");
                try json.write(err);
            },
        }
        try json.endObject();
    }
};
