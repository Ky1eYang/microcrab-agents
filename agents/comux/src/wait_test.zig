const std = @import("std");
const wait = @import("wait.zig");

const MockCtx = struct {
    now: i64 = 1000,
    snapshots: []const []const u8,
    idx: usize = 0,

    pub fn nowMs(self: *MockCtx) i64 {
        return self.now;
    }

    pub fn sleepMs(self: *MockCtx, ms: u32) ?wait.WaitRunError {
        self.now += ms;
        return null;
    }

    pub fn captureSnapshot(self: *MockCtx, _: std.mem.Allocator) union(enum) { ok: []const u8, err: wait.WaitRunError } {
        const out = if (self.idx < self.snapshots.len) self.snapshots[self.idx] else self.snapshots[self.snapshots.len - 1];
        if (self.idx + 1 < self.snapshots.len) self.idx += 1;
        return .{ .ok = out };
    }
};

test "wait mode change resolves on first screen refresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = MockCtx{
        .snapshots = &.{ "prompt $ ", "prompt $ ls\nfile1.txt" },
    };
    const cfg = wait.WaitConfig{ .mode = .change, .timeout_ms = 2000 };
    const matcher = wait.validateConfig(cfg, false).ok;
    const res = wait.runPollingWait(MockCtx, &ctx, arena.allocator(), cfg, &matcher, "prompt $ ");
    try std.testing.expectEqual(wait.WaitStatus.changed, res.ok.status);
    try std.testing.expect(std.mem.indexOf(u8, res.ok.text, "file1.txt") != null);
}

test "wait mode idle waits until quiet window elapses after output stops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = MockCtx{
        .snapshots = &.{ "step 1", "step 1\nstep 2", "step 1\nstep 2", "step 1\nstep 2", "step 1\nstep 2", "step 1\nstep 2" },
    };
    const cfg = wait.WaitConfig{ .mode = .idle, .idle_ms = 300, .timeout_ms = 3000 };
    const matcher = wait.validateConfig(cfg, false).ok;
    const res = wait.runPollingWait(MockCtx, &ctx, arena.allocator(), cfg, &matcher, "initial");
    try std.testing.expectEqual(wait.WaitStatus.idle, res.ok.status);
    try std.testing.expect(res.ok.elapsed_ms >= 500);
}

test "wait mode match regex ignores stale baseline when check_initial is false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx = MockCtx{
        .snapshots = &.{
            "DONE old\nprompt $ ",
            "DONE old\nprompt $ run\nworking...",
            "DONE old\nprompt $ run\nworking...\nDONE new-42",
        },
    };
    const cfg = wait.WaitConfig{
        .mode = .match,
        .regex = "^DONE new-[0-9]+$",
        .timeout_ms = 2000,
        .check_initial = false,
    };
    const matcher = wait.validateConfig(cfg, false).ok;
    const res = wait.runPollingWait(MockCtx, &ctx, arena.allocator(), cfg, &matcher, "DONE old\nprompt $ ");
    try std.testing.expectEqual(wait.WaitStatus.matched, res.ok.status);
    try std.testing.expectEqualStrings("DONE new-42", res.ok.matched_line.?);
}

test "cross-platform exit code wrapping and extraction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    try std.testing.expectEqual(wait.ShellSyntax.powershell, wait.resolveShellSyntax("auto", "windows", "pwsh"));
    try std.testing.expectEqual(wait.ShellSyntax.posix, wait.resolveShellSyntax("auto", "unix", "/bin/bash"));
    try std.testing.expectEqual(wait.ShellSyntax.cmd, wait.resolveShellSyntax("auto", "windows", "cmd.exe"));

    const wrapped = try wait.wrapExitCodeCommand(alloc, "echo hi", "a1b2c3d4", .posix);
    try std.testing.expect(std.mem.indexOf(u8, wrapped, "__CMX_EC_a1b2c3d4_%d__") != null);

    const screen = "prompt $ echo hi; printf '\\n__CMX_EC_a1b2c3d4_%d__\\n' $?\nhi\n__CMX_EC_a1b2c3d4_0__\nprompt $ ";
    const extracted = try wait.extractExitCode(alloc, screen, "a1b2c3d4");
    try std.testing.expectEqual(@as(?i32, 0), extracted.exit_code);
    try std.testing.expect(std.mem.indexOf(u8, extracted.text, "__CMX_EC_a1b2c3d4_0__") == null);
    try std.testing.expect(std.mem.indexOf(u8, extracted.text, "hi") != null);
}
