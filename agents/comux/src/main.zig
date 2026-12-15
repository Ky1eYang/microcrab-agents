//! CoMux Guest entry (`microcrab:comux@0.1.0`, `agent@0.11.0` Stackful Async + composed `process@0.1.0`).
const std = @import("std");
const abi = @import("comux_abi");
const catalog = @import("catalog.zig");
const init_probe = @import("init_probe.zig");
const guard = @import("guard.zig");
const drivers = @import("drivers.zig");
const keys_mod = @import("keys.zig");
const wait_mod = @import("wait.zig");
const types = abi.types;
const async_abi = abi.async_abi;
const invocation = abi.invocation;
const codec = abi.codec;
const memory = abi.wasm_abi;
const projection = abi.projection;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

comptime {
    _ = memory.cabi_realloc;
    @export(entryOnSessionCreated, .{ .name = "[async-lift-stackful]on-session-created" });
    @export(entryResolve, .{ .name = "[async-lift-stackful]resolve" });
    @export(entryProjectTools, .{ .name = "project-tools" });
    @export(postProjectTools, .{ .name = "cabi_post_project-tools" });
    @export(entryInvoke, .{ .name = "[async-lift-stackful]invoke" });
    @export(entryInvokeFramed, .{ .name = invocation.framed_export });
}

const init_script = @embedFile("scripts/init.rhai");
const read_state_script = "#{ env: vars::get(\"comux_env\"), session_id: vars::get(\"comux_session_id\") }";
const set_session_script = "vars::set_scoped(\"comux_session_id\", args.session_id, \"visible\", \"persisted\", [\"client\"])";
const sleep_script = "session::sleep(#{ time_ms: args.ms })";

fn validateUtf8(bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
}

const ProbeOutcome = enum { available, unavailable, unauthorized };

fn probeCommandStatus(scratch: Allocator, target: init_probe.ProbeTarget) ProbeOutcome {
    const res = abi.process_runner.probe(scratch, .{
        .program = target.binary,
        .args = target.args,
        .cwd = null,
        .env = &.{},
        .pty = null,
        .capture = .pipes,
    }, 3000);
    return switch (res) {
        .exited => |code| if (code != null and code.? == 0) .available else .unavailable,
        .spawn_error => |err| if (err.category == .permission) .unauthorized else .unavailable,
        else => .unavailable,
    };
}

fn probeCommandSuccess(scratch: Allocator, target: init_probe.ProbeTarget) bool {
    return probeCommandStatus(scratch, target) == .available;
}

fn fetchHostInfo(scratch: Allocator) types.Result(catalog.HostInfo, []const u8) {
    const imported = switch (abi.host.hostInfo(scratch)) {
        .ok => |value| value,
        .err => |failure| return .{ .err = failure.message },
    };
    return .{ .ok = catalog.parseHost(scratch, imported) catch |err| return .{ .err = @errorName(err) } };
}

