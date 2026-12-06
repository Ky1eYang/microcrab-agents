//! CoMux Guest entry (`microcrab:comux@0.1.0`, `agent@0.11.0` Stackful Async + composed `process@0.1.0`).
const std = @import("std");
const abi = @import("comux_abi");
const catalog = @import("catalog.zig");
const init_probe = @import("init_probe.zig");
const guard = @import("guard.zig");
const drivers = @import("drivers.zig");
const types = abi.types;
const async_abi = abi.async_abi;
const invocation = abi.invocation;
const codec = abi.codec;
const memory = abi.wasm_abi;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

comptime {
    _ = memory.cabi_realloc;
    @export(entryInit, .{ .name = "[async-lift-stackful]init" });
    @export(entryDescribe, .{ .name = "describe" });
    @export(postDescribe, .{ .name = "cabi_post_describe" });
    @export(entryInvoke, .{ .name = "[async-lift-stackful]invoke" });
    @export(entryInvokeFramed, .{ .name = invocation.framed_export });
}

const init_script = @embedFile("scripts/init.rhai");
const read_state_script = "#{ env: vars::get(\"comux_env\"), session_id: vars::get(\"comux_session_id\") }";
const set_session_script = "vars::set_scoped(\"comux_session_id\", args.session_id, \"visible\", \"persisted\", [\"client\"])";

fn validateUtf8(bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
}

fn probeCommandSuccess(scratch: Allocator, target: init_probe.ProbeTarget) bool {
    const res = abi.process_runner.probe(scratch, .{
        .program = target.binary,
        .args = target.args,
        .cwd = null,
        .env = &.{},
        .pty = null,
        .capture = .pipes,
    }, 3000);
    return switch (res) {
        .exited => |code| code != null and code.? == 0,
        else => false,
    };
}

fn fetchHostInfo(scratch: Allocator) types.Result(catalog.HostInfo, []const u8) {
    const imported = switch (abi.host.hostInfo(scratch)) {
        .ok => |value| value,
        .err => |failure| return .{ .err = failure.message },
    };
    return .{ .ok = catalog.parseHost(scratch, imported) catch |err| return .{ .err = @errorName(err) } };
}

fn entryInit() callconv(.C) void {
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const host = switch (fetchHostInfo(scratch)) {
        .ok => |h| h,
        .err => |msg| {
            async_abi.wasm.returnInitFailed("host_info_unavailable", msg);
            return;
        },
    };

    const targets = init_probe.probeOrder(scratch, host) catch |err| {
        async_abi.wasm.returnInitFailed("init_oom", @errorName(err));
        return;
    };
    if (targets.len == 0) {
        async_abi.wasm.returnInitFailed("process_capability_missing", "Host does not advertise process capability required by CoMux.");
        return;
    }

    const passed = scratch.alloc(bool, targets.len) catch |err| {
        async_abi.wasm.returnInitFailed("init_oom", @errorName(err));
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
        async_abi.wasm.returnInitFailed("init_oom", @errorName(err));
        return;
    }) orelse {
        async_abi.wasm.returnInitFailed(
            "no_shell_or_mux",
            "No terminal multiplexer (zellij, rmux, tmux) or fallback system shell was found on this Host.",
        );
        return;
    };

    const args_json = std.json.stringifyAlloc(scratch, selection, .{}) catch |err| {
        async_abi.wasm.returnInitFailed("init_encode_failed", @errorName(err));
        return;
    };

    switch (abi.session.eval(scratch, init_script, args_json)) {
        .ok => async_abi.wasm.returnInitReady(),
        .err => |failure| {
            const msg = std.fmt.allocPrint(scratch, "could not publish comux_env: {s}", .{failure.message}) catch failure.message;
            async_abi.wasm.returnInitFailed(@tagName(failure.code), msg);
        },
    }
}

fn entryDescribe() callconv(.C) u32 {
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const result: types.DescribeResult = switch (fetchHostInfo(scratch)) {
        .ok => |host| if (catalog.describe(scratch, host)) |json| .{ .ok = json } else |err| .{ .err = @errorName(err) },
        .err => |message| .{ .err = message },
    };
    const bytes = codec.alloc(types.DescribeResult);
    codec.lower(types.DescribeResult, result, bytes);
    return codec.pointer(bytes);
}

