//! Reusable Component Model Async (Canonical ABI) constants, layouts and core Wasm intrinsics.
const builtin = @import("builtin");
const std = @import("std");
const types = @import("agent_types.zig");
const wire = @import("imports.zig");
const codec = if (builtin.cpu.arch == .wasm32) @import("codec.zig") else struct {};

pub const CALLBACK_EXIT: u32 = 0;
pub const CALLBACK_YIELD: u32 = 1;

pub inline fn callbackWait(waitable_set: u32) u32 {
    return 2 | (waitable_set << 4);
}

pub inline fn callbackPoll(waitable_set: u32) u32 {
    return 3 | (waitable_set << 4);
}

pub const EVENT_NONE: u32 = 0;
pub const EVENT_SUBTASK: u32 = 1;
pub const EVENT_STREAM_READ: u32 = 2;
pub const EVENT_STREAM_WRITE: u32 = 3;
pub const EVENT_FUTURE_READ: u32 = 4;
pub const EVENT_FUTURE_WRITE: u32 = 5;
pub const EVENT_TASK_CANCELLED: u32 = 6;

pub const SUBTASK_STARTING: u32 = 0;
pub const SUBTASK_STARTED: u32 = 1;
pub const SUBTASK_RETURNED: u32 = 2;
pub const SUBTASK_START_CANCELLED: u32 = 3;
pub const SUBTASK_RETURN_CANCELLED: u32 = 4;

pub inline fn subtaskState(code: u32) u32 {
    return code & 0xf;
}

pub inline fn subtaskHandle(code: u32) u32 {
    return code >> 4;
}

pub const BLOCKED: u32 = 0xffff_ffff;
pub const STREAM_COMPLETED: u32 = 0;
pub const STREAM_DROPPED: u32 = 1;
pub const STREAM_CANCELLED: u32 = 2;

pub inline fn streamState(code: u32) u32 {
    return code & 0xf;
}

pub inline fn streamCount(code: u32) u32 {
    return code >> 4;
}

pub inline fn handleReadable(pair: u64) u32 {
    return @truncate(pair);
}

pub inline fn handleWritable(pair: u64) u32 {
    return @truncate(pair >> 32);
}

/// Canonical ABI memory layout for `microcrab:session/types@0.6.0#output-chunk`.
pub const OutputChunk = extern struct {
    channel_ptr: u32 = 0,
    channel_len: u32 = 0,
    content_ptr: u32 = 0,
    content_len: u32 = 0,
};

/// Canonical ABI memory layout for `result<_, microcrab:session/types@0.6.0#tool-failure>`.
pub const FutureTerminal = extern struct {
    tag: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    kind: u8 = 0,
    _pad1: [3]u8 = .{ 0, 0, 0 },
    code_ptr: u32 = 0,
    code_len: u32 = 0,
    msg_ptr: u32 = 0,
    msg_len: u32 = 0,
    retryable: u8 = 0,
    _pad2: [3]u8 = .{ 0, 0, 0 },
};

comptime {
    std.debug.assert(@sizeOf(OutputChunk) == 16);
    std.debug.assert(@alignOf(OutputChunk) == 4);
    std.debug.assert(@sizeOf(FutureTerminal) == 28);
    std.debug.assert(@alignOf(FutureTerminal) == 4);
}

inline fn slicePtr(bytes: []const u8) u32 {
    return if (bytes.len == 0) 0 else @intFromPtr(bytes.ptr);
}

