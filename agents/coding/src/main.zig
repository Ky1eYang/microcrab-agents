//! Coding Guest entry for `microcrab:coding@0.6.0` (`agent@0.13.3` Stackful Async + `fs@0.2.0` + composed `process@0.1.0`).
const std = @import("std");
const abi = @import("coding_abi");
const catalog = @import("catalog.zig");
const fs_tools = @import("fs_tools.zig");
const text = @import("text.zig");
const patch = @import("apply_patch.zig");
const shell = @import("shell.zig");
const git = @import("git.zig");
const rg = @import("rg.zig");
const travel = @import("travel.zig");
const goal = @import("goal.zig");
const types = abi.types;
const async_abi = abi.async_abi;
const invocation = abi.invocation;
const codec = abi.codec;
const memory = abi.wasm_abi;
const projection = abi.projection;
const Allocator = std.mem.Allocator;

comptime {
    _ = memory.cabi_realloc;
    @export(entryOnSessionCreated, .{ .name = "[async-lift-stackful]on-session-created" });
    @export(entryResolve, .{ .name = "[async-lift-stackful]resolve" });
    @export(entryProjectTools, .{ .name = "project-tools" });
    @export(postProjectTools, .{ .name = "cabi_post_project-tools" });
    @export(entryInvoke, .{ .name = "[async-lift-stackful]invoke" });
    @export(entryInvokeFramed, .{ .name = invocation.framed_export });
    @export(entryTravelMutation, .{ .name = "[async-lift-stackful]microcrab:agent/mutation@0.13.3#travel-mutation" });
    @export(entryLifecycleEvent, .{ .name = "[async-lift-stackful]microcrab:agent/lifecycle@0.13.3#on-event" });
    @export(entrySlashListCommands, .{ .name = "[async-lift-stackful]microcrab:agent/slash@0.13.3#list-commands" });
    @export(entrySlashExecute, .{ .name = "[async-lift-stackful]microcrab:agent/slash@0.13.3#execute-slash" });
}

const GlobIgnoredValue = union(enum) {
    paths: []const []const u8,
    unavailable: struct { status: []const u8, reason: []const u8 },

    pub fn jsonStringify(self: @This(), jws: anytype) !void {
        switch (self) {
            .paths => |list| try jws.write(list),
            .unavailable => |status| try jws.write(status),
        }
    }
};

const init_script = @embedFile("scripts/init.rhai");

fn validateUtf8(bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
}

const LiveFs = struct {
    pub const stat = abi.host.fs.stat;
    pub const list = abi.host.fs.list;
    pub const open = abi.host.fs.open;
    pub const read = abi.host.fs.read;
    pub const write = abi.host.fs.write;
    pub const fsync = abi.host.fs.fsync;
    pub const close = abi.host.fs.close;
    pub const mkdir = abi.host.fs.mkdir;
    pub const rename = abi.host.fs.rename;
    pub const remove = abi.host.fs.remove;
    pub const atomicWrite = abi.host.fs.atomicWrite;
    pub const listBatch = abi.fs_lister.listBatch;
};

const ProbeOutcome = enum { available, unavailable, unauthorized };

fn probeCommandStatus(scratch: Allocator, program: []const u8, args: []const []const u8) ProbeOutcome {
    const res = abi.process_runner.probe(scratch, .{
        .program = program,
        .args = args,
        .cwd = ".",
        .env = &.{},
        .pty = null,
        .capture = .pipes,
    }, 1500);
    return switch (res) {
        .exited => |code| if (code != null and code.? == 0) .available else .unavailable,
        .spawn_error => |err| if (err.category == .permission) .unauthorized else .unavailable,
        else => .unavailable,
    };
}

fn probeCommandSuccess(scratch: Allocator, program: []const u8, args: []const []const u8) bool {
    return probeCommandStatus(scratch, program, args) == .available;
}

