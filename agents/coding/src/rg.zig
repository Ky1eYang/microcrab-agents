//! Native Ripgrep (`rg`) tool executed directly via `microcrab:process/runner@0.1.0`.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("coding_abi");
const goal = @import("goal.zig");
const shell = @import("shell.zig");
const support = @import("shell_support.zig");
const types = abi.types;
const invocation = abi.invocation;
const Allocator = std.mem.Allocator;

pub const final_bytes: u32 = 6_144;
pub const prefix_limit: u32 = 6_145;
pub const default_yield_ms: u64 = 2_000;
pub const default_max_columns: u64 = 500;

pub const Arguments = struct {
    pattern: support.PresentString = .{},
    patterns: support.PresentStringList = .{},
    paths: support.PresentStringList = .{},
    cwd: support.PresentString = .{},
    yield_ms: support.Unsigned(u64) = .{ .value = default_yield_ms },

    output_mode: support.PresentString = .{},
    glob: support.PresentStringList = .{},
    iglob: support.PresentStringList = .{},
    type: support.PresentStringList = .{},
    type_not: support.PresentStringList = .{},

    fixed_strings: support.PresentBool = .{},
    ignore_case: support.PresentBool = .{},
    smart_case: support.PresentBool = .{},
    case_sensitive: support.PresentBool = .{},
    word_regexp: support.PresentBool = .{},
    line_regexp: support.PresentBool = .{},
    multiline: support.PresentBool = .{},
    multiline_dotall: support.PresentBool = .{},
    pcre2: support.PresentBool = .{},
    invert_match: support.PresentBool = .{},
    replace: support.PresentString = .{},

    hidden: support.PresentBool = .{},
    no_ignore: support.PresentBool = .{},
    no_ignore_vcs: support.PresentBool = .{},
    follow: support.PresentBool = .{},
    max_depth: support.OptionalUnsigned(u64) = .{},
    max_filesize: support.PresentString = .{},

    before_context: support.OptionalUnsigned(u64) = .{},
    after_context: support.OptionalUnsigned(u64) = .{},
    context: support.OptionalUnsigned(u64) = .{},
    only_matching: support.PresentBool = .{},
    column: support.PresentBool = .{},
    vimgrep: support.PresentBool = .{},
    max_count: support.OptionalUnsigned(u64) = .{},
    max_columns: support.Unsigned(u64) = .{ .value = default_max_columns },
    sort: support.PresentString = .{},
    sort_reverse: support.PresentBool = .{},
    stats: support.PresentBool = .{},
};

const OutputMode = enum {
    content,
    files_with_matches,
    files_without_match,
    count,
    count_matches,
    files,
    json,
};

fn parseOutputMode(raw: []const u8) ?OutputMode {
    inline for (std.meta.fields(OutputMode)) |field| {
        if (std.mem.eql(u8, raw, field.name)) return @enumFromInt(field.value);
    }
    return null;
}

fn validSizeSpec(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 16) return false;
    var digits: usize = 0;
    for (raw, 0..) |ch, i| {
        if (std.ascii.isDigit(ch)) {
            digits += 1;
        } else if (i + 1 == raw.len and (ch == 'K' or ch == 'M' or ch == 'G' or ch == 'k' or ch == 'm' or ch == 'g')) {
            return digits > 0;
        } else {
            return false;
        }
    }
    return digits > 0;
}

fn validSortField(raw: []const u8) bool {
    return std.mem.eql(u8, raw, "none") or
        std.mem.eql(u8, raw, "path") or
        std.mem.eql(u8, raw, "modified") or
        std.mem.eql(u8, raw, "accessed") or
        std.mem.eql(u8, raw, "created");
}

fn validTypeName(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 64 or !std.ascii.isAlphanumeric(raw[0])) return false;
    for (raw) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_') return false;
    }
    return true;
}

