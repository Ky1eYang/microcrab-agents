//! CDP command encoding, packet scanning, lifecycle dispatch, budgets,
//! diagnostics, and WebMCP attachment state for Browser.
const std = @import("std");
const cdp = @import("cdp_envelope.zig");
const diagnostics = @import("diagnostic.zig");
const webmcp = @import("webmcp.zig");
const obs = @import("observation.zig");
const decode = @import("observation_decode.zig");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Error = obs.Error;

const project_function = @embedFile("project.js");
// Share only the isolated-world authority, reference store and semantic helpers.
// Keep each fixed declaration small enough for the unchanged CDP send cap.
const scoped_prefix_end = blk: {
    @setEvalBranchQuota(20_000);
    break :blk std.mem.indexOf(u8, project_function, "  // Legacy projection and effects.").?;
};
const scoped_function = project_function[0..scoped_prefix_end] ++ @embedFile("project_scoped.js");

const legacy_receive_messages = 32;
const pending_detach_limit = 32;
const cleanup_bytes = 8 * 1024;
const cleanup_decode_tokens = 512;
const cleanup_messages = 4;

pub const KeyInput = struct { key: []const u8, ctrlKey: bool = false, altKey: bool = false, shiftKey: bool = false, metaKey: bool = false };
pub const ScopedInput = union(enum) {
    scroll: struct { x: i32, y: i32 },
    find: struct { text: ?[]const u8, role: ?[]const u8 },
    set_checked: bool,
    select_option: []const u8,
    wait_for: struct { condition: obs.WaitCondition, timeout_ms: u16 },
};
pub const ProjectQuery = struct {
    op: []const u8,
    ref: ?[]const u8,
    input: ?[]const u8 = null,
    keyboard: ?KeyInput = null,
    scoped_input: ?ScopedInput = null,

    pub fn effect(self: ProjectQuery) bool {
        if (self.scoped_input) |input| return input != .find and input != .wait_for;
        return !std.mem.eql(u8, self.op, "scan");
    }
};

pub const Target = struct {
    id: []const u8,
    title: []const u8,
    url: []const u8,
    special: bool,

    pub fn ordinary(self: Target) bool {
        return !self.special and decode.allowedHistoryUrl(self.url);
    }
};

pub const ContextWitness = struct {
    frame: []const u8,
    world: union(enum) { isolated: struct { id: i64, name: []const u8 }, main },
    unique: ?[]const u8 = null,
    observed_id: ?i64 = null,

    pub fn capture(self: *ContextWitness, params: Value) Error!void {
        const ctx = decode.objectField(params, "context") orelse return;
        const aux = decode.objectField(ctx, "auxData") orelse return;
        const id = decode.jsonInteger(ctx.object.get("id") orelse return) orelse return;
        if (id <= 0 or !std.mem.eql(u8, decode.stringField(aux, "frameId") orelse "", self.frame)) return;
        const kind = decode.stringField(aux, "type") orelse return;
        const is_default = aux.object.get("isDefault") orelse return;
        if (is_default != .bool) return;
        switch (self.world) {
            .isolated => |expected| if (is_default.bool or !std.mem.eql(u8, kind, "isolated") or id != expected.id or
                !std.mem.eql(u8, decode.stringField(ctx, "name") orelse "", expected.name)) return,
            .main => if (!is_default.bool or !std.mem.eql(u8, kind, "default")) return,
        }
        const unique = decode.checkedId(ctx, "uniqueId") orelse return;
        if (self.unique != null and (!std.mem.eql(u8, self.unique.?, unique) or self.observed_id != id)) return error.UnexpectedCdpResponse;
        self.unique = unique;
        self.observed_id = id;
    }

    pub fn clear(self: *ContextWitness) void {
        self.unique = null;
        self.observed_id = null;
    }

    pub fn destroy(self: *ContextWitness, params: Value) Error!void {
        if (params != .object) return error.InvalidCdpMessage;
        if (params.object.contains("executionContextUniqueId")) {
            const unique = decode.checkedId(params, "executionContextUniqueId") orelse return error.InvalidCdpMessage;
            if (self.unique) |expected| if (std.mem.eql(u8, expected, unique)) {
                self.clear();
            };
        } else {
            const id = decode.jsonInteger(params.object.get("executionContextId") orelse .null) orelse return error.InvalidCdpMessage;
            if (self.observed_id == id) self.clear();
        }
    }
};