fn entryOnSessionCreated(origin: u32) callconv(.C) void {
    _ = origin;
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const host = switch (fetchHostInfo(scratch)) {
        .ok => |h| h,
        .err => |msg| {
            async_abi.wasm.returnOnSessionCreatedFailed("host_info_unavailable", msg);
            return;
        },
    };

    const targets = init_probe.probeOrder(scratch, host) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("init_oom", @errorName(err));
        return;
    };
    if (targets.len == 0) {
        async_abi.wasm.returnOnSessionCreatedFailed("process_capability_missing", "Host does not advertise process capability required by CoMux.");
        return;
    }

    const passed = scratch.alloc(bool, targets.len) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("init_oom", @errorName(err));
        return;
    };
    var any_passed = false;
    for (targets, passed) |target, *slot| {
        if (!any_passed) {
            const ok = probeCommandSuccess(scratch, target);
            slot.* = ok;
            if (ok) any_passed = true;
        } else {
            slot.* = false;
        }
    }

    const selection = (init_probe.selectBackend(scratch, host, targets, passed) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("init_oom", @errorName(err));
        return;
    }) orelse {
        async_abi.wasm.returnOnSessionCreatedFailed(
            "no_shell_or_mux",
            "No terminal multiplexer (zellij, rmux, tmux) or fallback system shell was found on this Host.",
        );
        return;
    };

    const args_json = std.json.stringifyAlloc(scratch, .{ .comux_env = selection.comux_env }, .{}) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("init_encode_failed", @errorName(err));
        return;
    };

    switch (abi.session.eval(scratch, init_script, args_json)) {
        .ok => async_abi.wasm.returnOnSessionCreatedReady(),
        .err => |failure| {
            const msg = std.fmt.allocPrint(scratch, "could not publish comux_env: {s}", .{failure.message}) catch failure.message;
            async_abi.wasm.returnOnSessionCreatedFailed(@tagName(failure.code), msg);
        },
    }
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

    const host = switch (fetchHostInfo(scratch)) {
        .ok => |value| value,
        .err => |message| {
            async_abi.wasm.returnResolveErr(message);
            return;
        },
    };

    var filter: catalog.ToolFilter = .all;
    if (host.linked("resolve.probes")) {
        const targets = init_probe.probeOrder(scratch, host) catch |err| {
            async_abi.wasm.returnResolveErr(@errorName(err));
            return;
        };
        if (targets.len > 0) {
            var unauthorized = false;
            var matched = false;
            for (targets) |target| {
                switch (probeCommandStatus(scratch, target)) {
                    .available => {
                        filter = if (target.backend.isMultiplexer())
                            .mux_only
                        else
                            .{ .shell_only = target.tool_name };
                        matched = true;
                        break;
                    },
                    .unavailable => {},
                    .unauthorized => {
                        unauthorized = true;
                        break;
                    },
                }
            }
            if (!unauthorized and !matched) {
                async_abi.wasm.returnResolveErr(
                    "No terminal multiplexer (zellij, rmux, tmux) or fallback system shell was found on this Host.",
                );
                return;
            }
        }
    }

    const resolved = catalog.resolveWithFilter(scratch, host, agent_name, mode_name, filter) catch |err| {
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

const PersistedState = struct {
    env: init_probe.ComuxEnv,
    session_id: ?[]const u8 = null,
};

fn loadPersistedState(scratch: Allocator) types.Result(PersistedState, types.ToolFailure) {
    const raw = switch (abi.session.eval(scratch, read_state_script, null)) {
        .ok => |json| json,
        .err => |failure| return .{ .err = .{
            .kind = if (failure.code == .cancelled) .cancelled else .failed,
            .code = @tagName(failure.code),
            .message = failure.message,
            .retryable = false,
        } },
    };
    const root = std.json.parseFromSliceLeaky(Value, scratch, raw, .{}) catch {
        return .{ .err = fail("state_corrupt", "Invalid CoMux SessionState payload.") };
    };
    if (root != .object) return .{ .err = fail("state_corrupt", "CoMux SessionState must be an object.") };
    const env_val = root.object.get("env") orelse return .{ .err = fail("not_initialized", "comux_env is absent from SessionState.") };
    if (env_val != .object) return .{ .err = fail("not_initialized", "comux_env is absent or malformed in SessionState.") };

    const env = std.json.parseFromValueLeaky(init_probe.ComuxEnv, scratch, env_val, .{ .ignore_unknown_fields = true }) catch {
        return .{ .err = fail("state_corrupt", "Malformed comux_env in SessionState.") };
    };
    const sid: ?[]const u8 = if (root.object.get("session_id")) |v| switch (v) {
        .string => |s| if (s.len > 0) s else null,
        else => null,
    } else null;
    return .{ .ok = .{ .env = env, .session_id = sid } };
}

fn saveBoundSessionId(scratch: Allocator, session_id: []const u8) ?types.ToolFailure {
    const args_json = std.json.stringifyAlloc(scratch, .{ .session_id = session_id }, .{}) catch {
        return fail("out_of_memory", "Out of memory encoding session_id update.");
    };
    switch (abi.session.eval(scratch, set_session_script, args_json)) {
        .ok => return null,
        .err => |failure| return .{
            .kind = if (failure.code == .cancelled) .cancelled else .failed,
            .code = @tagName(failure.code),
            .message = failure.message,
            .retryable = false,
        },
    }
}

fn generateRandomHex(scratch: Allocator) types.Result([]const u8, types.ToolFailure) {
    const raw = switch (abi.session.eval(scratch, "session::random_bytes(4)", null)) {
        .ok => |json| json,
        .err => |failure| return .{ .err = fail(@tagName(failure.code), failure.message) },
    };
    const hex = std.json.parseFromSliceLeaky([]const u8, scratch, raw, .{}) catch {
        return .{ .err = fail("random_failed", "Invalid random_bytes response from Session.") };
    };
    return .{ .ok = hex };
}

fn optString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn optBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .bool => |b| b,
        else => null,
    };
}

fn optU32(obj: std.json.ObjectMap, key: []const u8) ?u32 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn optU64(obj: std.json.ObjectMap, key: []const u8) ?u64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |n| if (n >= 0) @intCast(n) else null,
        else => null,
    };
}

fn fail(code: []const u8, message: []const u8) types.ToolFailure {
    return .{ .kind = .failed, .code = code, .message = message, .retryable = false };
}

fn backendFromString(s: []const u8) ?catalog.BackendKind {
    if (std.mem.eql(u8, s, "zellij")) return .zellij;
    if (std.mem.eql(u8, s, "rmux")) return .rmux;
    if (std.mem.eql(u8, s, "tmux")) return .tmux;
    if (std.mem.eql(u8, s, "degraded_shell")) return .degraded_shell;
    return null;
}

fn parseJsonObject(scratch: Allocator, raw: []const u8) types.Result(std.json.ObjectMap, types.ToolFailure) {
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw, .{}) catch {
        return .{ .err = fail("invalid_request", "Tool arguments must be valid JSON.") };
    };
    if (parsed != .object) return .{ .err = fail("invalid_request", "Tool arguments must be a JSON object.") };
    return .{ .ok = parsed.object };
}

