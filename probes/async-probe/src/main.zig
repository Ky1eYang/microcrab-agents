//! Zig 0.13.0 Gate 2 probe exercising `[async-lift]`, `[callback][async-lift]`,
//! `[async-lower]` over `microcrab:host/net@0.2.0`, `stream<output-chunk>`, and `future<result<_, tool-failure>>`.
const std = @import("std");
const abi = @import("agent_abi");
const async_abi = abi.async_abi;
const w = async_abi.wasm;
const alloc = abi.wasm_abi.allocator;

comptime {
    _ = abi.wasm_abi.cabi_realloc;
}

extern "microcrab:host/host-info@0.2.0" fn @"host-info"(ret_ptr: u32) callconv(.C) void;
extern "microcrab:host/net@0.2.0" fn @"[async-lower]connect-tcp"(host_ptr: u32, host_len: u32, port: u32, ret_ptr: u32) callconv(.C) u32;
extern "microcrab:host/net@0.2.0" fn @"[async-lower]read"(socket_id: u64, max: u32, ret_ptr: u32) callconv(.C) u32;
extern "microcrab:host/net@0.2.0" fn @"[async-lower]write"(socket_id: u64, data_ptr: u32, data_len: u32, ret_ptr: u32) callconv(.C) u32;
extern "microcrab:host/net@0.2.0" fn @"[async-lower]close-socket"(socket_id: u64, ret_ptr: u32) callconv(.C) u32;

const ConnectRet = extern struct {
    tag: u8 = 0,
    _pad0: [7]u8 = .{0} ** 7,
    socket_id: u64 = 0,
    extra: u64 = 0,
};

const HostErrView = struct {
    retryable: bool,
    message: []const u8,
};

const ReadRet = extern struct {
    tag: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    f1: u32 = 0,
    f2: u32 = 0,
    f3: u32 = 0,
};

const WriteRet = extern struct {
    tag: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    f1: u32 = 0,
    f2: u32 = 0,
    f3: u32 = 0,
};

const CloseRet = extern struct {
    tag: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    f1: u32 = 0,
    f2: u32 = 0,
    f3: u32 = 0,
};

const HostInfoRet = extern struct {
    tag: u8 = 0,
    _pad0: [3]u8 = .{ 0, 0, 0 },
    f1: u32 = 0,
    f2: u32 = 0,
    f3: u32 = 0,
};

const RESOLVED_JSON = "{\"identity\":" ++ @embedFile("identity.json") ++ ",\"mode\":\"default\",\"availability\":\"ready\",\"variables\":{}}";
const TOOLS_JSON =
    \\{"agent":"async-probe","mode":"default","permissions":[{"mode":"default","permissions":[]}],"tools":[
    \\{"name":"probe_connect","description":"Connect TCP socket and stream events","parameters":{"type":"object","properties":{"host":{"type":"string"},"port":{"type":"integer","minimum":1,"maximum":65535}},"required":["host","port"],"additionalProperties":false}},
    \\{"name":"probe_send","description":"Send payload on open connection","parameters":{"type":"object","properties":{"conn_id":{"type":"integer","minimum":1},"payload":{"type":"string"}},"required":["conn_id","payload"],"additionalProperties":false}},
    \\{"name":"probe_stats","description":"Read active producer and callback stats","parameters":{"type":"object","properties":{},"additionalProperties":false}}
    \\]}
;

const MAX_CONNS = 32;
var next_conn_id: u32 = 1;
var active_producers: u32 = 0;
var callback_events: u32 = 0;
var open_sockets: u32 = 0;

const ConnSlot = struct {
    conn_id: u32 = 0,
    socket_id: u64 = 0,
    in_use: bool = false,
};
var conn_slots: [MAX_CONNS]ConnSlot = [_]ConnSlot{.{}} ** MAX_CONNS;

fn registerConn(socket_id: u64) ?u32 {
    for (&conn_slots) |*slot| {
        if (!slot.in_use) {
            const id = next_conn_id;
            next_conn_id +%= 1;
            if (next_conn_id == 0) next_conn_id = 1;
            slot.* = .{ .conn_id = id, .socket_id = socket_id, .in_use = true };
            open_sockets += 1;
            return id;
        }
    }
    return null;
}