pub const Attachment = struct { session: []const u8, target: []const u8 };
pub const MessageBudget = struct {
    received: usize = 0,
    message_limit: usize = legacy_receive_messages,
    bound: enum { normal, handoff, cleanup } = .normal,
    cleaning: bool = false,
    raw_received: usize = 0,
    raw_limit: usize = obs.max_raw_bytes,
    decode_limit: usize = obs.max_decode_bytes,
    decode: decode.DecodeBudget = .{},
    attachment: ?Attachment = null,
    attach_event: ?[]const u8 = null,
    pending_detach_count: usize = 0,
    pending_detach: [pending_detach_limit][]const u8 = undefined,
    witness: ?*ContextWitness = null,
    web_mcp_witness: ?webmcp.Witness = null,

    pub fn useTransport(self: *MessageBudget, transport: obs.Transport) void {
        // Scoped receives have time, raw-byte, fuel and Host-call ceilings.
        // Do not impose an additional small count on ordinary CDP events.
        if (self.bound == .normal and transport.scoped != null) self.message_limit = 0;
    }

    pub fn checkMessageCount(self: *const MessageBudget, transport: obs.Transport, method: diagnostics.Method) Error!void {
        if (self.message_limit != 0 and self.received >= self.message_limit) return messageLimit(transport, self, method);
    }

    pub fn cleanup(attachment: ?Attachment) MessageBudget {
        return .{
            .message_limit = cleanup_messages,
            .bound = .cleanup,
            .cleaning = true,
            .raw_limit = cleanup_bytes,
            .decode_limit = cleanup_bytes,
            .decode = .{ .bytes = cleanup_bytes, .tokens = cleanup_decode_tokens },
            .attachment = attachment,
        };
    }
};

