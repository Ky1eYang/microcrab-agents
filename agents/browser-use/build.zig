const std = @import("std");

comptime {
    if (@import("builtin").zig_version.order(.{ .major = 0, .minor = 13, .patch = 0 }) != .eq)
        @compileError("MicroCrab Agents requires Zig 0.13.0");
}

pub fn build(b: *std.Build) void {
    const tests = b.step("test", "Run isolated Browser native tests");
    b.default_step = tests;
    for ([_][]const u8{
        "src/observation_test.zig",
        "src/webmcp_test.zig",
        "src/network_queue_test.zig",
        "src/catalog.zig",
    }) |path| {
        const unit = b.addTest(.{
            .root_source_file = b.path(path),
            .target = b.host,
            .optimize = .Debug,
        });
        tests.dependOn(&b.addRunArtifact(unit).step);
    }

    const core = b.option([]const u8, "core", "Canonical microcrab-core checkout for Browser WIT drift checks");
    const drift = b.step("check-wit", "Fail on Browser byte drift from canonical Core WIT");
    if (core) |path| {
        const compare = b.addSystemCommand(&.{"bash"});
        compare.addFileArg(b.path("tools/check-wit.sh"));
        compare.addArg(path);
        compare.has_side_effects = true;
        drift.dependOn(&compare.step);
    } else {
        drift.makeFn = requireCore;
    }

    const shared_dep = b.dependency("shared", .{});
    const agent_abi = shared_dep.module("agent_abi");
    const debug_guest = b.option(bool, "browser-use-debug", "Build Browser Use with Debug options") orelse false;
    const unoptimized = b.option(bool, "browser-use-unoptimized", "Use Zig Debug optimization for diagnostics") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "debug_observation", debug_guest);

    const guest = b.addExecutable(.{
        .name = "browser-use",
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = if (unoptimized) .Debug else .ReleaseSmall,
    });
    guest.entry = .disabled;
    guest.export_memory = true;
    guest.root_module.addImport("agent_abi", agent_abi);
    guest.root_module.addOptions("browser_options", options);
    guest.root_module.export_symbol_names = &.{
        "cabi_realloc",
        "[async-lift-stackful]on-session-created",
        "[async-lift-stackful]resolve",
        "project-tools",
        "cabi_post_project-tools",
        "[async-lift-stackful]invoke",
        "[async-lift-stackful]microcrab:agent/framed-invoke@0.13.2#invoke-framed",
    };

    const wire = b.addSystemCommand(&.{"node"});
    wire.addFileArg(b.path("tools/test-browser-abi.mjs"));
    wire.addFileArg(guest.getEmittedBin());
    b.step("test-wasm", "Run Browser wasm32 wire tests against synthetic imports").dependOn(&wire.step);

    // Copy individually so Zig 0.13 caches changes to WIT file contents.
    const wit = b.addWriteFiles();
    for ([_][]const u8{
        "world.wit",
        "deps/agent/essential.wit",
        "deps/agent/framed.wit",
        "deps/agent/mutation.wit",
        "deps/agent/lifecycle.wit",
        "deps/agent/round.wit",
        "deps/agent/collaboration.wit",
        "deps/auxiliary/net-transport.wit",
        "deps/host/host.wit",
        "deps/session/session.wit",
    }) |file| {
        _ = wit.addCopyFile(b.path(b.fmt("wit/{s}", .{file})), file);
    }

    const embed = b.addSystemCommand(&.{ "wasm-tools", "component", "embed", "--world", "browser-use", "--encoding", "utf8" });
    embed.addDirectoryArg(wit.getDirectory());
    embed.addFileArg(guest.getEmittedBin());
    embed.addArg("-o");
    const embedded = embed.addOutputFileArg("browser-use.embedded.wasm");

    const raw_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    raw_comp.addFileArg(embedded);
    raw_comp.addArg("-o");
    const raw_artifact = raw_comp.addOutputFileArg("browser-use.raw.component.wasm");

    const inner_targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    inner_targets.addDirectoryArg(wit.getDirectory());
    inner_targets.addArgs(&.{ "--world", "browser-use" });
    inner_targets.addFileArg(raw_artifact);
    const validate_inner = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    validate_inner.addFileArg(raw_artifact);
    inner_targets.step.dependOn(&validate_inner.step);
    b.step("check-inner-component", "Validate the Browser Use inner Component against the vendored WIT").dependOn(&inner_targets.step);

    const outer_embed = b.addSystemCommand(&.{
        "wasm-tools",
        "component",
        "embed",
        "--dummy-names",
        "legacy",
        "--async-stackful",
        "--world",
        "browser-use-outer",
        "--encoding",
        "utf8",
    });
    outer_embed.addDirectoryArg(wit.getDirectory());
    outer_embed.addArg("-o");
    const outer_dummy = outer_embed.addOutputFileArg("browser-use.outer.dummy.wasm");

    const outer_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    outer_comp.addFileArg(outer_dummy);
    outer_comp.addArg("-o");
    const outer_shell = outer_comp.addOutputFileArg("browser-use.outer.shell.wasm");

    const auxiliary = b.option([]const u8, "net-transport", "Path to the built Core net-transport Component") orelse "";
    const vendored = b.step("check-vendored-component", "Verify composed Browser against the vendored WIT only");
    const check = b.step("check-component", "Verify composed Browser against the selected canonical Core WIT");
    check.dependOn(drift);
    const component = b.step("component", "Build composed Browser Component without staging it in Runtime");
    component.dependOn(check);
    const transport_component: std.Build.LazyPath = if (auxiliary.len != 0) .{ .cwd_relative = auxiliary } else {
        vendored.makeFn = requireAuxiliary;
        check.makeFn = requireAuxiliary;
        return;
    };

    const run_compose = b.addSystemCommand(&.{
        "cargo",
        "run",
        "--release",
        "--offline",
        "--locked",
        "--quiet",
        "--",
    });
    run_compose.setCwd(shared_dep.builder.path("tools/compose"));
    run_compose.addArg("--catalog");
    run_compose.addFileArg(b.path("src/catalog.json"));
    run_compose.addFileArg(outer_shell);
    run_compose.addFileArg(transport_component);
    run_compose.addFileArg(raw_artifact);
    const artifact = run_compose.addOutputFileArg("browser-use.component.wasm");
    run_compose.has_side_effects = true;

    const verify = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    verify.addFileArg(artifact);

    const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    targets.addDirectoryArg(wit.getDirectory());
    targets.addArgs(&.{ "--world", "browser-use-outer" });
    targets.addFileArg(artifact);
    targets.step.dependOn(&verify.step);

    vendored.dependOn(&targets.step);
    if (core != null) check.dependOn(&targets.step);
    if (core != null) {
        const output = b.addNamedWriteFiles("component");
        output.step.dependOn(check);
        const result = output.addCopyFile(artifact, "browser-use.component.wasm");
        component.dependOn(&b.addInstallFile(result, "browser-use.component.wasm").step);
    }
}

fn requireAuxiliary(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dnet-transport=/absolute/path/to/net-transport.component.wasm", .{});
}

fn requireCore(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dcore=/absolute/path/to/microcrab-core to check Browser canonical WIT", .{});
}
