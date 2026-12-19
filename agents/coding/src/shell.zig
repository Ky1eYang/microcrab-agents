//! Run the Host's linked shell asynchronously via `microcrab:host/process@0.2.0`.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("coding_abi");
const catalog = @import("catalog.zig");
const support = @import("shell_support.zig");
const goal = @import("goal.zig");
const types = abi.types;
const invocation = abi.invocation;
const Allocator = std.mem.Allocator;

const final_bytes: usize = 64;
const prefix_limit: usize = 65;

pub const Arguments = struct {
    command: support.String,
    cwd: support.PresentString = .{},
    yield_ms: support.Unsigned(u64) = .{ .value = 1000 },
};

pub fn parseArgs(scratch: Allocator, arguments: []const u8) types.Result(Arguments, types.ToolFailure) {
    const args = switch (support.parse(Arguments, scratch, arguments)) {
        .ok => |value| value,
        .err => |failure| return .{ .err = failure },
    };
    if (support.checkString(args.command.value, 65_536)) |failure| return .{ .err = failure };
    if (args.cwd.value) |cwd| if (support.checkString(cwd, 4096)) |failure| return .{ .err = failure };
    if (args.yield_ms.value > 60_000) return .{ .err = support.invalid("numeric argument must be between 0 and 60000") };
    return .{ .ok = args };
}

pub fn buildProcessSpec(
    scratch: Allocator,
    host_info: catalog.HostInfo,
    command: []const u8,
    cwd: ?[]const u8,
) Allocator.Error!types.ProcessSpec {
    const args: []const []const u8 = if (host_info.os_family == .windows) blk: {
        const wrapped = try std.mem.concat(scratch, u8, &.{
            "[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false); [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false); $OutputEncoding = [Console]::OutputEncoding;\n",
            command,
        });
        break :blk try scratch.dupe([]const u8, &.{ "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", wrapped });
    } else try scratch.dupe([]const u8, &.{ "-c", command });

    return .{
        .program = host_info.shell,
        .args = args,
        .cwd = cwd,
        .env = &.{},
        .pty = null,
        .capture = .pipes,
    };
}

pub fn terminalFailure(scratch: Allocator, state: types.ProcessState) ?types.ToolFailure {
    return switch (state) {
        .running => null,
        .failed => |message| support.failed("failed", message),
        .exited => |exit| blk: {
            const code = exit.code orelse break :blk null;
            if (code == 0) break :blk null;
            const message = std.fmt.allocPrint(scratch, "Process exited with code {d}", .{code}) catch break :blk support.allocationFailed();
            break :blk support.failed("failed", message);
        },
    };
}

pub const runtime = if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
    pub fn run(output: invocation.Invocation, scratch: Allocator, host_info: catalog.HostInfo, arguments: []const u8) void {
        const parsed = switch (parseArgs(scratch, arguments)) {
            .ok => |v| v,
            .err => |failure| {
                output.returnFailure(failure);
                return;
            },
        };
        const spec = buildProcessSpec(scratch, host_info, parsed.command.value, parsed.cwd.value) catch {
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
                const failure = processErrorToFailure(err);
                output.returnFailure(failure);
                return;
            },
        };
        const shell_tool = host_info.shellName() orelse "shell";
        switch (outcome) {
            .final => |short| {
                const content = shortOutcomeJson(scratch, short) catch {
                    const f = support.allocationFailed();
                    output.returnFailure(f);
                    return;
                };
                const failure = shortOutcomeFailure(scratch, short);
                const ev_outcome = if (failure == null) "exit_0" else "exit_nonzero";
                const ev_failure = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = shell_tool,
                    .kind = "execute",
                    .scope = parsed.cwd.value orelse ".",
                    .outcome = ev_outcome,
                    .summary = ev_outcome,
                });
                output.returnInvokeFinalWithFailure(content, goal.mergeToolFailure(scratch, failure, ev_failure));
            },
            .job => |job| {
                // WIT `process-job` carries no failure field and Core `turn_facts` tracks live jobs directly.
                _ = goal.recordToolEvidence(scratch, abi.session, .{
                    .tool = shell_tool,
                    .kind = "execute",
                    .scope = parsed.cwd.value orelse ".",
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

pub fn lossyUtf8(scratch: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return raw;
    var out = std.ArrayListUnmanaged(u8){};
    var i: usize = 0;
    while (i < raw.len) {
        const seq_len = std.unicode.utf8ByteSequenceLength(raw[i]) catch {
            try out.appendSlice(scratch, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + seq_len <= raw.len) {
            if (std.unicode.utf8Decode(raw[i .. i + seq_len])) |_| {
                try out.appendSlice(scratch, raw[i .. i + seq_len]);
                i += seq_len;
                continue;
            } else |_| {}
        }
        try out.appendSlice(scratch, "\u{FFFD}");
        i += 1;
    }
    return out.toOwnedSlice(scratch);
}

pub fn processErrorToFailure(err: abi.process_runner.ProcessError) types.ToolFailure {
    if (err.stage == .spawn and err.host.category == .timeout) {
        return .{ .kind = .timeout, .code = "startup_timeout", .message = err.host.message, .retryable = false };
    }
    return support.hostFailure(err.host);
}

pub fn shortOutcomeJson(scratch: Allocator, short: abi.process_runner.ShortResult) Allocator.Error![]const u8 {
    return std.json.stringifyAlloc(scratch, .{
        .exit_code = short.exit_code,
        .stderr = try lossyUtf8(scratch, short.stderr),
        .stdout = try lossyUtf8(scratch, short.stdout),
    }, .{});
}

pub fn shortOutcomeFailure(scratch: Allocator, short: abi.process_runner.ShortResult) ?types.ToolFailure {
    if (short.failed_message) |msg| return support.failed("failed", msg);
    if (short.exit_code) |code| {
        if (code != 0) {
            const msg = std.fmt.allocPrint(scratch, "Process exited with code {d}", .{code}) catch "Process exited with nonzero status";
            return support.failed("failed", msg);
        }
    }
    return null;
}
