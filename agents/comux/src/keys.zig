//! Unified terminal key-name encoder (Ctrl+c, Enter, Up, Tab, F1..F12, Alt+x, etc.).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const MAX_KEYS: usize = 256;

pub const KeyError = error{
    TooManyKeys,
    EmptyKey,
    UnsupportedKey,
    OutOfMemory,
};

pub fn encodeKeys(scratch: Allocator, keys: []const []const u8) KeyError![]u8 {
    if (keys.len > MAX_KEYS) return KeyError.TooManyKeys;
    var out = std.ArrayList(u8).init(scratch);
    for (keys) |key| {
        try encodeOne(key, &out);
    }
    return out.items;
}

fn encodeOne(key: []const u8, out: *std.ArrayList(u8)) KeyError!void {
    const trimmed = std.mem.trim(u8, key, " \t");
    if (trimmed.len == 0) return KeyError.EmptyKey;

    if (stripPrefixCi(trimmed, "ctrl+") orelse
        stripPrefixCi(trimmed, "ctrl-") orelse
        stripPrefixCi(trimmed, "c-")) |rest|
    {
        return encodeCtrl(rest, out);
    }

    if (stripPrefixCi(trimmed, "alt+") orelse stripPrefixCi(trimmed, "alt-")) |rest| {
        try out.append(0x1b);
        return encodeOne(rest, out);
    }

    var lower_buf: [32]u8 = undefined;
    if (trimmed.len <= lower_buf.len) {
        const lower = std.ascii.lowerString(&lower_buf, trimmed);
        if (eq(lower, "enter") or eq(lower, "return") or eq(lower, "cr")) return out.append('\r');
        if (eq(lower, "lf") or eq(lower, "newline")) return out.append('\n');
        if (eq(lower, "tab")) return out.append('\t');
        if (eq(lower, "backtab") or eq(lower, "shift+tab") or eq(lower, "shift-tab")) return out.appendSlice("\x1b[Z");
        if (eq(lower, "esc") or eq(lower, "escape")) return out.append(0x1b);
        if (eq(lower, "backspace") or eq(lower, "bs")) return out.append(0x7f);
        if (eq(lower, "space")) return out.append(' ');
        if (eq(lower, "up")) return out.appendSlice("\x1b[A");
        if (eq(lower, "down")) return out.appendSlice("\x1b[B");
        if (eq(lower, "right")) return out.appendSlice("\x1b[C");
        if (eq(lower, "left")) return out.appendSlice("\x1b[D");
        if (eq(lower, "home")) return out.appendSlice("\x1b[H");
        if (eq(lower, "end")) return out.appendSlice("\x1b[F");
        if (eq(lower, "insert") or eq(lower, "ins")) return out.appendSlice("\x1b[2~");
        if (eq(lower, "delete") or eq(lower, "del")) return out.appendSlice("\x1b[3~");
        if (eq(lower, "pageup") or eq(lower, "pgup")) return out.appendSlice("\x1b[5~");
        if (eq(lower, "pagedown") or eq(lower, "pgdn")) return out.appendSlice("\x1b[6~");
        if (eq(lower, "f1")) return out.appendSlice("\x1bOP");
        if (eq(lower, "f2")) return out.appendSlice("\x1bOQ");
        if (eq(lower, "f3")) return out.appendSlice("\x1bOR");
        if (eq(lower, "f4")) return out.appendSlice("\x1bOS");
        if (eq(lower, "f5")) return out.appendSlice("\x1b[15~");
        if (eq(lower, "f6")) return out.appendSlice("\x1b[17~");
        if (eq(lower, "f7")) return out.appendSlice("\x1b[18~");
        if (eq(lower, "f8")) return out.appendSlice("\x1b[19~");
        if (eq(lower, "f9")) return out.appendSlice("\x1b[20~");
        if (eq(lower, "f10")) return out.appendSlice("\x1b[21~");
        if (eq(lower, "f11")) return out.appendSlice("\x1b[23~");
        if (eq(lower, "f12")) return out.appendSlice("\x1b[24~");
    }

    const cp_count = std.unicode.utf8CountCodepoints(trimmed) catch return KeyError.UnsupportedKey;
    if (cp_count == 1) {
        try out.appendSlice(trimmed);
        return;
    }

    return KeyError.UnsupportedKey;
}

fn encodeCtrl(arg: []const u8, out: *std.ArrayList(u8)) KeyError!void {
    if (arg.len != 1) return KeyError.UnsupportedKey;
    const ch = std.ascii.toLower(arg[0]);
    const byte: u8 = switch (ch) {
        '@', ' ' => 0x00,
        'a'...'z' => ch - 'a' + 1,
        '[' => 0x1b,
        '\\' => 0x1c,
        ']' => 0x1d,
        '^' => 0x1e,
        '_' => 0x1f,
        '?' => 0x7f,
        else => return KeyError.UnsupportedKey,
    };
    try out.append(byte);
}

fn stripPrefixCi(s: []const u8, prefix: []const u8) ?[]const u8 {
    if (s.len < prefix.len) return null;
    if (std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix)) {
        return s[prefix.len..];
    }
    return null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
