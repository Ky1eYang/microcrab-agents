//! Typed canonical ABI wrappers for Browser's composed `microcrab:auxiliary/net-transport@0.12.0` imports.
const std = @import("std");
const agent_abi = @import("agent_abi");
const observation = @import("observation.zig");
const wire = agent_abi.imports;
const types = agent_abi.types;
const Allocator = std.mem.Allocator;

const transport_module = "microcrab:auxiliary/net-transport@0.12.0";

pub fn waitReady(id: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-wait-ready");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(void, wire.call(WtResult(void), fba.allocator(), raw, wire.slice(id)));
}

pub fn pauseObserver(id: []const u8, paused: bool) void {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-pause-observer");
    raw(@intFromPtr(id.ptr), @intCast(id.len), @intFromBool(paused));
}

pub fn tryPull(_: *anyopaque, alloc: Allocator, id: []const u8, cap: usize, _: u32) TE!observation.Pull {
    const raw = wire.function(fn (u32, u32, u32, u32) callconv(.C) void, transport_module, "ws-try-pull");
    const res = try unwrap(WsPullWire, wire.call(WtResult(WsPullWire), alloc, raw, wire.slice(id) ++ .{@as(u32, @intCast(cap))}));
    return switch (res) {
        .message => |msg| if (msg.len > cap) error.Oversized else .{ .message = msg },
        .empty => .empty,
        .closed => .closed,
    };
}

const TransportErrorTag = enum {
    unsupported,
    denied,
    invalid_request,
    limit,
    cancelled,
    timeout,
    stale,
    closed,
    outcome_unknown,
    io,
};
const HttpResponseWire = struct { status: u16, body: []const u8 };
const WsPullWire = union(enum) { message: []const u8, empty: void, closed: void };
const WsBudgetWire = struct { transport_ms: u32, guest_ms: u32 };
pub const StreamHandles = struct { events: u32, terminal: u32 };

fn WtResult(comptime Ok: type) type {
    return types.Result(Ok, TransportErrorTag);
}

var transport_context: u8 = 0;

pub fn interface(comptime _: bool) observation.Transport {
    return .{
        .context = &transport_context,
        .httpGet = httpGet,
        .open = open,
        .status = status,
        .send = send,
        .receive = receive,
        .close = close,
        .observe = observe,
        .checkpoint = null,
        .scoped = .{ .pull = pull, .budget = transportBudget, .settle = settle },
    };
}

fn observe(_: *anyopaque, _: observation.Diagnostic) void {}

const TE = observation.TransportError;

fn mapError(tag: TransportErrorTag) TE {
    return switch (tag) {
        .unsupported => error.Unsupported,
        .denied => error.Denied,
        .invalid_request => error.InvalidRequest,
        .limit => error.Oversized,
        .cancelled => error.Cancelled,
        .timeout => error.Timeout,
        .stale => error.Stale,
        .closed => error.Closed,
        .outcome_unknown => error.OutcomeUnknown,
        .io => error.TransportFailure,
    };
}

fn unwrap(comptime Ok: type, res: WtResult(Ok)) TE!Ok {
    return switch (res) {
        .ok => |v| v,
        .err => |e| mapError(e),
    };
}

fn httpGet(_: *anyopaque, a: Allocator, url: []const u8, cap: usize) TE!observation.HttpResponse {
    const raw = wire.function(fn (u32, u32, u32, u32) callconv(.C) void, transport_module, "http-get");
    const res = try unwrap(HttpResponseWire, wire.call(WtResult(HttpResponseWire), a, raw, wire.slice(url) ++ .{@as(u32, @intCast(cap))}));
    if (res.body.len > cap) return error.Oversized;
    return .{ .status = res.status, .body = res.body };
}

fn open(_: *anyopaque, a: Allocator, url: []const u8) TE![]const u8 {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-open");
    const id = try unwrap([]const u8, wire.call(WtResult([]const u8), a, raw, wire.slice(url)));
    if (id.len > observation.max_connection_bytes) return error.Oversized;
    return id;
}

fn status(_: *anyopaque, id: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-status");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(void, wire.call(WtResult(void), fba.allocator(), raw, wire.slice(id)));
}

fn send(_: *anyopaque, id: []const u8, text: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, transport_module, "ws-send");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(void, wire.call(WtResult(void), fba.allocator(), raw, wire.slice(id) ++ wire.slice(text)));
}

fn receive(ctx: *anyopaque, a: Allocator, id: []const u8, cap: usize) TE![]const u8 {
    return switch (try pull(ctx, a, id, cap, 15_000)) {
        .message => |msg| msg,
        .empty => error.Timeout,
        .closed => error.Closed,
    };
}

fn pull(_: *anyopaque, a: Allocator, id: []const u8, cap: usize, soft_wait_ms: u32) TE!observation.Pull {
    const raw = wire.function(fn (u32, u32, u32, u32, u32) callconv(.C) void, transport_module, "ws-pull");
    const res = try unwrap(WsPullWire, wire.call(WtResult(WsPullWire), a, raw, wire.slice(id) ++ .{ @as(u32, @intCast(cap)), soft_wait_ms }));
    return switch (res) {
        .message => |msg| if (msg.len > cap) error.Oversized else .{ .message = msg },
        .empty => .empty,
        .closed => .closed,
    };
}

fn transportBudget(_: *anyopaque, id: []const u8) TE!observation.Clock {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-budget");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    const clock = try unwrap(WsBudgetWire, wire.call(WtResult(WsBudgetWire), fba.allocator(), raw, wire.slice(id)));
    return .{ .transport_ms = clock.transport_ms, .guest_ms = clock.guest_ms };
}

fn settle(_: *anyopaque, id: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-settle");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(void, wire.call(WtResult(void), fba.allocator(), raw, wire.slice(id)));
}

fn close(_: *anyopaque, id: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-close");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(void, wire.call(WtResult(void), fba.allocator(), raw, wire.slice(id)));
}

pub fn startStream(_: Allocator, id: []const u8) TE!StreamHandles {
    const raw = wire.function(fn (u32, u32, u32) callconv(.C) void, transport_module, "ws-start-stream");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(StreamHandles, wire.call(WtResult(StreamHandles), fba.allocator(), raw, wire.slice(id)));
}

pub fn publishEvent(_: Allocator, id: []const u8, channel: []const u8, content: []const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32, u32) callconv(.C) void, transport_module, "ws-publish-event");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    return unwrap(
        void,
        wire.call(
            WtResult(void),
            fba.allocator(),
            raw,
            wire.slice(id) ++ wire.slice(channel) ++ wire.slice(content),
        ),
    );
}

pub fn finishStream(_: Allocator, id: []const u8, code: ?[]const u8, msg: ?[]const u8) TE!void {
    const raw = wire.function(fn (u32, u32, u32, u32, u32, u32, u32, u32, u32) callconv(.C) void, transport_module, "ws-finish-stream");
    var dummy: [0]u8 = .{};
    var fba = std.heap.FixedBufferAllocator.init(&dummy);
    const opt_code = wire.optionalSlice(code);
    const opt_msg = wire.optionalSlice(msg);
    return unwrap(
        void,
        wire.call(
            WtResult(void),
            fba.allocator(),
            raw,
            wire.slice(id) ++ .{ opt_code[0], opt_code[1], opt_code[2], opt_msg[0], opt_msg[1], opt_msg[2] },
        ),
    );
}
