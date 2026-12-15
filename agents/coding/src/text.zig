//! Coding text tools: validate and render here; Host `fs@0.2.0` owns effects and permissions.
const std = @import("std");
const types = @import("coding_abi").types;
const plan = @import("plan.zig");
const mutation = @import("mutation.zig");
const fs_tools = @import("fs_tools.zig");

pub fn needsToolCallFacts(name: []const u8) bool {
    return std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit");
}
const Allocator = std.mem.Allocator;
const ToolFailure = types.ToolFailure;
const Result = types.Result;

const max_bytes = 1_048_576;
const max_arguments = 4_300_000;
const max_lines = 10_000;
const max_results = 4096;
const max_replacements = 64;
const path_bytes = 4096;
const pattern_bytes = 1024;

/// Execute a Coding text or search tool against `host.fs` (`fs@0.2.0`), optional
/// `host.session` (`mutation::*`), and optional `host.path_separator` (default `"/"`).
pub fn invoke(scratch: Allocator, name: []const u8, arguments: []const u8, host: anytype, invocation: ?types.CallFacts) Result([]const u8, ToolFailure) {
    const facts = if (needsToolCallFacts(name)) blk: {
        const admitted = invocation orelse return .{ .err = planDenied("missing admitted invocation context") };
        const is_plan = if (admitted.admitted_mode) |mode| blk_mode: {
            if (std.mem.eql(u8, mode, "plan")) break :blk_mode true;
            if (std.mem.eql(u8, mode, "build")) break :blk_mode false;
            return .{ .err = invalidFacts("UnknownInvocationMode") };
        } else false;
        if (!plan.validSessionId(admitted.session_id)) return .{ .err = invalidFacts("InvalidInvocationSession") };
        break :blk if (is_plan) admitted else null;
    } else null;
    return invokeInner(scratch, name, arguments, host, facts) catch .{ .err = allocation_failure };
}

fn invalidFacts(message: []const u8) ToolFailure {
    return .{ .kind = .failed, .code = "failed", .message = message, .retryable = false };
}

fn planDenied(message: []const u8) ToolFailure {
    return operationFailure(.{ .code = .denied, .message = message });
}

const allocation_failure: ToolFailure = .{
    .kind = .failed,
    .code = "failed",
    .message = "text tool allocation failed",
    .retryable = false,
};

pub fn operationFailure(err: types.OperationError) ToolFailure {
    return .{
        .kind = switch (err.code) {
            .timeout => .timeout,
            .cancelled => .cancelled,
            else => .failed,
        },
        .code = @tagName(err.code),
        .message = err.message,
        .retryable = false,
    };
}

fn sessionFailure(err: types.SessionError) ToolFailure {
    return .{
        .kind = switch (err.code) {
            .cancelled => .cancelled,
            else => .failed,
        },
        .code = @tagName(err.code),
        .message = err.message,
        .retryable = false,
    };
}

pub fn invalid(message: []const u8) ToolFailure {
    return operationFailure(.{ .code = .invalid_request, .message = message });
}

fn replyLimit() ToolFailure {
    return operationFailure(.{ .code = .limit, .message = "Host reply exceeds the text tool output limit" });
}

const String = struct {
    value: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!String {
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            .string, .allocated_string => |value| .{ .value = value },
            else => error.UnexpectedToken,
        };
    }
};

const PresentString = struct {
    value: ?[]const u8 = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!PresentString {
        return .{ .value = (try String.jsonParse(allocator, source, options)).value };
    }
};

const Unsigned = struct {
    value: u64,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Unsigned {
        const digits = switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            .number, .allocated_number => |value| value,
            else => return error.UnexpectedToken,
        };
        if (digits.len > 20) return error.Overflow;
        for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
        return .{ .value = try std.fmt.parseInt(u64, digits, 10) };
    }
};

const ReadArgs = struct {
    path: String,
    offset_line: Unsigned = .{ .value = 1 },
    max_lines: Unsigned = .{ .value = 200 },
    max_bytes: Unsigned = .{ .value = 65536 },
};
const GlobArgs = struct {
    root: String,
    pattern: String,
    include_hidden: bool = false,
    ignored_list: []const String,
    include_directories: bool = false,
    max_results: Unsigned = .{ .value = 100 },
};
const GrepArgs = struct {
    root: String,
    pattern: String,
    include_glob: PresentString = .{},
    case_sensitive: bool = true,
    literal: bool = false,
    max_matches: Unsigned = .{ .value = 100 },
    max_bytes: Unsigned = .{ .value = 65536 },
};
const WriteArgs = struct { path: String, content: String };
const EditArgs = struct {
    path: String,
    expected_hash: String,
    old_string: String,
    new_string: String,
    replace_all: bool = false,
};
const Replacement = struct { old_string: String, new_string: String, replace_all: bool = false };
const Replacements = struct {
    values: std.BoundedArray(Replacement, max_replacements),

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Replacements {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var values: std.BoundedArray(Replacement, max_replacements) = .{};
        while (try source.peekNextTokenType() != .array_end) {
            if (values.len == max_replacements) return error.LengthMismatch;
            values.appendAssumeCapacity(try std.json.innerParse(Replacement, allocator, source, options));
        }
        _ = try source.next();
        if (values.len == 0) return error.LengthMismatch;
        return .{ .values = values };
    }
};
const PatchArgs = struct { path: String, expected_hash: String, replacements: Replacements };