fn findConn(conn_id: u32) ?u64 {
    for (conn_slots) |slot| {
        if (slot.in_use and slot.conn_id == conn_id) return slot.socket_id;
    }
    return null;
}

fn removeConn(conn_id: u32) void {
    for (&conn_slots) |*slot| {
        if (slot.in_use and slot.conn_id == conn_id) {
            slot.* = .{};
            if (open_sockets > 0) open_sockets -= 1;
            return;
        }
    }
}

fn freeCabiSlice(ptr: u32, len: u32) void {
    if (len > 0 and ptr != 0) {
        const raw: [*]u8 = @ptrFromInt(ptr);
        alloc.free(raw[0..len]);
    }
}

fn parseHostErrFrom12(ptr: [*]const u8) HostErrView {
    const retry = ptr[1] != 0;
    const msg_ptr = std.mem.readInt(u32, ptr[4..8], .little);
    const msg_len = std.mem.readInt(u32, ptr[8..12], .little);
    const slice: []const u8 = if (msg_len > 0 and msg_ptr != 0)
        @as([*]const u8, @ptrFromInt(msg_ptr))[0..msg_len]
    else
        "host error";
    return .{ .retryable = retry, .message = slice };
}

fn returnFinalAndFree(msg: []const u8, is_owned: bool) u32 {
    w.returnInvokeFinal(msg);
    if (is_owned) alloc.free(msg);
    return async_abi.CALLBACK_EXIT;
}

fn returnErrorSlice(kind: u32, code: []const u8, message: []const u8, retryable: bool) u32 {
    w.returnInvokeError(kind, code, message, retryable);
    return async_abi.CALLBACK_EXIT;
}

const ConnectPhase = enum {
    connecting,
    reading,
    writing_stream,
    closing_socket,
    writing_terminal,
    cancelling_subtask_before_return,
    cancelling_stream_on_cancel,
    cancelling_future_on_cancel,
};

const TaskKind = enum {
    send,
    connect,
};

const Task = struct {
    kind: TaskKind,
    ws: u32 = 0,
    subtask: u32 = 0,
    subtask_joined: bool = false,
    stream_joined: bool = false,
    future_joined: bool = false,
    returned: bool = false,
    cancelled_requested: bool = false,

    // send state
    send_payload: ?[]u8 = null,
    write_ret: WriteRet = .{},

    // connect state
    phase: ConnectPhase = .connecting,
    connect_host: ?[]u8 = null,
    conn_id: u32 = 0,
    socket_id: u64 = 0,
    socket_open: bool = false,
    producer_counted: bool = false,
    events_write: u32 = 0,
    events_closed: bool = false,
    terminal_write: u32 = 0,
    terminal_closed: bool = false,

    connect_ret: ConnectRet = .{},
    read_ret: ReadRet = .{},
    close_ret: CloseRet = .{},

    pending_content: ?[]u8 = null,
    chunk: async_abi.OutputChunk = .{},
    term_code: []const u8 = "",
    term_msg_owned: ?[]u8 = null,
    term_msg_const: []const u8 = "",
    term_val: async_abi.FutureTerminal = .{},
};

fn unjoinSubtask(task: *Task) void {
    if (task.subtask_joined and task.subtask != 0) {
        w.@"[waitable-join]"(task.subtask, 0);
        task.subtask_joined = false;
    }
}

fn dropSubtask(task: *Task) void {
    unjoinSubtask(task);
    if (task.subtask != 0) {
        w.@"[subtask-drop]"(task.subtask);
        task.subtask = 0;
    }
}

fn unjoinStream(task: *Task) void {
    if (task.stream_joined and task.events_write != 0) {
        w.@"[waitable-join]"(task.events_write, 0);
        task.stream_joined = false;
    }
}

fn closeEventsStream(task: *Task) void {
    unjoinStream(task);
    if (!task.events_closed and task.events_write != 0) {
        w.@"[stream-drop-writable-0]invoke"(task.events_write);
        task.events_closed = true;
    }
}