pub const Action = union(enum) {
    version,
    targets,
    attach: []const u8,
    tree,
    enable_runtime,
    disable_runtime,
    world: struct { name: []const u8, frame: []const u8 },
    projection: struct { query: ProjectQuery, context: []const u8, key: []const u8 },
    evaluate: struct { context: []const u8, expression: []const u8, timeout_ms: u16 },
    navigate: []const u8,
    create_tab: []const u8,
    activate_tab: []const u8,
    close_tab: []const u8,
    frame_tree,
    web_mcp: webmcp.Command,
    reload: []const u8,
    navigation_history,
    history_entry: i32,
    layout_metrics,
    network_enable,
    network_body: []const u8,
    screenshot: struct { quality: u8, clip: ?decode.CaptureClip },
    detach: []const u8,

    pub fn tabEffect(self: Action) bool {
        return switch (self) {
            .create_tab, .activate_tab, .close_tab, .reload, .history_entry, .evaluate => true,
            else => false,
        };
    }

    pub fn diagnosticCommand(self: Action) ?diagnostics.Command {
        return switch (self) {
            .version => .browser_get_version,
            .targets => .target_get_targets,
            .attach => .target_attach_to_target,
            .detach => .target_detach_from_target,
            .create_tab => .target_create_target,
            .activate_tab => .target_activate_target,
            .close_tab => .target_close_target,
            .tree => .accessibility_get_full_ax_tree,
            .enable_runtime => .runtime_enable,
            .disable_runtime => .runtime_disable,
            .projection => .runtime_call_function_on,
            .world => .page_create_isolated_world,
            .navigate => .page_navigate,
            .frame_tree => .page_get_frame_tree,
            .reload => .page_reload,
            .navigation_history => .page_get_navigation_history,
            .history_entry => .page_navigate_to_history_entry,
            .layout_metrics => .page_get_layout_metrics,
            .screenshot => .page_capture_screenshot,
            .network_enable, .network_body, .evaluate => null,
            .web_mcp => |cmd| switch (cmd) {
                .enable => .web_mcp_enable,
                .invoke_tool => .web_mcp_invoke_tool,
                .cancel_invocation => .web_mcp_cancel_invocation,
            },
        };
    }

    pub fn diagnosticMethod(self: Action) diagnostics.Method {
        return switch (self) {
            .version => .browser,
            .targets => .target_get_targets,
            .attach => .target_attach,
            .detach => .target_detach,
            .enable_runtime => .runtime_enable,
            .disable_runtime => .runtime_disable,
            .projection => .runtime_call_function_on,
            .evaluate => .runtime,
            .screenshot => .page_capture_screenshot,
            .create_tab, .activate_tab, .close_tab => .target,
            .tree => .dom,
            .web_mcp => |cmd| switch (cmd) {
                .enable => .web_mcp_enable,
                .invoke_tool => .web_mcp_invoke,
                .cancel_invocation => .web_mcp,
            },
            else => .page,
        };
    }

    pub fn encode(self: Action, alloc: Allocator, id: u32, session: ?[]const u8) Allocator.Error![]const u8 {
        const options = std.json.StringifyOptions{ .emit_null_optional_fields = false };
        return switch (self) {
            .version => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Browser.getVersion" }, options),
            .targets => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.getTargets" }, options),
            .attach => |target| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.attachToTarget", .params = .{ .targetId = target, .flatten = true } }, options),
            .tree => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Accessibility.getFullAXTree", .sessionId = session }, options),
            .enable_runtime => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Runtime.enable", .sessionId = session }, options),
            .disable_runtime => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Runtime.disable", .sessionId = session }, options),
            .world => |world| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.createIsolatedWorld", .sessionId = session, .params = .{ .frameId = world.frame, .worldName = world.name } }, options),
            .projection => |projection| blk: {
                const encoder = std.base64.standard.Encoder;
                const input: ?[]const u8 = if (projection.query.input) |text| encoded: {
                    const buffer = try alloc.alloc(u8, encoder.calcSize(text.len));
                    break :encoded encoder.encode(buffer, text);
                } else if (projection.query.keyboard) |keyboard| try std.json.stringifyAlloc(alloc, keyboard, .{}) else if (projection.query.scoped_input) |scoped| switch (scoped) {
                    // Avoid nested JSON escaping of an exact page value (up
                    // to 512 UTF-8 bytes) inside the fixed command envelope.
                    .select_option => |value| encoded: {
                        const buffer = try alloc.alloc(u8, encoder.calcSize(value.len));
                        break :encoded encoder.encode(buffer, value);
                    },
                    inline else => |value| try std.json.stringifyAlloc(alloc, value, .{}),
                } else null;
                break :blk std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Runtime.callFunctionOn", .sessionId = session, .params = .{
                    .functionDeclaration = if (projection.query.scoped_input != null) scoped_function else project_function,
                    .awaitPromise = if (projection.query.scoped_input) |scoped| scoped == .wait_for else false,
                    .uniqueContextId = projection.context,
                    .returnByValue = true,
                    .silent = true,
                    .arguments = [_]struct { value: ?[]const u8 }{
                        .{ .value = projection.key }, .{ .value = projection.query.op }, .{ .value = projection.query.ref }, .{ .value = input },
                    },
                } }, .{});
            },
            .evaluate => |evaluate| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Runtime.evaluate", .sessionId = session, .params = .{
                .expression = evaluate.expression,
                .uniqueContextId = evaluate.context,
                .timeout = evaluate.timeout_ms,
                .returnByValue = true,
                .generatePreview = false,
                .includeCommandLineAPI = false,
                .awaitPromise = false,
                .allowUnsafeEvalBlockedByCSP = false,
                .disableBreaks = true,
                .silent = true,
            } }, options),
            .navigate => |url| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.navigate", .sessionId = session, .params = .{ .url = url } }, options),
            .create_tab => |url| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.createTarget", .params = .{ .url = url, .newWindow = false, .forTab = false } }, options),
            .activate_tab => |target| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.activateTarget", .params = .{ .targetId = target } }, options),
            .close_tab => |target| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.closeTarget", .params = .{ .targetId = target } }, options),
            .web_mcp => |cmd| cmd.encode(alloc, id, session.?),
            .frame_tree => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.getFrameTree", .sessionId = session }, options),
            .reload => |loader| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.reload", .sessionId = session, .params = .{ .loaderId = loader } }, options),
            .navigation_history => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.getNavigationHistory", .sessionId = session }, options),
            .history_entry => |entry| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.navigateToHistoryEntry", .sessionId = session, .params = .{ .entryId = entry } }, options),
            .layout_metrics => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.getLayoutMetrics", .sessionId = session }, options),
            .network_enable => std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Network.enable", .sessionId = session, .params = .{ .maxTotalBufferSize = @as(u32, 256 * 1024), .maxResourceBufferSize = @as(u32, 16 * 1024), .maxPostDataSize = @as(u32, 0) } }, options),
            .network_body => |request| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Network.getResponseBody", .sessionId = session, .params = .{ .requestId = request } }, options),
            .screenshot => |capture| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Page.captureScreenshot", .sessionId = session, .params = .{
                .format = "jpeg",
                .quality = capture.quality,
                .fromSurface = true,
                .captureBeyondViewport = false,
                .clip = capture.clip,
            } }, options),
            .detach => |attached| std.json.stringifyAlloc(alloc, .{ .id = id, .method = "Target.detachFromTarget", .params = .{ .sessionId = attached } }, options),
        };
    }
};

