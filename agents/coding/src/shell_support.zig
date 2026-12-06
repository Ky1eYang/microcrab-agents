//! Call-scoped argument validation and failure translation for the shell tool.
const std = @import("std");
const types = @import("coding_abi").types;
const Allocator = std.mem.Allocator;

const max_arguments = 4_300_000;

pub const String = struct {
    value: []const u8,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!String {
        return switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
            .string, .allocated_string => |value| .{ .value = value },
            else => error.UnexpectedToken,
        };
    }
};

// Optional field, but an explicit null is not permitted by the tool schema.
pub const PresentString = struct {
    value: ?[]const u8 = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!PresentString {
        return .{ .value = (try String.jsonParse(allocator, source, options)).value };
    }
};

pub const PresentBool = struct {
    value: ?bool = null,

    pub fn jsonParse(_: Allocator, source: anytype, _: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!PresentBool {
        return switch (try source.next()) {
            .true => .{ .value = true },
            .false => .{ .value = false },
            else => error.UnexpectedToken,
        };
    }
};

pub const PresentStringList = struct {
    value: ?[]const []const u8 = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!PresentStringList {
        if (try source.next() != .array_begin) return error.UnexpectedToken;
        var list = std.ArrayListUnmanaged([]const u8){};
        while (true) {
            const token = try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?);
            switch (token) {
                .array_end => break,
                .string, .allocated_string => |item| try list.append(allocator, item),
                else => return error.UnexpectedToken,
            }
        }
        return .{ .value = try list.toOwnedSlice(allocator) };
    }
};

pub fn OptionalUnsigned(comptime T: type) type {
    return struct {
        value: ?T = null,

        pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            return .{ .value = (try Unsigned(T).jsonParse(allocator, source, options)).value };
        }
    };
}

// Zig's default integer decoder accepts strings and integral floats. Require a
// nonnegative JSON integer token (including for exact continuation identities).
pub fn Unsigned(comptime T: type) type {
    return struct {
        value: T,

        pub fn jsonParse(allocator: Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!@This() {
            const digits = switch (try source.nextAllocMax(allocator, options.allocate.?, options.max_value_len.?)) {
                .number, .allocated_number => |value| value,
                else => return error.UnexpectedToken,
            };
            for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidNumber;
            return .{ .value = try std.fmt.parseInt(T, digits, 10) };
        }
    };
}

pub fn parse(comptime T: type, scratch: Allocator, arguments: []const u8) types.Result(T, types.ToolFailure) {
    if (arguments.len > max_arguments) return .{ .err = invalid("argument byte limit exceeded") };
    const value = std.json.parseFromSliceLeaky(T, scratch, arguments, .{}) catch |err| return .{ .err = switch (err) {
        error.OutOfMemory => allocationFailed(),
        error.DuplicateField => invalid("duplicate argument field"),
        error.UnknownField => invalid("unknown argument field"),
        error.MissingField => invalid("missing required argument field"),
        error.UnexpectedToken => invalid("unexpected JSON value in arguments"),
        error.InvalidNumber, error.Overflow, error.InvalidCharacter => invalid("invalid unsigned integer argument"),
        else => invalid("malformed JSON arguments"),
    } };
    return .{ .ok = value };
}

pub fn checkString(value: []const u8, comptime limit: usize) ?types.ToolFailure {
    if (value.len > limit) return invalid(std.fmt.comptimePrint("string exceeds maximum {d} bytes", .{limit}));
    if (std.mem.indexOfScalar(u8, value, 0) != null) return invalid("string contains NUL");
    if (value.len == 0) return invalid("string must not be empty");
    return null;
}

pub fn checkOptionalString(value: ?[]const u8, comptime limit: usize) ?types.ToolFailure {
    if (value) |s| return checkString(s, limit);
    return null;
}

pub fn checkStringList(list: ?[]const []const u8, comptime max_items: usize, comptime max_bytes: usize) ?types.ToolFailure {
    const items = list orelse return null;
    if (items.len > max_items) return invalid("array exceeds maximum item count");
    for (items) |item| {
        if (checkString(item, max_bytes)) |failure| return failure;
    }
    return null;
}

pub fn rejectLeadingDash(value: []const u8, comptime field_name: []const u8) ?types.ToolFailure {
    if (value.len > 0 and value[0] == '-') {
        return invalid(field_name ++ " must not start with '-'");
    }
    return null;
}

pub fn failed(code: []const u8, message: []const u8) types.ToolFailure {
    return .{ .kind = .failed, .code = code, .message = message, .retryable = false };
}

pub fn allocationFailed() types.ToolFailure {
    return failed("failed", "tool allocation failed");
}

pub fn invalid(message: []const u8) types.ToolFailure {
    return failed("invalid_request", message);
}

pub fn hostFailure(err: types.HostError) types.ToolFailure {
    return switch (err.category) {
        .timeout => .{ .kind = .timeout, .code = "timeout", .message = err.message, .retryable = false },
        .cancelled => .{ .kind = .cancelled, .code = "cancelled", .message = err.message, .retryable = false },
        .permission => failed("denied", err.message),
        .not_found, .io => failed("io", err.message),
        .conflict, .unsupported => failed(@tagName(err.category), err.message),
    };
}
