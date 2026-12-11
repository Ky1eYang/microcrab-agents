//! Preserve author frontmatter and manage the two values used by PLAN writes.
const std = @import("std");
const CallFacts = @import("coding_abi").types.CallFacts;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const bom = "\xef\xbb\xbf";

pub fn validSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return false;
    for (id) |ch| if (std.ascii.isControl(ch)) return false;
    return true;
}

pub fn markdownPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".md");
}

const Line = struct {
    raw: []const u8,
    text: []const u8,

    fn take(rest: *[]const u8) Line {
        const lf = std.mem.indexOfScalar(u8, rest.*, '\n');
        const raw = rest.*[0..if (lf) |n| n + 1 else rest.len];
        rest.* = rest.*[raw.len..];
        return .{ .raw = raw, .text = std.mem.trimRight(u8, raw, "\r\n") };
    }
};

const Key = enum { session_id, edited_at_unix_ms };
const Field = struct { key: ?Key, value: []const u8 };
const ParseError = error{MalformedHeader} || Allocator.Error;

fn field(scratch: Allocator, line: []const u8) ParseError!Field {
    const quote = line[0];
    const separator = if (quote == '"' or quote == '\'') blk: {
        var i: usize = 1;
        while (i < line.len) : (i += 1) {
            if (quote == '"' and line[i] == '\\') {
                i += 1;
                continue;
            }
            if (line[i] != quote) continue;
            if (quote == '\'' and i + 1 < line.len and line[i + 1] == quote) {
                i += 1;
                continue;
            }
            const suffix = std.mem.trimLeft(u8, line[i + 1 ..], " \t");
            if (suffix.len == 0 or suffix[0] != ':') return error.MalformedHeader;
            break :blk line.len - suffix.len;
        }
        return error.MalformedHeader;
    } else std.mem.indexOfScalar(u8, line, ':') orelse return error.MalformedHeader;
    const name = std.mem.trimRight(u8, line[0..separator], " \t");
    if (name.len == 0 or separator + 1 < line.len and line[separator + 1] != ' ' and line[separator + 1] != '\t')
        return error.MalformedHeader;
    const key = switch (quote) {
        '"' => try string(scratch, name),
        '\'' => name[1 .. name.len - 1],
        else => blk: {
            if (std.mem.indexOfScalar(u8, "?&*!{}[],|>%@#`", quote) != null or eq(u8, name, "<<"))
                return error.MalformedHeader;
            break :blk name;
        },
    };
    return .{
        .key = std.meta.stringToEnum(Key, key),
        .value = std.mem.trim(u8, line[separator + 1 ..], " \t"),
    };
}

fn string(scratch: Allocator, value: []const u8) ParseError![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"') return error.MalformedHeader;
    return std.json.parseFromSliceLeaky([]const u8, scratch, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.MalformedHeader,
    };
}

const Header = struct {
    bom_bytes: []const u8,
    opening: []const u8 = "",
    fields: []const u8 = "",
    closing: []const u8 = "",
    body: []const u8,

    fn parse(content: []const u8) error{MalformedHeader}!Header {
        const prefix = if (std.mem.startsWith(u8, content, bom)) bom else "";
        const body = content[prefix.len..];
        var rest = body;
        const first = Line.take(&rest);
        var header: Header = .{ .bom_bytes = prefix, .body = body };
        if (!eq(u8, std.mem.trimRight(u8, first.text, " \t"), "---") or first.raw.len == first.text.len)
            return header;
        header.opening = first.raw;
        const fields = rest;
        while (rest.len != 0) {
            const start = rest;
            const line = Line.take(&rest);
            const marker = std.mem.trimRight(u8, line.text, " \t");
            if (eq(u8, marker, "---") or eq(u8, marker, "...")) {
                header.fields = fields[0 .. fields.len - start.len];
                header.closing = line.raw;
                header.body = rest;
                return header;
            }
        }
        return error.MalformedHeader;
    }
};

