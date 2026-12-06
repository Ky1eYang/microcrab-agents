//! Bounded JSON decoding, CDP payload validation, accessibility tree projection,
//! screenshot header inspection, and URL/reference validation for Browser.
const std = @import("std");
const cdp = @import("cdp_envelope.zig");
const endpoint = @import("endpoint.zig");
const network = @import("network_capture.zig");
const webmcp = @import("webmcp.zig");
const obs = @import("observation.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Error = obs.Error;

pub const CaptureClip = struct { x: f64, y: f64, width: f64, height: f64, scale: f64 };

pub const DecodeError = error{ InvalidCdpMessage, DecodeByteBudgetExceeded, DecodeTokenBudgetExceeded } || Allocator.Error;
pub const DecodeBudget = struct {
    bytes: usize = obs.max_decode_bytes,
    tokens: usize = obs.max_decode_tokens,

    pub fn next(self: *DecodeBudget, alloc: Allocator, scanner: *std.json.Scanner) DecodeError!std.json.Token {
        if (self.tokens == 0) return error.DecodeTokenBudgetExceeded;
        self.tokens -= 1;
        // Complete input belongs to the same arena. Unescaped strings and
        // numbers need no additional copy; the scanner validates UTF-8.
        return scanner.nextAlloc(alloc, .alloc_if_needed) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InvalidCdpMessage,
        };
    }
};

pub const FieldBudget = struct {
    remaining: usize = obs.max_result_field_bytes,
    escaped_remaining: usize = 24 * 1024,
    truncated: bool = false,

    pub fn copy(self: *FieldBudget, alloc: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const cap = @min(self.remaining, obs.max_field_bytes, text.len);
        var escaped: usize = 0;
        var len: usize = 0;
        while (len < cap) : (len += 1) {
            const cost: usize = switch (text[len]) {
                0...31 => 6, // conservative JSON escape bound
                '"', '\\' => 2,
                else => 1,
            };
            if (escaped + cost > self.escaped_remaining) break;
            escaped += cost;
        }
        if (len < text.len) {
            self.truncated = true;
            while (len > 0 and (text[len] & 0xc0) == 0x80) {
                len -= 1;
                escaped -= 1;
            }
        }
        self.remaining -= len;
        self.escaped_remaining -= escaped;
        return alloc.dupe(u8, text[0..len]);
    }
};

pub fn validKey(key: []const u8) bool {
    if (key.len == 1 and key[0] >= ' ' and key[0] <= '~') return true;
    for (obs.named_keys) |named| if (std.mem.eql(u8, key, named)) return true;
    return false;
}