/// Canonical ABI core Wasm intrinsics for `microcrab:agent@0.13.3`.
pub const wasm = if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
    pub extern "$root" fn @"[waitable-set-new]"() callconv(.C) u32;
    pub extern "$root" fn @"[waitable-set-drop]"(set: u32) callconv(.C) void;
    pub extern "$root" fn @"[waitable-join]"(waitable: u32, set: u32) callconv(.C) void;
    pub extern "$root" fn @"[context-get-0]"() callconv(.C) u32;
    pub extern "$root" fn @"[context-set-0]"(val: u32) callconv(.C) void;
    pub extern "$root" fn @"[subtask-drop]"(subtask: u32) callconv(.C) void;
    pub extern "$root" fn @"[subtask-cancel]"(subtask: u32) callconv(.C) u32;

    pub extern "[export]$root" fn @"[task-cancel]"() callconv(.C) void;
    pub extern "[export]$root" fn @"[task-return]resolve"(
        tag: u32,
        ptr: u32,
        len: u32,
    ) callconv(.C) void;
    pub extern "[export]$root" fn @"[task-return]on-session-created"(
        tag: u32,
        code_ptr: u32,
        code_len: u32,
        msg_ptr: u32,
        msg_len: u32,
    ) callconv(.C) void;
    pub extern "[export]$root" fn @"[task-return]init"(
        tag: u32,
        code_ptr: u32,
        code_len: u32,
        msg_ptr: u32,
        msg_len: u32,
    ) callconv(.C) void;
    pub extern "[export]$root" fn @"[task-return]invoke"(
        p0: u32,
        p1: u32,
        p2: u64,
        p3: u32,
        p4: u32,
        p5: u32,
        p6: u32,
        p7: u32,
        p8: u32,
        p9: u32,
        p10: u32,
        p11: u32,
        p12: u32,
        p13: u32,
    ) callconv(.C) void;

    pub extern "[export]$root" fn @"[stream-new-0]invoke"() callconv(.C) u64;
    pub extern "[export]$root" fn @"[async-lower][stream-write-0]invoke"(
        writable: u32,
        ptr: u32,
        len: u32,
    ) callconv(.C) u32;
    pub extern "[export]$root" fn @"[stream-cancel-write-0]invoke"(
        writable: u32,
    ) callconv(.C) u32;
    pub extern "[export]$root" fn @"[stream-drop-writable-0]invoke"(writable: u32) callconv(.C) void;

    pub extern "[export]$root" fn @"[future-new-1]invoke"() callconv(.C) u64;
    pub extern "[export]$root" fn @"[async-lower][future-write-1]invoke"(
        writable: u32,
        ptr: u32,
    ) callconv(.C) u32;
    pub extern "[export]$root" fn @"[future-cancel-write-1]invoke"(
        writable: u32,
    ) callconv(.C) u32;
    pub extern "[export]$root" fn @"[future-drop-writable-1]invoke"(writable: u32) callconv(.C) void;

    pub fn returnResolveOk(json: []const u8) void {
        @"[task-return]resolve"(0, slicePtr(json), @intCast(json.len));
    }

    pub fn returnResolveErr(message: []const u8) void {
        @"[task-return]resolve"(1, slicePtr(message), @intCast(message.len));
    }

    pub fn returnOnSessionCreatedReady() void {
        @"[task-return]on-session-created"(0, 0, 0, 0, 0);
    }

    pub fn returnOnSessionCreatedFailed(code: []const u8, message: []const u8) void {
        @"[task-return]on-session-created"(
            1,
            slicePtr(code),
            @intCast(code.len),
            slicePtr(message),
            @intCast(message.len),
        );
    }

    pub fn returnInitReady() void {
        @"[task-return]init"(0, 0, 0, 0, 0);
    }

    pub fn returnInitFailed(code: []const u8, message: []const u8) void {
        @"[task-return]init"(
            1,
            slicePtr(code),
            @intCast(code.len),
            slicePtr(message),
            @intCast(message.len),
        );
    }

    pub fn returnInvokeFinal(content: []const u8) void {
        returnInvokeFinalWithFailure(content, null);
    }

    pub fn returnInvokeFinalWithFailure(content: []const u8, failure: ?types.ToolFailure) void {
        if (failure) |f| {
            @"[task-return]invoke"(
                0,
                0,
                @as(u64, slicePtr(content)),
                @intCast(content.len),
                1,
                @intFromEnum(f.kind),
                slicePtr(f.code),
                @intCast(f.code.len),
                slicePtr(f.message),
                @intCast(f.message.len),
                @intFromBool(f.retryable),
                0,
                0,
                0,
            );
        } else {
            @"[task-return]invoke"(
                0,
                0,
                @as(u64, slicePtr(content)),
                @intCast(content.len),
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                0,
            );
        }
    }

    pub const TaskReturn = @TypeOf(&@"[task-return]invoke");

    pub fn returnInvokeProcessJobTo(
        taskReturn: TaskReturn,
        handle_id: u64,
        pid: ?u32,
        initial_stdout: []const u8,
        initial_stderr: []const u8,
        truncated: bool,
        include_initial: bool,
        private_media_type: ?[]const u8,
    ) void {
        const has_pid: u32 = @intFromBool(pid != null);
        const pid_val: u32 = pid orelse 0;
        const has_mime: u32 = @intFromBool(private_media_type != null);
        const mime = private_media_type orelse "";
        taskReturn(
            0,
            1,
            handle_id,
            has_pid,
            pid_val,
            slicePtr(initial_stdout),
            @intCast(initial_stdout.len),
            slicePtr(initial_stderr),
            @intCast(initial_stderr.len),
            @intFromBool(truncated),
            @intFromBool(include_initial),
            has_mime,
            slicePtr(mime),
            @intCast(mime.len),
        );
    }

    pub fn returnInvokeStreamJob(initial: []const u8, events_readable: u32, terminal_readable: u32) void {
        returnInvokeStreamJobTo(&@"[task-return]invoke", initial, events_readable, terminal_readable);
    }

    pub fn returnInvokeStreamJobTo(taskReturn: TaskReturn, initial: []const u8, events_readable: u32, terminal_readable: u32) void {
        taskReturn(
            0,
            2,
            @as(u64, slicePtr(initial)),
            @intCast(initial.len),
            events_readable,
            terminal_readable,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        );
    }

    pub fn returnInvokeError(kind: u32, code: []const u8, message: []const u8, retryable: bool) void {
        returnInvokeErrorTo(&@"[task-return]invoke", kind, code, message, retryable);
    }

    pub fn returnInvokeErrorTo(taskReturn: TaskReturn, kind: u32, code: []const u8, message: []const u8, retryable: bool) void {
        taskReturn(
            1,
            kind,
            @as(u64, slicePtr(code)),
            @intCast(code.len),
            slicePtr(message),
            @intCast(message.len),
            @intFromBool(retryable),
            0,
            0,
            0,
            0,
            0,
            0,
            0,
        );
    }
} else struct {};