fn postDescribe(address: u32) callconv(.C) void {
    codec.release(types.DescribeResult, address);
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

fn generateSessionId(scratch: Allocator) types.Result([]const u8, types.ToolFailure) {
    const raw = switch (abi.session.eval(scratch, "session::random_bytes(4)", null)) {
        .ok => |json| json,
        .err => |failure| return .{ .err = fail(@tagName(failure.code), failure.message) },
    };
    const hex = std.json.parseFromSliceLeaky([]const u8, scratch, raw, .{}) catch {
        return .{ .err = fail("random_failed", "Invalid random_bytes response from Session.") };
    };
    const slug = std.fmt.allocPrint(scratch, "comux-{s}", .{hex}) catch {
        return .{ .err = fail("out_of_memory", "Out of memory generating session_id.") };
    };
    return .{ .ok = slug };
}

fn parseActionArgs(scratch: Allocator, raw_json: []const u8) types.Result(drivers.ActionArgs, types.ToolFailure) {
    const parsed = std.json.parseFromSliceLeaky(Value, scratch, raw_json, .{}) catch {
        return .{ .err = fail("invalid_request", "Tool arguments must be valid JSON.") };
    };
    if (parsed != .object) return .{ .err = fail("invalid_request", "Tool arguments must be a JSON object.") };
    const obj = parsed.object;
    const action = optString(obj, "action") orelse return .{ .err = fail("invalid_request", "action is required.") };

    var byte_slice: ?[]const u8 = null;
    if (obj.get("bytes")) |bval| {
        if (bval != .array) return .{ .err = fail("invalid_request", "bytes must be an array of integers 0..=255.") };
        const buf = scratch.alloc(u8, bval.array.items.len) catch return .{ .err = fail("out_of_memory", "Out of memory.") };
        for (bval.array.items, buf) |item, *slot| {
            if (item != .integer or item.integer < 0 or item.integer > 255) {
                return .{ .err = fail("invalid_request", "bytes elements must be integers 0..=255.") };
            }
            slot.* = @intCast(item.integer);
        }
        byte_slice = buf;
    }

    return .{ .ok = .{
        .action = action,
        .session_id = optString(obj, "session_id"),
        .tab_id = optString(obj, "tab_id"),
        .pane_id = optString(obj, "pane_id"),
        .session_name = optString(obj, "session_name"),
        .recreate_if_missing = optBool(obj, "recreate_if_missing") orelse false,
        .cwd = optString(obj, "cwd"),
        .window_name = optString(obj, "window_name"),
        .tab_name = optString(obj, "tab_name"),
        .layout = optString(obj, "layout"),
        .direction = optString(obj, "direction"),
        .floating = optBool(obj, "floating") orelse false,
        .split = optString(obj, "split"),
        .keys = optString(obj, "keys"),
        .literal = optBool(obj, "literal") orelse false,
        .enter = optBool(obj, "enter") orelse false,
        .chars = optString(obj, "chars"),
        .bytes = byte_slice,
        .full = optBool(obj, "full") orelse false,
        .lines = optU32(obj, "lines"),
        .width = optU32(obj, "width"),
        .height = optU32(obj, "height"),
        .match = optString(obj, "match"),
        .timeout_ms = optU32(obj, "timeout_ms"),
        .command = optString(obj, "command"),
    } };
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
            .final => |short| {
                const code = short.exit_code orelse return false;
                return code == 0;
            },
        },
    }
}

fn verifyZellijSessionReady(scratch: Allocator, binary: []const u8, session_id: []const u8) union(enum) { ok: CreatedCoords, err: []const u8 } {
    const list_spec = drivers.buildZellijCommand(scratch, binary, .{ .action = "list_panes" }, session_id) catch {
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
            .err => |pe| {
                last_err = pe.host.message;
            },
        }
    }
    return .{ .err = last_err };
}

const CreatedCoords = struct { tab_id: []const u8, pane_id: []const u8 };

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