pub fn parseArgs(scratch: Allocator, arguments: []const u8) types.Result(Arguments, types.ToolFailure) {
    const args = switch (support.parse(Arguments, scratch, arguments)) {
        .ok => |v| v,
        .err => |failure| return .{ .err = failure },
    };
    if (args.cwd.value) |cwd| if (support.checkString(cwd, 4096)) |f| return .{ .err = f };
    if (args.yield_ms.value > 60_000) return .{ .err = support.invalid("numeric argument must be between 0 and 60000") };

    const mode = if (args.output_mode.value) |m| blk: {
        if (support.checkString(m, 64)) |f| return .{ .err = f };
        break :blk parseOutputMode(m) orelse return .{ .err = support.invalid("unsupported output_mode") };
    } else OutputMode.content;

    if (args.pattern.value) |p| if (support.checkString(p, 4096)) |f| return .{ .err = f };
    if (support.checkStringList(args.patterns.value, 64, 4096)) |f| return .{ .err = f };
    const has_patterns = args.pattern.value != null or (args.patterns.value != null and args.patterns.value.?.len > 0);
    if (mode != .files and !has_patterns) {
        return .{ .err = support.invalid("pattern or patterns is required unless output_mode is files") };
    }

    if (support.checkStringList(args.paths.value, 256, 4096)) |f| return .{ .err = f };
    if (support.checkStringList(args.glob.value, 128, 1024)) |f| return .{ .err = f };
    if (support.checkStringList(args.iglob.value, 128, 1024)) |f| return .{ .err = f };
    if (support.checkStringList(args.type.value, 64, 64)) |f| return .{ .err = f };
    if (support.checkStringList(args.type_not.value, 64, 64)) |f| return .{ .err = f };
    if (args.type.value) |list| for (list) |item| if (!validTypeName(item)) return .{ .err = support.invalid("invalid ripgrep type identifier") };
    if (args.type_not.value) |list| for (list) |item| if (!validTypeName(item)) return .{ .err = support.invalid("invalid ripgrep type_not identifier") };

    const case_flags = @as(u8, @intFromBool(args.ignore_case.value == true)) +
        @as(u8, @intFromBool(args.smart_case.value == true)) +
        @as(u8, @intFromBool(args.case_sensitive.value == true));
    if (case_flags > 1) return .{ .err = support.invalid("ignore_case, smart_case, and case_sensitive are mutually exclusive") };

    if (args.replace.value) |rep| {
        if (rep.len > 4096 or std.mem.indexOfScalar(u8, rep, 0) != null) return .{ .err = support.invalid("invalid replace string") };
    }
    if (args.max_filesize.value) |sz| {
        if (!validSizeSpec(sz)) return .{ .err = support.invalid("invalid max_filesize; expected digits with optional K/M/G suffix") };
    }
    if (args.sort.value) |s| {
        if (!validSortField(s)) return .{ .err = support.invalid("sort must be none, path, modified, accessed, or created") };
    }
    if (args.before_context.value) |v| if (v > 100) return .{ .err = support.invalid("before_context must be <= 100") };
    if (args.after_context.value) |v| if (v > 100) return .{ .err = support.invalid("after_context must be <= 100") };
    if (args.context.value) |v| if (v > 100) return .{ .err = support.invalid("context must be <= 100") };
    if (args.max_depth.value) |v| if (v == 0 or v > 256) return .{ .err = support.invalid("max_depth must be between 1 and 256") };
    if (args.max_count.value) |v| if (v == 0 or v > 10_000) return .{ .err = support.invalid("max_count must be between 1 and 10000") };
    if (args.max_columns.value == 0 or args.max_columns.value > 4096) return .{ .err = support.invalid("max_columns must be between 1 and 4096") };

    return .{ .ok = args };
}

pub fn buildProcessSpec(scratch: Allocator, args: Arguments) Allocator.Error!types.ProcessSpec {
    var argv = std.ArrayListUnmanaged([]const u8){};
    try argv.appendSlice(scratch, &.{ "--no-config", "--color=never" });

    const mode = if (args.output_mode.value) |m| parseOutputMode(m).? else .content;
    switch (mode) {
        .content => {
            try argv.appendSlice(scratch, &.{ "--line-number", "--no-heading" });
            if (args.vimgrep.value == true) try argv.append(scratch, "--vimgrep");
            if (args.column.value == true) try argv.append(scratch, "--column");
        },
        .files_with_matches => try argv.append(scratch, "--files-with-matches"),
        .files_without_match => try argv.append(scratch, "--files-without-match"),
        .count => try argv.append(scratch, "--count"),
        .count_matches => try argv.append(scratch, "--count-matches"),
        .files => try argv.append(scratch, "--files"),
        .json => try argv.append(scratch, "--json"),
    }

    if (args.fixed_strings.value == true) try argv.append(scratch, "-F");
    if (args.ignore_case.value == true) try argv.append(scratch, "-i");
    if (args.smart_case.value == true) try argv.append(scratch, "-S");
    if (args.case_sensitive.value == true) try argv.append(scratch, "-s");
    if (args.word_regexp.value == true) try argv.append(scratch, "-w");
    if (args.line_regexp.value == true) try argv.append(scratch, "-x");
    if (args.multiline.value == true) try argv.append(scratch, "-U");
    if (args.multiline_dotall.value == true) try argv.append(scratch, "--multiline-dotall");
    if (args.pcre2.value == true) try argv.append(scratch, "-P");
    if (args.invert_match.value == true) try argv.append(scratch, "-v");
    if (args.only_matching.value == true) try argv.append(scratch, "-o");
    if (args.replace.value) |rep| try argv.appendSlice(scratch, &.{ "-r", rep });

    if (args.hidden.value == true) try argv.append(scratch, "--hidden");
    if (args.no_ignore.value == true) try argv.append(scratch, "--no-ignore");
    if (args.no_ignore_vcs.value == true) try argv.append(scratch, "--no-ignore-vcs");
    if (args.follow.value == true) try argv.append(scratch, "-L");
    if (args.max_depth.value) |d| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--max-depth={d}", .{d}));
    if (args.max_filesize.value) |sz| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--max-filesize={s}", .{sz}));

    if (args.before_context.value) |b| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--before-context={d}", .{b}));
    if (args.after_context.value) |a| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--after-context={d}", .{a}));
    if (args.context.value) |c| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--context={d}", .{c}));
    if (args.max_count.value) |m| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--max-count={d}", .{m}));
    try argv.append(scratch, try std.fmt.allocPrint(scratch, "--max-columns={d}", .{args.max_columns.value}));

    if (args.sort.value) |s| {
        const flag = if (args.sort_reverse.value == true) "--sortr" else "--sort";
        try argv.appendSlice(scratch, &.{ flag, s });
    }
    if (args.stats.value == true) try argv.append(scratch, "--stats");

    if (args.glob.value) |globs| for (globs) |g| try argv.appendSlice(scratch, &.{ "-g", g });
    if (args.iglob.value) |iglobs| for (iglobs) |g| try argv.appendSlice(scratch, &.{ "--iglob", g });
    if (args.type.value) |ts| for (ts) |ty| try argv.appendSlice(scratch, &.{ "-t", ty });
    if (args.type_not.value) |tns| for (tns) |ty| try argv.appendSlice(scratch, &.{ "-T", ty });

    if (mode != .files) {
        if (args.pattern.value) |p| try argv.appendSlice(scratch, &.{ "-e", p });
        if (args.patterns.value) |ps| for (ps) |p| try argv.appendSlice(scratch, &.{ "-e", p });
    }

    try argv.append(scratch, "--");
    if (args.paths.value) |ps| {
        if (ps.len > 0) {
            try argv.appendSlice(scratch, ps);
        } else {
            try argv.append(scratch, ".");
        }
    } else {
        try argv.append(scratch, ".");
    }

    return .{
        .program = "rg",
        .args = try argv.toOwnedSlice(scratch),
        .cwd = args.cwd.value,
        .env = &.{},
        .pty = null,
        .capture = .pipes,
    };
}