fn unjoinFuture(task: *Task) void {
    if (task.future_joined and task.terminal_write != 0) {
        w.@"[waitable-join]"(task.terminal_write, 0);
        task.future_joined = false;
    }
}

fn closeTerminalFuture(task: *Task) void {
    unjoinFuture(task);
    if (!task.terminal_closed and task.terminal_write != 0) {
        w.@"[future-drop-writable-1]invoke"(task.terminal_write);
        task.terminal_closed = true;
    }
}

fn freeTaskBuffers(task: *Task) void {
    if (task.send_payload) |p| {
        alloc.free(p);
        task.send_payload = null;
    }
    if (task.connect_host) |h| {
        alloc.free(h);
        task.connect_host = null;
    }
    if (task.pending_content) |c| {
        alloc.free(c);
        task.pending_content = null;
    }
    if (task.term_msg_owned) |m| {
        alloc.free(m);
        task.term_msg_owned = null;
    }
}

fn finishAndFreeTask(task: *Task) u32 {
    dropSubtask(task);
    closeEventsStream(task);
    closeTerminalFuture(task);
    if (task.ws != 0) {
        w.@"[waitable-set-drop]"(task.ws);
        task.ws = 0;
    }
    if (task.producer_counted) {
        if (active_producers > 0) active_producers -= 1;
        task.producer_counted = false;
    }
    freeTaskBuffers(task);
    alloc.destroy(task);
    w.@"[context-set-0]"(0);
    return async_abi.CALLBACK_EXIT;
}

fn setTerminalOk(task: *Task) void {
    if (task.term_msg_owned) |m| {
        alloc.free(m);
        task.term_msg_owned = null;
    }
    task.term_val = .{ .tag = 0 };
}

fn setTerminalErr(task: *Task, kind: u8, code: []const u8, msg: []const u8, retryable: bool) void {
    if (task.term_msg_owned) |m| {
        alloc.free(m);
        task.term_msg_owned = null;
    }
    task.term_code = code;
    const copied = alloc.dupe(u8, msg) catch "";
    const msg_slice: []const u8 = if (copied.len > 0) blk: {
        task.term_msg_owned = @constCast(copied);
        break :blk copied;
    } else msg;
    task.term_val = .{
        .tag = 1,
        .kind = kind,
        .code_ptr = @intFromPtr(code.ptr),
        .code_len = @intCast(code.len),
        .msg_ptr = @intFromPtr(msg_slice.ptr),
        .msg_len = @intCast(msg_slice.len),
        .retryable = @intFromBool(retryable),
    };
}

fn startClosingOrTerminal(task: *Task) u32 {
    closeEventsStream(task);
    if (task.socket_open) {
        task.socket_open = false;
        removeConn(task.conn_id);
        task.phase = .closing_socket;
        task.close_ret = .{};
        const code = @"[async-lower]close-socket"(task.socket_id, @intFromPtr(&task.close_ret));
        const st = async_abi.subtaskState(code);
        const h = async_abi.subtaskHandle(code);
        if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
            task.subtask = h;
            w.@"[waitable-join]"(h, task.ws);
            task.subtask_joined = true;
            return async_abi.callbackWait(task.ws);
        }
        if (h != 0) w.@"[subtask-drop]"(h);
        if (task.close_ret.tag == 1) {
            const ptr: [*]const u8 = @ptrCast(&task.close_ret);
            const msg_ptr = std.mem.readInt(u32, ptr[8..12], .little);
            const msg_len = std.mem.readInt(u32, ptr[12..16], .little);
            freeCabiSlice(msg_ptr, msg_len);
        }
    }
    return startWritingTerminal(task);
}

fn startWritingTerminal(task: *Task) u32 {
    if (task.terminal_closed or task.terminal_write == 0) {
        return finishAndFreeTask(task);
    }
    task.phase = .writing_terminal;
    const rc = w.@"[async-lower][future-write-1]invoke"(task.terminal_write, @intFromPtr(&task.term_val));
    if (rc == async_abi.BLOCKED) {
        w.@"[waitable-join]"(task.terminal_write, task.ws);
        task.future_joined = true;
        return async_abi.callbackWait(task.ws);
    }
    // Immediate completion (COMPLETED, DROPPED, or CANCELLED).
    return finishAndFreeTask(task);
}