fn entryOnSessionCreated(origin: u32) callconv(.C) void {
    _ = origin;
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    var agent_docs: []const []const u8 = &.{};
    const glob_ignored: GlobIgnoredValue = switch (fs_tools.discoverWorkspaceInit(scratch, LiveFs) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("glob_ignored_oom", @errorName(err));
        return;
    }) {
        .ok => |scan| blk: {
            agent_docs = scan.agent_docs;
            break :blk .{ .paths = scan.ignored };
        },
        .err => |failure| .{
            .unavailable = .{
                .status = if (failure.code == .limit) "incomplete" else "unavailable",
                // An operation message can contain host paths or other private details.
                .reason = @tagName(failure.code),
            },
        },
    };

    var git_available = false;
    var rg_available = false;
    switch (fetchHostInfo(scratch)) {
        .ok => |host| {
            if (host.offers("git")) {
                git_available = probeCommandSuccess(scratch, "git", &.{"--version"});
            }
            if (host.offers("rg")) {
                rg_available = probeCommandSuccess(scratch, "rg", &.{"--version"});
            }
        },
        .err => {},
    }

    const args_json = std.json.stringifyAlloc(scratch, .{
        .glob_ignored = glob_ignored,
        .agent_docs = agent_docs,
        .git_available = git_available,
        .rg_available = rg_available,
    }, .{}) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("glob_ignored_encode_failed", @errorName(err));
        return;
    };

    switch (abi.session.eval(scratch, init_script, args_json)) {
        .ok => async_abi.wasm.returnOnSessionCreatedReady(),
        .err => |failure| {
            const msg = std.fmt.allocPrint(scratch, "could not publish glob_ignored: {s}", .{failure.message}) catch failure.message;
            async_abi.wasm.returnOnSessionCreatedFailed(@tagName(failure.code), msg);
        },
    }
}