pub const Packet = struct { bytes: []const u8, envelope: cdp.Envelope, capture_data: ?[]const u8 = null };
pub const CaptureExpectation = struct { id: u32, session: ?[]const u8 };

pub fn scanPacket(transport: obs.Transport, scratch: Allocator, budget: *MessageBudget, method: diagnostics.Method, capture: ?CaptureExpectation, bytes: []const u8) Error!Packet {
    try budget.checkMessageCount(transport, method);
    budget.received += 1;
    if (bytes.len > obs.max_text_bytes) {
        reportLimit(transport, .receive, method, .raw_bytes, bytes.len, obs.max_text_bytes, .not_confirmed);
        return error.Oversized;
    }
    budget.raw_received += bytes.len;
    if (budget.raw_received > budget.raw_limit) {
        reportLimit(transport, .receive, method, .raw_bytes, budget.raw_received, budget.raw_limit, .not_confirmed);
        return error.RawByteBudgetExceeded;
    }
    if (capture) |expected| {
        const compact = compactCaptureEnvelope(scratch, bytes, expected) catch |err| {
            failure(transport, .classify, method, .not_confirmed, err);
            return err;
        };
        if (compact) |packet| return packet;
    }
    const envelope = cdp.scan(bytes) catch |err| {
        failure(transport, .classify, method, .not_confirmed, err);
        return err;
    };
    return .{ .bytes = bytes, .envelope = envelope };
}

fn compactCaptureEnvelope(alloc: Allocator, bytes: []const u8, expected: CaptureExpectation) Error!?Packet {
    const cap = 8 * 1024;
    const key = "\"data\"";
    const whitespace = " \t\r\n";
    if (bytes.len <= cap) return null;
    const key_at = std.mem.indexOf(u8, bytes[0..cap], key) orelse return null;
    var tail = std.mem.trimLeft(u8, bytes[key_at + key.len ..], whitespace);
    if (tail.len == 0 or tail[0] != ':') return null;
    tail = std.mem.trimLeft(u8, tail[1..], whitespace);
    if (tail.len == 0 or tail[0] != '"') return null;
    const start = @intFromPtr(tail.ptr) - @intFromPtr(bytes.ptr) + 1;
    const end = start + (std.mem.indexOfScalar(u8, bytes[start..], '"') orelse return null);
    if (start + bytes.len - end > cap) return null;
    const compact = try std.mem.concat(alloc, u8, &.{ bytes[0..start], bytes[end..] });
    const envelope = cdp.scan(compact) catch return null;
    if (envelope.kind != .reply or !envelope.matches(expected.session)) return null;
    const reply = envelope.kind.reply;
    if (reply.id != expected.id or reply.rejected) return null;
    const placeholder = (cdp.screenshotData(reply.payload) catch return null) orelse return null;
    if (placeholder.len != 0 or placeholder.ptr != compact[start..].ptr) return null;
    const data = bytes[start..end];
    // Prove the skipped string is unescaped ASCII JSON. The JPEG decoder
    // validates the Base64 payload if its admitted size permits decoding.
    if (!validCaptureJsonString(data)) return error.InvalidCdpMessage;
    return .{ .bytes = bytes, .envelope = envelope, .capture_data = data };
}