pub fn validRef(ref: []const u8) bool {
    if (ref.len != 32) return false;
    for (ref) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

pub fn validNavigationUrl(url: []const u8) bool {
    if (url.len > obs.max_navigation_url_bytes) return false;
    if (!std.mem.startsWith(u8, url, "http://") and !std.mem.startsWith(u8, url, "https://")) return false;
    const base = url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
    for (url) |c| switch (c) {
        0...32, 127, '\\' => return false,
        else => {},
    };
    _ = endpoint.parse(base) catch return false;
    return true;
}

pub fn validNetworkPrefix(value: []const u8) bool {
    return value.len <= network.max_filter and validNavigationUrl(value);
}

pub fn allowedHistoryUrl(url: []const u8) bool {
    return std.mem.eql(u8, url, "about:blank") or validNavigationUrl(url);
}

pub fn validConnectionId(id: []const u8) bool {
    if (id.len == 0 or id.len > obs.max_connection_bytes) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub fn historyEntryId(entry: Value) Error!i32 {
    if (entry != .object) return error.InvalidCdpMessage;
    const id = jsonInteger(entry.object.get("id") orelse return error.InvalidCdpMessage) orelse return error.InvalidCdpMessage;
    if (id <= 0 or id > std.math.maxInt(i32)) return error.InvalidCdpMessage;
    return @intCast(id);
}

pub fn jsonInteger(value: Value) ?i64 {
    if (value != .number_string or !std.json.isNumberFormattedLikeAnInteger(value.number_string)) return null;
    return std.fmt.parseInt(i64, value.number_string, 10) catch null;
}

pub fn stringField(value: Value, name: []const u8) ?[]const u8 {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .string) field.string else null;
}

pub fn checkedId(value: Value, name: []const u8) ?[]const u8 {
    const id = stringField(value, name) orelse return null;
    if (id.len == 0 or id.len > obs.max_cdp_identifier_bytes) return null;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.' and c != ':') return null;
    return id;
}

pub fn arrayField(value: Value, name: []const u8) ?[]const Value {
    if (value != .object) return null;
    const field = value.object.get(name) orelse return null;
    return if (field == .array) field.array.items else null;
}

pub fn objectField(value: Value, key: []const u8) ?Value {
    if (value != .object) return null;
    const child = value.object.get(key) orelse return null;
    return if (child == .object) child else null;
}

pub fn singleton(a: Allocator, key: []const u8, value: []const u8) Error!Value {
    var result = std.json.ObjectMap.init(a);
    try result.put(key, .{ .string = value });
    return .{ .object = result };
}

pub fn checkedOutcome(a: Allocator, data: Value, allowed: []const []const u8, fallback: Error) Error!Value {
    const outcome = stringField(data, "outcome") orelse return fallback;
    for (allowed) |expected| {
        if (std.mem.eql(u8, outcome, expected)) return singleton(a, "outcome", expected);
    }
    return fallback;
}

pub fn safeProjection(a: Allocator, data: Value, row_cap: usize) Error!Value {
    const rows = arrayField(data, "rows") orelse return error.InvalidCdpMessage;
    if (rows.len > row_cap) return error.InvalidCdpMessage;
    const coverage = stringField(data, "coverage") orelse return error.InvalidCdpMessage;
    if (!std.mem.eql(u8, coverage, "more") and !std.mem.eql(u8, coverage, "depth_limit") and !std.mem.eql(u8, coverage, "end_of_scope")) return error.InvalidCdpMessage;
    var result = (try singleton(a, "representation", "light_dom_semantic")).object;
    try result.put("coverage", .{ .string = coverage });
    const cursor = data.object.get("continuation") orelse return error.InvalidCdpMessage;
    if (cursor != .null and (cursor != .string or !validRef(cursor.string))) return error.InvalidCdpMessage;
    if (std.mem.eql(u8, coverage, "more") and cursor == .null) return error.InvalidCdpMessage;
    if (cursor != .null) try result.put("continuation", cursor);
    const limited = data.object.get("presentationLimited") orelse return error.InvalidCdpMessage;
    if (limited != .bool) return error.InvalidCdpMessage;
    try result.put("presentation_limited", limited);
    var output = std.json.Array.init(a);
    var fields = FieldBudget{};
    for (rows) |row| {
        const kind = stringField(row, "r") orelse return error.InvalidCdpMessage;
        if (kind.len == 0) return error.InvalidCdpMessage;
        var line = (try singleton(a, "role", try fields.copy(a, kind))).object;
        for ([_][]const u8{ "n", "g", "v", "d" }, [_][]const u8{ "name", "group", "value", "detail" }) |source, dest| {
            const text = stringField(row, source) orelse continue;
            if (text.len != 0) try line.put(dest, .{ .string = try fields.copy(a, text) });
        }
        if (row.object.get("gi")) |group_value| {
            const group = jsonInteger(group_value) orelse return error.InvalidCdpMessage;
            if (group < 0 or group > std.math.maxInt(u31)) return error.InvalidCdpMessage;
            if (group != 0) try line.put("group_index", group_value);
        }
        if (stringField(row, "ref")) |id| {
            if (!validRef(id)) return error.InvalidCdpMessage;
            try line.put("ref", .{ .string = id });
        }
        if (arrayField(row, "s")) |flags| {
            if (flags.len > 12) return error.InvalidCdpMessage;
            if (flags.len != 0) {
                var safe = std.json.Array.init(a);
                for (flags) |flag| {
                    if (flag != .string or flag.string.len > 24) return error.InvalidCdpMessage;
                    try safe.append(flag);
                }
                try line.put("states", .{ .array = safe });
            }
        }
        try output.append(.{ .object = line });
    }
    try result.put("rows", .{ .array = output });
    const source_truncated: Value = data.object.get("fieldsTruncated") orelse .{ .bool = false };
    if (source_truncated != .bool) return error.InvalidCdpMessage;
    try result.put("fields_truncated", .{ .bool = fields.truncated or source_truncated.bool });
    return .{ .object = result };
}

fn viewportNumber(viewport: Value, key: []const u8) Error!f64 {
    const field = viewport.object.get(key) orelse return error.ScreenshotGeometryUnavailable;
    if (field != .number_string) return error.ScreenshotGeometryUnavailable;
    const number = std.fmt.parseFloat(f64, field.number_string) catch return error.ScreenshotGeometryUnavailable;
    if (!std.math.isFinite(number)) return error.ScreenshotGeometryUnavailable;
    return number;
}

pub fn screenshotClip(metrics: Value, options: obs.ScreenshotOptions) Error!CaptureClip {
    const viewport = objectField(metrics, "cssVisualViewport") orelse return error.ScreenshotGeometryUnavailable;
    // Capture clips use document-relative DIPs, while these metrics use CSS
    // pixels. Require both scales to be known and neutral. Device pixel ratio
    // is not browser zoom and affects only the final output pixel dimensions.
    if (try viewportNumber(viewport, "scale") != 1 or try viewportNumber(viewport, "zoom") != 1) return error.ScreenshotGeometryUnavailable;
    const x = try viewportNumber(viewport, "pageX");
    const y = try viewportNumber(viewport, "pageY");
    const width = try viewportNumber(viewport, "clientWidth");
    const height = try viewportNumber(viewport, "clientHeight");
    // Do not pass anomalous geometry into Chromium's finite-precision
    // compositor. Reject rather than clamp or substitute document dimensions.
    const max_viewport_side = 16 * 1024;
    const max_document_edge = 1 << 24;
    const scale = options.scale orelse 1;
    if (x < 0 or y < 0 or width * scale < 1 or height * scale < 1 or
        width > max_viewport_side or height > max_viewport_side or
        x + width > max_document_edge or y + height > max_document_edge) return error.ScreenshotGeometryUnavailable;
    const clip = options.clip orelse obs.Clip{ .x = 0, .y = 0, .width = width, .height = height };
    // Compare against the remaining space from both sides instead of adding
    // edges: a tiny positive x must not disappear when width equals the viewport.
    if (clip.x > width - clip.width or clip.width > width - clip.x or
        clip.y > height - clip.height or clip.height > height - clip.y) return error.ScreenshotClipOutOfBounds;
    if (clip.width * scale * clip.height * scale > 16 * 1024 * 1024) return error.InvalidScreenshotOptions;
    return .{ .x = x + clip.x, .y = y + clip.y, .width = clip.width, .height = clip.height, .scale = scale };
}

pub fn projectTree(output: Allocator, scratch: Allocator, tree: Value) Error!obs.Snapshot {
    const raw = arrayField(tree, "nodes") orelse return error.InvalidCdpMessage;
    const count = @min(raw.len, obs.max_nodes);
    var indexes = std.StringHashMap(usize).init(scratch);
    for (raw, 0..) |node, i| {
        const id = checkedId(node, "nodeId") orelse return error.InvalidCdpMessage;
        const entry = try indexes.getOrPut(id);
        if (entry.found_existing) return error.InvalidCdpMessage;
        entry.value_ptr.* = i;
    }
    var budget = FieldBudget{};
    const nodes = try output.alloc(obs.Node, count);
    errdefer output.free(nodes);
    var written: usize = 0;
    errdefer for (nodes[0..written]) |node| {
        output.free(node.role);
        output.free(node.name);
        output.free(node.value);
        output.free(node.description);
    };
    for (raw[0..count], nodes, 0..) |source, *node, i| {
        const ignored = source.object.get("ignored") orelse return error.InvalidCdpMessage;
        if (ignored != .bool) return error.InvalidCdpMessage;
        var parent: ?usize = null;
        if (source.object.get("parentId")) |field| {
            if (field != .string) return error.InvalidCdpMessage;
            if (indexes.get(field.string)) |p| {
                if (p == i) return error.InvalidCdpMessage;
                if (p < count) parent = p;
            }
        }
        const role = try budget.copy(output, try axText(scratch, source, "role"));
        errdefer output.free(role);
        const name = try budget.copy(output, try axText(scratch, source, "name"));
        errdefer output.free(name);
        const value = try budget.copy(output, try axText(scratch, source, "value"));
        errdefer output.free(value);
        const description = try budget.copy(output, try axText(scratch, source, "description"));
        node.* = .{ .parent_index = parent, .ignored = ignored.bool, .role = role, .name = name, .value = value, .description = description };
        written += 1;
    }
    return .{ .nodes = nodes, .omitted_nodes = raw.len - count, .fields_truncated = budget.truncated };
}

pub fn decodeScreenshot(alloc: Allocator, result: Value) Error![]const u8 {
    const data = stringField(result, "data") orelse return error.InvalidScreenshot;
    const decoder = std.base64.standard.Decoder;
    const length = decoder.calcSizeForSlice(data) catch return error.InvalidScreenshot;
    if (length > obs.max_jpeg_bytes) return error.ScreenshotTooLarge;
    if (length < 4) return error.InvalidScreenshot;
    const jpeg = try alloc.alloc(u8, length);
    errdefer alloc.free(jpeg);
    decoder.decode(jpeg, data) catch return error.InvalidScreenshot;
    if (!std.mem.startsWith(u8, jpeg, "\xff\xd8") or !std.mem.endsWith(u8, jpeg, "\xff\xd9")) return error.InvalidScreenshot;
    return jpeg;
}

const base64_alphabet = blk: {
    var table = [_]bool{false} ** 256;
    for ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/") |c| table[c] = true;
    break :blk table;
};

fn validBase64Body(body: []const u8) bool {
    var i: usize = 0;
    while (i + 4 <= body.len) : (i += 4) {
        if (!base64_alphabet[body[i]] or
            !base64_alphabet[body[i + 1]] or
            !base64_alphabet[body[i + 2]] or
            !base64_alphabet[body[i + 3]]) return false;
    }
    while (i < body.len) : (i += 1) {
        if (!base64_alphabet[body[i]]) return false;
    }
    return true;
}

const HeaderParse = union(enum) {
    dimensions: obs.JpegDimensions,
    need_more,
    invalid,
};

fn parseJpegDimensionsBounded(jpeg: []const u8) HeaderParse {
    if (jpeg.len < 2) return .need_more;
    if (!std.mem.startsWith(u8, jpeg, "\xff\xd8")) return .invalid;
    var offset: usize = 2;
    while (offset < jpeg.len) {
        if (jpeg[offset] != 0xff) return .invalid;
        while (offset < jpeg.len and jpeg[offset] == 0xff) offset += 1;
        if (jpeg.len - offset < 3) return .need_more;
        const marker = jpeg[offset];
        offset += 1;
        if (marker == 0xda or marker == 0xd9 or marker == 0) return .invalid;
        const length = std.mem.readInt(u16, jpeg[offset..][0..2], .big);
        if (length < 2) return .invalid;
        if (length > jpeg.len - offset) return .need_more;
        switch (marker) {
            0xc0...0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => {
                if (length < 8) return .invalid;
                const height = std.mem.readInt(u16, jpeg[offset + 3 ..][0..2], .big);
                const width = std.mem.readInt(u16, jpeg[offset + 5 ..][0..2], .big);
                if (width == 0 or height == 0) return .invalid;
                return .{ .dimensions = .{ .width = width, .height = height } };
            },
            else => offset += length,
        }
    }
    return .need_more;
}

pub fn jpegDimensions(jpeg: []const u8) ?obs.JpegDimensions {
    return switch (parseJpegDimensionsBounded(jpeg)) {
        .dimensions => |dims| dims,
        .need_more, .invalid => null,
    };
}

/// Validates a borrowed Base64 JPEG string without decoding or re-encoding the
/// full payload: checks bounds, Base64 body characters + EOI tail (`\xff\xd9`),
/// and incrementally decodes only the JPEG header prefix needed to find SOF.
pub fn validateScreenshotCapture(alloc: Allocator, result: Value) Error!obs.ScreenshotCapture {
    const data = stringField(result, "data") orelse return error.InvalidScreenshot;
    const decoder = std.base64.standard.Decoder;
    const length = decoder.calcSizeForSlice(data) catch return error.InvalidScreenshot;
    if (length > obs.max_jpeg_bytes) return error.ScreenshotTooLarge;
    if (length < 4 or data.len < 8) return error.InvalidScreenshot;

    const tail_start = data.len - 8;
    const tail_len = decoder.calcSizeForSlice(data[tail_start..]) catch return error.InvalidScreenshot;
    var tail_buf: [6]u8 = undefined;
    decoder.decode(tail_buf[0..tail_len], data[tail_start..]) catch return error.InvalidScreenshot;
    if (!std.mem.endsWith(u8, tail_buf[0..tail_len], "\xff\xd9")) return error.InvalidScreenshot;

    if (!validBase64Body(data[0..tail_start])) return error.InvalidScreenshot;

    const prefix_b64: usize = @min(data.len, 4096);
    var decoded = try alloc.alloc(u8, decoder.calcSizeForSlice(data[0..prefix_b64]) catch return error.InvalidScreenshot);
    defer alloc.free(decoded);
    decoder.decode(decoded, data[0..prefix_b64]) catch return error.InvalidScreenshot;

    var decoded_len = decoded.len;
    var prev_b64: usize = prefix_b64;
    while (true) {
        switch (parseJpegDimensionsBounded(decoded[0..decoded_len])) {
            .dimensions => |dims| return .{
                .base64 = data,
                .bytes = length,
                .width = dims.width,
                .height = dims.height,
            },
            .invalid => return error.InvalidScreenshot,
            .need_more => {
                if (prev_b64 >= data.len) return error.InvalidScreenshot;
                const next_b64 = @min(data.len, prev_b64 * 2);
                const extra_len = decoder.calcSizeForSlice(data[prev_b64..next_b64]) catch return error.InvalidScreenshot;
                const grown = try alloc.alloc(u8, decoded_len + extra_len);
                @memcpy(grown[0..decoded_len], decoded[0..decoded_len]);
                alloc.free(decoded);
                decoded = grown;
                decoder.decode(decoded[decoded_len .. decoded_len + extra_len], data[prev_b64..next_b64]) catch return error.InvalidScreenshot;
                decoded_len += extra_len;
                prev_b64 = next_b64;
            },
        }
    }
}

pub fn parseWebMcpArguments(alloc: Allocator, bytes: []const u8) DecodeError!Value {
    var budget = DecodeBudget{ .bytes = webmcp.max_args_bytes, .tokens = 1024 };
    return parseJson(alloc, bytes, &budget);
}

pub fn parseJson(alloc: Allocator, bytes: []const u8, budget: *DecodeBudget) DecodeError!Value {
    if (bytes.len > budget.bytes) return error.DecodeByteBudgetExceeded;
    budget.bytes -= bytes.len;
    var scanner = std.json.Scanner.initCompleteInput(alloc, bytes);
    defer scanner.deinit();
    const root = (try readJson(alloc, &scanner, budget, 0)) orelse return error.InvalidCdpMessage;
    if ((try budget.next(alloc, &scanner)) != .end_of_document) return error.InvalidCdpMessage;
    return root;
}

// Zig 0.13's dynamic Value parser overwrites duplicate keys regardless of
// ParseOptions. Use the stdlib tokenizer, but reject duplicate object keys and
// bound recursion ourselves before inspecting any envelope or discovery URL.
fn readJson(alloc: Allocator, scanner: *std.json.Scanner, budget: *DecodeBudget, depth: usize) DecodeError!?Value {
    if (depth > cdp.max_json_depth) return error.InvalidCdpMessage;
    const token = try budget.next(alloc, scanner);
    return switch (token) {
        .string, .allocated_string => |s| .{ .string = s },
        .number, .allocated_number => |n| .{ .number_string = n },
        .true => .{ .bool = true },
        .false => .{ .bool = false },
        .null => .null,
        .array_end => null,
        .array_begin => blk: {
            var items = std.json.Array.init(alloc);
            while (try readJson(alloc, scanner, budget, depth + 1)) |item| try items.append(item);
            break :blk .{ .array = items };
        },
        .object_begin => blk: {
            var fields = std.json.ObjectMap.init(alloc);
            while (true) {
                const token_key = try budget.next(alloc, scanner);
                if (token_key == .object_end) break;
                const key = switch (token_key) {
                    .string, .allocated_string => |s| s,
                    else => return error.InvalidCdpMessage,
                };
                const entry = try fields.getOrPut(key);
                if (entry.found_existing) return error.InvalidCdpMessage;
                entry.value_ptr.* = (try readJson(alloc, scanner, budget, depth + 1)) orelse return error.InvalidCdpMessage;
            }
            break :blk .{ .object = fields };
        },
        else => error.InvalidCdpMessage,
    };
}

fn axText(scratch: Allocator, value: Value, key: []const u8) Error![]const u8 {
    const wrapped = value.object.get(key) orelse return "";
    if (wrapped != .object) return error.InvalidCdpMessage;
    const field = wrapped.object.get("value") orelse return "";
    return switch (field) {
        .string, .number_string => |text| text,
        .bool => |boolean| if (boolean) "true" else "false",
        .integer, .float => std.json.stringifyAlloc(scratch, field, .{}),
        .null => "",
        else => error.InvalidCdpMessage,
    };
}
