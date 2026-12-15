//! Browser's Agent `@0.11.0` entrypoint over composed `net-transport`.
//! No network operation runs in discovery (`init` / `describe`).
const std = @import("std");
const agent_abi = @import("agent_abi");
const abi_transport = @import("abi_transport.zig");
const observation = @import("observation.zig");
const catalog = @import("catalog.zig");
const guest = @import("guest.zig");
const types = agent_abi.types;
const async_abi = agent_abi.async_abi;
const invocation = agent_abi.invocation;
const codec = agent_abi.codec;
const session = agent_abi.session;
const memory = agent_abi.wasm_abi;
const projection = agent_abi.projection;
const Allocator = std.mem.Allocator;

comptime {
    _ = memory.cabi_realloc;
    @export(entryOnSessionCreated, .{ .name = "[async-lift-stackful]on-session-created" });
    @export(entryResolve, .{ .name = "[async-lift-stackful]resolve" });
    @export(entryProjectTools, .{ .name = "project-tools" });
    @export(postProjectTools, .{ .name = "cabi_post_project-tools" });
    @export(entryInvoke, .{ .name = "[async-lift-stackful]invoke" });
    @export(entryInvokeFramed, .{ .name = invocation.framed_export });
}

// Runtime serializes calls to this exact Session/epoch instance and retains
// authoritative ownership. Never load/store this value through Session State.
var browser = observation.Browser{};
const transport = abi_transport.interface(false);

fn validateUtf8(bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
}

fn entryOnSessionCreated(origin: u32) callconv(.C) void {
    _ = origin;
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const ok = compatible(scratch) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("invalid_host_info", @errorName(err));
        return;
    };
    if (!ok) {
        async_abi.wasm.returnOnSessionCreatedFailed(
            "unsupported_host",
            "Browser requires Host net.resolve, net.connect-tcp, net.read, net.write, and net.close-socket capabilities.",
        );
        return;
    }
    async_abi.wasm.returnOnSessionCreatedReady();
}

fn entryResolve(
    agent_ptr: u32,
    agent_len: u32,
    mode_ptr: u32,
    mode_len: u32,
    boot_ptr: u32,
    boot_len: u32,
) callconv(.C) void {
    defer codec.releaseInput(agent_ptr, agent_len);
    defer codec.releaseInput(mode_ptr, mode_len);
    defer codec.releaseInput(boot_ptr, boot_len);

    projection.clear();

    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const agent_name = codec.view(agent_ptr, agent_len);
    const mode_name = codec.view(mode_ptr, mode_len);
    const bootstrap = codec.view(boot_ptr, boot_len);
    validateUtf8(agent_name);
    validateUtf8(mode_name);
    validateUtf8(bootstrap);

    projection.validateBootstrapObject(scratch, bootstrap) catch {
        async_abi.wasm.returnResolveErr("Resolve bootstrap must be a JSON object");
        return;
    };

    const ok = compatible(scratch) catch {
        async_abi.wasm.returnResolveErr("Browser received invalid or inconsistent Host facts.");
        return;
    };
    if (!ok) {
        async_abi.wasm.returnResolveErr(
            "Browser requires Host net.resolve, net.connect-tcp, net.read, net.write, and net.close-socket capabilities.",
        );
        return;
    }

    const resolved = catalog.resolve(scratch, agent_name, mode_name) catch |err| {
        async_abi.wasm.returnResolveErr(@errorName(err));
        return;
    };
    projection.store(resolved.projection_json) catch |err| {
        async_abi.wasm.returnResolveErr(@errorName(err));
        return;
    };
    async_abi.wasm.returnResolveOk(resolved.resolved_json);
}

fn entryProjectTools() callconv(.C) u32 {
    return projection.entryProjectTools();
}

fn postProjectTools(address: u32) callconv(.C) void {
    projection.postProjectTools(address);
}