fn invoke(output: invocation.Invocation, scratch: Allocator, name: []const u8, arguments: []const u8) void {
    const state = switch (loadPersistedState(scratch)) {
        .ok => |s| s,
        .err => |f| return output.returnFailure(f),
    };

    if (!std.mem.eql(u8, name, state.env.tool)) {
        const msg = std.fmt.allocPrint(
            scratch,
            "Tool {s} is disabled for this Session; active CoMux backend is {s}.",
            .{ name, state.env.tool },
        ) catch "Tool is disabled for this CoMux Session.";
        return output.returnFailure(fail("tool_excluded", msg));
    }

    const backend = backendFromString(state.env.backend) orelse {
        return output.returnFailure(fail("state_corrupt", "Unknown comux_env.backend in SessionState."));
    };

    if (backend == .degraded_shell) {
        const parsed = std.json.parseFromSliceLeaky(Value, scratch, arguments, .{}) catch {
            return output.returnFailure(fail("invalid_request", "Arguments must be valid JSON."));
        };
        if (parsed != .object) return output.returnFailure(fail("invalid_request", "Arguments must be a JSON object."));
        const command = optString(parsed.object, "command") orelse {
            return output.returnFailure(fail("invalid_request", "command is required."));
        };
        const cwd = optString(parsed.object, "cwd");
        const yield_ms = @min(optU64(parsed.object, "yield_ms") orelse 1000, 60_000);
        const spec = drivers.buildDegradedShellCommand(scratch, state.env.binary, command, cwd) catch {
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
                return;
            },
            .final => |short| {
                const body = std.json.stringifyAlloc(scratch, .{
                    .degraded = true,
                    .degraded_warning = state.env.notice,
                    .exit_code = short.exit_code,
                    .stdout = short.stdout,
                    .stderr = short.stderr,
                }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
                return output.returnInvokeFinal(body);
            },
        }
    }

    const args = switch (parseActionArgs(scratch, arguments)) {
        .ok => |a| a,
        .err => |f| return output.returnFailure(f),
    };

    const decision = guard.checkActionBoundary(args.action, args.session_id, args.tab_id, args.pane_id, state.session_id);
    switch (decision) {
        .err => |f| return output.returnFailure(f),
        .create => {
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
                if (!args.recreate_if_missing) {
                    const msg = std.fmt.allocPrint(
                        scratch,
                        "Previously bound CoMux session '{s}' is no longer running on this Host. Pass recreate_if_missing=true to start a new session.",
                        .{existing},
                    ) catch "Previously bound CoMux session is missing.";
                    return output.returnFailure(fail("session_missing", msg));
                }
            }

            const new_sid = if (args.session_name) |sn| blk: {
                if (!guard.validateSessionSlug(sn)) {
                    return output.returnFailure(fail("invalid_request", "session_name must be 1..=48 ASCII [A-Za-z0-9_-] starting with alphanumeric."));
                }
                break :blk sn;
            } else switch (generateSessionId(scratch)) {
                .ok => |id| id,
                .err => |f| return output.returnFailure(f),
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

            const spec = switch (backend) {
                .zellij => drivers.buildZellijCommand(scratch, state.env.binary, args, new_sid),
                .rmux => drivers.buildTmuxRmuxCommand(scratch, state.env.binary, true, args, new_sid),
                .tmux => drivers.buildTmuxRmuxCommand(scratch, state.env.binary, false, args, new_sid),
                .degraded_shell => unreachable,
            } catch |err| {
                return output.returnFailure(fail("invalid_request", @errorName(err)));
            };

            const outcome = switch (abi.process_runner.run(scratch, spec, .{
                .yield_ms = 5000,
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
                    return;
                },
                .final => |short| {
                    if (short.exit_code == null or short.exit_code.? != 0) {
                        const msg = std.fmt.allocPrint(
                            scratch,
                            "Failed creating {s} session: {s}",
                            .{ state.env.tool, if (short.stderr.len > 0) short.stderr else short.failed_message orelse "non-zero exit" },
                        ) catch "Failed creating multiplexer session.";
                        return output.returnFailure(fail("create_failed", msg));
                    }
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
                        .backend = state.env.tool,
                        .session_id = new_sid,
                        .tab_id = coords.tab_id,
                        .pane_id = coords.pane_id,
                        .attach_command = attach,
                        .stdout = short.stdout,
                    }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
                    return output.returnInvokeFinal(payload);
                },
            }
        },
        .ok => |coords| {
            const spec = switch (backend) {
                .zellij => drivers.buildZellijCommand(scratch, state.env.binary, args, coords.session_id),
                .rmux => drivers.buildTmuxRmuxCommand(scratch, state.env.binary, true, args, coords.session_id),
                .tmux => drivers.buildTmuxRmuxCommand(scratch, state.env.binary, false, args, coords.session_id),
                .degraded_shell => unreachable,
            } catch |err| {
                return output.returnFailure(fail("invalid_request", @errorName(err)));
            };

            const wait_ms: u64 = if (std.mem.eql(u8, args.action, "wait_pane"))
                @min(@as(u64, args.timeout_ms orelse 10_000) + 1000, 60_000)
            else
                5000;

            const outcome = switch (abi.process_runner.run(scratch, spec, .{
                .yield_ms = wait_ms,
                .final_bytes = 65536,
                .prefix_limit = 65537,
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
                    return;
                },
                .final => |short| {
                    if (short.exit_code == null or short.exit_code.? != 0) {
                        if (drivers.isSessionMissingOutput(backend, short.stderr)) {
                            const msg = std.fmt.allocPrint(
                                scratch,
                                "CoMux session '{s}' is no longer running on the Host ({s}). Call action='create' with recreate_if_missing=true to start a replacement.",
                                .{ coords.session_id, std.mem.trim(u8, short.stderr, " \t\r\n") },
                            ) catch "Bound CoMux session is missing.";
                            return output.returnFailure(fail("session_missing", msg));
                        }
                        const msg = std.fmt.allocPrint(
                            scratch,
                            "{s} {s} failed (exit={?}): {s}",
                            .{ state.env.tool, args.action, short.exit_code, if (short.stderr.len > 0) short.stderr else short.stdout },
                        ) catch "CoMux command failed.";
                        return output.returnFailure(fail("command_failed", msg));
                    }
                    if (std.mem.eql(u8, args.action, "kill_session") or std.mem.eql(u8, args.action, "delete_session")) {
                        if (saveBoundSessionId(scratch, "")) |f| return output.returnFailure(f);
                    }
                    const payload = std.json.stringifyAlloc(scratch, .{
                        .status = "ok",
                        .backend = state.env.tool,
                        .action = args.action,
                        .session_id = coords.session_id,
                        .tab_id = coords.tab_id,
                        .pane_id = coords.pane_id,
                        .exit_code = short.exit_code,
                        .stdout = short.stdout,
                        .stderr = short.stderr,
                    }, .{}) catch return output.returnFailure(fail("out_of_memory", "Out of memory."));
                    return output.returnInvokeFinal(payload);
                },
            }
        },
    }
}