fn startNextReadLoop(task: *Task) u32 {
    while (true) {
        task.phase = .reading;
        task.read_ret = .{};
        const code = @"[async-lower]read"(task.socket_id, 256, @intFromPtr(&task.read_ret));
        const st = async_abi.subtaskState(code);
        const h = async_abi.subtaskHandle(code);
        if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
            task.subtask = h;
            w.@"[waitable-join]"(h, task.ws);
            task.subtask_joined = true;
            return async_abi.callbackWait(task.ws);
        }
        if (h != 0) w.@"[subtask-drop]"(h);
        // Synchronous completion: handle inline and either block on stream_write or loop.
        switch (handleReadCompleted(task)) {
            .continue_read => continue,
            .wait_callback => |ret| return ret,
        }
    }
}

const ReadOutcome = union(enum) {
    continue_read,
    wait_callback: u32,
};

fn handleReadCompleted(task: *Task) ReadOutcome {
    if (task.cancelled_requested) {
        if (task.read_ret.tag == 0) {
            freeCabiSlice(task.read_ret.f1, task.read_ret.f2);
        } else {
            freeCabiSlice(task.read_ret.f2, task.read_ret.f3);
        }
        setTerminalErr(task, 2, "cancelled", "Producer cancelled", false);
        return .{ .wait_callback = startClosingOrTerminal(task) };
    }
    if (task.read_ret.tag != 0) {
        const raw: [*]const u8 = @ptrCast(&task.read_ret);
        const herr = parseHostErrFrom12(raw + 4);
        const msg = alloc.dupe(u8, herr.message) catch "network read failed";
        freeCabiSlice(task.read_ret.f2, task.read_ret.f3);
        setTerminalErr(task, 0, "net_read_error", msg, herr.retryable);
        alloc.free(msg);
        return .{ .wait_callback = startClosingOrTerminal(task) };
    }
    const data_ptr = task.read_ret.f1;
    const data_len = task.read_ret.f2;
    if (data_len == 0) {
        freeCabiSlice(data_ptr, data_len);
        setTerminalOk(task);
        return .{ .wait_callback = startClosingOrTerminal(task) };
    }
    const raw_slice = @as([*]const u8, @ptrFromInt(data_ptr))[0..data_len];
    if (std.mem.startsWith(u8, raw_slice, "FAIL:")) {
        const err_msg = alloc.dupe(u8, raw_slice[5..]) catch "peer failure";
        freeCabiSlice(data_ptr, data_len);
        setTerminalErr(task, 0, "peer_failure", err_msg, false);
        alloc.free(err_msg);
        return .{ .wait_callback = startClosingOrTerminal(task) };
    }
    const copied = alloc.dupe(u8, raw_slice) catch {
        freeCabiSlice(data_ptr, data_len);
        setTerminalErr(task, 0, "oom", "Out of memory", false);
        return .{ .wait_callback = startClosingOrTerminal(task) };
    };
    freeCabiSlice(data_ptr, data_len);
    task.pending_content = copied;
    const ch = "event";
    task.chunk = .{
        .channel_ptr = @intFromPtr(ch.ptr),
        .channel_len = ch.len,
        .content_ptr = @intFromPtr(copied.ptr),
        .content_len = @intCast(copied.len),
    };
    task.phase = .writing_stream;
    const rc = w.@"[async-lower][stream-write-0]invoke"(
        task.events_write,
        @intFromPtr(&task.chunk),
        1,
    );
    if (rc == async_abi.BLOCKED) {
        w.@"[waitable-join]"(task.events_write, task.ws);
        task.stream_joined = true;
        return .{ .wait_callback = async_abi.callbackWait(task.ws) };
    }
    alloc.free(copied);
    task.pending_content = null;
    const st = async_abi.streamState(rc);
    if (st == async_abi.STREAM_COMPLETED) {
        return .continue_read;
    }
    setTerminalErr(task, 2, "cancelled", "Output stream closed by consumer", false);
    return .{ .wait_callback = startClosingOrTerminal(task) };
}

