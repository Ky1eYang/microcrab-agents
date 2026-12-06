const std = @import("std");
const keys = @import("keys.zig");

test "encodes control, alt, navigation, function, and single char keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try keys.encodeKeys(arena.allocator(), &.{
        "Ctrl+c",
        "Enter",
        "Alt+x",
        "Up",
        "Shift+Tab",
        "F5",
        "y",
    });
    try std.testing.expectEqualSlices(u8, "\x03\r\x1bx\x1b[A\x1b[Z\x1b[15~y", out);
}

test "rejects unsupported or empty keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnsupportedKey, keys.encodeKeys(arena.allocator(), &.{"Hyper+Space"}));
    try std.testing.expectError(error.EmptyKey, keys.encodeKeys(arena.allocator(), &.{"   "}));
}