/// Separate optional Canonical ABI intrinsics for `microcrab:agent/mutation`.
/// Kept outside `wasm` so agents that do not export `mutation` never import this symbol.
pub fn MutationWasm(comptime version: []const u8) type {
    return if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
        const TaskReturnFn = fn (u32, u32, u32, u32, u32) callconv(.C) void;
        const returnFn = wire.function(
            TaskReturnFn,
            "[export]microcrab:agent/mutation@" ++ version,
            "[task-return]travel-mutation",
        );

        pub fn returnTravelOk() void {
            returnFn(0, 0, 0, 0, 0);
        }

        pub fn returnTravelError(code: []const u8, message: []const u8) void {
            returnFn(
                1,
                slicePtr(code),
                @intCast(code.len),
                slicePtr(message),
                @intCast(message.len),
            );
        }
    } else struct {};
}

pub const mutation_wasm = MutationWasm("0.13.2");
pub const mutation_wasm_0133 = MutationWasm("0.13.3");

/// Separate optional Canonical ABI intrinsics for `microcrab:agent/lifecycle`.
/// Kept outside `wasm` so agents that do not export `lifecycle` never import this symbol.
pub fn LifecycleWasm(comptime version: []const u8) type {
    return if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
        const TaskReturnFn = fn (u32, u32, u32, u32, u32) callconv(.C) void;
        const returnFn = wire.function(
            TaskReturnFn,
            "[export]microcrab:agent/lifecycle@" ++ version,
            "[task-return]on-event",
        );

        pub fn returnAck() void {
            returnFn(0, 0, 0, 0, 0);
        }

        pub fn returnCompact(summary: ?[]const u8) void {
            if (summary) |text| {
                returnFn(0, 1, 1, slicePtr(text), @intCast(text.len));
            } else {
                returnFn(0, 1, 0, 0, 0);
            }
        }

        pub fn returnFailure(code: []const u8, message: []const u8) void {
            returnFn(
                1,
                slicePtr(code),
                @intCast(code.len),
                slicePtr(message),
                @intCast(message.len),
            );
        }
    } else struct {};
}

pub const lifecycle_wasm = LifecycleWasm("0.13.2");
pub const lifecycle_wasm_0133 = LifecycleWasm("0.13.3");