fn parse(comptime T: type, scratch: Allocator, arguments: []const u8) Allocator.Error!Result(T, ToolFailure) {
    const value = std.json.parseFromSliceLeaky(T, scratch, arguments, .{}) catch |err| return .{ .err = invalid(switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateField => "duplicate argument field",
        error.UnknownField => "unknown argument field",
        error.MissingField => "missing required argument field",
        error.UnexpectedToken => "unexpected JSON value in arguments",
        error.LengthMismatch => "patch requires 1..=64 replacements",
        error.InvalidNumber, error.Overflow, error.InvalidCharacter => "invalid unsigned integer argument",
        else => "malformed JSON arguments",
    }) };
    return .{ .ok = value };
}

fn checkString(value: []const u8, comptime limit: usize, nonempty: bool) ?ToolFailure {
    if (value.len > limit) return invalid(std.fmt.comptimePrint("string exceeds maximum {d} bytes", .{limit}));
    if (std.mem.indexOfScalar(u8, value, 0) != null) return invalid("string contains NUL");
    if (nonempty and value.len == 0) return invalid("string must not be empty");
    return null;
}

fn checkRange(value: u64, comptime max: u64) ?ToolFailure {
    if (value < 1 or value > max) return invalid(std.fmt.comptimePrint("numeric argument must be between 1 and {d}", .{max}));
    return null;
}

const invalid_digest: ToolFailure = invalid("expected_hash must resolve to the exact file hash");

fn json(scratch: Allocator, value: anytype) Allocator.Error!Result([]const u8, ToolFailure) {
    return .{ .ok = try std.json.stringifyAlloc(scratch, value, .{}) };
}

fn hostPathSep(host: anytype) []const u8 {
    if (comptime hasField(@TypeOf(host), "path_separator")) return host.path_separator;
    return "/";
}

