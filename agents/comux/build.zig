const std = @import("std");

comptime {
    const version = @import("builtin").zig_version;
    if (version.order(.{ .major = 0, .minor = 13, .patch = 0 }) != .eq)
        @compileError("MicroCrab Agents requires Zig 0.13.0");
}

pub fn build(b: *std.Build) void {
    const shared = b.dependency("shared", .{});
    const agent_abi = shared.module("agent_abi");
    const comux_abi = b.createModule(.{
        .root_source_file = b.path("abi/root.zig"),
        .imports = &.{.{ .name = "agent_abi", .module = agent_abi }},
    });

    const tests = b.step("test", "Run native CoMux catalog, probe, guard, driver, and ABI tests");
    b.default_step = tests;
    tests.dependOn(shared.builder.default_step);
    const layout_tests = b.addTest(.{
        .root_source_file = b.path("abi/types.zig"),
        .target = b.host,
        .optimize = .Debug,
    });
    layout_tests.root_module.addImport("agent_abi", agent_abi);
    tests.dependOn(&b.addRunArtifact(layout_tests).step);

    for ([_][]const u8{ "catalog_test", "init_probe_test", "guard_test", "drivers_test", "regex_test", "keys_test", "wait_test" }) |name| {
        const unit = b.addTest(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = b.host,
            .optimize = .Debug,
        });
        unit.root_module.addImport("comux_abi", comux_abi);
        tests.dependOn(&b.addRunArtifact(unit).step);
    }

    const core = b.option([]const u8, "core", "Canonical microcrab-core checkout for WIT drift checks");
    const process_aux = b.option([]const u8, "process-aux", "Path to the built Core process auxiliary Component") orelse "";
    const drift = b.step("check-wit", "Fail on any byte drift from canonical Core WIT");
    if (core) |path| {
        const compare = b.addSystemCommand(&.{"bash"});
        compare.addFileArg(b.path("tools/check-wit.sh"));
        compare.addArg(path);
        compare.has_side_effects = true;
        drift.dependOn(&compare.step);
    } else {
        drift.makeFn = requireCore;
    }

    const guest = b.addExecutable(.{
        .name = "comux",
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
    });
    guest.entry = .disabled;
    guest.export_memory = true;
    guest.root_module.addImport("comux_abi", comux_abi);
    guest.root_module.export_symbol_names = &.{
        "cabi_realloc",
        "[async-lift-stackful]on-session-created",
        "[async-lift-stackful]resolve",
        "project-tools",
        "cabi_post_project-tools",
        "[async-lift-stackful]invoke",
        "[async-lift-stackful]microcrab:agent/framed-invoke@0.13.2#invoke-framed",
    };

    const wit = b.addWriteFiles();
    for ([_][]const u8{
        "world.wit",
        "deps/agent/essential.wit",
        "deps/agent/framed.wit",
        "deps/agent/mutation.wit",
        "deps/agent/lifecycle.wit",
        "deps/agent/round.wit",
        "deps/agent/collaboration.wit",
        "deps/auxiliary/process.wit",
        "deps/host/host.wit",
        "deps/session/session.wit",
    }) |file| {
        _ = wit.addCopyFile(b.path(b.fmt("wit/{s}", .{file})), file);
    }

    const embed = b.addSystemCommand(&.{ "wasm-tools", "component", "embed", "--world", "comux", "--encoding", "utf8" });
    embed.addDirectoryArg(wit.getDirectory());
    embed.addFileArg(guest.getEmittedBin());
    embed.addArg("-o");
    const embedded = embed.addOutputFileArg("comux.embedded.wasm");

    const raw_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    raw_comp.addFileArg(embedded);
    raw_comp.addArg("-o");
    const raw_artifact = raw_comp.addOutputFileArg("comux.raw.component.wasm");

    const validate_inner = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    validate_inner.addFileArg(raw_artifact);
    const inner_targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    inner_targets.addDirectoryArg(wit.getDirectory());
    inner_targets.addArgs(&.{ "--world", "comux" });
    inner_targets.addFileArg(raw_artifact);
    inner_targets.step.dependOn(&validate_inner.step);
    b.step("check-inner-component", "Validate the CoMux inner Component against vendored WIT").dependOn(&inner_targets.step);

    const outer_embed = b.addSystemCommand(&.{
        "wasm-tools", "component", "embed", "--dummy-names", "legacy", "--async-stackful", "--world", "comux-outer", "--encoding", "utf8",
    });
    outer_embed.addDirectoryArg(wit.getDirectory());
    outer_embed.addArg("-o");
    const outer_dummy = outer_embed.addOutputFileArg("comux.outer.dummy.wasm");

    const outer_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    outer_comp.addFileArg(outer_dummy);
    outer_comp.addArg("-o");
    const outer_shell = outer_comp.addOutputFileArg("comux.outer.shell.wasm");

    const vendored = b.step("check-vendored-component", "Verify composed CoMux against vendored WIT only");
    const check_component = b.step("check-component", "Verify composed CoMux against canonical Core WIT");
    check_component.dependOn(drift);
    const component = b.step("component", "Build composed CoMux Component without staging it");
    component.dependOn(check_component);

    if (process_aux.len == 0) {
        vendored.makeFn = requireAuxiliary;
        check_component.makeFn = requireAuxiliary;
        return;
    }

    const run_compose = b.addSystemCommand(&.{
        "cargo", "run", "--release", "--offline", "--locked", "--quiet", "--",
    });
    run_compose.setCwd(shared.builder.path("tools/compose"));
    run_compose.addArg("--catalog");
    run_compose.addFileArg(b.path("src/catalog.json"));
    run_compose.addFileArg(outer_shell);
    run_compose.addFileArg(.{ .cwd_relative = process_aux });
    run_compose.addFileArg(raw_artifact);
    const artifact = run_compose.addOutputFileArg("comux.component.wasm");
    run_compose.has_side_effects = true;

    const verify = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    verify.addFileArg(artifact);

    const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    targets.addDirectoryArg(wit.getDirectory());
    targets.addArgs(&.{ "--world", "comux-outer" });
    targets.addFileArg(artifact);
    targets.step.dependOn(&verify.step);

    vendored.dependOn(&targets.step);
    if (core != null) {
        check_component.dependOn(&targets.step);
        const output = b.addNamedWriteFiles("component");
        output.step.dependOn(check_component);
        const result = output.addCopyFile(artifact, "comux.component.wasm");
        component.dependOn(&b.addInstallFile(result, "comux.component.wasm").step);
    }
}

fn requireAuxiliary(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dprocess-aux=/abs/path/to/process.component.wasm", .{});
}

fn requireCore(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dcore=/abs/path/to/microcrab-core to check CoMux canonical WIT", .{});
}