fn parseWaitConfig(
    obj: std.json.ObjectMap,
    required: bool,
    default_check_initial: bool,
) types.Result(wait_mod.WaitConfig, types.ToolFailure) {
    const raw_wait = obj.get("wait") orelse {
        if (required) return .{ .err = fail("invalid_request", "wait object is required.") };
        return .{ .ok = .{ .mode = .idle, .check_initial = default_check_initial } };
    };
    if (raw_wait != .object) return .{ .err = fail("invalid_request", "wait must be an object.") };
    const wobj = raw_wait.object;

    const mode: wait_mod.WaitMode = if (optString(wobj, "mode")) |ms|
        wait_mod.WaitMode.parse(ms) orelse return .{ .err = fail("invalid_request", "Unknown wait.mode.") }
    else if (required)
        return .{ .err = fail("invalid_request", "wait.mode is required.") }
    else
        .idle;

    return .{ .ok = .{
        .mode = mode,
        .fixed_ms = optU32(wobj, "fixed_ms"),
        .idle_ms = optU32(wobj, "idle_ms") orelse wait_mod.DEFAULT_IDLE_MS,
        .regex = optString(wobj, "regex"),
        .contains = optString(wobj, "contains"),
        .case_insensitive = optBool(wobj, "case_insensitive") orelse false,
        .timeout_ms = optU32(wobj, "timeout_ms") orelse wait_mod.DEFAULT_TIMEOUT_MS,
        .check_initial = optBool(wobj, "check_initial") orelse default_check_initial,
    } };
}

fn runShortProcess(
    scratch: Allocator,
    spec: types.ProcessSpec,
    yield_ms: u64,
    backend: catalog.BackendKind,
    session_id: []const u8,
    op_label: []const u8,
) types.Result(abi.process_runner.ShortResult, types.ToolFailure) {
    const outcome = switch (abi.process_runner.run(scratch, spec, .{
        .yield_ms = yield_ms,
        .final_bytes = 65536,
        .prefix_limit = 65537,
        .allow_short_release = true,
    })) {
        .ok => |o| o,
        .err => |pe| return .{ .err = fail(@tagName(pe.host.category), pe.host.message) },
    };
    switch (outcome) {
        .job => return .{ .err = fail("command_timeout", "Multiplexer control command exceeded synchronous timeout.") },
        .final => |short| {
            if (short.exit_code == null or short.exit_code.? != 0) {
                if (drivers.isSessionMissingOutput(backend, short.stderr)) {
                    const msg = std.fmt.allocPrint(
                        scratch,
                        "CoMux session '{s}' is no longer running on the Host ({s}). Call mux_create_session with recreate_if_missing=true to start a replacement.",
                        .{ session_id, std.mem.trim(u8, short.stderr, " \t\r\n") },
                    ) catch "Bound CoMux session is missing.";
                    return .{ .err = fail("session_missing", msg) };
                }
                const detail = if (short.stderr.len > 0) short.stderr else if (short.stdout.len > 0) short.stdout else short.failed_message orelse "non-zero exit";
                const msg = std.fmt.allocPrint(
                    scratch,
                    "{s} {s} failed (exit={?}): {s}",
                    .{ @tagName(backend), op_label, short.exit_code, std.mem.trim(u8, detail, " \t\r\n") },
                ) catch "CoMux command failed.";
                return .{ .err = fail("command_failed", msg) };
            }
            return .{ .ok = short };
        },
    }
}

fn checkSessionAlive(scratch: Allocator, backend: catalog.BackendKind, binary: []const u8, session_id: []const u8) bool {
    const spec = drivers.buildLivenessCheck(scratch, backend, binary, session_id) catch return false;
    const outcome = abi.process_runner.run(scratch, spec, .{
        .yield_ms = 2000,
        .final_bytes = 8192,
        .prefix_limit = 8193,
        .allow_short_release = true,
    });
    switch (outcome) {
        .err => return false,
        .ok => |run_out| switch (run_out) {
            .job => return false,
            .final => |short| return short.exit_code != null and short.exit_code.? == 0,
        },
    }
}

const CreatedCoords = struct { tab_id: []const u8, pane_id: []const u8 };

fn verifyZellijSessionReady(scratch: Allocator, binary: []const u8, session_id: []const u8) union(enum) { ok: CreatedCoords, err: []const u8 } {
    const list_spec = drivers.buildListPanes(scratch, .zellij, binary, session_id) catch {
        return .{ .err = "Invalid Zellij session_id for list_panes." };
    };
    var last_err: []const u8 = "Zellij session did not respond to list-panes";
    for (0..8) |_| {
        const outcome = abi.process_runner.run(scratch, list_spec, .{
            .yield_ms = 1000,
            .final_bytes = 65536,
            .prefix_limit = 65537,
            .allow_short_release = true,
        });
        switch (outcome) {
            .ok => |run_out| switch (run_out) {
                .final => |short| {
                    if (short.exit_code != null and short.exit_code.? == 0) {
                        if (drivers.parseZellijStartupAboutPlugin(scratch, short.stdout)) |about_id| {
                            if (drivers.buildLayoutCommand(scratch, .zellij, binary, session_id, .{
                                .op = "close_pane",
                                .pane_id = about_id,
                            })) |close_spec| {
                                _ = abi.process_runner.run(scratch, close_spec, .{
                                    .yield_ms = 1500,
                                    .final_bytes = 4096,
                                    .prefix_limit = 4097,
                                    .allow_short_release = true,
                                });
                            } else |_| {}
                        }
                        if (drivers.parseZellijFirstTerminalPane(scratch, short.stdout)) |parsed| {
                            return .{ .ok = .{ .tab_id = parsed.tab_id, .pane_id = parsed.pane_id } };
                        }
                        return .{ .ok = .{ .tab_id = "0", .pane_id = "terminal_0" } };
                    }
                    if (short.stderr.len > 0) {
                        last_err = std.mem.trim(u8, short.stderr, " \t\r\n");
                    } else if (short.failed_message) |fm| {
                        last_err = fm;
                    }
                },
                .job => {},
            },
            .err => |pe| last_err = pe.host.message,
        }
    }
    return .{ .err = last_err };
}

