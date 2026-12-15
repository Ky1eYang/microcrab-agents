//! Orchestrator Guest entry (`microcrab:orchestrator@0.1.0`, `agent@0.11.0` Stackful Async + composed `mcp@0.1.0`).
const std = @import("std");
const abi = @import("orchestrator_abi");
const catalog = @import("catalog.zig");
const rhai = @import("rhai_emit.zig");
const team_tools = @import("team_tools.zig");
const mcp_tools = @import("mcp_tools.zig");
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
}

fn validateUtf8(bytes: []const u8) void {
    if (!std.unicode.utf8ValidateSlice(bytes)) @trap();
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

    const args_json = std.json.stringifyAlloc(scratch, .{
        .env = .{
            .os_family = @tagName(host.os_family),
            .os = host.os,
            .arch = host.arch,
            .net_linked = host.linked("net"),
            .process_linked = host.linked("process"),
        },
    }, .{}) catch |err| {
        async_abi.wasm.returnOnSessionCreatedFailed("init_encode_failed", @errorName(err));
        return;
    };

    switch (abi.session.eval(scratch, rhai.init_script, args_json)) {
        .ok => async_abi.wasm.returnOnSessionCreatedReady(),
        .err => |failure| {
            const msg = std.fmt.allocPrint(scratch, "could not initialize orchestrator state: {s}", .{failure.message}) catch failure.message;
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

    const resolved = catalog.resolve(scratch, host, agent_name, mode_name) catch |err| {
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
    if (std.mem.eql(u8, name, "subagent_deploy_topology")) {
        team_tools.handleDeployTopology(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "subagent_link")) {
        team_tools.handleLink(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "subagent_dispatch")) {
        team_tools.handleDispatch(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "subagent_status")) {
        team_tools.handleStatus(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "subagent_wait")) {
        team_tools.handleWait(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "subagent_close")) {
        team_tools.handleClose(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "mcp_connect")) {
        mcp_tools.handleConnect(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "mcp_list")) {
        mcp_tools.handleList(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "mcp_call")) {
        mcp_tools.handleCall(output, scratch, arguments);
    } else if (std.mem.eql(u8, name, "mcp_close")) {
        mcp_tools.handleClose(output, scratch, arguments);
    } else {
        output.returnFailure(team_tools.fail("unknown_tool", "Unknown tool invoked on Orchestrator."));
    }
}