fn validCaptureJsonString(data: []const u8) bool {
    const lanes: u64 = 0x0101010101010101;
    const high: u64 = lanes * 0x80;
    var offset: usize = 0;
    while (offset + 8 <= data.len) : (offset += 8) {
        const word = std.mem.readInt(u64, data[offset..][0..8], .little);
        // With high bits clear, adding 0x60 detects bytes below 0x20.
        if (((word | ~(word +% (lanes * 0x60))) & high) != 0) return false;
        const escaped = word ^ (lanes * '\\');
        if (((escaped -% lanes) & ~escaped & high) != 0) return false;
    }
    for (data[offset..]) |c| if (c < 0x20 or c >= 0x80 or c == '\\') return false;
    return true;
}

test "screenshot fast path accepts only plain JSON bytes and matches the exact reply" {
    const expected = CaptureExpectation{ .id = 7, .session = "scope" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const head = "{\"result\":{\"data\":\"";
    const suffix = "\"},\"sessionId\":\"scope\",\"id\":7}";
    const message = try std.mem.concat(alloc, u8, &.{ head, "A" ** 9000, suffix });
    try std.testing.expectEqual(@as(usize, 9000), (try compactCaptureEnvelope(alloc, message, expected)).?.capture_data.?.len);
    try std.testing.expect((try compactCaptureEnvelope(alloc, message, .{ .id = 8, .session = "scope" })) == null);
    try std.testing.expect((try compactCaptureEnvelope(alloc, message, .{ .id = 7, .session = "other" })) == null);
    for (0..9) |offset| {
        var sample = [_]u8{'A'} ** 9;
        for (0..256) |byte| {
            sample[offset] = @intCast(byte);
            try std.testing.expectEqual(byte >= 0x20 and byte < 0x80 and byte != '\\', validCaptureJsonString(&sample));
        }
    }
}

pub fn dispatchEvent(transport: obs.Transport, scratch: Allocator, budget: *MessageBudget, method: diagnostics.Method, packet: *const Packet, action: ?Action) Error!void {
    dispatch(transport, scratch, budget, method, packet, action) catch |err| {
        switch (err) {
            error.DecodeByteBudgetExceeded, error.DecodeTokenBudgetExceeded => {}, // reported by the decoder
            else => failure(transport, .dispatch, method, .not_confirmed, err),
        }
        return err;
    };
}

fn dispatch(transport: obs.Transport, scratch: Allocator, budget: *MessageBudget, method: diagnostics.Method, packet: *const Packet, action: ?Action) Error!void {
    const event = packet.envelope.kind.event;
    const attached = budget.attachment;
    const exact_session = if (attached) |active| packet.envelope.matches(active.session) else false;
    switch (event.method) {
        .@"Inspector.detached", .@"Inspector.targetCrashed", .@"Target.attachedToTarget", .@"Target.detachedFromTarget", .@"Target.targetDestroyed", .@"Target.targetCrashed" => try dispatchLifecycle(transport, scratch, budget, method, packet, action, exact_session),
        .@"Runtime.executionContextCreated", .@"Runtime.executionContextDestroyed", .@"Runtime.executionContextsCleared" => {
            const witness = budget.witness orelse return;
            if (!exact_session) return;
            const params = try eventParams(transport, scratch, budget, method, packet);
            switch (event.method) {
                .@"Runtime.executionContextCreated" => try witness.capture(params),
                .@"Runtime.executionContextDestroyed" => try witness.destroy(params),
                .@"Runtime.executionContextsCleared" => witness.clear(),
                else => unreachable,
            }
        },
        .@"WebMCP.toolsAdded", .@"WebMCP.toolsRemoved", .@"WebMCP.toolInvoked", .@"WebMCP.toolResponded" => {
            const witness = budget.web_mcp_witness orelse return;
            if (!exact_session) return;
            const registry = event.method == .@"WebMCP.toolsAdded" or event.method == .@"WebMCP.toolsRemoved";
            if (registry != (witness == .registry)) return;
            try witness.captureParams(@tagName(event.method), try eventParams(transport, scratch, budget, method, packet));
        },
        .unknown, .@"Network.responseReceived", .@"Network.loadingFinished", .@"Network.loadingFailed" => {},
    }
}

// Lifecycle data is considered with the outstanding command *or* while
// idle waiting for WebMCP events. It is not gated by a payload witness.
fn dispatchLifecycle(transport: obs.Transport, scratch: Allocator, budget: *MessageBudget, method: diagnostics.Method, packet: *const Packet, action: ?Action, exact_session: bool) Error!void {
    const attached = budget.attachment;
    const root = packet.envelope.session == null;
    const attach_target = if (action) |a| if (a == .attach) a.attach else null else null;
    const event = packet.envelope.kind.event;
    switch (event.method) {
        .@"Inspector.detached", .@"Inspector.targetCrashed" => {
            // These notifications are scoped by the flat header (or root).
            if (root or exact_session) return error.StalePage;
        },
        .@"Target.attachedToTarget" => {
            if (!root or (attach_target == null and attached == null)) return;
            const params = try eventParams(transport, scratch, budget, method, packet);
            const info = decode.objectField(params, "targetInfo") orelse return error.InvalidCdpMessage;
            const target = decode.checkedId(info, "targetId") orelse return error.InvalidCdpMessage;
            const session = decode.checkedId(params, "sessionId") orelse return error.InvalidCdpMessage;
            if (!std.mem.eql(u8, target, attach_target orelse attached.?.target)) return;
            const waiting = params.object.get("waitingForDebugger") orelse return error.InvalidCdpMessage;
            if (waiting != .bool or waiting.bool) return error.UnexpectedCdpResponse;
            if (attached) |active| {
                if (!std.mem.eql(u8, active.session, session)) return error.UnexpectedCdpResponse;
            } else {
                if (budget.attach_event != null) return error.UnexpectedCdpResponse;
                budget.attach_event = session;
            }
        },
        .@"Target.detachedFromTarget" => {
            if (!root or (attach_target == null and attached == null)) return;
            const params = try eventParams(transport, scratch, budget, method, packet);
            const detached = decode.checkedId(params, "sessionId") orelse return error.InvalidCdpMessage;
            if (attach_target) |target| {
                if (budget.attach_event) |announced| {
                    if (std.mem.eql(u8, announced, detached)) return error.StalePage;
                    return;
                }
                // The ACK may arrive before the attach event; a late detach
                // for an older session must not poison the new attachment.
                if (params.object.contains("targetId")) {
                    const reported = decode.checkedId(params, "targetId") orelse return error.InvalidCdpMessage;
                    if (!std.mem.eql(u8, reported, target)) return;
                }
                if (budget.pending_detach_count == budget.pending_detach.len) return error.MessageBudgetExceeded;
                budget.pending_detach[budget.pending_detach_count] = detached;
                budget.pending_detach_count += 1;
                return;
            }
            if (!std.mem.eql(u8, attached.?.session, detached)) return;
            // An expected notification can precede the cleanup reply but does
            // not replace the exact detach acknowledgement.
            if (action) |a| if (a == .detach and std.mem.eql(u8, a.detach, detached)) return;
            return error.StalePage;
        },
        .@"Target.targetDestroyed", .@"Target.targetCrashed" => {
            if (!root or (attach_target == null and attached == null)) return;
            const params = try eventParams(transport, scratch, budget, method, packet);
            const target = decode.checkedId(params, "targetId") orelse return error.InvalidCdpMessage;
            if (std.mem.eql(u8, target, attach_target orelse attached.?.target)) return error.StalePage;
        },
        else => unreachable,
    }
}

pub fn eventParams(transport: obs.Transport, scratch: Allocator, budget: *MessageBudget, method: diagnostics.Method, packet: *const Packet) Error!Value {
    const params = packet.envelope.kind.event.params orelse return .null;
    return materialize(transport, scratch, budget, method, packet.bytes.len, params, .not_confirmed);
}

pub const WebMcpAttached = struct {
    pub const ProtocolError = Error;
    browser: *obs.Browser,
    transport: obs.Transport,
    scratch: Allocator,
    budget: *MessageBudget,
    session: []const u8,
    invoke_attempted: bool = false,

    pub fn command(self: *WebMcpAttached, action: webmcp.Command, witness: ?webmcp.Witness) Error!Value {
        self.budget.web_mcp_witness = witness;
        defer self.budget.web_mcp_witness = null;
        if (action == .invoke_tool) self.invoke_attempted = true;
        return self.browser.command(self.transport, self.scratch, self.budget, .{ .web_mcp = action }, self.session);
    }

    pub fn rootLoader(self: *WebMcpAttached, expected: []const u8, witness: ?webmcp.Witness) Error!?[]const u8 {
        self.budget.web_mcp_witness = witness;
        defer self.budget.web_mcp_witness = null;
        const tree = try self.browser.command(self.transport, self.scratch, self.budget, .frame_tree, self.session);
        const root = decode.objectField(tree, "frameTree") orelse return error.InvalidCdpMessage;
        const frame = decode.objectField(root, "frame") orelse return error.InvalidCdpMessage;
        if (!std.mem.eql(u8, decode.checkedId(frame, "id") orelse return error.InvalidCdpMessage, expected) or frame != .object or frame.object.contains("parentId")) return null;
        if (!decode.allowedHistoryUrl(decode.stringField(frame, "url") orelse return error.InvalidCdpMessage)) return null;
        return decode.checkedId(frame, "loaderId") orelse error.InvalidCdpMessage;
    }

    pub fn receive(self: *WebMcpAttached, witness: webmcp.Witness) Error!void {
        const method = .web_mcp_invoke;
        const packet = try self.browser.readEnvelope(self.transport, self.scratch, self.budget, method, null);
        switch (packet.envelope.kind) {
            .reply => |reply| {
                // No command is outstanding during event waiting.
                if (reply.id < self.browser.next_command) return;
                failure(self.transport, .classify, method, .not_confirmed, error.UnexpectedCdpResponse);
                return error.UnexpectedCdpResponse;
            },
            .event => {
                self.budget.web_mcp_witness = witness;
                defer self.budget.web_mcp_witness = null;
                self.browser.observeNetwork(self.transport, self.scratch, self.budget, method, &packet);
                try dispatchEvent(self.transport, self.scratch, self.budget, method, &packet, null);
            },
        }
    }

    pub fn cancel(self: *WebMcpAttached, action: webmcp.Command, witness: webmcp.Witness) Error!Value {
        // Reserve a small separate decode/message budget for exact cancellation
        // after a local cap. This never extends the Host transport deadline.
        var cleanup = MessageBudget.cleanup(self.budget.attachment);
        cleanup.web_mcp_witness = witness;
        return self.browser.command(self.transport, self.scratch, &cleanup, .{ .web_mcp = action }, self.session);
    }

    pub fn invalidate(self: *WebMcpAttached) void {
        if (self.browser.state == .connected) self.browser.invalidate(self.transport, .closed);
    }
};

pub fn checkpoint(transport: obs.Transport, maybe_command: ?diagnostics.Command, stage: diagnostics.CheckpointPhase, exchange: u8, reply: diagnostics.Reply) void {
    const cmd = maybe_command orelse return;
    if (transport.checkpoint) |record| record(transport.context, .{ .command = cmd, .stage = stage, .exchange = exchange, .reply = reply });
}

fn report(transport: obs.Transport, event: obs.Diagnostic) void {
    if (transport.observe) |record| record(transport.context, event);
}

pub fn failure(transport: obs.Transport, stage: diagnostics.Phase, method: diagnostics.Method, confirmation: diagnostics.Confirmation, err: Error) void {
    report(transport, .{
        .severity = .warn,
        .code = switch (err) {
            error.InvalidCdpMessage => .invalid_envelope,
            error.UnexpectedCdpResponse => .unexpected_reply,
            error.OutcomeUnknown => .effect_uncertain,
            else => .failed,
        },
        .stage = stage,
        .method_family = method,
        .confirmation = confirmation,
    });
}

pub fn reportLimit(transport: obs.Transport, stage: diagnostics.Phase, method: diagnostics.Method, metric: diagnostics.Counter, measured: usize, limit: usize, confirmation: diagnostics.Confirmation) void {
    report(transport, .{ .severity = .warn, .code = .limit_exceeded, .stage = stage, .method_family = method, .metric = metric, .measured = @intCast(measured), .limit = @intCast(limit), .confirmation = confirmation });
}

fn messageLimit(transport: obs.Transport, budget: *const MessageBudget, method: diagnostics.Method) Error {
    reportLimit(transport, .receive, method, .raw_messages, budget.message_limit, budget.message_limit, .not_confirmed);
    return error.MessageBudgetExceeded;
}

pub fn materialize(transport: obs.Transport, alloc: Allocator, budget: *MessageBudget, method: diagnostics.Method, charged_bytes: usize, payload: []const u8, confirmation: diagnostics.Confirmation) decode.DecodeError!Value {
    if (charged_bytes > budget.decode.bytes) {
        reportLimit(transport, .decode, method, .decoded_bytes, budget.decode_limit - budget.decode.bytes + charged_bytes, budget.decode_limit, confirmation);
        return error.DecodeByteBudgetExceeded;
    }
    // Charge the full frame for materialized payloads (including headers),
    // but only allocate a JSON Value for the actual result/error/params range.
    budget.decode.bytes -= charged_bytes - payload.len;
    return decode.parseJson(alloc, payload, &budget.decode) catch |err| {
        if (err == error.DecodeTokenBudgetExceeded) {
            const limit: usize = if (budget.message_limit == cleanup_messages) cleanup_decode_tokens else obs.max_decode_tokens;
            reportLimit(transport, .decode, method, .decoded_tokens, limit + 1, limit, confirmation);
        } else failure(transport, .decode, method, confirmation, err);
        return err;
    };
}

pub fn decodeReply(transport: obs.Transport, alloc: Allocator, budget: *MessageBudget, method: diagnostics.Method, wire_len: usize, result: []const u8, capture: bool) Error!Value {
    const metadata_cap = 8 * 1024;
    if (capture and wire_len > metadata_cap) {
        const selected = cdp.screenshotData(result) catch |err| {
            failure(transport, .decode, method, .confirmed, err);
            return err;
        };
        if (selected) |data| {
            const metadata_len = wire_len - data.len;
            if (metadata_len <= metadata_cap) {
                // Remove only the exact validated, unescaped result.data
                // content. The Base64 text is borrowed, not passed to JSON.
                const start = @intFromPtr(data.ptr) - @intFromPtr(result.ptr);
                const metadata = try std.mem.concat(alloc, u8, &.{ result[0..start], result[start + data.len ..] });
                var value = try materialize(transport, alloc, budget, method, metadata_len, metadata, .confirmed);
                value.object.getPtr("data").?.* = .{ .string = data }; // scanner and decoder agree on the exact key
                return value;
            }
        }
    }
    return materialize(transport, alloc, budget, method, wire_len, result, .confirmed);
}