pub fn shortOutcomeJson(scratch: Allocator, short: abi.process_runner.ShortResult) Allocator.Error![]const u8 {
    return std.json.stringifyAlloc(scratch, .{
        .exit_code = short.exit_code,
        .matched = short.exit_code == 0,
        .stderr = try shell.lossyUtf8(scratch, short.stderr),
        .stdout = try shell.lossyUtf8(scratch, short.stdout),
    }, .{});
}

/// Ripgrep exits 1 when search completes normally with zero matches.
pub fn shortOutcomeFailure(scratch: Allocator, short: abi.process_runner.ShortResult) ?types.ToolFailure {
    if (short.failed_message) |msg| return support.failed("failed", msg);
    if (short.exit_code) |code| {
        if (code == 0 or code == 1) return null;
        const msg = std.fmt.allocPrint(scratch, "rg exited with code {d}", .{code}) catch "rg exited with error status";
        return support.failed("failed", msg);
    }
    return support.failed("failed", "rg terminated without exit code");
}

pub const runtime = if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
    pub fn run(output: invocation.Invocation, scratch: Allocator, arguments: []const u8) void {
        const parsed = switch (parseArgs(scratch, arguments)) {
            .ok => |v| v,
            .err => |failure| {
                output.returnFailure(failure);
                return;
            },
        };
        const spec = buildProcessSpec(scratch, parsed) catch {
            const f = support.allocationFailed();
            output.returnFailure(f);
            return;
        };
        const outcome = switch (abi.process_runner.run(scratch, spec, .{
            .yield_ms = parsed.yield_ms.value,
            .final_bytes = final_bytes,
            .prefix_limit = prefix_limit,
            .allow_short_release = true,
        })) {
            .ok => |o| o,
            .err => |err| {
                const failure = shell.processErrorToFailure(err);
                output.returnFailure(failure);
                return;
            },
        };
        const rg_scope = if (parsed.paths.value) |paths|
            (if (paths.len > 0) paths[0] else (parsed.cwd.value orelse "."))
        else
            (parsed.cwd.value orelse ".");
        switch (outcome) {
            .final => |short| {
                const content = shortOutcomeJson(scratch, short) catch {
                    const f = support.allocationFailed();
                    output.returnFailure(f);
                    return;
                };
                const failure = shortOutcomeFailure(scratch, short);
                const ev_outcome = if (failure == null) "ok" else "failed";
                const ev_failure = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = "rg",
                    .kind = "search",
                    .scope = rg_scope,
                    .outcome = ev_outcome,
                    .summary = ev_outcome,
                });
                output.returnInvokeFinalWithFailure(content, goal.mergeToolFailure(scratch, failure, ev_failure));
            },
            .job => |job| {
                // WIT `process-job` carries no failure field and Core `turn_facts` tracks live jobs directly.
                _ = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = "rg",
                    .kind = "search",
                    .scope = rg_scope,
                    .outcome = "background_job_started",
                    .process_id = job.process.id,
                    .summary = "background_job_started",
                });
                output.returnInvokeProcessJob(
                    job.process.id,
                    job.process.pid,
                    job.initial_stdout,
                    job.initial_stderr,
                    job.truncated,
                    job.include_initial,
                    null,
                );
            },
        }
    }
} else struct {};