fn parseTmuxCreatedCoords(stdout: []const u8) CreatedCoords {
    const trimmed = std.mem.trim(u8, stdout, " \t\r\n");
    var it = std.mem.splitScalar(u8, trimmed, '\t');
    _ = it.next(); // session_name
    const tab_id = it.next() orelse "0";
    const pane_id = it.next() orelse "0";
    return .{
        .tab_id = if (tab_id.len > 0) tab_id else "0",
        .pane_id = if (pane_id.len > 0) pane_id else "0",
    };
}

const SessionWaitCtx = struct {
    scratch: Allocator,
    backend: catalog.BackendKind,
    binary: []const u8,
    session_id: []const u8,
    tab_id: ?[]const u8,
    pane_id: []const u8,

    pub fn nowMs(self: *SessionWaitCtx) i64 {
        const raw = switch (abi.session.eval(self.scratch, "session::now_unix_ms()", null)) {
            .ok => |j| j,
            .err => return 0,
        };
        return std.json.parseFromSliceLeaky(i64, self.scratch, raw, .{}) catch 0;
    }

    pub fn sleepMs(self: *SessionWaitCtx, ms: u32) ?wait_mod.WaitRunError {
        if (ms == 0) return null;
        const args_json = std.json.stringifyAlloc(self.scratch, .{ .ms = ms }, .{}) catch {
            return .{ .failed = "Out of memory encoding sleep arguments." };
        };
        const raw = switch (abi.session.eval(self.scratch, sleep_script, args_json)) {
            .ok => |j| j,
            .err => |e| return if (e.code == .cancelled)
                .{ .cancelled = e.message }
            else
                .{ .failed = e.message },
        };
        const parsed = std.json.parseFromSliceLeaky(Value, self.scratch, raw, .{}) catch return null;
        if (parsed == .object) {
            if (optBool(parsed.object, "cancelled") orelse false) {
                return .{ .cancelled = "Wait cancelled by session." };
            }
        }
        return null;
    }

    pub fn captureSnapshot(self: *SessionWaitCtx, scratch: Allocator) union(enum) { ok: []const u8, err: wait_mod.WaitRunError } {
        const spec = drivers.buildSnapshot(
            scratch,
            self.backend,
            self.binary,
            self.session_id,
            self.tab_id,
            self.pane_id,
            null,
            false,
            false,
        ) catch return .{ .err = .{ .failed = "Invalid snapshot target." } };

        const short = switch (runShortProcess(scratch, spec, 5000, self.backend, self.session_id, "snapshot")) {
            .ok => |s| s,
            .err => |f| return .{ .err = if (f.kind == .cancelled) .{ .cancelled = f.message } else .{ .failed = f.message } },
        };
        const trimmed = drivers.trimTrailingLines(scratch, short.stdout, null) catch short.stdout;
        return .{ .ok = trimmed };
    }
};

fn mapWaitError(err: wait_mod.WaitRunError) types.ToolFailure {
    return switch (err) {
        .cancelled => |msg| .{ .kind = .cancelled, .code = "cancelled", .message = msg, .retryable = false },
        .failed => |msg| fail("wait_failed", msg),
    };
}