fn entryInvoke(name_ptr: u32, name_len: u32, args_ptr: u32, args_len: u32) callconv(.C) void {
    defer codec.releaseInput(name_ptr, name_len);
    defer codec.releaseInput(args_ptr, args_len);

    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const name = codec.view(name_ptr, name_len);
    const arguments = codec.view(args_ptr, args_len);
    validateUtf8(name);
    validateUtf8(arguments);
    invoke(.{}, scratch, name, arguments);
}

fn entryInvokeFramed(name_ptr: u32, name_len: u32, call: u32) callconv(.C) void {
    defer codec.releaseInput(name_ptr, name_len);

    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const name = codec.view(name_ptr, name_len);
    validateUtf8(name);
    const output = invocation.Invocation{ .call = call };
    const arguments = switch (output.readArguments(scratch)) {
        .ok => |bytes| bytes,
        .err => |failure| return output.returnFailure(failure),
    };
    invoke(output, scratch, name, arguments);
}

fn invoke(output: invocation.Invocation, scratch: Allocator, name: []const u8, arguments: []const u8) void {
    const ready = compatible(scratch) catch {
        output.returnInvokeError(0, "invalid_host_info", "Browser received invalid or inconsistent Host facts.", false);
        return;
    };
    const mode = if (ready and catalog.needsToolCallFacts(name)) admittedMode(scratch) else null;

    // Foreground tools own the queue until the exact reply and cleanup settle.
    var saved_id: [observation.max_connection_bytes]u8 = undefined;
    const active_id = saved_id[0..browser.handle().len];
    @memcpy(active_id, browser.handle());
    if (active_id.len != 0) abi_transport.pauseObserver(active_id, true);
    defer if (active_id.len != 0) abi_transport.pauseObserver(active_id, false);

    switch (guest.invoke(&browser, transport, createReference, scratch, memory.allocator, ready, mode, name, arguments)) {
        .ok => |text| {
            if (std.mem.eql(u8, name, "connect")) {
                const initial = std.json.stringifyAlloc(scratch, .{
                    .status = "connected",
                    .connect_id = browser.handle(),
                }, .{}) catch |err| {
                    browser.retire(transport) catch {};
                    output.returnInvokeError(0, "connection_job_failed", @errorName(err), false);
                    return;
                };
                const handles = abi_transport.startStream(scratch, browser.handle()) catch |err| {
                    browser.retire(transport) catch {};
                    const msg = std.fmt.allocPrint(scratch, "Unable to start Browser connection stream ({s}).", .{@errorName(err)}) catch "Unable to start Browser connection stream.";
                    output.returnInvokeError(0, "connection_job_failed", msg, false);
                    return;
                };
                var id_buf: [observation.max_connection_bytes]u8 = undefined;
                const id = id_buf[0..browser.handle().len];
                @memcpy(id, browser.handle());
                output.returnInvokeStreamJob(initial, handles.events, handles.terminal);
                observeConnection(id);
                return;
            }
            if (browser.reusable() and browser.handle().len > 0) {
                var sink = StreamEventSink{ .scratch = scratch, .id = browser.handle() };
                browser.publishNetwork(16, &sink) catch {};
            }
            output.returnInvokeFinal(text);
        },
        .fail => |failure| {
            const kind: u32 = switch (failure.kind) {
                .failed => 0,
                .timeout => 1,
                .cancelled => 2,
            };
            output.returnInvokeError(kind, failure.code, failure.message, false);
        },
    }
}