fn invokeInner(scratch: Allocator, name: []const u8, arguments: []const u8, host: anytype, facts: ?types.CallFacts) Allocator.Error!Result([]const u8, ToolFailure) {
    if (arguments.len > max_arguments) return .{ .err = invalid("argument byte limit exceeded") };
    const Tool = enum { read, glob, grep, write, edit, patch };
    switch (std.meta.stringToEnum(Tool, name) orelse return .{ .err = invalid("unknown tool") }) {
        .read => {
            const a = switch (try parse(ReadArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| return .{ .err = err },
            };
            if (checkString(a.path.value, path_bytes, true) orelse checkRange(a.offset_line.value, std.math.maxInt(u64)) orelse
                checkRange(a.max_lines.value, max_lines) orelse checkRange(a.max_bytes.value, max_bytes)) |err| return .{ .err = err };
            const output = switch (try fs_tools.readFilePaged(scratch, host.fs, a.path.value, a.offset_line.value, a.max_lines.value, a.max_bytes.value)) {
                .ok => |out| out,
                .err => |err| return .{ .err = operationFailure(err) },
            };
            if (output.content.len > a.max_bytes.value or output.file_hash.len > 64) return .{ .err = replyLimit() };
            const line_count = countLines(output.content);
            if (line_count > a.max_lines.value) return .{ .err = replyLimit() };
            var numbered = std.ArrayList(u8).init(scratch);
            defer numbered.deinit();
            try numbered.ensureTotalCapacityPrecise(output.content.len + line_count * 21);
            var remaining = output.content;
            var number = output.start_line;
            while (remaining.len != 0) : (number +|= 1) {
                const end = if (std.mem.indexOfScalar(u8, remaining, '\n')) |lf| lf + 1 else remaining.len;
                try numbered.writer().print("{d}\t{s}", .{ number, remaining[0..end] });
                remaining = remaining[end..];
            }
            return json(scratch, .{
                .content = numbered.items,
                .start_line = output.start_line,
                .next_line = output.next_line,
                .truncated = output.truncated,
                .file_hash = output.file_hash,
            });
        },
        .glob => {
            const a = switch (try parse(GlobArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| {
                    if (std.mem.eql(u8, err.message, "missing required argument field") or
                        std.mem.eql(u8, err.message, "unexpected JSON value in arguments"))
                        return .{ .err = invalid("glob requires root and pattern strings and a resolved ignored_list array; supply a list explicitly (use [] to disable filtering) if the default is unavailable") };
                    return .{ .err = err };
                },
            };
            if (checkString(a.root.value, path_bytes, true) orelse checkString(a.pattern.value, pattern_bytes, true) orelse
                checkRange(a.max_results.value, max_results)) |err| return .{ .err = err };
            if (a.ignored_list.len > 4096) return .{ .err = invalid("ignored_list exceeds 4096 paths") };
            const ignored_list = try scratch.alloc([]const u8, a.ignored_list.len);
            for (a.ignored_list, ignored_list) |item, *slot| {
                if (checkString(item.value, path_bytes, true)) |err| return .{ .err = err };
                slot.* = item.value;
            }
            const output = switch (try fs_tools.runGlob(scratch, host.fs, .{
                .root = a.root.value,
                .pattern = a.pattern.value,
                .include_hidden = a.include_hidden,
                .include_directories = a.include_directories,
                .max_results = a.max_results.value,
            }, ignored_list, hostPathSep(host))) {
                .ok => |out| out,
                .err => |err| return .{ .err = operationFailure(err) },
            };
            return renderGlob(scratch, output, a.max_results.value);
        },
        .grep => {
            const a = switch (try parse(GrepArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| return .{ .err = err },
            };
            if (checkString(a.root.value, path_bytes, true) orelse checkString(a.pattern.value, pattern_bytes, true)) |err| return .{ .err = err };
            if (a.include_glob.value) |g| if (checkString(g, pattern_bytes, true)) |err| return .{ .err = err };
            if (checkRange(a.max_matches.value, max_results) orelse checkRange(a.max_bytes.value, max_bytes)) |err| return .{ .err = err };
            const output = switch (try fs_tools.runGrep(scratch, host.fs, .{
                .root = a.root.value,
                .pattern = a.pattern.value,
                .include_glob = a.include_glob.value,
                .case_sensitive = a.case_sensitive,
                .literal = a.literal,
                .max_matches = a.max_matches.value,
                .max_bytes = a.max_bytes.value,
            }, hostPathSep(host))) {
                .ok => |out| out,
                .err => |err| return .{ .err = operationFailure(err) },
            };
            return renderGrep(scratch, output, a.max_matches.value, @intCast(a.max_bytes.value));
        },
        .write => {
            const a = switch (try parse(WriteArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| return .{ .err = err },
            };
            if (checkString(a.path.value, path_bytes, true) orelse checkString(a.content.value, max_bytes, false)) |err| return .{ .err = err };
            const output = switch (try writeFile(scratch, host, a.path.value, a.content.value, facts)) {
                .ok => |out| out,
                .err => |err| return .{ .err = err },
            };
            return committedJson(scratch, .{
                .file_hash = try fs_tools.formatShortHash(scratch, output.version),
                .bytes = output.bytes,
            });
        },
        .edit => {
            const a = switch (try parse(EditArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| return .{ .err = err },
            };
            return replace(scratch, host, a.path.value, a.expected_hash.value, &.{.{ .old_string = a.old_string, .new_string = a.new_string, .replace_all = a.replace_all }}, facts, "edit");
        },
        .patch => {
            const a = switch (try parse(PatchArgs, scratch, arguments)) {
                .ok => |args| args,
                .err => |err| return .{ .err = err },
            };
            return replace(scratch, host, a.path.value, a.expected_hash.value, a.replacements.values.constSlice(), null, "patch");
        },
    }
}

fn renderGlob(scratch: Allocator, output: types.GlobOutput, limit: u64) Allocator.Error!Result([]const u8, ToolFailure) {
    if (output.entries.len > limit) return .{ .err = replyLimit() };
    const Kind = @TypeOf(@as(types.GlobEntry, undefined).kind);
    const Group = struct { kind: Kind, path: []const []const u8 };
    const kinds = [_]Kind{ .file, .directory, .symlink };
    const paths = try scratch.alloc([]const u8, output.entries.len);
    defer scratch.free(paths);
    var groups: std.BoundedArray(Group, kinds.len) = .{};
    var remaining = paths;
    var budget: usize = max_bytes * 3;
    for (kinds) |kind| {
        var written: usize = 0;
        for (output.entries) |entry| {
            if (entry.kind != kind) continue;
            if (entry.path.len > budget) return .{ .err = replyLimit() };
            budget -= entry.path.len;
            remaining[written] = entry.path;
            written += 1;
        }
        if (written == 0) continue;
        groups.appendAssumeCapacity(.{ .kind = kind, .path = remaining[0..written] });
        remaining = remaining[written..];
    }
    return .{ .ok = try std.json.stringifyAlloc(scratch, .{
        .groups = groups.constSlice(),
        .truncated = output.truncated,
        .scan_incomplete = output.scan_incomplete,
    }, .{ .emit_null_optional_fields = false }) };
}

test "glob JSON keeps complete responses stable and explains incomplete scans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    var result = types.GlobOutput{ .entries = &.{}, .truncated = false };
    try std.testing.expectEqualStrings("{\"groups\":[],\"truncated\":false}", (try renderGlob(scratch, result, 1)).ok);
    result.scan_incomplete = .{ .reason = .entries, .limit = 16_384, .observed = 16_385 };
    const partial = try std.json.parseFromSliceLeaky(std.json.Value, scratch, (try renderGlob(scratch, result, 1)).ok, .{});
    try std.testing.expect(!partial.object.get("truncated").?.bool);
    const detail = partial.object.get("scan_incomplete").?.object;
    try std.testing.expectEqualStrings("entries", detail.get("reason").?.string);
    try std.testing.expectEqual(16_384, detail.get("limit").?.integer);
    try std.testing.expectEqual(16_385, detail.get("observed").?.integer);
    try std.testing.expect(std.mem.indexOf(u8, detail.get("guidance").?.string, "root") != null);
}

fn renderGrep(scratch: Allocator, output: types.GrepOutput, limit: u64, bytes: usize) Allocator.Error!Result([]const u8, ToolFailure) {
    if (output.matches.len > limit) return .{ .err = replyLimit() };
    var budget = bytes;
    var rendered_bytes: usize = 0;
    for (output.matches) |m| {
        const min_path_bytes = m.path.len / 3 + @intFromBool(m.path.len % 3 != 0);
        if (min_path_bytes > budget) return .{ .err = replyLimit() };
        budget -= min_path_bytes;
        if (m.text.len > budget) return .{ .err = replyLimit() };
        budget -= m.text.len;
        rendered_bytes += m.path.len + m.text.len;
    }
    var rendered = std.ArrayList(u8).init(scratch);
    defer rendered.deinit();
    try rendered.ensureTotalCapacityPrecise(rendered_bytes + 23 * output.matches.len);
    for (output.matches, 0..) |m, i| {
        if (i != 0) try rendered.append('\n');
        try rendered.writer().print("{s}:{d}:{s}", .{ m.path, m.line, m.text });
    }
    return json(scratch, .{ .content = rendered.items, .matches = output.matches, .truncated = output.truncated });
}

fn countLines(bytes: []const u8) usize {
    return std.mem.count(u8, bytes, "\n") + @intFromBool(bytes.len != 0 and bytes[bytes.len - 1] != '\n');
}

fn refreshPlan(scratch: Allocator, host: anytype, path: []const u8, pre_version: []const u8, refreshed: []const u8) Allocator.Error!Result(types.WriteOutput, ToolFailure) {
    return switch (try fs_tools.casWrite(scratch, host.fs, .{
        .path = path,
        .content = refreshed,
        .precondition = .{ .version = pre_version },
    })) {
        .ok => |output| .{ .ok = output },
        .err => |err| blk: {
            var failure = operationFailure(err);
            failure.message = std.fmt.allocPrint(scratch, "content write succeeded; PLAN metadata refresh failed: {s}", .{err.message}) catch
                "content write succeeded; PLAN metadata refresh failed";
            break :blk .{ .err = failure };
        },
    };
}

const PlanOwnership = struct {
    verified: plan.Verified,
    allow_other_session: bool,
};

fn sanitizeConfirmationReason(scratch: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out = std.ArrayList(u8).init(scratch);
    for (raw) |ch| {
        if (out.items.len >= 1024) break;
        if (ch < 0x20 or ch == 0x7f) {
            try out.append(' ');
        } else {
            try out.append(ch);
        }
    }
    var end = out.items.len;
    while (end > 0 and (out.items[end - 1] & 0xC0) == 0x80) : (end -= 1) {}
    if (end > 0 and std.unicode.utf8ByteSequenceLength(out.items[end - 1]) catch 1 > out.items.len - (end - 1)) {
        end -= 1;
    }
    return out.items[0..end];
}

fn planOwnership(
    scratch: Allocator,
    bridge: anytype,
    path: []const u8,
    original: []const u8,
    facts: types.CallFacts,
) Allocator.Error!Result(PlanOwnership, ToolFailure) {
    const parsed = plan.inspect(scratch, original) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedHeader => return .{ .err = planDenied("existing Markdown has no valid PLAN ownership metadata") },
    };
    const verified: plan.Verified = .{
        .body = parsed.body,
        .edited_at_unix_ms = parsed.edited_at_unix_ms,
    };
    if (std.mem.eql(u8, parsed.owner_session_id, facts.session_id)) {
        return .{ .ok = .{ .verified = verified, .allow_other_session = false } };
    }
    const raw_reason = try std.fmt.allocPrint(
        scratch,
        "PLAN file '{s}' is owned by another Session ({s}); confirm editing across Sessions",
        .{ path, parsed.owner_session_id },
    );
    const reason = try sanitizeConfirmationReason(scratch, raw_reason);
    return switch (mutation.confirmConditional(scratch, bridge, "coding.plan.other-session", reason)) {
        .ok => |approved| if (approved)
            .{ .ok = .{ .verified = verified, .allow_other_session = true } }
        else
            .{ .err = planDenied("plan frontmatter belongs to a different Session") },
        .err => |err| if (err.code == .denied)
            .{ .err = planDenied("plan frontmatter belongs to a different Session") }
        else
            .{ .err = sessionFailure(err) },
    };
}

fn preparePlan(scratch: Allocator, content: []const u8, facts: types.CallFacts) Allocator.Error!Result(plan.Prepared, ToolFailure) {
    const prepared = plan.prepare(scratch, content, facts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedHeader => return .{ .err = invalid("PLAN requires a complete Markdown frontmatter block with top-level fields") },
    };
    if (prepared.refreshed.len > max_bytes or countLines(prepared.refreshed) > max_lines)
        return .{ .err = invalid("plan including updated metadata exceeds edit limits") };
    return .{ .ok = prepared };
}

fn hasField(comptime T: type, comptime field_name: []const u8) bool {
    const info = @typeInfo(T);
    const base = if (info == .Pointer) info.Pointer.child else T;
    return @typeInfo(base) == .Struct and @hasField(base, field_name);
}

fn sessionBridge(host: anytype) if (hasField(@TypeOf(host), "session")) @TypeOf(host.session) else mutation.LiveSession {
    if (comptime hasField(@TypeOf(host), "session")) return host.session;
    return .{};
}

fn probeMutationContext(scratch: Allocator, host: anytype) Result(?mutation.SessionContext, ToolFailure) {
    if (comptime !hasField(@TypeOf(host), "session") and !std.meta.hasFn(@TypeOf(host), "stat") and @TypeOf(host) == struct {}) {
        return .{ .ok = null };
    }
    const bridge = sessionBridge(host);
    return switch (mutation.probeSession(scratch, bridge)) {
        .ok => |ctx| .{ .ok = ctx },
        .err => |err| .{ .err = operationFailure(err) },
    };
}

fn writeFile(scratch: Allocator, host: anytype, path: []const u8, content: []const u8, facts: ?types.CallFacts) Allocator.Error!Result(types.WriteOutput, ToolFailure) {
    const mctx = switch (probeMutationContext(scratch, host)) {
        .ok => |ctx| ctx,
        .err => |err| return .{ .err = err },
    };
    const bridge = sessionBridge(host);
    const prepared = if (facts) |admitted| blk: {
        if (!plan.markdownPath(path)) return .{ .err = planDenied("PLAN write requires a .md path") };
        break :blk switch (try preparePlan(scratch, content, admitted)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
    } else null;

    if (mctx) |ctx| {
        const obs = switch (mutation.observePath(scratch, bridge, path)) {
            .ok => |v| v,
            .err => |err| {
                if (err.code == .limit) {
                    return .{ .err = invalid("overwrite of existing file exceeding 1 MiB is rejected to preserve reversibility") };
                }
                return .{ .err = operationFailure(err) };
            },
        };
        var allow_other_session = false;
        if (obs.exists) {
            if (obs.bytes > max_bytes) {
                return .{ .err = invalid("overwrite of existing file exceeding 1 MiB is rejected to preserve reversibility") };
            }
            const observed_read = switch (try fs_tools.readFileCompleteText(scratch, host.fs, obs.path)) {
                .ok => |out| out,
                .err => |read_err| {
                    if (read_err.code == .invalid_request) {
                        return .{ .err = invalid("overwrite of non-UTF-8 existing file is rejected to preserve reversibility") };
                    }
                    if (read_err.code == .limit) {
                        return .{ .err = invalid("overwrite of existing file exceeding 1 MiB or 10000 lines is rejected to preserve reversibility") };
                    }
                    return .{ .err = operationFailure(read_err) };
                },
            };
            if (obs.version == null or !std.ascii.eqlIgnoreCase(obs.version.?, observed_read.version)) {
                return .{ .err = operationFailure(.{ .code = .conflict, .message = "file content changed before write; retry write" }) };
            }
            if (facts) |admitted| {
                const ownership = switch (try planOwnership(scratch, bridge, path, observed_read.raw_content, admitted)) {
                    .ok => |value| value,
                    .err => |denied| return .{ .err = denied },
                };
                allow_other_session = ownership.allow_other_session;
                if (admitted.observed_at_unix_ms <= ownership.verified.edited_at_unix_ms) {
                    return .{ .err = operationFailure(.{ .code = .conflict, .message = "PLAN overwrite requires a newer invocation timestamp" }) };
                }
            }
        }

        const final_bytes = if (prepared) |value| value.refreshed else content;
        const final_version = try mutation.sha256Hex(scratch, final_bytes);
        const reserve_bytes: u64 = (if (obs.exists) obs.bytes else 0) + 4096;
        switch (mutation.reserveEvidence(scratch, bridge, reserve_bytes)) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }

        var evidence_refs = std.BoundedArray(types.EvidenceRef, 2){};
        var before_blob: ?types.EvidenceRef = null;
        if (obs.exists) {
            const captured = switch (mutation.captureEvidence(scratch, bridge, obs.path, obs.version.?)) {
                .ok => |ref| ref,
                .err => |err| return .{ .err = operationFailure(err) },
            };
            before_blob = captured;
            evidence_refs.appendAssumeCapacity(captured);
        }

        const prev_ctrl = mutation.lookupControlled(ctx.controlled, obs.path);
        const prev_controlled = &[_]mutation.ControlledEntry{.{ .path = obs.path, .version = prev_ctrl }};
        const post_controlled = &[_]mutation.ControlledEntry{.{ .path = obs.path, .version = final_version }};
        const manifest_bytes = try std.json.stringifyAlloc(scratch, mutation.WriteManifest{
            .path = obs.path,
            .existed = obs.exists,
            .before_version = if (obs.exists) obs.version.? else null,
            .after_version = final_version,
            .before_blob = before_blob,
            .plan_facts = if (facts) |admitted| .{
                .session_id = admitted.session_id,
                .observed_at_unix_ms = admitted.observed_at_unix_ms,
                .allow_other_session = allow_other_session,
            } else null,
            .prev_controlled = prev_controlled,
            .post_controlled = post_controlled,
        }, .{});
        const manifest_ref = switch (mutation.putEvidence(scratch, bridge, manifest_bytes)) {
            .ok => |ref| ref,
            .err => |err| return .{ .err = operationFailure(err) },
        };
        evidence_refs.appendAssumeCapacity(manifest_ref);

        const before_sha256 = try mutation.computeStateDigest(scratch, ctx.seed, ctx.controlled);
        const next_controlled = try mutation.mergeControlled(scratch, ctx.controlled, post_controlled);
        const after_sha256 = try mutation.computeStateDigest(scratch, ctx.seed, next_controlled);

        switch (mutation.registerIntent(scratch, bridge, &.{obs.path}, before_sha256, null, evidence_refs.constSlice())) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }

        const first_content = if (prepared) |value| value.content else content;
        const first_out = switch (try fs_tools.casWrite(scratch, host.fs, .{
            .path = obs.path,
            .content = first_content,
            .precondition = if (obs.exists) .{ .version = obs.version.? } else .missing,
        })) {
            .ok => |out| out,
            .err => |err| return .{ .err = operationFailure(err) },
        };
        const final_output = if (prepared) |value| switch (try refreshPlan(scratch, host, obs.path, first_out.version, value.refreshed)) {
            .ok => |out| out,
            .err => |err| return .{ .err = err },
        } else first_out;

        switch (mutation.submitCheckpoint(scratch, bridge, before_sha256, after_sha256, null, null, post_controlled, evidence_refs.constSlice())) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }
        return .{ .ok = final_output };
    }

    const existing = switch (try fs_tools.statVersion(scratch, host.fs, path)) {
        .ok => |v| v,
        .err => |err| return .{ .err = operationFailure(err) },
    };
    const precondition: types.WritePrecondition = if (existing) |cur| blk: {
        if (facts) |admitted| {
            const original = switch (try fs_tools.readFileCompleteText(scratch, host.fs, path)) {
                .ok => |out| out,
                .err => |read_err| return .{ .err = operationFailure(read_err) },
            };
            const ownership = switch (try planOwnership(scratch, bridge, path, original.raw_content, admitted)) {
                .ok => |value| value,
                .err => |denied| return .{ .err = denied },
            };
            if (admitted.observed_at_unix_ms <= ownership.verified.edited_at_unix_ms)
                return .{ .err = operationFailure(.{ .code = .conflict, .message = "PLAN overwrite requires a newer invocation timestamp" }) };
        }
        break :blk .{ .version = cur.version };
    } else .missing;

    const first_content = if (prepared) |value| value.content else content;
    const first_out = switch (try fs_tools.casWrite(scratch, host.fs, .{
        .path = path,
        .content = first_content,
        .precondition = precondition,
    })) {
        .ok => |out| out,
        .err => |err| return .{ .err = operationFailure(err) },
    };
    if (prepared) |value| return refreshPlan(scratch, host, path, first_out.version, value.refreshed);
    return .{ .ok = first_out };
}

fn committedJson(scratch: Allocator, value: anytype) Result([]const u8, ToolFailure) {
    if (value.file_hash.len > 64) return .{ .err = operationFailure(.{ .code = .limit, .message = "write succeeded; Host file hash exceeds the text tool output limit" }) };
    return json(scratch, value) catch .{ .err = .{
        .kind = .failed,
        .code = "failed",
        .message = "write succeeded; could not encode the result",
        .retryable = false,
    } };
}

fn replace(scratch: Allocator, host: anytype, path: []const u8, expected: []const u8, replacements: []const Replacement, facts: ?types.CallFacts, tool_name: []const u8) Allocator.Error!Result([]const u8, ToolFailure) {
    if (checkString(path, path_bytes, true)) |err| return .{ .err = err };
    if (facts != null and !plan.markdownPath(path)) return .{ .err = planDenied("PLAN edit requires a .md path") };
    if (!fs_tools.validExpectedHash(expected)) return .{ .err = invalid_digest };
    for (replacements) |r| {
        if (checkString(r.old_string.value, max_bytes, true) orelse checkString(r.new_string.value, max_bytes, false)) |err| return .{ .err = err };
    }
    const mctx = switch (probeMutationContext(scratch, host)) {
        .ok => |ctx| ctx,
        .err => |err| return .{ .err = err },
    };
    const bridge = sessionBridge(host);
    const original = switch (try fs_tools.readFileCompleteText(scratch, host.fs, path)) {
        .ok => |out| out,
        .err => |err| {
            if (err.code == .limit or err.code == .invalid_request) {
                return .{ .err = invalid("edit requires a complete bounded read; file exceeds edit limits") };
            }
            return .{ .err = operationFailure(err) };
        },
    };
    if (!fs_tools.matchesExpectedHash(original.version, expected)) return .{ .err = operationFailure(.{
        .code = .conflict,
        .message = "file content changed since expected_hash; reread the file before retrying",
    }) };

    const ownership = if (facts) |admitted| switch (try planOwnership(scratch, bridge, path, original.raw_content, admitted)) {
        .ok => |value| value,
        .err => |err| return .{ .err = err },
    } else null;
    const verified = if (ownership) |o| o.verified else null;
    const body = if (verified) |header| header.body else original.raw_content;

    var workspace: LiteralWorkspace = .{};
    defer workspace.deinit(scratch);
    var buffers: [2]std.ArrayListUnmanaged(u8) = .{ .{}, .{} };
    defer for (&buffers) |*buffer| buffer.deinit(scratch);
    var counts: std.BoundedArray(usize, max_replacements) = .{};
    var added: usize = 0;
    var removed: usize = 0;
    var content = body;
    for (replacements, 0..) |r, i| {
        const old = r.old_string.value;
        const new = r.new_string.value;
        const buffer = &buffers[i % 2];
        const count = switch (try workspace.replace(scratch, content, old, new, r.replace_all, buffer)) {
            .ok => |count| count,
            .err => |reason| return .{ .err = invalid(try std.fmt.allocPrint(scratch, "replacement step {d}: {s}", .{ i + 1, reason })) },
        };
        content = buffer.items;
        counts.appendAssumeCapacity(count);
        if (!std.mem.eql(u8, old, new)) {
            added += countLines(new) * count;
            removed += countLines(old) * count;
        }
    }
    if (std.mem.eql(u8, body, content)) return json(scratch, .{
        .file_hash = original.file_hash,
        .bytes = original.raw_content.len,
        .changed = false,
        .replacement_counts = counts.constSlice(),
    });
    const prepared = if (verified) |header| blk: {
        if (facts.?.observed_at_unix_ms < header.edited_at_unix_ms)
            return .{ .err = operationFailure(.{ .code = .conflict, .message = "PLAN edit cannot move the recorded timestamp backward" }) };
        const next = try std.mem.concat(scratch, u8, &.{ original.raw_content[0 .. original.raw_content.len - body.len], content });
        break :blk switch (try preparePlan(scratch, next, facts.?)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
    } else null;

    if (mctx) |ctx| {
        const obs = switch (mutation.observePath(scratch, bridge, path)) {
            .ok => |v| v,
            .err => |err| return .{ .err = operationFailure(err) },
        };
        if (!obs.exists or obs.version == null or !std.ascii.eqlIgnoreCase(obs.version.?, original.version)) {
            return .{ .err = operationFailure(.{
                .code = .conflict,
                .message = "file content changed before edit; reread the file before retrying",
            }) };
        }
        const final_bytes = if (prepared) |value| value.refreshed else content;
        const final_version = try mutation.sha256Hex(scratch, final_bytes);
        const span = try mutation.computeInverseSpan(scratch, original.raw_content, final_bytes);

        const reserve_bytes: u64 = (if (span.before_b64.len > mutation.inline_span_limit) original.raw_content.len else span.before_b64.len) + 4096;
        switch (mutation.reserveEvidence(scratch, bridge, reserve_bytes)) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }

        var evidence_refs = std.BoundedArray(types.EvidenceRef, 2){};
        var inline_span: ?mutation.InverseSpan = span;
        var before_blob: ?types.EvidenceRef = null;
        if (span.before_b64.len > mutation.inline_span_limit) {
            const captured = switch (mutation.captureEvidence(scratch, bridge, obs.path, obs.version.?)) {
                .ok => |ref| ref,
                .err => |err| return .{ .err = operationFailure(err) },
            };
            before_blob = captured;
            inline_span = null;
            evidence_refs.appendAssumeCapacity(captured);
        }

        const prev_ctrl = mutation.lookupControlled(ctx.controlled, obs.path);
        const prev_controlled = &[_]mutation.ControlledEntry{.{ .path = obs.path, .version = prev_ctrl }};
        const post_controlled = &[_]mutation.ControlledEntry{.{ .path = obs.path, .version = final_version }};
        const manifest_bytes = try std.json.stringifyAlloc(scratch, mutation.EditManifest{
            .tool = tool_name,
            .path = obs.path,
            .before_version = obs.version.?,
            .after_version = final_version,
            .inverse_span = inline_span,
            .before_blob = before_blob,
            .plan_facts = if (facts) |admitted| .{
                .session_id = admitted.session_id,
                .observed_at_unix_ms = admitted.observed_at_unix_ms,
                .allow_other_session = if (ownership) |o| o.allow_other_session else false,
            } else null,
            .prev_controlled = prev_controlled,
            .post_controlled = post_controlled,
        }, .{});
        const manifest_ref = switch (mutation.putEvidence(scratch, bridge, manifest_bytes)) {
            .ok => |ref| ref,
            .err => |err| return .{ .err = operationFailure(err) },
        };
        evidence_refs.appendAssumeCapacity(manifest_ref);

        const before_sha256 = try mutation.computeStateDigest(scratch, ctx.seed, ctx.controlled);
        const next_controlled = try mutation.mergeControlled(scratch, ctx.controlled, post_controlled);
        const after_sha256 = try mutation.computeStateDigest(scratch, ctx.seed, next_controlled);

        switch (mutation.registerIntent(scratch, bridge, &.{obs.path}, before_sha256, null, evidence_refs.constSlice())) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }

        const first_content = if (prepared) |value| value.content else content;
        const first_out = switch (try fs_tools.casWrite(scratch, host.fs, .{
            .path = obs.path,
            .content = first_content,
            .precondition = .{ .version = original.version },
        })) {
            .ok => |value| value,
            .err => |err| return .{ .err = operationFailure(err) },
        };
        const output = if (prepared) |value| switch (try refreshPlan(scratch, host, obs.path, first_out.version, value.refreshed)) {
            .ok => |out| out,
            .err => |err| return .{ .err = err },
        } else first_out;

        switch (mutation.submitCheckpoint(scratch, bridge, before_sha256, after_sha256, null, null, post_controlled, evidence_refs.constSlice())) {
            .ok => {},
            .err => |err| return .{ .err = operationFailure(err) },
        }
        return committedJson(scratch, .{
            .file_hash = try fs_tools.formatShortHash(scratch, output.version),
            .bytes = output.bytes,
            .changed = true,
            .replacement_counts = counts.constSlice(),
            .lines_added = added,
            .lines_removed = removed,
        });
    }

    const first_content = if (prepared) |value| value.content else content;
    const first_out = switch (try fs_tools.casWrite(scratch, host.fs, .{
        .path = path,
        .content = first_content,
        .precondition = .{ .version = original.version },
    })) {
        .ok => |value| value,
        .err => |err| return .{ .err = operationFailure(err) },
    };
    const output = if (prepared) |value| switch (try refreshPlan(scratch, host, path, first_out.version, value.refreshed)) {
        .ok => |out| out,
        .err => |err| return .{ .err = err },
    } else first_out;
    return committedJson(scratch, .{
        .file_hash = try fs_tools.formatShortHash(scratch, output.version),
        .bytes = output.bytes,
        .changed = true,
        .replacement_counts = counts.constSlice(),
        .lines_added = added,
        .lines_removed = removed,
    });
}