fn invoke(output: invocation.Invocation, scratch: Allocator, name: []const u8, arguments: []const u8) void {
    const state = switch (loadPersistedState(scratch)) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };

    const backend = backendFromString(state.env.backend) orelse {
        return output.returnFailure(fail("state_corrupt", "Unknown comux_env.backend in SessionState."));
    };

    if (backend == .degraded_shell) {
        if (!std.mem.eql(u8, name, state.env.tool)) {
            const msg = std.fmt.allocPrint(
                scratch,
                "Tool {s} is disabled for this degraded CoMux Session; active fallback shell is {s}.",
                .{ name, state.env.tool },
            ) catch "Tool is disabled for this CoMux Session.";
            return output.returnFailure(fail("tool_excluded", msg));
        }
        return handleDegradedShell(output, scratch, state.env, arguments);
    }

    if (!catalog.isMuxTool(name)) {
        const msg = std.fmt.allocPrint(
            scratch,
            "Tool {s} is disabled for this CoMux Session; active multiplexer backend is {s} (use mux_* tools).",
            .{ name, state.env.backend },
        ) catch "Tool is disabled for this CoMux Session.";
        return output.returnFailure(fail("tool_excluded", msg));
    }

    const obj = switch (parseJsonObject(scratch, arguments)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };

    if (std.mem.eql(u8, name, "mux_create_session")) {
        return handleCreateSession(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_close_session")) {
        return handleCloseSession(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_list_panes")) {
        return handleListPanes(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_snapshot")) {
        return handleSnapshot(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_run_command")) {
        return handleRunCommand(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_send_input")) {
        return handleSendInput(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_wait_for")) {
        return handleWaitFor(output, scratch, backend, state, obj);
    }
    if (std.mem.eql(u8, name, "mux_manage_layout")) {
        return handleManageLayout(output, scratch, backend, state, obj);
    }

    return output.returnFailure(fail("unknown_tool", "Unknown CoMux tool."));
}

fn handleDegradedShell(output: invocation.Invocation, scratch: Allocator, env: init_probe.ComuxEnv, arguments: []const u8) void {
    const obj = switch (parseJsonObject(scratch, arguments)) {
        .ok => |o| o,
        .err => |f| return output.returnFailure(f),
    };
    const command = optString(obj, "command") orelse {
        return output.returnFailure(fail("invalid_request", "command is required."));
    };
    const cwd = optString(obj, "cwd");
    const yield_ms = @min(optU64(obj, "yield_ms") orelse 1000, 60_000);
    const spec = drivers.buildDegradedShellCommand(scratch, env.binary, command, cwd) catch {
        return output.returnFailure(fail("invalid_request", "Invalid degraded shell command."));
    };
    const outcome = switch (abi.process_runner.run(scratch, spec, .{
        .yield_ms = yield_ms,
        .final_bytes = 32768,
        .prefix_limit = 32769,
        .allow_short_release = true,
    })) {
        .ok => |o| o,
        .err => |pe| return output.returnFailure(fail(@tagName(pe.host.category), pe.host.message)),
    };
    switch (outcome) {
        .job => |job| {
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
        .final => |short| {
            const body = std.json.stringifyAlloc(scratch, .{
                .degraded = true,
                .degraded_warning = env.notice,
                .exit_code = short.exit_code,
                .stdout = short.stdout,
                .stderr = short.stderr,
            }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
            output.returnInvokeFinal(body);
        },
    }
}

fn handleCreateSession(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const recreate_if_missing = optBool(obj, "recreate_if_missing") orelse false;
    if (state.session_id) |existing| {
        if (checkSessionAlive(scratch, backend, state.env.binary, existing)) {
            const attach = drivers.attachCommand(scratch, backend, state.env.binary, existing) catch "";
            const msg = std.fmt.allocPrint(
                scratch,
                "CoMux session '{s}' is already active (attach: {s}). Reuse it instead of creating another session.",
                .{ existing, attach },
            ) catch "CoMux session is already active.";
            return output.returnFailure(fail("session_already_active", msg));
        }
        if (!recreate_if_missing) {
            const msg = std.fmt.allocPrint(
                scratch,
                "Previously bound CoMux session '{s}' is no longer running on this Host. Pass recreate_if_missing=true to start a new session.",
                .{existing},
            ) catch "Previously bound CoMux session is missing.";
            return output.returnFailure(fail("session_missing", msg));
        }
    }

    const new_sid = if (optString(obj, "session_name")) |sn| blk: {
        if (!guard.validateSessionSlug(sn)) {
            return output.returnFailure(fail("invalid_request", "session_name must be 1..=48 ASCII [A-Za-z0-9_-] starting with alphanumeric."));
        }
        break :blk sn;
    } else blk: {
        const hex = switch (generateRandomHex(scratch)) {
            .ok => |h| h,
            .err => |f| return output.returnFailure(f),
        };
        break :blk std.fmt.allocPrint(scratch, "comux-{s}", .{hex}) catch {
            return output.returnFailure(fail("out_of_memory", "Out of memory generating session_id."));
        };
    };

    if (backend == .zellij) {
        if (drivers.buildZellijDeleteSpec(scratch, state.env.binary, new_sid)) |del_spec| {
            _ = abi.process_runner.run(scratch, del_spec, .{
                .yield_ms = 1500,
                .final_bytes = 4096,
                .prefix_limit = 4097,
                .allow_short_release = true,
            });
        } else |_| {}
    }

    const spec = drivers.buildCreateSession(
        scratch,
        backend,
        state.env.binary,
        new_sid,
        optString(obj, "cwd"),
        optString(obj, "layout"),
        optString(obj, "command"),
    ) catch |err| {
        return output.returnFailure(fail("invalid_request", @errorName(err)));
    };

    const short = switch (runShortProcess(scratch, spec, 5000, backend, new_sid, "create_session")) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(fail("create_failed", f.message)),
    };

    const coords: CreatedCoords = if (backend == .zellij)
        switch (verifyZellijSessionReady(scratch, state.env.binary, new_sid)) {
            .ok => |c| c,
            .err => |reason| {
                const msg = std.fmt.allocPrint(
                    scratch,
                    "Zellij session '{s}' did not stay alive after create: {s}",
                    .{ new_sid, reason },
                ) catch "Zellij session did not stay alive after create.";
                return output.returnFailure(fail("create_failed", msg));
            },
        }
    else
        parseTmuxCreatedCoords(short.stdout);

    if (saveBoundSessionId(scratch, new_sid)) |f| return output.returnFailure(f);
    const attach = drivers.attachCommand(scratch, backend, state.env.binary, new_sid) catch "";
    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "created",
        .backend = state.env.backend,
        .os_family = state.env.os_family,
        .host_shell = state.env.host_shell,
        .session_id = new_sid,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .attach_command = attach,
    }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleCloseSession(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const sid = switch (guard.checkSessionOnly(optString(obj, "session_id"), state.session_id)) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };
    const spec = drivers.buildCloseSession(scratch, backend, state.env.binary, sid) catch |err| {
        return output.returnFailure(fail("invalid_request", @errorName(err)));
    };
    _ = switch (runShortProcess(scratch, spec, 5000, backend, sid, "close_session")) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };
    if (saveBoundSessionId(scratch, "")) |f| return output.returnFailure(f);
    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "closed",
        .backend = state.env.backend,
        .session_id = sid,
    }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleListPanes(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const sid = switch (guard.checkSessionOnly(optString(obj, "session_id"), state.session_id)) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };
    const spec = drivers.buildListPanes(scratch, backend, state.env.binary, sid) catch |err| {
        return output.returnFailure(fail("invalid_request", @errorName(err)));
    };
    const short = switch (runShortProcess(scratch, spec, 5000, backend, sid, "list_panes")) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };
    const panes = (if (backend == .zellij)
        drivers.parseZellijPanes(scratch, short.stdout)
    else
        drivers.parseTmuxPanes(scratch, short.stdout)) catch {
        return output.returnFailure(fail("out_of_memory", "Out of memory parsing pane topology."));
    };
    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .session_id = sid,
        .panes = panes,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleSnapshot(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const coords = switch (guard.checkPaneBound(
        optString(obj, "session_id"),
        optString(obj, "tab_id"),
        optString(obj, "pane_id"),
        state.session_id,
    )) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const lines = optU32(obj, "lines");
    const full = optBool(obj, "full") orelse false;
    const include_ansi = optBool(obj, "include_ansi") orelse false;
    const spec = drivers.buildSnapshot(
        scratch,
        backend,
        state.env.binary,
        coords.session_id,
        coords.tab_id,
        coords.pane_id,
        lines,
        full,
        include_ansi,
    ) catch |err| {
        return output.returnFailure(fail("invalid_request", @errorName(err)));
    };
    const short = switch (runShortProcess(scratch, spec, 5000, backend, coords.session_id, "snapshot")) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };
    const text = drivers.trimTrailingLines(scratch, short.stdout, lines) catch short.stdout;
    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .text = text,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleRunCommand(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const coords = switch (guard.checkPaneBound(
        optString(obj, "session_id"),
        optString(obj, "tab_id"),
        optString(obj, "pane_id"),
        state.session_id,
    )) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const command = optString(obj, "command") orelse {
        return output.returnFailure(fail("invalid_request", "command is required."));
    };
    if (command.len == 0 or command.len > 65536) {
        return output.returnFailure(fail("invalid_request", "command must be 1..=65536 bytes."));
    }

    const wait_cfg = switch (parseWaitConfig(obj, false, false)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const matcher = switch (wait_mod.validateConfig(wait_cfg, true)) {
        .ok => |m| m,
        .err => |msg| return output.returnFailure(fail("invalid_request", msg)),
    };

    var wait_ctx = SessionWaitCtx{
        .scratch = scratch,
        .backend = backend,
        .binary = state.env.binary,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
    };

    const baseline: ?[]const u8 = if (wait_mod.needsBaseline(wait_cfg.mode)) switch (wait_ctx.captureSnapshot(scratch)) {
        .ok => |t| t,
        .err => |e| return output.returnFailure(mapWaitError(e)),
    } else null;

    const capture_exit = optBool(obj, "capture_exit_code") orelse false;
    var nonce: ?[]const u8 = null;
    const effective_cmd = if (capture_exit) blk: {
        const hex = switch (generateRandomHex(scratch)) {
            .ok => |h| h,
            .err => |f| return output.returnFailure(f),
        };
        nonce = hex;
        const syntax = wait_mod.resolveShellSyntax(optString(obj, "shell_syntax"), state.env.os_family, state.env.host_shell);
        break :blk wait_mod.wrapExitCodeCommand(scratch, command, hex, syntax) catch {
            return output.returnFailure(fail("out_of_memory", "Out of memory wrapping command."));
        };
    } else std.mem.trimRight(u8, command, "\r\n");

    if (effective_cmd.len > 0) {
        const text_spec = drivers.buildWriteText(
            scratch,
            backend,
            state.env.binary,
            coords.session_id,
            coords.tab_id,
            coords.pane_id,
            effective_cmd,
        ) catch |err| return output.returnFailure(fail("invalid_request", @errorName(err)));
        _ = switch (runShortProcess(scratch, text_spec, 5000, backend, coords.session_id, "run_command.write")) {
            .ok => |s| s,
            .err => |f| return output.returnFailure(f),
        };
    }

    const enter_spec = drivers.buildWriteBytes(
        scratch,
        backend,
        state.env.binary,
        coords.session_id,
        coords.tab_id,
        coords.pane_id,
        "\r",
    ) catch |err| return output.returnFailure(fail("invalid_request", @errorName(err)));
    _ = switch (runShortProcess(scratch, enter_spec, 5000, backend, coords.session_id, "run_command.enter")) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };

    const wait_out = switch (wait_mod.runPollingWait(SessionWaitCtx, &wait_ctx, scratch, wait_cfg, &matcher, baseline)) {
        .ok => |o| o,
        .err => |e| return output.returnFailure(mapWaitError(e)),
    };

    var final_text = wait_out.text;
    var exit_code: ?i32 = null;
    if (nonce) |n| {
        if (wait_mod.extractExitCode(scratch, final_text, n)) |ext| {
            final_text = ext.text;
            exit_code = ext.exit_code;
        } else |_| {}
    }

    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .wait_status = wait_out.status.asStr(),
        .elapsed_ms = wait_out.elapsed_ms,
        .exit_code = exit_code,
        .matched_line = wait_out.matched_line,
        .text = final_text,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleSendInput(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const coords = switch (guard.checkPaneBound(
        optString(obj, "session_id"),
        optString(obj, "tab_id"),
        optString(obj, "pane_id"),
        state.session_id,
    )) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };

    const text = optString(obj, "text");
    var key_bytes: ?[]const u8 = null;
    if (obj.get("keys")) |kv| {
        if (kv != .array) return output.returnFailure(fail("invalid_request", "keys must be an array of key name strings."));
        if (kv.array.items.len > 0) {
            const key_strs = scratch.alloc([]const u8, kv.array.items.len) catch {
                return output.returnFailure(fail("out_of_memory", "Out of memory."));
            };
            for (kv.array.items, key_strs) |item, *slot| {
                if (item != .string) return output.returnFailure(fail("invalid_request", "keys entries must be strings."));
                slot.* = item.string;
            }
            key_bytes = keys_mod.encodeKeys(scratch, key_strs) catch |err| {
                const msg = switch (err) {
                    error.TooManyKeys => "keys exceeds 256 items.",
                    error.EmptyKey => "keys cannot contain an empty key name.",
                    error.UnsupportedKey => "keys contains an unsupported key name.",
                    error.OutOfMemory => "Out of memory encoding keys.",
                };
                return output.returnFailure(fail("invalid_request", msg));
            };
        }
    }

    if ((text == null or text.?.len == 0) and key_bytes == null) {
        return output.returnFailure(fail("invalid_request", "Either text or keys is required."));
    }

    const wait_cfg = switch (parseWaitConfig(obj, false, false)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const matcher = switch (wait_mod.validateConfig(wait_cfg, true)) {
        .ok => |m| m,
        .err => |msg| return output.returnFailure(fail("invalid_request", msg)),
    };

    var wait_ctx = SessionWaitCtx{
        .scratch = scratch,
        .backend = backend,
        .binary = state.env.binary,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
    };

    const baseline: ?[]const u8 = if (wait_mod.needsBaseline(wait_cfg.mode)) switch (wait_ctx.captureSnapshot(scratch)) {
        .ok => |t| t,
        .err => |e| return output.returnFailure(mapWaitError(e)),
    } else null;

    if (text) |t| {
        if (t.len > 0) {
            const text_spec = drivers.buildWriteText(
                scratch,
                backend,
                state.env.binary,
                coords.session_id,
                coords.tab_id,
                coords.pane_id,
                t,
            ) catch |err| return output.returnFailure(fail("invalid_request", @errorName(err)));
            _ = switch (runShortProcess(scratch, text_spec, 5000, backend, coords.session_id, "send_input.text")) {
                .ok => |s| s,
                .err => |f| return output.returnFailure(f),
            };
        }
    }

    if (key_bytes) |kb| {
        const bytes_spec = drivers.buildWriteBytes(
            scratch,
            backend,
            state.env.binary,
            coords.session_id,
            coords.tab_id,
            coords.pane_id,
            kb,
        ) catch |err| return output.returnFailure(fail("invalid_request", @errorName(err)));
        _ = switch (runShortProcess(scratch, bytes_spec, 5000, backend, coords.session_id, "send_input.keys")) {
            .ok => |s| s,
            .err => |f| return output.returnFailure(f),
        };
    }

    const wait_out = switch (wait_mod.runPollingWait(SessionWaitCtx, &wait_ctx, scratch, wait_cfg, &matcher, baseline)) {
        .ok => |o| o,
        .err => |e| return output.returnFailure(mapWaitError(e)),
    };

    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .wait_status = wait_out.status.asStr(),
        .elapsed_ms = wait_out.elapsed_ms,
        .matched_line = wait_out.matched_line,
        .text = wait_out.text,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleWaitFor(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const coords = switch (guard.checkPaneBound(
        optString(obj, "session_id"),
        optString(obj, "tab_id"),
        optString(obj, "pane_id"),
        state.session_id,
    )) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };

    const wait_cfg = switch (parseWaitConfig(obj, true, true)) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };
    const matcher = switch (wait_mod.validateConfig(wait_cfg, false)) {
        .ok => |m| m,
        .err => |msg| return output.returnFailure(fail("invalid_request", msg)),
    };

    var wait_ctx = SessionWaitCtx{
        .scratch = scratch,
        .backend = backend,
        .binary = state.env.binary,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
    };

    const wait_out = switch (wait_mod.runPollingWait(SessionWaitCtx, &wait_ctx, scratch, wait_cfg, &matcher, null)) {
        .ok => |o| o,
        .err => |e| return output.returnFailure(mapWaitError(e)),
    };

    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .session_id = coords.session_id,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .wait_status = wait_out.status.asStr(),
        .elapsed_ms = wait_out.elapsed_ms,
        .matched_line = wait_out.matched_line,
        .text = wait_out.text,
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}

fn handleManageLayout(
    output: invocation.Invocation,
    scratch: Allocator,
    backend: catalog.BackendKind,
    state: PersistedState,
    obj: std.json.ObjectMap,
) void {
    const op = optString(obj, "op") orelse {
        return output.returnFailure(fail("invalid_request", "op is required for mux_manage_layout."));
    };
    const direction = optString(obj, "direction");
    const coords = switch (guard.checkLayoutBoundary(
        op,
        optString(obj, "session_id"),
        optString(obj, "tab_id"),
        optString(obj, "pane_id"),
        direction,
        state.session_id,
    )) {
        .ok => |c| c,
        .err => |f| return output.returnFailure(f),
    };

    const layout_args = drivers.LayoutArgs{
        .op = op,
        .tab_id = coords.tab_id,
        .pane_id = coords.pane_id,
        .name = optString(obj, "name"),
        .direction = direction,
        .cwd = optString(obj, "cwd"),
        .command = optString(obj, "command"),
        .layout = optString(obj, "layout"),
        .floating = optBool(obj, "floating") orelse false,
        .no_focus = optBool(obj, "no_focus") orelse true,
        .width = optU32(obj, "width"),
        .height = optU32(obj, "height"),
    };

    const spec = drivers.buildLayoutCommand(scratch, backend, state.env.binary, coords.session_id, layout_args) catch |err| {
        if (err == drivers.BuildError.UnsupportedByBackend) {
            const msg = std.fmt.allocPrint(
                scratch,
                "Layout op '{s}' with the requested options is not supported by backend '{s}'.",
                .{ op, state.env.backend },
            ) catch "Layout operation is not supported by active backend.";
            return output.returnFailure(fail("unsupported_by_backend", msg));
        }
        return output.returnFailure(fail("invalid_request", @errorName(err)));
    };

    const short = switch (runShortProcess(scratch, spec, 5000, backend, coords.session_id, op)) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };

    var out_tab_id = coords.tab_id;
    var out_pane_id = coords.pane_id;
    if (std.mem.eql(u8, op, "new_pane")) {
        if (backend == .zellij) {
            if (drivers.parseZellijCreatedPaneId(short.stdout)) |created_pid| {
                out_pane_id = created_pid;
                if (layout_args.name) |label| {
                    if (drivers.buildLayoutCommand(scratch, .zellij, state.env.binary, coords.session_id, .{
                        .op = "rename_pane",
                        .pane_id = created_pid,
                        .name = label,
                    })) |ren_spec| {
                        _ = abi.process_runner.run(scratch, ren_spec, .{
                            .yield_ms = 2000,
                            .final_bytes = 4096,
                            .prefix_limit = 4097,
                            .allow_short_release = true,
                        });
                    } else |_| {}
                }
            }
        } else {
            const trimmed = std.mem.trim(u8, short.stdout, " \t\r\n");
            var it = std.mem.splitScalar(u8, trimmed, '\t');
            if (it.next()) |tid| {
                if (tid.len > 0) out_tab_id = tid;
            }
            if (it.next()) |pid| {
                if (pid.len > 0) out_pane_id = pid;
            }
            if (layout_args.name) |label| {
                if (out_pane_id) |pid| {
                    if (drivers.buildLayoutCommand(scratch, backend, state.env.binary, coords.session_id, .{
                        .op = "rename_pane",
                        .tab_id = out_tab_id,
                        .pane_id = pid,
                        .name = label,
                    })) |ren_spec| {
                        _ = abi.process_runner.run(scratch, ren_spec, .{
                            .yield_ms = 2000,
                            .final_bytes = 4096,
                            .prefix_limit = 4097,
                            .allow_short_release = true,
                        });
                    } else |_| {}
                }
            }
        }
    } else if (std.mem.eql(u8, op, "new_tab") and backend != .zellij) {
        const trimmed = std.mem.trim(u8, short.stdout, " \t\r\n");
        var it = std.mem.splitScalar(u8, trimmed, '\t');
        if (it.next()) |tid| {
            if (tid.len > 0) out_tab_id = tid;
        }
        if (it.next()) |pid| {
            if (pid.len > 0) out_pane_id = pid;
        }
    }

    const payload = std.json.stringifyAlloc(scratch, .{
        .status = "ok",
        .backend = state.env.backend,
        .op = op,
        .session_id = coords.session_id,
        .tab_id = out_tab_id,
        .pane_id = out_pane_id,
        .stdout = std.mem.trim(u8, short.stdout, " \t\r\n"),
    }, .{ .emit_null_optional_fields = false }) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
    output.returnInvokeFinal(payload);
}
