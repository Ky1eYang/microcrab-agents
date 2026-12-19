//! Structured Git tool executed directly via `microcrab:process/runner@0.1.0` without shell interpolation.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("coding_abi");
const shell = @import("shell.zig");
const support = @import("shell_support.zig");
const goal = @import("goal.zig");
const types = abi.types;
const invocation = abi.invocation;
const Allocator = std.mem.Allocator;

pub const final_bytes: u32 = 6_144;
pub const prefix_limit: u32 = 6_145;
pub const default_yield_ms: u64 = 5_000;

pub const Command = enum {
    status,
    diff,
    log,
    show,
    blame,
    rev_parse,
    ls_files,
    branch,
    worktree,
    stash,
    tag,
    remote,
    add,
    restore,
    commit,
    @"switch",
    merge,
    rebase,
    cherry_pick,
    reset,
    init,
    fetch,
    pull,
    push,
    clone,
};

pub const Operation = enum {
    list,
    create,
    rename,
    delete,
    add,
    remove,
    prune,
    lock,
    unlock,
    push,
    pop,
    apply,
    drop,
    clear,
    set_url,
};

pub const Arguments = struct {
    command: support.String,
    operation: support.PresentString = .{},
    cwd: support.PresentString = .{},
    yield_ms: support.Unsigned(u64) = .{ .value = default_yield_ms },

    paths: support.PresentStringList = .{},
    ref: support.PresentString = .{},
    base: support.PresentString = .{},
    target: support.PresentString = .{},
    branch: support.PresentString = .{},
    new_name: support.PresentString = .{},
    start_point: support.PresentString = .{},
    remote: support.PresentString = .{},
    url: support.PresentString = .{},
    path: support.PresentString = .{},
    stash_ref: support.PresentString = .{},
    onto: support.PresentString = .{},
    line_range: support.PresentString = .{},
    mode: support.PresentString = .{},
    message: support.PresentString = .{},

    staged: support.PresentBool = .{},
    stat: support.PresentBool = .{},
    name_only: support.PresentBool = .{},
    name_status: support.PresentBool = .{},
    oneline: support.PresentBool = .{},
    graph: support.PresentBool = .{},
    all: support.PresentBool = .{},
    amend: support.PresentBool = .{},
    detach: support.PresentBool = .{},
    create_branch: support.PresentBool = .{},
    track: support.PresentBool = .{},
    force: support.PresentBool = .{},
    tags: support.PresentBool = .{},
    prune: support.PresentBool = .{},
    include_untracked: support.PresentBool = .{},
    short: support.PresentBool = .{},
    porcelain: support.PresentBool = .{},
    no_ff: support.PresentBool = .{},
    squash: support.PresentBool = .{},
    abort: support.PresentBool = .{},
    @"continue": support.PresentBool = .{},
    annotated: support.PresentBool = .{},
    ff_only: support.PresentBool = .{},
    set_upstream: support.PresentBool = .{},
    rebase: support.PresentBool = .{},

    context_lines: support.OptionalUnsigned(u64) = .{},
    limit: support.OptionalUnsigned(u64) = .{},
    depth: support.OptionalUnsigned(u64) = .{},
};

pub fn parseCommand(raw: []const u8) ?Command {
    inline for (std.meta.fields(Command)) |field| {
        if (std.mem.eql(u8, raw, field.name)) return @enumFromInt(field.value);
    }
    return null;
}

pub fn parseOperation(raw: []const u8) ?Operation {
    inline for (std.meta.fields(Operation)) |field| {
        if (std.mem.eql(u8, raw, field.name)) return @enumFromInt(field.value);
    }
    return null;
}

fn checkPositional(value: ?[]const u8, comptime field_name: []const u8, comptime limit: usize) ?types.ToolFailure {
    const s = value orelse return null;
    if (support.checkString(s, limit)) |failure| return failure;
    if (support.rejectLeadingDash(s, field_name)) |failure| return failure;
    return null;
}