/// Shared literal replacement, also usable for exact unified-patch hunks.
pub const LiteralWorkspace = struct {
    prefix: std.ArrayListUnmanaged(u32) = .{},

    pub fn deinit(self: *LiteralWorkspace, scratch: Allocator) void {
        self.prefix.deinit(scratch);
    }

    pub fn replace(self: *LiteralWorkspace, scratch: Allocator, content: []const u8, old: []const u8, new: []const u8, replace_all: bool, output: *std.ArrayListUnmanaged(u8)) Allocator.Error!Result(usize, []const u8) {
        if (old.len == 0) return .{ .err = "old_string must not be empty" };
        if (old.len > content.len) return .{ .err = "old_string was not found (zero literal matches)" };
        if (content.len > max_bytes) return .{ .err = "replacement exceeds the file byte limit" };
        var matches = MatchIterator{ .needle = old, .content = content };
        if (old.len > 4) {
            try self.prefix.resize(scratch, old.len);
            const prefix = self.prefix.items;
            prefix[0] = 0;
            var matched: u32 = 0;
            for (old[1..], 1..) |byte, i| {
                while (matched != 0 and old[matched] != byte) matched = prefix[matched - 1];
                if (old[matched] == byte) matched += 1;
                prefix[i] = matched;
            }
            matches.prefix = prefix;
        }
        const start = matches;
        var count: usize = 0;
        var end: usize = 0;
        while (matches.next()) |at| {
            if (at < end) return .{ .err = "old_string has overlapping matches; provide larger exact context" };
            end = at + old.len;
            count += 1;
        }
        if (count == 0) return .{ .err = "old_string was not found (zero literal matches)" };
        if (!replace_all and count != 1) return .{ .err = try std.fmt.allocPrint(scratch, "old_string is ambiguous: {d} matches; provide unique context or set replace_all=true", .{count}) };

        const unchanged = content.len - old.len * count;
        const added = std.math.mul(usize, new.len, count) catch return .{ .err = "replacement byte size overflow" };
        const size = std.math.add(usize, unchanged, added) catch return .{ .err = "replacement byte size overflow" };
        if (size > max_bytes) return .{ .err = "replacement exceeds the file byte limit" };
        try output.ensureTotalCapacity(scratch, size);
        output.clearRetainingCapacity();
        matches = start;
        end = 0;
        while (matches.next()) |at| {
            output.appendSliceAssumeCapacity(content[end..at]);
            output.appendSliceAssumeCapacity(new);
            end = at + old.len;
        }
        output.appendSliceAssumeCapacity(content[end..]);
        return .{ .ok = count };
    }
};

const MatchIterator = struct {
    needle: []const u8,
    content: []const u8,
    prefix: []const u32 = &.{},
    cursor: usize = 0,
    matched: usize = 0,

    fn next(self: *MatchIterator) ?usize {
        if (self.prefix.len == 0) {
            const at = std.mem.indexOfPos(u8, self.content, self.cursor, self.needle) orelse return null;
            self.cursor = at + 1;
            return at;
        }
        while (self.cursor < self.content.len) {
            const byte = self.content[self.cursor];
            self.cursor += 1;
            while (self.matched != 0 and self.needle[self.matched] != byte) self.matched = self.prefix[self.matched - 1];
            if (self.needle[self.matched] == byte) self.matched += 1;
            if (self.matched == self.needle.len) {
                self.matched = self.prefix[self.matched - 1];
                return self.cursor - self.needle.len;
            }
        }
        return null;
    }
};

test {
    _ = @import("text_test.zig");
}
