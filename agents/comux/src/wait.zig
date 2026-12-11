//! Cross-backend polling Wait Engine, viewport delta matcher, and cross-platform exit-code capture.
const std = @import("std");
const regex_mod = @import("regex.zig");
const Allocator = std.mem.Allocator;

pub const DEFAULT_TIMEOUT_MS: u32 = 10_000;
pub const MIN_TIMEOUT_MS: u32 = 500;
pub const MAX_TIMEOUT_MS: u32 = 60_000;
pub const DEFAULT_IDLE_MS: u32 = 500;
pub const MIN_IDLE_MS: u32 = 100;
pub const MAX_IDLE_MS: u32 = 10_000;
pub const MAX_FIXED_MS: u32 = 30_000;
pub const MAX_PATTERN_LEN: usize = regex_mod.MAX_PATTERN_LEN;

pub const WaitMode = enum {
    none,
    fixed_ms,
    change,
    idle,
    match,

    pub fn parse(s: []const u8) ?WaitMode {
        if (std.mem.eql(u8, s, "none")) return .none;
        if (std.mem.eql(u8, s, "fixed_ms")) return .fixed_ms;
        if (std.mem.eql(u8, s, "change")) return .change;
        if (std.mem.eql(u8, s, "idle")) return .idle;
        if (std.mem.eql(u8, s, "match")) return .match;
        return null;
    }
};

pub const WaitStatus = enum {
    none,
    completed,
    changed,
    idle,
    matched,
    timeout,

    pub fn asStr(self: WaitStatus) []const u8 {
        return @tagName(self);
    }
};

pub const WaitConfig = struct {
    mode: WaitMode = .idle,
    fixed_ms: ?u32 = null,
    idle_ms: u32 = DEFAULT_IDLE_MS,
    regex: ?[]const u8 = null,
    contains: ?[]const u8 = null,
    case_insensitive: bool = false,
    timeout_ms: u32 = DEFAULT_TIMEOUT_MS,
    check_initial: bool = false,
};

pub const CompiledMatcher = union(enum) {
    none: void,
    contains: struct {
        needle: []const u8,
        case_insensitive: bool,
    },
    regex: regex_mod.Regex,

    pub fn matches(self: *const CompiledMatcher, text: []const u8) bool {
        return switch (self.*) {
            .none => false,
            .contains => |c| if (c.case_insensitive)
                containsIgnoreCase(text, c.needle)
            else
                std.mem.indexOf(u8, text, c.needle) != null,
            .regex => |*re| re.isMatch(text),
        };
    }
};

pub const ValidationResult = union(enum) {
    ok: CompiledMatcher,
    err: []const u8,
};

pub fn validateConfig(cfg: WaitConfig, allow_none: bool) ValidationResult {
    if (cfg.timeout_ms < MIN_TIMEOUT_MS or cfg.timeout_ms > MAX_TIMEOUT_MS) {
        return .{ .err = "wait.timeout_ms must be between 500 and 60000." };
    }
    if (cfg.idle_ms < MIN_IDLE_MS or cfg.idle_ms > MAX_IDLE_MS) {
        return .{ .err = "wait.idle_ms must be between 100 and 10000." };
    }
    switch (cfg.mode) {
        .none => {
            if (!allow_none) return .{ .err = "wait.mode='none' is not allowed for mux_wait_for." };
            return .{ .ok = .none };
        },
        .fixed_ms => {
            const ms = cfg.fixed_ms orelse return .{ .err = "wait.fixed_ms is required when wait.mode='fixed_ms'." };
            if (ms > MAX_FIXED_MS) return .{ .err = "wait.fixed_ms must be between 0 and 30000." };
            return .{ .ok = .none };
        },
        .change, .idle => return .{ .ok = .none },
        .match => {
            if (cfg.regex != null and cfg.contains != null) {
                return .{ .err = "Specify either wait.regex or wait.contains for wait.mode='match', not both." };
            }
            if (cfg.regex) |pat| {
                if (pat.len == 0 or pat.len > MAX_PATTERN_LEN) {
                    return .{ .err = "wait.regex must be 1..=512 bytes." };
                }
                const compiled = regex_mod.Regex.compile(pat, cfg.case_insensitive) catch |e| {
                    return .{ .err = switch (e) {
                        error.EmptyPattern => "wait.regex cannot be empty.",
                        error.PatternTooLong => "wait.regex exceeds 512 bytes.",
                        error.TooManyStates => "wait.regex is too complex (exceeds 256 NFA states).",
                        error.UnmatchedParen => "wait.regex has unmatched parentheses.",
                        error.UnterminatedClass => "wait.regex has an unterminated character class.",
                        error.InvalidEscape => "wait.regex has an invalid escape sequence.",
                        error.InvalidQuantifier => "wait.regex has an invalid quantifier.",
                        error.InvalidRange => "wait.regex has an invalid character class range.",
                    } };
                };
                return .{ .ok = .{ .regex = compiled } };
            }
            if (cfg.contains) |sub| {
                if (sub.len == 0 or sub.len > MAX_PATTERN_LEN) {
                    return .{ .err = "wait.contains must be 1..=512 bytes." };
                }
                return .{ .ok = .{ .contains = .{ .needle = sub, .case_insensitive = cfg.case_insensitive } } };
            }
            return .{ .err = "wait.regex or wait.contains is required when wait.mode='match'." };
        },
    }
}