fn validLineRange(raw: []const u8) bool {
    if (raw.len == 0 or raw.len > 64) return false;
    var comma: ?usize = null;
    for (raw, 0..) |ch, i| {
        if (ch == ',') {
            if (comma != null or i == 0 or i + 1 == raw.len) return false;
            comma = i;
        } else if (ch == '+') {
            if (comma == null or i != comma.? + 1 or i + 1 == raw.len) return false;
        } else if (!std.ascii.isDigit(ch)) {
            return false;
        }
    }
    return std.ascii.isDigit(raw[0]);
}

pub fn parseArgs(scratch: Allocator, arguments: []const u8) types.Result(Arguments, types.ToolFailure) {
    const args = switch (support.parse(Arguments, scratch, arguments)) {
        .ok => |v| v,
        .err => |failure| return .{ .err = failure },
    };
    if (support.checkString(args.command.value, 64)) |f| return .{ .err = f };
    const cmd = parseCommand(args.command.value) orelse return .{ .err = support.invalid("unsupported git command") };

    if (args.cwd.value) |cwd| if (support.checkString(cwd, 4096)) |f| return .{ .err = f };
    if (args.yield_ms.value > 60_000) return .{ .err = support.invalid("numeric argument must be between 0 and 60000") };

    if (args.operation.value) |op_str| {
        if (support.checkString(op_str, 64)) |f| return .{ .err = f };
        if (parseOperation(op_str) == null) return .{ .err = support.invalid("unsupported git operation") };
    }
    const needs_operation = switch (cmd) {
        .branch, .worktree, .stash, .tag, .remote => true,
        else => false,
    };
    if (needs_operation and args.operation.value == null) {
        return .{ .err = support.invalid("operation is required for this git command") };
    }
    if (!needs_operation and args.operation.value != null) {
        return .{ .err = support.invalid("operation is not valid for this git command") };
    }

    if (support.checkStringList(args.paths.value, 256, 4096)) |f| return .{ .err = f };
    if (checkPositional(args.ref.value, "ref", 512)) |f| return .{ .err = f };
    if (checkPositional(args.base.value, "base", 512)) |f| return .{ .err = f };
    if (checkPositional(args.target.value, "target", 512)) |f| return .{ .err = f };
    if (checkPositional(args.branch.value, "branch", 512)) |f| return .{ .err = f };
    if (checkPositional(args.new_name.value, "new_name", 512)) |f| return .{ .err = f };
    if (checkPositional(args.start_point.value, "start_point", 512)) |f| return .{ .err = f };
    if (checkPositional(args.remote.value, "remote", 256)) |f| return .{ .err = f };
    if (checkPositional(args.url.value, "url", 2048)) |f| return .{ .err = f };
    if (checkPositional(args.path.value, "path", 4096)) |f| return .{ .err = f };
    if (checkPositional(args.stash_ref.value, "stash_ref", 256)) |f| return .{ .err = f };
    if (checkPositional(args.onto.value, "onto", 512)) |f| return .{ .err = f };
    if (args.mode.value) |m| if (support.checkString(m, 64)) |f| return .{ .err = f };
    if (args.message.value) |msg| if (support.checkString(msg, 65_536)) |f| return .{ .err = f };
    if (args.line_range.value) |lr| {
        if (support.checkString(lr, 64)) |f| return .{ .err = f };
        if (!validLineRange(lr)) return .{ .err = support.invalid("invalid blame line_range; expected start or start,end") };
    }
    if (args.context_lines.value) |u| if (u > 1000) return .{ .err = support.invalid("context_lines must be <= 1000") };
    if (args.limit.value) |u| if (u == 0 or u > 1000) return .{ .err = support.invalid("limit must be between 1 and 1000") };
    if (args.depth.value) |u| if (u == 0 or u > 10_000) return .{ .err = support.invalid("depth must be between 1 and 10000") };

    return .{ .ok = args };
}

fn appendPaths(argv: *std.ArrayListUnmanaged([]const u8), scratch: Allocator, paths: ?[]const []const u8) Allocator.Error!void {
    const items = paths orelse return;
    if (items.len == 0) return;
    try argv.append(scratch, "--");
    try argv.appendSlice(scratch, items);
}

fn requireOne(value: ?[]const u8, msg: []const u8) types.Result([]const u8, types.ToolFailure) {
    if (value) |v| return .{ .ok = v };
    return .{ .err = support.invalid(msg) };
}

