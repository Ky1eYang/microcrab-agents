const std = @import("std");
const regex = @import("regex.zig");

test "literals, alternation, groups, and quantifiers" {
    const re = try regex.Regex.compile("foo(bar|baz)+\\d?", false);
    try std.testing.expect(re.isMatch("xxfoobar1yy"));
    try std.testing.expect(re.isMatch("foobazbar"));
    try std.testing.expect(!re.isMatch("foob"));
}

test "anchors match line boundaries" {
    const re = try regex.Regex.compile("^exit=[0-9]+$", false);
    try std.testing.expect(re.isMatch("exit=0"));
    try std.testing.expect(re.isMatch("hello\nexit=42\nworld"));
    try std.testing.expect(!re.isMatch("prefix exit=0"));
    try std.testing.expect(!re.isMatch("exit=0 suffix"));
}

test "character classes, negation, shorthands, and case insensitivity" {
    const re = try regex.Regex.compile("ready\\s+on\\s+https?://[^\\s]+:\\d+", true);
    try std.testing.expect(re.isMatch("READY   on  HTTP://127.0.0.1:8080/api"));
    try std.testing.expect(!re.isMatch("ready on http://localhost"));
}

test "non-backtracking pathological pattern runs in linear time" {
    const re = try regex.Regex.compile("(a+)+b", false);
    try std.testing.expect(!re.isMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaac"));
    try std.testing.expect(re.isMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"));
}

test "rejects malformed or oversized patterns" {
    try std.testing.expectError(error.EmptyPattern, regex.Regex.compile("", false));
    try std.testing.expectError(error.UnmatchedParen, regex.Regex.compile("(abc", false));
    try std.testing.expectError(error.UnterminatedClass, regex.Regex.compile("[abc", false));
    try std.testing.expectError(error.InvalidQuantifier, regex.Regex.compile("*abc", false));
    try std.testing.expectError(error.InvalidRange, regex.Regex.compile("[z-a]", false));
}
