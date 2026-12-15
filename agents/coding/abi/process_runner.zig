//! Stackful Component Model client binding for `microcrab:auxiliary/process@0.12.0`.
const std = @import("std");
const agent_abi = @import("agent_abi");
const types = @import("types.zig");
const codec = agent_abi.codec;
const layout = agent_abi.layout;
const wire = agent_abi.imports;
const Allocator = std.mem.Allocator;

const runner_module = "microcrab:auxiliary/process@0.12.0";

pub const ProcessStage = enum {
    spawn,
    wait_for_state,
    read_stdout,
    read_stderr,
    release,
};

pub const ProcessError = struct {
    stage: ProcessStage,
    host: types.HostError,
};

pub const ShortResult = struct {
    exit_code: ?i32,
    failed_message: ?[]const u8,
    stdout: []const u8,
    stderr: []const u8,
};

pub const JobHandoff = struct {
    process: types.ProcessHandle,
    initial_stdout: []const u8,
    initial_stderr: []const u8,
    truncated: bool,
    include_initial: bool,
};

pub const RunOutcome = union(enum) {
    final: ShortResult,
    job: JobHandoff,
};

pub const ProbeResult = union(enum) {
    exited: ?i32,
    timed_out: void,
    failed: []const u8,
    spawn_error: types.HostError,
};

pub const ObserveOptions = struct {
    yield_ms: u64,
    final_bytes: u32,
    prefix_limit: u32,
    allow_short_release: bool,
};

const RunArgs = struct {
    spec: types.ProcessSpec,
    options: ObserveOptions,
};

pub fn run(scratch: Allocator, spec: types.ProcessSpec, options: ObserveOptions) types.Result(RunOutcome, ProcessError) {
    const raw = wire.function(fn (u32, u32) callconv(.C) void, runner_module, "run");
    const args_layout = comptime layout.of(RunArgs);
    const args_bytes = scratch.alignedAlloc(u8, @intCast(args_layout.alignment), args_layout.size) catch @trap();
    codec.lowerScratch(RunArgs, scratch, .{ .spec = spec, .options = options }, args_bytes);
    return wire.call(types.Result(RunOutcome, ProcessError), scratch, raw, .{codec.pointer(args_bytes)});
}

pub fn probe(scratch: Allocator, spec: types.ProcessSpec, timeout_ms: u64) ProbeResult {
    const raw = wire.function(
        fn (u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u32, u64, u32) callconv(.C) void,
        runner_module,
        "probe",
    );
    const args_layout = comptime layout.of([]const []const u8);
    var args_bytes: [args_layout.size]u8 align(args_layout.alignment) = undefined;
    codec.lowerScratch([]const []const u8, scratch, spec.args, &args_bytes);
    const args_ptr = std.mem.readInt(u32, args_bytes[0..4], .little);
    const args_len = std.mem.readInt(u32, args_bytes[4..8], .little);

    const env_layout = comptime layout.of([]const types.EnvEntry);
    var env_bytes: [env_layout.size]u8 align(env_layout.alignment) = undefined;
    codec.lowerScratch([]const types.EnvEntry, scratch, spec.env, &env_bytes);
    const env_ptr = std.mem.readInt(u32, env_bytes[0..4], .little);
    const env_len = std.mem.readInt(u32, env_bytes[4..8], .little);

    const has_cwd: u32 = @intFromBool(spec.cwd != null);
    const cwd_slice = wire.slice(spec.cwd orelse "");
    const has_pty: u32 = @intFromBool(spec.pty != null);
    const pty_rows: u32 = if (spec.pty) |pty| pty.rows else 0;
    const pty_cols: u32 = if (spec.pty) |pty| pty.cols else 0;
    const capture: u32 = @intFromEnum(spec.capture);
    const detach_descendants: u32 = @intFromBool(spec.detach_descendants);

    return wire.call(
        ProbeResult,
        scratch,
        raw,
        wire.slice(spec.program) ++
            .{ args_ptr, args_len, has_cwd } ++
            cwd_slice ++
            .{ env_ptr, env_len, has_pty, pty_rows, pty_cols, capture, detach_descendants, timeout_ms },
    );
}