pub fn needsBaseline(mode: WaitMode) bool {
    return mode == .change or mode == .idle or mode == .match;
}

pub fn normalizeLines(scratch: Allocator, text: []const u8) ![]const []const u8 {
    var list = std.ArrayList([]const u8).init(scratch);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, " \t\r");
        try list.append(line);
    }
    while (list.items.len > 0 and list.items[list.items.len - 1].len == 0) {
        _ = list.pop();
    }
    return list.items;
}

pub fn computeDeltaLines(prev: []const []const u8, curr: []const []const u8) []const []const u8 {
    if (curr.len == 0) return &.{};
    if (prev.len == 0) return curr;

    var prefix: usize = 0;
    const min_len = @min(prev.len, curr.len);
    while (prefix < min_len and std.mem.eql(u8, prev[prefix], curr[prefix])) : (prefix += 1) {}
    if (prefix > 0) {
        return curr[prefix..];
    }

    var overlap: usize = min_len;
    while (overlap > 0) : (overlap -= 1) {
        var all_eq = true;
        for (0..overlap) |i| {
            if (!std.mem.eql(u8, prev[prev.len - overlap + i], curr[i])) {
                all_eq = false;
                break;
            }
        }
        if (all_eq) return curr[overlap..];
    }

    return curr;
}

pub fn fingerprintLines(lines: []const []const u8) u64 {
    var h = std.hash.Wyhash.init(0x517cc1b727220a95);
    for (lines) |line| {
        h.update(line);
        h.update("\n");
    }
    return h.final();
}

pub fn matchLineWindow(scratch: Allocator, lines: []const []const u8, matcher: *const CompiledMatcher) !?[]const u8 {
    if (lines.len == 0) return null;
    for (lines) |line| {
        if (matcher.matches(line)) return line;
    }
    // Check sliding 4-line window for multi-line patterns.
    var i: usize = 0;
    while (i < lines.len) : (i += 1) {
        const end = @min(i + 4, lines.len);
        if (end - i < 2) continue;
        const joined = try std.mem.join(scratch, "\n", lines[i..end]);
        if (matcher.matches(joined)) return lines[end - 1];
    }
    return null;
}

pub const WaitOutcome = struct {
    status: WaitStatus,
    elapsed_ms: u64,
    text: []const u8,
    matched_line: ?[]const u8 = null,
};

pub const WaitRunError = union(enum) {
    cancelled: []const u8,
    failed: []const u8,
};

pub const WaitResult = union(enum) {
    ok: WaitOutcome,
    err: WaitRunError,
};