fn observeConnection(id: []const u8) void {
    while (true) {
        abi_transport.waitReady(id) catch return;
        if (!std.mem.eql(u8, id, browser.handle())) return;
        if (!browser.acquireTool()) continue;
        defer browser.releaseTool();
        var arena = std.heap.ArenaAllocator.init(memory.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var idle_transport = transport;
        idle_transport.scoped.?.pull = abi_transport.tryPull;
        _ = browser.driveReceive(idle_transport, scratch) catch |err| {
            abi_transport.finishStream(scratch, id, "connection_receive_failed", @errorName(err)) catch {};
            return;
        };
        var sink = StreamEventSink{ .scratch = scratch, .id = id };
        browser.publishNetwork(16, &sink) catch {};
    }
}

const StreamEventSink = struct {
    scratch: Allocator,
    id: []const u8,

    pub fn publish(self: *const StreamEventSink, publication: @import("network_queue.zig").Publication) !void {
        var line_buf: [512]u8 = undefined;
        const line = switch (publication) {
            .summary => |row| blk: {
                var number: [20]u8 = undefined;
                const record = try std.fmt.bufPrint(&number, "{d}", .{row.summary.record_id});
                var stream = std.io.fixedBufferStream(&line_buf);
                try std.json.stringify(.{
                    .kind = "network",
                    .page_ref = @as([]const u8, &row.summary.page_ref),
                    .record_id = record,
                    .outcome = @tagName(row.summary.outcome),
                    .http_status = row.summary.http_status,
                }, .{ .emit_null_optional_fields = false }, stream.writer());
                try stream.writer().writeByte('\n');
                break :blk stream.getWritten();
            },
            .loss => |loss| try std.fmt.bufPrint(
                &line_buf,
                "[... dropped {d} network events; sequence {d}–{d} ...]\n",
                .{ loss.count(), loss.first_sequence, loss.last_sequence },
            ),
        };
        abi_transport.publishEvent(self.scratch, self.id, "network", line) catch |err| switch (err) {
            error.Closed, error.Stale => return,
            else => return err,
        };
    }
};

fn compatible(a: Allocator) !bool {
    const imported = switch (session.hostInfo(a)) {
        .ok => |bytes| bytes,
        .err => return error.HostInfoUnavailable,
    };
    return catalog.compatible(a, imported);
}

const CallFactsMode = struct {
    admitted_mode: ?[]const u8 = null,
};

fn admittedMode(scratch: Allocator) ?[]const u8 {
    const raw = switch (session.eval(scratch, "vars::call_facts()", null)) {
        .ok => |bytes| bytes,
        .err => return null,
    };
    const parsed = std.json.parseFromSlice(CallFactsMode, scratch, raw, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    const mode = parsed.value.admitted_mode orelse return null;
    const known = std.meta.stringToEnum(catalog.Mode, mode) orelse return null;
    return @tagName(known);
}

fn createReference(alloc: Allocator, title: []const u8, media_type: []const u8, b64: []const u8) guest.ReferenceResult {
    // Only JSON-escape title/media_type; b64 has already been validated as strict
    // standard Base64 ASCII, avoiding both encode/decode and 150 KB JSON escaping in WASM.
    const header = std.json.stringifyAlloc(alloc, .{
        .title = title,
        .media_type = media_type,
    }, .{}) catch return .{ .err = "Out of memory encoding reference request." };
    const field = ",\"data\":\"";
    const suffix = "\"}";
    const prefix = header[0 .. header.len - 1];
    const args_json = alloc.alloc(u8, prefix.len + field.len + b64.len + suffix.len) catch return .{ .err = "Out of memory encoding reference request." };
    var pos: usize = 0;
    @memcpy(args_json[pos .. pos + prefix.len], prefix);
    pos += prefix.len;
    @memcpy(args_json[pos .. pos + field.len], field);
    pos += field.len;
    @memcpy(args_json[pos .. pos + b64.len], b64);
    pos += b64.len;
    @memcpy(args_json[pos .. pos + suffix.len], suffix);

    const raw = switch (session.eval(alloc, "refs::create_base64(args.title, args.media_type, args.data)", args_json)) {
        .ok => |bytes| bytes,
        .err => |failure| {
            const msg = std.fmt.allocPrint(alloc, "refs::create_base64 failed (code={s}): {s}", .{ @tagName(failure.code), failure.message }) catch "refs::create_base64 failed.";
            return .{ .err = msg };
        },
    };

    const id = std.json.parseFromSliceLeaky([]const u8, alloc, raw, .{}) catch |err| {
        const msg = std.fmt.allocPrint(alloc, "refs::create_base64 returned invalid JSON id ({s}): {s}", .{ @errorName(err), raw }) catch "refs::create_base64 returned invalid JSON id.";
        return .{ .err = msg };
    };
    return .{ .ok = id };
}