fn onConnectSubtaskDone(task: *Task) u32 {
    if (task.connect_ret.tag != 0) {
        const raw: [*]const u8 = @ptrCast(&task.connect_ret);
        const herr = parseHostErrFrom12(raw + 8);
        w.returnInvokeError(0, "connect_failed", herr.message, herr.retryable);
        const msg_ptr = std.mem.readInt(u32, (raw + 8)[4..8], .little);
        const msg_len = std.mem.readInt(u32, (raw + 8)[8..12], .little);
        freeCabiSlice(msg_ptr, msg_len);
        return finishAndFreeTask(task);
    }
    if (task.connect_host) |h| {
        alloc.free(h);
        task.connect_host = null;
    }
    const socket_id = task.connect_ret.socket_id;
    const conn_id = registerConn(socket_id) orelse {
        w.returnInvokeError(0, "limit", "Connection table full", false);
        return finishAndFreeTask(task);
    };
    task.conn_id = conn_id;
    task.socket_id = socket_id;
    task.socket_open = true;
    active_producers += 1;
    task.producer_counted = true;

    const events_pair = w.@"[stream-new-0]invoke"();
    const terminal_pair = w.@"[future-new-1]invoke"();
    const events_read = async_abi.handleReadable(events_pair);
    task.events_write = async_abi.handleWritable(events_pair);
    const terminal_read = async_abi.handleReadable(terminal_pair);
    task.terminal_write = async_abi.handleWritable(terminal_pair);

    const initial = std.fmt.allocPrint(alloc, "{{\"connected\":true,\"conn_id\":{d}}}", .{conn_id}) catch {
        return finishAndFreeTask(task);
    };
    w.returnInvokeStreamJob(initial, events_read, terminal_read);
    alloc.free(initial);
    task.returned = true;

    return startNextReadLoop(task);
}

fn finishSend(task: *Task) u32 {
    if (task.write_ret.tag == 0) {
        const out = std.fmt.allocPrint(alloc, "{{\"written\":{d}}}", .{task.write_ret.f1}) catch {
            w.returnInvokeError(0, "oom", "Out of memory", false);
            return finishAndFreeTask(task);
        };
        w.returnInvokeFinal(out);
        alloc.free(out);
    } else {
        const raw: [*]const u8 = @ptrCast(&task.write_ret);
        const herr = parseHostErrFrom12(raw + 4);
        w.returnInvokeError(0, "net_write_error", herr.message, herr.retryable);
        freeCabiSlice(task.write_ret.f2, task.write_ret.f3);
    }
    return finishAndFreeTask(task);
}

fn validateUtf8View(ptr: u32, len: u32) []const u8 {
    if (len == 0) return "";
    const bytes = @as([*]const u8, @ptrFromInt(ptr))[0..len];
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
    return bytes;
}

fn createdStart(_: u32) callconv(.C) u32 {
    var info: HostInfoRet = .{};
    @"host-info"(@intFromPtr(&info));
    if (info.tag == 0) {
        freeCabiSlice(info.f1, info.f2);
    } else {
        freeCabiSlice(info.f2, info.f3);
    }
    w.returnOnSessionCreatedReady();
    return async_abi.CALLBACK_EXIT;
}

fn completedCallback(_: u32, _: u32, _: u32) callconv(.C) u32 {
    return async_abi.CALLBACK_EXIT;
}