pub fn runPollingWait(
    comptime Ctx: type,
    ctx: *Ctx,
    scratch: Allocator,
    cfg: WaitConfig,
    matcher: *const CompiledMatcher,
    baseline_text: ?[]const u8,
) WaitResult {
    const start_ms = ctx.nowMs();
    const hard_deadline = start_ms + @as(i64, cfg.timeout_ms);

    switch (cfg.mode) {
        .none => {
            const snap = switch (ctx.captureSnapshot(scratch)) {
                .ok => |t| t,
                .err => |e| return .{ .err = e },
            };
            return .{ .ok = .{
                .status = .none,
                .elapsed_ms = elapsedSince(ctx.nowMs(), start_ms),
                .text = snap,
            } };
        },
        .fixed_ms => {
            const target_ms = cfg.fixed_ms orelse 0;
            const effective = @min(target_ms, cfg.timeout_ms);
            if (effective > 0) {
                if (ctx.sleepMs(effective)) |err| return .{ .err = err };
            }
            const snap = switch (ctx.captureSnapshot(scratch)) {
                .ok => |t| t,
                .err => |e| return .{ .err = e },
            };
            const timed_out = target_ms > cfg.timeout_ms;
            return .{ .ok = .{
                .status = if (timed_out) .timeout else .completed,
                .elapsed_ms = elapsedSince(ctx.nowMs(), start_ms),
                .text = snap,
            } };
        },
        .change, .idle, .match => {},
    }

    const prev_text = baseline_text orelse switch (ctx.captureSnapshot(scratch)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    var prev_lines = normalizeLines(scratch, prev_text) catch return .{ .err = .{ .failed = "Out of memory." } };
    var prev_fp = fingerprintLines(prev_lines);
    const baseline_fp = prev_fp;

    if (cfg.mode == .match and cfg.check_initial) {
        const hit = matchLineWindow(scratch, prev_lines, matcher) catch return .{ .err = .{ .failed = "Out of memory." } };
        if (hit) |line| {
            return .{ .ok = .{
                .status = .matched,
                .elapsed_ms = elapsedSince(ctx.nowMs(), start_ms),
                .text = prev_text,
                .matched_line = line,
            } };
        }
    }

    var last_change_ms = start_ms;
    var latest_text = prev_text;

    while (true) {
        const now = ctx.nowMs();
        if (now >= hard_deadline) {
            return .{ .ok = .{
                .status = .timeout,
                .elapsed_ms = elapsedSince(now, start_ms),
                .text = latest_text,
            } };
        }

        const remaining_hard: u64 = @intCast(hard_deadline - now);
        const elapsed_so_far: u64 = elapsedSince(now, start_ms);
        var step: u64 = if (elapsed_so_far < 1000) 100 else if (elapsed_so_far < 3000) 150 else 250;
        if (cfg.mode == .idle) {
            const idle_deadline = last_change_ms + @as(i64, cfg.idle_ms);
            if (idle_deadline > now) {
                const rem_idle: u64 = @intCast(idle_deadline - now);
                step = @min(step, rem_idle);
            }
        }
        step = @max(@as(u64, 1), @min(step, remaining_hard));

        if (ctx.sleepMs(@intCast(step))) |err| return .{ .err = err };

        const curr_text = switch (ctx.captureSnapshot(scratch)) {
            .ok => |t| t,
            .err => |e| return .{ .err = e },
        };
        latest_text = curr_text;
        const curr_lines = normalizeLines(scratch, curr_text) catch return .{ .err = .{ .failed = "Out of memory." } };
        const curr_fp = fingerprintLines(curr_lines);
        const after_poll = ctx.nowMs();

        const changed_this_tick = curr_fp != prev_fp;
        if (changed_this_tick) {
            last_change_ms = after_poll;
        }

        switch (cfg.mode) {
            .change => {
                if (curr_fp != baseline_fp) {
                    return .{ .ok = .{
                        .status = .changed,
                        .elapsed_ms = elapsedSince(after_poll, start_ms),
                        .text = curr_text,
                    } };
                }
            },
            .idle => {
                if (!changed_this_tick) {
                    const quiet_ms = after_poll - last_change_ms;
                    if (quiet_ms >= @as(i64, cfg.idle_ms)) {
                        return .{ .ok = .{
                            .status = .idle,
                            .elapsed_ms = elapsedSince(after_poll, start_ms),
                            .text = curr_text,
                        } };
                    }
                }
            },
            .match => {
                const delta = if (cfg.check_initial) curr_lines else computeDeltaLines(prev_lines, curr_lines);
                const hit = matchLineWindow(scratch, delta, matcher) catch return .{ .err = .{ .failed = "Out of memory." } };
                if (hit) |line| {
                    return .{ .ok = .{
                        .status = .matched,
                        .elapsed_ms = elapsedSince(after_poll, start_ms),
                        .text = curr_text,
                        .matched_line = line,
                    } };
                }
            },
            else => unreachable,
        }

        prev_lines = curr_lines;
        prev_fp = curr_fp;
    }
}

fn elapsedSince(now_ms: i64, start_ms: i64) u64 {
    if (now_ms <= start_ms) return 0;
    return @intCast(now_ms - start_ms);
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub const ShellSyntax = enum {
    posix,
    powershell,
    cmd,

    pub fn parseExplicit(s: []const u8) ?ShellSyntax {
        if (std.mem.eql(u8, s, "posix")) return .posix;
        if (std.mem.eql(u8, s, "powershell")) return .powershell;
        if (std.mem.eql(u8, s, "cmd")) return .cmd;
        return null;
    }
};

pub fn resolveShellSyntax(explicit: ?[]const u8, os_family: []const u8, host_shell: []const u8) ShellSyntax {
    if (explicit) |ex| {
        if (!std.mem.eql(u8, ex, "auto")) {
            if (ShellSyntax.parseExplicit(ex)) |parsed| return parsed;
        }
    }
    if (containsIgnoreCase(host_shell, "pwsh") or containsIgnoreCase(host_shell, "powershell")) {
        return .powershell;
    }
    if (containsIgnoreCase(host_shell, "cmd")) {
        return .cmd;
    }
    if (std.mem.eql(u8, os_family, "windows")) {
        return .powershell;
    }
    return .posix;
}

pub fn wrapExitCodeCommand(scratch: Allocator, command: []const u8, nonce: []const u8, syntax: ShellSyntax) ![]const u8 {
    const trimmed = std.mem.trimRight(u8, command, "\r\n");
    return switch (syntax) {
        .posix => std.fmt.allocPrint(scratch, "{s}; printf '\\n__CMX_EC_{s}_%d__\\n' $?", .{ trimmed, nonce }),
        .powershell => std.fmt.allocPrint(
            scratch,
            "{s}; Write-Output (\"__CMX_EC_\" + \"{s}_\" + $(if ($null -ne $LASTEXITCODE) {{ $LASTEXITCODE }} elseif ($?) {{ 0 }} else {{ 1 }}) + \"__\")",
            .{ trimmed, nonce },
        ),
        .cmd => std.fmt.allocPrint(scratch, "{s} & echo __CMX_EC_{s}_%ERRORLEVEL%__", .{ trimmed, nonce }),
    };
}

pub const ExitCodeExtraction = struct {
    text: []const u8,
    exit_code: ?i32,
};

pub fn extractExitCode(scratch: Allocator, text: []const u8, nonce: []const u8) !ExitCodeExtraction {
    const prefix = try std.fmt.allocPrint(scratch, "__CMX_EC_{s}_", .{nonce});
    var kept = std.ArrayList([]const u8).init(scratch);
    var found_code: ?i32 = null;

    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trimRight(u8, raw, "\r");
        if (parseExitCodeMarker(line, prefix)) |code| {
            found_code = code;
            continue;
        }
        try kept.append(line);
    }

    while (kept.items.len > 0 and std.mem.trimRight(u8, kept.items[kept.items.len - 1], " \t").len == 0) {
        _ = kept.pop();
    }

    const cleaned = try std.mem.join(scratch, "\n", kept.items);
    return .{ .text = cleaned, .exit_code = found_code };
}

fn parseExitCodeMarker(line: []const u8, prefix: []const u8) ?i32 {
    const start = std.mem.indexOf(u8, line, prefix) orelse return null;
    const after = line[start + prefix.len ..];
    const end = std.mem.indexOf(u8, after, "__") orelse return null;
    const num_str = after[0..end];
    if (num_str.len == 0) return null;
    return std.fmt.parseInt(i32, num_str, 10) catch null;
}