fn fetchHostInfo(scratch: Allocator) types.Result(catalog.HostInfo, []const u8) {
    const imported = switch (abi.host.hostInfo(scratch)) {
        .ok => |value| value,
        .err => |failure| return .{ .err = failure.message },
    };
    return .{ .ok = catalog.parseHost(scratch, imported) catch |err| return .{ .err = @errorName(err) } };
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

    var probe_availability: catalog.ProbeAvailability = .{};
    if (host.linked("resolve.probes")) {
        var unauthorized = false;
        if (host.offers("git")) {
            switch (probeCommandStatus(scratch, "git", &.{"--version"})) {
                .available => probe_availability.git = true,
                .unavailable => probe_availability.git = false,
                .unauthorized => unauthorized = true,
            }
        }
        if (!unauthorized and host.offers("rg")) {
            switch (probeCommandStatus(scratch, "rg", &.{"--version"})) {
                .available => probe_availability.rg = true,
                .unavailable => probe_availability.rg = false,
                .unauthorized => {},
            }
        }
    }

    const resolved = catalog.resolveWithProbe(scratch, host, agent_name, mode_name, probe_availability) catch |err| {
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
    const host = switch (fetchHostInfo(scratch)) {
        .ok => |value| value,
        .err => |message| {
            output.returnInvokeError(0, "failed", message, false);
            return;
        },
    };

    if (!host.offers(name)) {
        output.returnInvokeError(0, "invalid_request", "unknown or unavailable tool on this Host", false);
        return;
    }

    if (host.shellName()) |name_of_shell| {
        if (std.mem.eql(u8, name, name_of_shell)) {
            shell.runtime.run(output, scratch, host, arguments);
            return;
        }
    }
    if (std.mem.eql(u8, name, "git")) {
        git.runtime.run(output, scratch, arguments);
        return;
    }
    if (std.mem.eql(u8, name, "rg")) {
        rg.runtime.run(output, scratch, arguments);
        return;
    }

    const multi_patch = std.mem.eql(u8, name, "apply_patch");
    const facts: ?types.CallFacts = if (text.needsToolCallFacts(name))
        switch (abi.session.eval(scratch, "vars::call_facts()", null)) {
            .ok => |payload| std.json.parseFromSliceLeaky(types.CallFacts, scratch, payload, .{ .ignore_unknown_fields = true }) catch |err| {
                const msg = std.fmt.allocPrint(scratch, "invalid session call facts: {s}", .{@errorName(err)}) catch "invalid session call facts";
                output.returnInvokeError(0, "failed", msg, false);
                return;
            },
            .err => |failure| {
                const kind: u32 = if (failure.code == .cancelled) 2 else 0;
                output.returnInvokeError(kind, @tagName(failure.code), failure.message, false);
                return;
            },
        }
    else
        null;

    const result = if (multi_patch)
        patch.invoke(scratch, arguments)
    else
        text.invoke(scratch, name, arguments, .{ .fs = LiveFs, .path_separator = host.path_separator }, facts);

    switch (result) {
        .ok => |content| {
            const ev_failure = goal.recordTextToolEvidence(scratch, abi.session, name, arguments, content, null);
            output.returnInvokeFinalWithFailure(content, ev_failure);
        },
        .err => |failure| {
            const ev_failure = goal.recordTextToolEvidence(scratch, abi.session, name, arguments, null, failure.code);
            output.returnFailure(goal.mergeToolFailure(scratch, failure, ev_failure).?);
        },
    }
}

fn entryLifecycleEvent(
    tag: u32,
    p0: u64,
    p1: u64,
    p2: u32,
    p3: u32,
    p4: u32,
    p5: u32,
    p6: u32,
    p7: u32,
    p8: u32,
) callconv(.C) void {
    switch (tag) {
        0 => {
            codec.releaseInput(@intCast(p1), p2);
            if (p3 == 1) codec.releaseInput(p4, p5);
            if (p6 == 1) codec.releaseInput(p7, p8);
            async_abi.lifecycle_wasm_0133.returnAck();
        },
        4 => {
            var arena = std.heap.ArenaAllocator.init(memory.allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            switch (goal.handleTurnEnded(scratch, abi.session, p2)) {
                .ok => async_abi.lifecycle_wasm_0133.returnAck(),
                .err => |failure| async_abi.lifecycle_wasm_0133.returnFailure(failure.code, failure.message),
            }
        },
        5 => {
            if (p0 == 1) codec.releaseInput(@intCast(p1), p2);
            codec.releaseInput(p3, p4);
            async_abi.lifecycle_wasm_0133.returnAck();
        },
        6 => {
            var arena = std.heap.ArenaAllocator.init(memory.allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            switch (goal.evaluateBeforeTurnComplete(scratch, abi.session)) {
                .ok => async_abi.lifecycle_wasm_0133.returnAck(),
                .err => |failure| async_abi.lifecycle_wasm_0133.returnFailure(failure.code, failure.message),
            }
        },
        else => async_abi.lifecycle_wasm_0133.returnAck(),
    }
}

fn entrySlashListCommands() callconv(.C) void {
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    async_abi.slash_wasm_0133.returnListCommandsOk(arena.allocator(), &goal.catalog_specs);
}

fn entrySlashExecute(
    name_ptr: u32,
    name_len: u32,
    raw_ptr: u32,
    raw_len: u32,
    epoch_id: u64,
    turn_id: u64,
    session_busy: u32,
    has_user_input: u32,
    batch_index: u32,
    batch_len: u32,
) callconv(.C) void {
    defer codec.releaseInput(name_ptr, name_len);
    defer codec.releaseInput(raw_ptr, raw_len);

    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const name = codec.view(name_ptr, name_len);
    const raw_args = codec.view(raw_ptr, raw_len);
    validateUtf8(name);
    validateUtf8(raw_args);

    _ = has_user_input;
    _ = batch_len;
    switch (goal.executeSlashWithSession(
        scratch,
        abi.session,
        name,
        raw_args,
        epoch_id,
        turn_id,
        session_busy != 0,
        batch_index,
    )) {
        .direct_ephemeral => |msg| async_abi.slash_wasm_0133.returnDirectOutput(msg, .ephemeral),
        .continue_llm => |cont| async_abi.slash_wasm_0133.returnContinueWithLlm(cont.prompt, cont.preamble),
        .rejected => |reason| async_abi.slash_wasm_0133.returnRejected(reason),
        .err => |err| async_abi.slash_wasm_0133.returnExecuteErr(err),
    }
}

fn entryTravelMutation(req_ptr: u32) callconv(.C) void {
    var arena = std.heap.ArenaAllocator.init(memory.allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const req = codec.liftAndFree(types.TravelRequest, scratch, req_ptr);
    validateUtf8(req.invocation.call_id);
    validateUtf8(req.invocation.tool_name);
    validateUtf8(req.arguments_json);
    validateUtf8(req.result_json);
    validateUtf8(req.before_sha256);
    validateUtf8(req.after_sha256);
    for (req.evidence) |item| validateUtf8(item.sha256);

    switch (travel.travelMutation(scratch, req)) {
        .ok => async_abi.mutation_wasm_0133.returnTravelOk(),
        .err => |failure| async_abi.mutation_wasm_0133.returnTravelError(failure.code, failure.message),
    }
}