fn resolveStart(agent_ptr: u32, agent_len: u32, mode_ptr: u32, mode_len: u32, boot_ptr: u32, boot_len: u32) callconv(.C) u32 {
    defer freeCabiSlice(agent_ptr, agent_len);
    defer freeCabiSlice(mode_ptr, mode_len);
    defer freeCabiSlice(boot_ptr, boot_len);
    abi.projection.clear();
    if (!std.mem.eql(u8, validateUtf8View(agent_ptr, agent_len), "async-probe") or
        !std.mem.eql(u8, validateUtf8View(mode_ptr, mode_len), "default"))
    {
        w.returnResolveErr("Unsupported probe identity or mode");
        return async_abi.CALLBACK_EXIT;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    abi.projection.validateBootstrapObject(arena.allocator(), validateUtf8View(boot_ptr, boot_len)) catch {
        w.returnResolveErr("Expected a bootstrap object");
        return async_abi.CALLBACK_EXIT;
    };
    abi.projection.store(TOOLS_JSON) catch |err| {
        w.returnResolveErr(@errorName(err));
        return async_abi.CALLBACK_EXIT;
    };
    w.returnResolveOk(RESOLVED_JSON);
    return async_abi.CALLBACK_EXIT;
}

fn projectTools() callconv(.C) u32 {
    return abi.projection.entryProjectTools();
}

fn postProjectTools(address: u32) callconv(.C) void {
    abi.projection.postProjectTools(address);
}

fn invokeStart(name_ptr: u32, name_len: u32, args_ptr: u32, args_len: u32) callconv(.C) u32 {
    defer freeCabiSlice(name_ptr, name_len);
    defer freeCabiSlice(args_ptr, args_len);

    const name = validateUtf8View(name_ptr, name_len);
    const args = validateUtf8View(args_ptr, args_len);

    if (std.mem.eql(u8, name, "probe_stats")) {
        const out = std.fmt.allocPrint(
            alloc,
            "{{\"active_producers\":{d},\"callback_events\":{d},\"open_sockets\":{d}}}",
            .{ active_producers, callback_events, open_sockets },
        ) catch return returnErrorSlice(0, "oom", "Out of memory", false);
        return returnFinalAndFree(out, true);
    }

    if (std.mem.eql(u8, name, "probe_send")) {
        const SendArgs = struct { conn_id: u32, payload: []const u8 };
        const parsed = std.json.parseFromSlice(SendArgs, alloc, args, .{}) catch {
            return returnErrorSlice(0, "invalid_args", "Invalid probe_send JSON", false);
        };
        defer parsed.deinit();

        const socket_id = findConn(parsed.value.conn_id) orelse {
            return returnErrorSlice(0, "not_found", "Unknown connection id", false);
        };
        const payload = alloc.dupe(u8, parsed.value.payload) catch {
            return returnErrorSlice(0, "oom", "Out of memory", false);
        };
        const task = alloc.create(Task) catch {
            alloc.free(payload);
            return returnErrorSlice(0, "oom", "Out of memory", false);
        };
        task.* = .{
            .kind = .send,
            .ws = w.@"[waitable-set-new]"(),
            .send_payload = payload,
        };
        w.@"[context-set-0]"(@intFromPtr(task));
        const code = @"[async-lower]write"(
            socket_id,
            @intFromPtr(payload.ptr),
            @intCast(payload.len),
            @intFromPtr(&task.write_ret),
        );
        const st = async_abi.subtaskState(code);
        const h = async_abi.subtaskHandle(code);
        if (st == async_abi.SUBTASK_RETURNED or st == async_abi.SUBTASK_RETURN_CANCELLED) {
            if (h != 0) w.@"[subtask-drop]"(h);
            return finishSend(task);
        }
        task.subtask = h;
        w.@"[waitable-join]"(h, task.ws);
        task.subtask_joined = true;
        return async_abi.callbackWait(task.ws);
    }

    if (std.mem.eql(u8, name, "probe_connect")) {
        const ConnectArgs = struct { host: []const u8, port: u16 };
        const parsed = std.json.parseFromSlice(ConnectArgs, alloc, args, .{}) catch {
            return returnErrorSlice(0, "invalid_args", "Invalid probe_connect JSON", false);
        };
        defer parsed.deinit();

        const host_buf = alloc.dupe(u8, parsed.value.host) catch {
            return returnErrorSlice(0, "oom", "Out of memory", false);
        };
        const task = alloc.create(Task) catch {
            alloc.free(host_buf);
            return returnErrorSlice(0, "oom", "Out of memory", false);
        };
        task.* = .{
            .kind = .connect,
            .ws = w.@"[waitable-set-new]"(),
            .phase = .connecting,
            .connect_host = host_buf,
        };
        w.@"[context-set-0]"(@intFromPtr(task));
        const code = @"[async-lower]connect-tcp"(
            @intFromPtr(host_buf.ptr),
            @intCast(host_buf.len),
            parsed.value.port,
            @intFromPtr(&task.connect_ret),
        );
        const st = async_abi.subtaskState(code);
        const h = async_abi.subtaskHandle(code);
        if (st == async_abi.SUBTASK_RETURNED or st == async_abi.SUBTASK_RETURN_CANCELLED) {
            if (h != 0) w.@"[subtask-drop]"(h);
            return onConnectSubtaskDone(task);
        }
        task.subtask = h;
        w.@"[waitable-join]"(h, task.ws);
        task.subtask_joined = true;
        return async_abi.callbackWait(task.ws);
    }

    return returnErrorSlice(0, "unknown_tool", name, false);
}

fn handleTaskCancelled(task: *Task) u32 {
    task.cancelled_requested = true;
    if (!task.returned) {
        if (task.subtask != 0) {
            const c = w.@"[subtask-cancel]"(task.subtask);
            const st = async_abi.subtaskState(c);
            if (st != async_abi.SUBTASK_RETURNED and
                st != async_abi.SUBTASK_START_CANCELLED and
                st != async_abi.SUBTASK_RETURN_CANCELLED)
            {
                task.phase = .cancelling_subtask_before_return;
                return async_abi.callbackWait(task.ws);
            }
            dropSubtask(task);
        }
        w.@"[task-cancel]"();
        return finishAndFreeTask(task);
    }

    if (task.phase == .writing_stream and !task.events_closed and task.events_write != 0) {
        const rc = w.@"[stream-cancel-write-0]invoke"(task.events_write);
        if (rc == async_abi.BLOCKED) {
            task.phase = .cancelling_stream_on_cancel;
            return async_abi.callbackWait(task.ws);
        }
        setTerminalErr(task, 2, "cancelled", "Stream cancelled", false);
        return startClosingOrTerminal(task);
    }
    if (task.phase == .writing_terminal and !task.terminal_closed and task.terminal_write != 0) {
        const rc = w.@"[future-cancel-write-1]invoke"(task.terminal_write);
        if (rc == async_abi.BLOCKED) {
            task.phase = .cancelling_future_on_cancel;
            return async_abi.callbackWait(task.ws);
        }
        return finishAndFreeTask(task);
    }
    if (task.subtask != 0) {
        const c = w.@"[subtask-cancel]"(task.subtask);
        const st = async_abi.subtaskState(c);
        if (st != async_abi.SUBTASK_RETURNED and
            st != async_abi.SUBTASK_START_CANCELLED and
            st != async_abi.SUBTASK_RETURN_CANCELLED)
        {
            return async_abi.callbackWait(task.ws);
        }
        dropSubtask(task);
    }
    setTerminalErr(task, 2, "cancelled", "Producer cancelled", false);
    return startClosingOrTerminal(task);
}

fn invokeCallback(event_code: u32, p1: u32, p2: u32) callconv(.C) u32 {
    const raw_ctx = w.@"[context-get-0]"();
    if (raw_ctx == 0) return async_abi.CALLBACK_EXIT;
    const task: *Task = @ptrFromInt(raw_ctx);

    callback_events += 1;

    if (event_code == async_abi.EVENT_TASK_CANCELLED) {
        return handleTaskCancelled(task);
    }

    if (task.kind == .send) {
        if (event_code == async_abi.EVENT_SUBTASK and p1 == task.subtask) {
            const st = async_abi.subtaskState(p2);
            if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
                return async_abi.callbackWait(task.ws);
            }
            dropSubtask(task);
            return finishSend(task);
        }
        return async_abi.callbackWait(task.ws);
    }

    switch (task.phase) {
        .cancelling_subtask_before_return => {
            if (event_code == async_abi.EVENT_SUBTASK and p1 == task.subtask) {
                const st = async_abi.subtaskState(p2);
                if (st == async_abi.SUBTASK_RETURNED or
                    st == async_abi.SUBTASK_START_CANCELLED or
                    st == async_abi.SUBTASK_RETURN_CANCELLED)
                {
                    dropSubtask(task);
                    w.@"[task-cancel]"();
                    return finishAndFreeTask(task);
                }
            }
            return async_abi.callbackWait(task.ws);
        },
        .cancelling_stream_on_cancel => {
            if (event_code == async_abi.EVENT_STREAM_WRITE and p1 == task.events_write) {
                setTerminalErr(task, 2, "cancelled", "Stream cancelled", false);
                return startClosingOrTerminal(task);
            }
            return async_abi.callbackWait(task.ws);
        },
        .cancelling_future_on_cancel => {
            if (event_code == async_abi.EVENT_FUTURE_WRITE and p1 == task.terminal_write) {
                return finishAndFreeTask(task);
            }
            return async_abi.callbackWait(task.ws);
        },
        .connecting => {
            if (event_code == async_abi.EVENT_SUBTASK and p1 == task.subtask) {
                const st = async_abi.subtaskState(p2);
                if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
                    return async_abi.callbackWait(task.ws);
                }
                dropSubtask(task);
                if (task.cancelled_requested) {
                    w.@"[task-cancel]"();
                    return finishAndFreeTask(task);
                }
                return onConnectSubtaskDone(task);
            }
            return async_abi.callbackWait(task.ws);
        },
        .reading => {
            if (event_code == async_abi.EVENT_SUBTASK and p1 == task.subtask) {
                const st = async_abi.subtaskState(p2);
                if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
                    return async_abi.callbackWait(task.ws);
                }
                dropSubtask(task);
                switch (handleReadCompleted(task)) {
                    .continue_read => return startNextReadLoop(task),
                    .wait_callback => |ret| return ret,
                }
            }
            return async_abi.callbackWait(task.ws);
        },
        .writing_stream => {
            if (event_code == async_abi.EVENT_STREAM_WRITE and p1 == task.events_write) {
                unjoinStream(task);
                if (task.pending_content) |c| {
                    alloc.free(c);
                    task.pending_content = null;
                }
                const st = async_abi.streamState(p2);
                if (st == async_abi.STREAM_COMPLETED and !task.cancelled_requested) {
                    return startNextReadLoop(task);
                }
                setTerminalErr(task, 2, "cancelled", "Output stream closed by consumer", false);
                return startClosingOrTerminal(task);
            }
            return async_abi.callbackWait(task.ws);
        },
        .closing_socket => {
            if (event_code == async_abi.EVENT_SUBTASK and p1 == task.subtask) {
                const st = async_abi.subtaskState(p2);
                if (st != async_abi.SUBTASK_RETURNED and st != async_abi.SUBTASK_RETURN_CANCELLED) {
                    return async_abi.callbackWait(task.ws);
                }
                dropSubtask(task);
                if (task.close_ret.tag == 1) {
                    const ptr: [*]const u8 = @ptrCast(&task.close_ret);
                    const msg_ptr = std.mem.readInt(u32, ptr[8..12], .little);
                    const msg_len = std.mem.readInt(u32, ptr[12..16], .little);
                    freeCabiSlice(msg_ptr, msg_len);
                }
                return startWritingTerminal(task);
            }
            return async_abi.callbackWait(task.ws);
        },
        .writing_terminal => {
            if (event_code == async_abi.EVENT_FUTURE_WRITE and p1 == task.terminal_write) {
                return finishAndFreeTask(task);
            }
            return async_abi.callbackWait(task.ws);
        },
    }
}

comptime {
    @export(createdStart, .{ .name = "[async-lift]on-session-created" });
    @export(completedCallback, .{ .name = "[callback][async-lift]on-session-created" });
    @export(resolveStart, .{ .name = "[async-lift]resolve" });
    @export(completedCallback, .{ .name = "[callback][async-lift]resolve" });
    @export(projectTools, .{ .name = "project-tools" });
    @export(postProjectTools, .{ .name = "cabi_post_project-tools" });
    @export(invokeStart, .{ .name = "[async-lift]invoke" });
    @export(invokeCallback, .{ .name = "[callback][async-lift]invoke" });
}