pub fn buildProcessSpec(scratch: Allocator, args: Arguments) Allocator.Error!types.Result(types.ProcessSpec, types.ToolFailure) {
    const cmd = parseCommand(args.command.value).?;
    var argv = std.ArrayListUnmanaged([]const u8){};

    switch (cmd) {
        .status => {
            try argv.append(scratch, "status");
            if (args.short.value == true) try argv.append(scratch, "--short");
            if (args.porcelain.value == true) try argv.append(scratch, "--porcelain=v1");
            if (args.branch.value != null or args.track.value == true) try argv.append(scratch, "--branch");
            if (args.include_untracked.value) |u| {
                try argv.append(scratch, if (u) "--untracked-files=all" else "--untracked-files=no");
            }
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .diff => {
            try argv.append(scratch, "diff");
            if (args.staged.value == true) try argv.append(scratch, "--staged");
            if (args.stat.value == true) try argv.append(scratch, "--stat");
            if (args.name_only.value == true) try argv.append(scratch, "--name-only");
            if (args.name_status.value == true) try argv.append(scratch, "--name-status");
            if (args.context_lines.value) |n| {
                try argv.append(scratch, try std.fmt.allocPrint(scratch, "--unified={d}", .{n}));
            }
            if (args.base.value != null and args.target.value != null) {
                try argv.append(scratch, args.base.value.?);
                try argv.append(scratch, args.target.value.?);
            } else if (args.base.value) |base| {
                try argv.append(scratch, base);
            } else if (args.target.value) |target| {
                try argv.append(scratch, target);
            } else if (args.ref.value) |ref| {
                try argv.append(scratch, ref);
            }
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .log => {
            try argv.append(scratch, "log");
            const limit = args.limit.value orelse 20;
            try argv.append(scratch, try std.fmt.allocPrint(scratch, "-n{d}", .{limit}));
            if (args.oneline.value == true) try argv.append(scratch, "--oneline");
            if (args.graph.value == true) try argv.append(scratch, "--graph");
            if (args.stat.value == true) try argv.append(scratch, "--stat");
            if (args.name_status.value == true) try argv.append(scratch, "--name-status");
            if (args.all.value == true) try argv.append(scratch, "--all");
            if (args.ref.value) |ref| try argv.append(scratch, ref);
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .show => {
            try argv.append(scratch, "show");
            if (args.stat.value == true) try argv.append(scratch, "--stat");
            if (args.name_only.value == true) try argv.append(scratch, "--name-only");
            if (args.name_status.value == true) try argv.append(scratch, "--name-status");
            if (args.ref.value) |ref| try argv.append(scratch, ref);
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .blame => {
            try argv.append(scratch, "blame");
            if (args.line_range.value) |lr| {
                try argv.append(scratch, "-L");
                try argv.append(scratch, lr);
            }
            if (args.ref.value) |ref| try argv.append(scratch, ref);
            const path = if (args.path.value) |p| p else if (args.paths.value) |ps| blk: {
                if (ps.len != 1) return .{ .err = support.invalid("blame requires exactly one path") };
                break :blk ps[0];
            } else return .{ .err = support.invalid("blame requires path or single-item paths") };
            try argv.append(scratch, "--");
            try argv.append(scratch, path);
        },
        .rev_parse => {
            try argv.append(scratch, "rev-parse");
            const default_mode = if (args.ref.value != null or args.target.value != null) "verify" else "top_level";
            const mode = args.mode.value orelse default_mode;
            if (std.mem.eql(u8, mode, "top_level")) {
                try argv.append(scratch, "--show-toplevel");
            } else if (std.mem.eql(u8, mode, "git_dir")) {
                try argv.append(scratch, "--git-dir");
            } else if (std.mem.eql(u8, mode, "abbrev_ref")) {
                try argv.append(scratch, "--abbrev-ref");
                try argv.append(scratch, args.ref.value orelse args.target.value orelse "HEAD");
            } else if (std.mem.eql(u8, mode, "verify")) {
                const target = args.ref.value orelse args.target.value orelse "HEAD";
                try argv.append(scratch, "--verify");
                try argv.append(scratch, target);
            } else {
                return .{ .err = support.invalid("rev_parse mode must be top_level, git_dir, abbrev_ref, or verify") };
            }
        },
        .ls_files => {
            try argv.append(scratch, "ls-files");
            if (args.staged.value == true) try argv.append(scratch, "--stage");
            if (args.include_untracked.value == true) try argv.appendSlice(scratch, &.{ "--others", "--exclude-standard" });
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .branch => {
            const op = parseOperation(args.operation.value.?).?;
            try argv.append(scratch, "branch");
            switch (op) {
                .list => {
                    if (args.all.value == true) try argv.append(scratch, "-a");
                },
                .create => {
                    const name = switch (requireOne(args.branch.value orelse args.target.value, "branch create requires branch")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    if (args.force.value == true) try argv.append(scratch, "-f");
                    try argv.append(scratch, name);
                    if (args.start_point.value) |sp| try argv.append(scratch, sp);
                },
                .rename => {
                    const next = switch (requireOne(args.new_name.value, "branch rename requires new_name")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.append(scratch, if (args.force.value == true) "-M" else "-m");
                    if (args.branch.value) |old_name| try argv.append(scratch, old_name);
                    try argv.append(scratch, next);
                },
                .delete => {
                    const name = switch (requireOne(args.branch.value orelse args.target.value, "branch delete requires branch")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.append(scratch, if (args.force.value == true) "-D" else "-d");
                    try argv.append(scratch, name);
                },
                else => return .{ .err = support.invalid("branch operation must be list, create, rename, or delete") },
            }
        },
        .worktree => {
            const op = parseOperation(args.operation.value.?).?;
            try argv.append(scratch, "worktree");
            switch (op) {
                .list => try argv.appendSlice(scratch, &.{ "list", "--porcelain" }),
                .add => {
                    const p = switch (requireOne(args.path.value, "worktree add requires path")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.append(scratch, "add");
                    if (args.force.value == true) try argv.append(scratch, "--force");
                    if (args.detach.value == true) {
                        try argv.append(scratch, "--detach");
                    } else if (args.create_branch.value == true) {
                        const b = switch (requireOne(args.branch.value orelse args.new_name.value, "worktree add with create_branch requires branch")) {
                            .ok => |v| v,
                            .err => |e| return .{ .err = e },
                        };
                        try argv.appendSlice(scratch, &.{ "-b", b });
                    }
                    try argv.append(scratch, p);
                    if (args.start_point.value) |sp| {
                        try argv.append(scratch, sp);
                    } else if (args.create_branch.value != true and args.detach.value != true) {
                        if (args.branch.value) |b| try argv.append(scratch, b);
                    }
                },
                .remove => {
                    const p = switch (requireOne(args.path.value, "worktree remove requires path")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.append(scratch, "remove");
                    if (args.force.value == true) try argv.append(scratch, "--force");
                    try argv.append(scratch, p);
                },
                .prune => try argv.append(scratch, "prune"),
                .lock => {
                    const p = switch (requireOne(args.path.value, "worktree lock requires path")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.append(scratch, "lock");
                    if (args.message.value) |reason| try argv.appendSlice(scratch, &.{ "--reason", reason });
                    try argv.append(scratch, p);
                },
                .unlock => {
                    const p = switch (requireOne(args.path.value, "worktree unlock requires path")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.appendSlice(scratch, &.{ "unlock", p });
                },
                else => return .{ .err = support.invalid("worktree operation must be list, add, remove, prune, lock, or unlock") },
            }
        },
        .stash => {
            const op = parseOperation(args.operation.value.?).?;
            try argv.append(scratch, "stash");
            switch (op) {
                .list => try argv.append(scratch, "list"),
                .push => {
                    try argv.append(scratch, "push");
                    if (args.include_untracked.value == true) try argv.append(scratch, "--include-untracked");
                    if (args.staged.value == true) try argv.append(scratch, "--staged");
                    if (args.message.value) |msg| try argv.appendSlice(scratch, &.{ "-m", msg });
                    try appendPaths(&argv, scratch, args.paths.value);
                },
                .pop => {
                    try argv.append(scratch, "pop");
                    if (args.stash_ref.value) |sr| try argv.append(scratch, sr);
                },
                .apply => {
                    try argv.append(scratch, "apply");
                    if (args.stash_ref.value) |sr| try argv.append(scratch, sr);
                },
                .drop => {
                    try argv.append(scratch, "drop");
                    if (args.stash_ref.value) |sr| try argv.append(scratch, sr);
                },
                .clear => try argv.append(scratch, "clear"),
                else => return .{ .err = support.invalid("stash operation must be list, push, pop, apply, drop, or clear") },
            }
        },
        .tag => {
            const op = parseOperation(args.operation.value.?).?;
            try argv.append(scratch, "tag");
            switch (op) {
                .list => try argv.append(scratch, "--list"),
                .create => {
                    const name = switch (requireOne(args.ref.value orelse args.target.value, "tag create requires ref")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    if (args.force.value == true) try argv.append(scratch, "-f");
                    if (args.annotated.value == true or args.message.value != null) {
                        const msg = switch (requireOne(args.message.value, "annotated tag requires message")) {
                            .ok => |v| v,
                            .err => |e| return .{ .err = e },
                        };
                        try argv.appendSlice(scratch, &.{ "-a", name, "-m", msg });
                    } else {
                        try argv.append(scratch, name);
                    }
                    if (args.start_point.value) |sp| try argv.append(scratch, sp);
                },
                .delete => {
                    const name = switch (requireOne(args.ref.value orelse args.target.value, "tag delete requires ref")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.appendSlice(scratch, &.{ "-d", name });
                },
                else => return .{ .err = support.invalid("tag operation must be list, create, or delete") },
            }
        },
        .remote => {
            const op = parseOperation(args.operation.value.?).?;
            try argv.append(scratch, "remote");
            switch (op) {
                .list => try argv.append(scratch, "-v"),
                .add => {
                    const rem = switch (requireOne(args.remote.value, "remote add requires remote")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    const u = switch (requireOne(args.url.value, "remote add requires url")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.appendSlice(scratch, &.{ "add", rem, u });
                },
                .remove => {
                    const rem = switch (requireOne(args.remote.value, "remote remove requires remote")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.appendSlice(scratch, &.{ "remove", rem });
                },
                .set_url => {
                    const rem = switch (requireOne(args.remote.value, "remote set_url requires remote")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    const u = switch (requireOne(args.url.value, "remote set_url requires url")) {
                        .ok => |v| v,
                        .err => |e| return .{ .err = e },
                    };
                    try argv.appendSlice(scratch, &.{ "set-url", rem, u });
                },
                else => return .{ .err = support.invalid("remote operation must be list, add, remove, or set_url") },
            }
        },
        .add => {
            try argv.append(scratch, "add");
            if (args.force.value == true) try argv.append(scratch, "--force");
            if (args.all.value == true) {
                try argv.append(scratch, "--all");
            } else {
                const items = args.paths.value orelse return .{ .err = support.invalid("add requires paths or all=true") };
                if (items.len == 0) return .{ .err = support.invalid("add paths must not be empty") };
                try appendPaths(&argv, scratch, items);
            }
        },
        .restore => {
            try argv.append(scratch, "restore");
            if (args.staged.value == true) try argv.append(scratch, "--staged");
            if (args.ref.value) |src| try argv.appendSlice(scratch, &.{ "--source", src });
            const items = args.paths.value orelse return .{ .err = support.invalid("restore requires non-empty paths") };
            if (items.len == 0) return .{ .err = support.invalid("restore requires non-empty paths") };
            try appendPaths(&argv, scratch, items);
        },
        .commit => {
            if (args.message.value == null and args.amend.value != true) {
                return .{ .err = support.invalid("commit requires message unless amend=true") };
            }
            try argv.append(scratch, "commit");
            if (args.all.value == true) try argv.append(scratch, "--all");
            if (args.amend.value == true) try argv.append(scratch, "--amend");
            if (args.message.value) |msg| {
                try argv.appendSlice(scratch, &.{ "-m", msg });
            } else {
                try argv.append(scratch, "--no-edit");
            }
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .@"switch" => {
            try argv.append(scratch, "switch");
            if (args.detach.value == true) {
                const target = switch (requireOne(args.target.value orelse args.start_point.value, "switch --detach requires target")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try argv.appendSlice(scratch, &.{ "--detach", target });
            } else if (args.create_branch.value == true) {
                const b = switch (requireOne(args.branch.value orelse args.new_name.value, "switch create_branch requires branch")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try argv.appendSlice(scratch, &.{ if (args.force.value == true) "-C" else "-c", b });
                if (args.start_point.value) |sp| try argv.append(scratch, sp);
            } else {
                const b = switch (requireOne(args.branch.value orelse args.target.value, "switch requires branch")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try argv.append(scratch, b);
            }
        },
        .merge => {
            try argv.append(scratch, "merge");
            if (args.abort.value == true and args.@"continue".value == true) {
                return .{ .err = support.invalid("abort and continue are mutually exclusive") };
            }
            if (args.abort.value == true) {
                try argv.append(scratch, "--abort");
            } else if (args.@"continue".value == true) {
                try argv.appendSlice(scratch, &.{ "--continue", "--no-edit" });
            } else {
                const target = switch (requireOne(args.target.value orelse args.branch.value, "merge requires target")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                if (args.no_ff.value == true) try argv.append(scratch, "--no-ff");
                if (args.squash.value == true) try argv.append(scratch, "--squash");
                if (args.message.value) |msg| try argv.appendSlice(scratch, &.{ "-m", msg });
                try argv.appendSlice(scratch, &.{ "--no-edit", target });
            }
        },
        .rebase => {
            try argv.append(scratch, "rebase");
            if (args.abort.value == true and args.@"continue".value == true) {
                return .{ .err = support.invalid("abort and continue are mutually exclusive") };
            }
            if (args.abort.value == true) {
                try argv.append(scratch, "--abort");
            } else if (args.@"continue".value == true) {
                try argv.append(scratch, "--continue");
            } else {
                if (args.onto.value) |onto| {
                    try argv.appendSlice(scratch, &.{ "--onto", onto });
                }
                const target = switch (requireOne(args.target.value orelse args.branch.value, "rebase requires target")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try argv.append(scratch, target);
            }
        },
        .cherry_pick => {
            try argv.append(scratch, "cherry-pick");
            if (args.abort.value == true and args.@"continue".value == true) {
                return .{ .err = support.invalid("abort and continue are mutually exclusive") };
            }
            if (args.abort.value == true) {
                try argv.append(scratch, "--abort");
            } else if (args.@"continue".value == true) {
                try argv.append(scratch, "--continue");
            } else {
                const target = switch (requireOne(args.target.value orelse args.ref.value, "cherry_pick requires target")) {
                    .ok => |v| v,
                    .err => |e| return .{ .err = e },
                };
                try argv.appendSlice(scratch, &.{ "--no-edit", target });
            }
        },
        .reset => {
            try argv.append(scratch, "reset");
            const has_paths = args.paths.value != null and args.paths.value.?.len > 0;
            if (args.mode.value) |mode| {
                if (has_paths) return .{ .err = support.invalid("reset mode cannot be combined with paths") };
                if (std.mem.eql(u8, mode, "soft")) {
                    try argv.append(scratch, "--soft");
                } else if (std.mem.eql(u8, mode, "mixed")) {
                    try argv.append(scratch, "--mixed");
                } else if (std.mem.eql(u8, mode, "hard")) {
                    try argv.append(scratch, "--hard");
                } else {
                    return .{ .err = support.invalid("reset mode must be soft, mixed, or hard") };
                }
            }
            if (args.ref.value orelse args.target.value) |ref| try argv.append(scratch, ref);
            try appendPaths(&argv, scratch, args.paths.value);
        },
        .init => {
            try argv.append(scratch, "init");
            if (args.branch.value) |b| try argv.appendSlice(scratch, &.{ "--initial-branch", b });
            if (args.path.value) |p| try argv.append(scratch, p);
        },
        .fetch => {
            try argv.append(scratch, "fetch");
            if (args.all.value == true) try argv.append(scratch, "--all");
            if (args.prune.value == true) try argv.append(scratch, "--prune");
            if (args.tags.value == true) try argv.append(scratch, "--tags");
            if (args.depth.value) |d| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--depth={d}", .{d}));
            if (args.remote.value) |rem| try argv.append(scratch, rem);
            if (args.ref.value) |ref| try argv.append(scratch, ref);
        },
        .pull => {
            try argv.append(scratch, "pull");
            if (args.rebase.value == true) try argv.append(scratch, "--rebase");
            if (args.ff_only.value == true) try argv.append(scratch, "--ff-only");
            try argv.append(scratch, "--no-edit");
            if (args.remote.value) |rem| try argv.append(scratch, rem);
            if (args.branch.value) |b| try argv.append(scratch, b);
        },
        .push => {
            try argv.append(scratch, "push");
            if (args.set_upstream.value == true) try argv.append(scratch, "--set-upstream");
            if (args.force.value == true) try argv.append(scratch, "--force-with-lease");
            if (args.tags.value == true) try argv.append(scratch, "--tags");
            if (args.remote.value) |rem| try argv.append(scratch, rem);
            if (args.branch.value orelse args.target.value) |b| try argv.append(scratch, b);
        },
        .clone => {
            const url = switch (requireOne(args.url.value, "clone requires url")) {
                .ok => |v| v,
                .err => |e| return .{ .err = e },
            };
            try argv.append(scratch, "clone");
            if (args.branch.value) |b| try argv.appendSlice(scratch, &.{ "--branch", b });
            if (args.depth.value) |d| try argv.append(scratch, try std.fmt.allocPrint(scratch, "--depth={d}", .{d}));
            try argv.append(scratch, "--");
            try argv.append(scratch, url);
            if (args.path.value) |p| try argv.append(scratch, p);
        },
    }

    const env = try scratch.dupe(types.EnvEntry, &.{
        .{ .key = "GIT_TERMINAL_PROMPT", .value = "0" },
        .{ .key = "GIT_PAGER", .value = "" },
    });

    return .{ .ok = .{
        .program = "git",
        .args = try argv.toOwnedSlice(scratch),
        .cwd = args.cwd.value,
        .env = env,
        .pty = null,
        .capture = .pipes,
    } };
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
        const spec = switch (buildProcessSpec(scratch, parsed) catch {
            const f = support.allocationFailed();
            output.returnFailure(f);
            return;
        }) {
            .ok => |s| s,
            .err => |failure| {
                output.returnFailure(failure);
                return;
            },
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
        const git_scope = if (parsed.paths.value) |paths|
            (if (paths.len > 0) paths[0] else (parsed.cwd.value orelse "."))
        else
            (parsed.cwd.value orelse ".");
        const git_kind: []const u8 = if (parseCommand(parsed.command.value)) |cmd| switch (cmd) {
            .status, .diff, .log, .show, .blame, .rev_parse, .ls_files => "inspect",
            .branch, .worktree, .stash, .tag, .remote => blk: {
                const is_list = if (parsed.operation.value) |op|
                    parseOperation(op) == .list
                else
                    true;
                break :blk if (is_list) "inspect" else "mutate";
            },
            .add, .restore, .commit, .@"switch", .merge, .rebase, .cherry_pick, .reset, .init, .pull, .clone => "mutate",
            .fetch, .push => "execute",
        } else "execute";
        switch (outcome) {
            .final => |short| {
                const content = shell.shortOutcomeJson(scratch, short) catch {
                    const f = support.allocationFailed();
                    output.returnFailure(f);
                    return;
                };
                const failure = shell.shortOutcomeFailure(scratch, short);
                const ev_outcome = if (failure == null) "exit_0" else "exit_nonzero";
                const ev_failure = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = "git",
                    .kind = git_kind,
                    .scope = git_scope,
                    .outcome = ev_outcome,
                    .summary = parsed.command.value,
                });
                output.returnInvokeFinalWithFailure(content, goal.mergeToolFailure(scratch, failure, ev_failure));
            },
            .job => |job| {
                // WIT `process-job` carries no failure field and Core `turn_facts` tracks live jobs directly.
                _ = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = "git",
                    .kind = git_kind,
                    .scope = git_scope,
                    .outcome = "background_job_started",
                    .process_id = job.process.id,
                    .summary = parsed.command.value,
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