/// Separate optional Canonical ABI intrinsics for `microcrab:agent/slash@0.13.3`.
/// Kept outside `wasm` so agents that do not export `slash` never import these symbols.
pub const slash_wasm_0133 = if (builtin.cpu.arch == .wasm32 and builtin.os.tag == .freestanding) struct {
    pub extern "[export]microcrab:agent/slash@0.13.3" fn @"[task-return]list-commands"(
        tag: u32,
        ptr: u32,
        len: u32,
    ) callconv(.C) void;

    pub extern "[export]microcrab:agent/slash@0.13.3" fn @"[task-return]execute-slash"(
        tag: u32,
        inner_tag_or_err_ptr: u32,
        p0_or_err_len: u32,
        p1: u32,
        p2: u32,
        p3: u32,
        p4: u32,
    ) callconv(.C) void;

    pub fn returnListCommandsOk(scratch: std.mem.Allocator, specs: []const types.SlashCommandSpec) void {
        var wire_pair: [8]u8 align(4) = undefined;
        codec.lowerScratch([]const types.SlashCommandSpec, scratch, specs, &wire_pair);
        const ptr = std.mem.readInt(u32, wire_pair[0..4], .little);
        const len = std.mem.readInt(u32, wire_pair[4..8], .little);
        @"[task-return]list-commands"(0, ptr, len);
    }

    pub fn returnListCommandsErr(message: []const u8) void {
        @"[task-return]list-commands"(1, slicePtr(message), @intCast(message.len));
    }

    pub fn returnDirectOutput(content: []const u8, visibility: types.SlashVisibility) void {
        @"[task-return]execute-slash"(
            0,
            0,
            slicePtr(content),
            @intCast(content.len),
            @intFromEnum(visibility),
            0,
            0,
        );
    }

    pub fn returnContinueWithLlm(prompt: []const u8, preamble: ?[]const u8) void {
        if (preamble) |pre| {
            @"[task-return]execute-slash"(
                0,
                1,
                slicePtr(prompt),
                @intCast(prompt.len),
                1,
                slicePtr(pre),
                @intCast(pre.len),
            );
        } else {
            @"[task-return]execute-slash"(
                0,
                1,
                slicePtr(prompt),
                @intCast(prompt.len),
                0,
                0,
                0,
            );
        }
    }

    pub fn returnRejected(reason: []const u8) void {
        @"[task-return]execute-slash"(0, 2, slicePtr(reason), @intCast(reason.len), 0, 0, 0);
    }

    pub fn returnExecuteErr(message: []const u8) void {
        @"[task-return]execute-slash"(1, slicePtr(message), @intCast(message.len), 0, 0, 0, 0);
    }
} else struct {};

test "async abi bit helpers match canonical abi constants" {
    try std.testing.expectEqual(@as(u32, 0x22), callbackWait(2));
    try std.testing.expectEqual(@as(u32, 0x33), callbackPoll(3));
    try std.testing.expectEqual(SUBTASK_RETURNED, subtaskState(0x52));
    try std.testing.expectEqual(@as(u32, 5), subtaskHandle(0x52));
    try std.testing.expectEqual(STREAM_COMPLETED, streamState(0x10));
    try std.testing.expectEqual(@as(u32, 1), streamCount(0x10));
    try std.testing.expectEqual(@as(u32, 7), handleReadable((@as(u64, 9) << 32) | 7));
    try std.testing.expectEqual(@as(u32, 9), handleWritable((@as(u64, 9) << 32) | 7));
}

test "lifecycle abi types compile and construct cleanly" {
    const ev = types.LifecycleEvent{
        .after_compact_summary = .{
            .trigger = .self_triggered,
            .summary = "summary",
            .instructions = "inst",
            .hint_json = "{}",
        },
    };
    try std.testing.expectEqual(types.CompactTrigger.self_triggered, ev.after_compact_summary.trigger);
    const ack = types.LifecycleResult{ .ok = .{ .ack = {} } };
    try std.testing.expect(ack == .ok);
    const compact = types.LifecycleResult{ .ok = .{ .compact = .{ .summary = "rewritten" } } };
    try std.testing.expectEqualStrings("rewritten", compact.ok.compact.summary.?);
}