const Fields = struct {
    rest: []const u8,
    preceding_key: bool = false,

    const Entry = struct {
        line: Line,
        field: ?Field = null,
        continuation: bool = false,
    };

    fn next(self: *Fields, scratch: Allocator) ParseError!?Entry {
        if (self.rest.len == 0) return null;
        const line = Line.take(&self.rest);
        const trimmed = std.mem.trimLeft(u8, line.text, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') return .{ .line = line };
        if (trimmed.len != line.text.len or std.mem.startsWith(u8, trimmed, "- ")) {
            if (!self.preceding_key) return error.MalformedHeader;
            return .{ .line = line, .continuation = true };
        }
        const item = try field(scratch, line.text);
        self.preceding_key = true;
        return .{ .line = line, .field = item };
    }
};

pub const Verified = struct {
    body: []const u8,
    edited_at_unix_ms: u64,
};

pub const Parsed = struct {
    owner_session_id: []const u8,
    body: []const u8,
    edited_at_unix_ms: u64,
};

pub fn inspect(scratch: Allocator, content: []const u8) ParseError!Parsed {
    if (std.mem.indexOfScalar(u8, content, 0) != null) return error.MalformedHeader;
    const header = try Header.parse(content);
    var fields: Fields = .{ .rest = header.fields };
    var owner: ?[]const u8 = null;
    var time: ?u64 = null;
    var managed = false;
    while (try fields.next(scratch)) |entry| {
        if (entry.continuation and managed) return error.MalformedHeader;
        const item = entry.field orelse continue;
        managed = item.key != null;
        switch (item.key orelse continue) {
            .session_id => {
                if (owner != null) return error.MalformedHeader;
                owner = try string(scratch, item.value);
            },
            .edited_at_unix_ms => {
                if (time != null) return error.MalformedHeader;
                const digits = try string(scratch, item.value);
                if (digits.len == 0 or digits.len > 20) return error.MalformedHeader;
                for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.MalformedHeader;
                time = std.fmt.parseInt(u64, digits, 10) catch return error.MalformedHeader;
            },
        }
    }
    const id = owner orelse return error.MalformedHeader;
    const edited_at_unix_ms = time orelse return error.MalformedHeader;
    return .{ .owner_session_id = id, .body = header.body, .edited_at_unix_ms = edited_at_unix_ms };
}

// PLAN permissions are based on the stored fields and the admitted Session.
// These fields provide no proof against actors already authorized to edit the file.
pub fn verify(scratch: Allocator, content: []const u8, session_id: []const u8) (ParseError || error{OtherSession})!Verified {
    const parsed = try inspect(scratch, content);
    if (!eq(u8, parsed.owner_session_id, session_id)) return error.OtherSession;
    return .{ .body = parsed.body, .edited_at_unix_ms = parsed.edited_at_unix_ms };
}

pub const Prepared = struct {
    content: []const u8,
    refreshed: []const u8,
};

// The first write has no Session claim. If the follow-up cannot commit, PLAN
// access fails closed until the partial write is reconciled.
pub fn prepare(scratch: Allocator, content: []const u8, facts: CallFacts) ParseError!Prepared {
    const header = try Header.parse(content);
    var clean = std.ArrayList(u8).init(scratch);
    const newline = if (std.mem.endsWith(u8, header.opening, "\r\n")) "\r\n" else "\n";
    try clean.appendSlice(header.bom_bytes);
    try clean.appendSlice(header.opening);
    const insert_at = clean.items.len;
    var fields: Fields = .{ .rest = header.fields };
    var managed = false;
    while (try fields.next(scratch)) |entry| {
        if (entry.field) |item| managed = item.key != null;
        if (entry.field != null and managed or entry.continuation and managed) continue;
        try clean.appendSlice(entry.line.raw);
    }
    try clean.appendSlice(header.closing);
    try clean.appendSlice(header.body);

    var refreshed = std.ArrayList(u8).init(scratch);
    try refreshed.appendSlice(clean.items[0..insert_at]);
    if (header.opening.len == 0) try refreshed.appendSlice("---\n");
    try refreshed.appendSlice("session_id: ");
    try std.json.stringify(facts.session_id, .{}, refreshed.writer());
    try refreshed.writer().print("{s}edited_at_unix_ms: \"{d}\"{s}", .{ newline, facts.observed_at_unix_ms, newline });
    if (header.opening.len == 0) try refreshed.appendSlice("---\n");
    try refreshed.appendSlice(clean.items[insert_at..]);
    return .{ .content = try clean.toOwnedSlice(), .refreshed = try refreshed.toOwnedSlice() };
}
