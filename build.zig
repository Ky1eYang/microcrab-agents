const std = @import("std");

pub fn build(b: *std.Build) void {
    const core = b.option([]const u8, "core", "Canonical microcrab-core checkout for WIT drift checks");
    const process_aux = b.option([]const u8, "process-aux", "Path to the built Core process auxiliary Component") orelse "";
    const fs_lister_aux = b.option([]const u8, "fs-lister-aux", "Path to the built Core fs-lister auxiliary Component") orelse "";
    const mcp_aux = b.option([]const u8, "mcp-aux", "Path to the built Core mcp auxiliary Component") orelse "";
    const coding = if (core) |path|
        b.dependency("coding", .{ .core = path, .@"process-aux" = process_aux, .@"fs-lister-aux" = fs_lister_aux })
    else
        b.dependency("coding", .{ .@"process-aux" = process_aux, .@"fs-lister-aux" = fs_lister_aux });

    for ([_][]const u8{
        "test",
        "test-wasm",
        "check-wit",
        "test-coding-abi",
        "test-coding-framed-abi",
        "check-component",
        "check-vendored-component",
    }) |name| {
        const child = coding.builder.top_level_steps.get(name).?;
        const step = b.step(name, child.description);
        step.dependOn(&child.step);
        if (std.mem.eql(u8, name, "test")) b.default_step = step;
    }

    const component = b.step("component", "Build the opt-in Coding Component without staging it");
    if (core != null and process_aux.len != 0 and fs_lister_aux.len != 0) {
        const output = coding.namedWriteFiles("component").getDirectory();
        const artifact = output.path(b, "coding.component.wasm");
        // Use the invoking prefix, not Zig 0.13's cache-only dependency prefix.
        component.dependOn(&b.addInstallFile(artifact, "coding.component.wasm").step);
    } else if (core != null) {
        component.dependOn(&coding.builder.top_level_steps.get("component").?.step);
    } else {
        component.dependOn(&coding.builder.top_level_steps.get("check-wit").?.step);
    }

    const browser_use_debug = b.option(bool, "browser-use-debug", "Build Browser Use with Debug observation checkpoints") orelse false;
    const browser_use_unoptimized = b.option(bool, "browser-use-unoptimized", "Use unoptimized Zig Debug for Browser Use") orelse false;
    const net_transport = b.option([]const u8, "net-transport", "Path to the built Core net-transport Component");
    const browser_use = if (core) |path|
        b.dependency("browser-use", .{ .core = path, .@"net-transport" = net_transport orelse "", .@"browser-use-debug" = browser_use_debug, .@"browser-use-unoptimized" = browser_use_unoptimized })
    else
        b.dependency("browser-use", .{ .@"net-transport" = net_transport orelse "", .@"browser-use-debug" = browser_use_debug, .@"browser-use-unoptimized" = browser_use_unoptimized });
    for ([_][]const u8{ "test", "test-wasm", "check-inner-component", "check-wit", "check-component", "check-vendored-component" }) |name| {
        const child = browser_use.builder.top_level_steps.get(name).?;
        b.step(b.fmt("{s}-browser-use", .{name}), child.description).dependOn(&child.step);
    }
    const browser_use_component = b.step("component-browser-use", "Build the opt-in Browser Use Component without staging it");
    const browser_use_component_alias = b.step("browser-use-component", "Build the opt-in Browser Use Component without staging it");
    browser_use_component_alias.dependOn(browser_use_component);
    if (core != null and net_transport != null) {
        const output = browser_use.namedWriteFiles("component").getDirectory();
        browser_use_component.dependOn(&b.addInstallFile(output.path(b, "browser-use.component.wasm"), "browser-use.component.wasm").step);
    } else {
        browser_use_component.dependOn(&browser_use.builder.top_level_steps.get("component").?.step);
    }

    const comux = if (core) |path|
        b.dependency("comux", .{ .core = path, .@"process-aux" = process_aux })
    else
        b.dependency("comux", .{ .@"process-aux" = process_aux });
    for ([_][]const u8{ "test", "check-inner-component", "check-wit", "check-component", "check-vendored-component" }) |name| {
        const child = comux.builder.top_level_steps.get(name).?;
        b.step(b.fmt("{s}-comux", .{name}), child.description).dependOn(&child.step);
    }
    const comux_component = b.step("component-comux", "Build the opt-in CoMux Component without staging it");
    const comux_component_alias = b.step("comux-component", "Build the opt-in CoMux Component without staging it");
    comux_component_alias.dependOn(comux_component);
    if (core != null and process_aux.len != 0) {
        const output = comux.namedWriteFiles("component").getDirectory();
        comux_component.dependOn(&b.addInstallFile(output.path(b, "comux.component.wasm"), "comux.component.wasm").step);
    } else {
        comux_component.dependOn(&comux.builder.top_level_steps.get("component").?.step);
    }

    const orchestrator = if (core) |path|
        b.dependency("orchestrator", .{ .core = path, .@"mcp-aux" = mcp_aux })
    else
        b.dependency("orchestrator", .{ .@"mcp-aux" = mcp_aux });
    for ([_][]const u8{ "test", "check-inner-component", "check-wit", "check-component", "check-vendored-component" }) |name| {
        const child = orchestrator.builder.top_level_steps.get(name).?;
        b.step(b.fmt("{s}-orchestrator", .{name}), child.description).dependOn(&child.step);
    }
    const orchestrator_component = b.step("component-orchestrator", "Build the opt-in Orchestrator Component without staging it");
    const orchestrator_component_alias = b.step("orchestrator-component", "Build the opt-in Orchestrator Component without staging it");
    orchestrator_component_alias.dependOn(orchestrator_component);
    if (core != null and mcp_aux.len != 0) {
        const output = orchestrator.namedWriteFiles("component").getDirectory();
        orchestrator_component.dependOn(&b.addInstallFile(output.path(b, "orchestrator.component.wasm"), "orchestrator.component.wasm").step);
    } else {
        orchestrator_component.dependOn(&orchestrator.builder.top_level_steps.get("component").?.step);
    }

    const probe_async = b.step("probe-async", "Build and validate the Gate 2 Zig callback-async probe component");
    if (core) |core_path| {
        const agent_abi_probe = b.createModule(.{ .root_source_file = b.path("shared/src/root.zig") });
        const probe_wasm = b.addExecutable(.{
            .name = "async-probe",
            .root_source_file = b.path("probes/async-probe/src/main.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = .ReleaseSmall,
        });
        probe_wasm.entry = .disabled;
        probe_wasm.export_memory = true;
        probe_wasm.root_module.addImport("agent_abi", agent_abi_probe);
        probe_wasm.root_module.export_symbol_names = &.{
            "cabi_realloc",
            "[async-lift]on-session-created",
            "[callback][async-lift]on-session-created",
            "[async-lift]resolve",
            "[callback][async-lift]resolve",
            "project-tools",
            "cabi_post_project-tools",
            "[async-lift]invoke",
            "[callback][async-lift]invoke",
        };

        const wit = b.addWriteFiles();
        _ = wit.addCopyFile(b.path("probes/async-probe/wit/world.wit"), "world.wit");
        _ = wit.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ core_path, "crates/agent/wit/host/host.wit" }) }, "deps/host/host.wit");
        _ = wit.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ core_path, "crates/agent/wit/session/session.wit" }) }, "deps/session/session.wit");
        _ = wit.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ core_path, "crates/agent/wit/agent/essential.wit" }) }, "deps/agent/essential.wit");

        const embed = b.addSystemCommand(&.{
            "wasm-tools", "component", "embed", "--world", "async-probe", "--encoding", "utf8",
        });
        embed.addDirectoryArg(wit.getDirectory());
        embed.addFileArg(probe_wasm.getEmittedBin());
        embed.addArg("-o");
        const embedded = embed.addOutputFileArg("async-probe.embedded.wasm");

        const compose = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
        compose.addFileArg(embedded);
        compose.addArg("-o");
        const raw_probe = compose.addOutputFileArg("async-probe.raw.wasm");
        const catalog = b.addSystemCommand(&.{"node"});
        catalog.addFileArg(b.path("probes/async-probe/catalog.mjs"));
        catalog.addFileArg(b.path("probes/async-probe/src/identity.json"));
        catalog.addFileArg(raw_probe);
        const artifact = catalog.addOutputFileArg("async-probe.component.wasm");

        const validate = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
        validate.addFileArg(artifact);

        const wit_extract = b.addSystemCommand(&.{ "wasm-tools", "component", "wit" });
        wit_extract.addFileArg(artifact);
        wit_extract.addArg("-o");
        _ = wit_extract.addOutputFileArg("async-probe.component.wit");

        const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
        targets.addDirectoryArg(wit.getDirectory());
        targets.addArgs(&.{ "--world", "async-probe" });
        targets.addFileArg(artifact);
        targets.step.dependOn(&validate.step);
        targets.step.dependOn(&wit_extract.step);

        const install = b.addInstallFile(artifact, "async-probe.component.wasm");
        install.step.dependOn(&targets.step);
        probe_async.dependOn(&install.step);
    } else {
        const missing = b.addSystemCommand(&.{ "cmd", "/c", "echo", "pass -Dcore=/path/to/microcrab-core to build async-probe", "&&", "exit", "1" });
        probe_async.dependOn(&missing.step);
    }
}
