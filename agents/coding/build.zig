const std = @import("std");

comptime {
    const version = @import("builtin").zig_version;
    if (version.order(.{ .major = 0, .minor = 13, .patch = 0 }) != .eq)
        @compileError("MicroCrab Agents requires Zig 0.13.0");
}

pub fn build(b: *std.Build) void {
    const shared = b.dependency("shared", .{});
    const agent_abi = shared.module("agent_abi");
    const coding_abi = b.createModule(.{
        .root_source_file = b.path("abi/root.zig"),
        .imports = &.{.{ .name = "agent_abi", .module = agent_abi }},
    });

    const tests = b.step("test", "Run native Coding tool, catalog and ABI tests (default)");
    b.default_step = tests;
    tests.dependOn(shared.builder.default_step);
    const layout_tests = b.addTest(.{
        .root_source_file = b.path("abi/types.zig"),
        .target = b.host,
        .optimize = .Debug,
    });
    layout_tests.root_module.addImport("agent_abi", agent_abi);
    tests.dependOn(&b.addRunArtifact(layout_tests).step);
    for ([_][]const u8{ "catalog_test", "fs_tools_test", "text_test", "apply_patch_test", "shell_test", "git_test", "rg_test", "travel_test", "goal_test" }) |name| {
        const tool_test = b.addTest(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = b.host,
            .optimize = .Debug,
        });
        tool_test.root_module.addImport("coding_abi", coding_abi);
        tests.dependOn(&b.addRunArtifact(tool_test).step);
    }

    const smoke = b.step("test-wasm", "Test the freestanding ABI memory module (requires Node.js)");
    smoke.dependOn(&shared.builder.top_level_steps.get("test-wasm").?.step);

    const core = b.option([]const u8, "core", "Canonical microcrab-core checkout for WIT drift checks");
    const process_aux = b.option([]const u8, "process-aux", "Path to the built Core process auxiliary Component") orelse "";
    const fs_lister_aux = b.option([]const u8, "fs-lister-aux", "Path to the built Core fs-lister auxiliary Component") orelse "";
    const has_aux = process_aux.len != 0 and fs_lister_aux.len != 0;
    const check = b.step("check-wit", "Fail on any byte drift from the canonical Core WIT");
    if (core) |path| {
        const drift = b.addSystemCommand(&.{"bash"});
        drift.addFileArg(b.path("tools/check-wit.sh"));
        drift.addArg(path);
        drift.setCwd(.{ .cwd_relative = "." });
        // The authoritative inputs live outside this package and may change.
        drift.has_side_effects = true;
        check.dependOn(&drift.step);
    } else {
        check.makeFn = requireCore;
    }

    const vendored_wit = addWitTree(b);
    const guest = freestanding(b, "coding", b.path("src/main.zig"));
    addCodingAbiStackful(guest, coding_abi);
    const framed_wire = b.addSystemCommand(&.{"node"});
    framed_wire.addFileArg(b.path("tools/test-framed-abi.mjs"));
    framed_wire.addFileArg(guest.getEmittedBin());
    b.step("test-coding-framed-abi", "Test the maintained Coding invocation ABI").dependOn(&framed_wire.step);
    const vendored_check = b.step("check-vendored-component", "Verify the composed Coding Component against vendored WIT only");

    const inner = addCodingComponent(b, vendored_wit, "coding", guest);
    const wire_gate = b.step("test-coding-abi", "Check the production Coding wire behavior and inner Component world");
    wire_gate.dependOn(&framed_wire.step);
    wire_gate.dependOn(inner.verified);
    if (core != null) wire_gate.dependOn(check);

    const check_component = b.step("check-component", "Validate the opt-in Coding Component against Core WIT");
    const component = b.step("component", "Build the opt-in Coding Component without staging it");
    check_component.dependOn(check);
    component.dependOn(check_component);

    if (!has_aux) {
        vendored_check.makeFn = requireAuxiliary;
        check_component.makeFn = requireAuxiliary;
        return;
    }
    const packaging = addComposedCodingComponent(b, shared, vendored_wit, inner.artifact, .{ .cwd_relative = fs_lister_aux }, .{ .cwd_relative = process_aux });
    vendored_check.dependOn(packaging.verified);
    if (core != null) {
        check_component.dependOn(packaging.verified);
        // Export the verified output to the aggregate without attaching it to install.
        const output = b.addNamedWriteFiles("component");
        output.step.dependOn(check_component);
        const artifact = output.addCopyFile(packaging.artifact, "coding.component.wasm");
        component.dependOn(&b.addInstallFile(artifact, "coding.component.wasm").step);
    }
}

fn freestanding(b: *std.Build, name: []const u8, source: std.Build.LazyPath) *std.Build.Step.Compile {
    const wasm = b.addExecutable(.{
        .name = name,
        .root_source_file = source,
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
    });
    wasm.entry = .disabled;
    wasm.export_memory = true;
    return wasm;
}

fn addWitTree(b: *std.Build) std.Build.LazyPath {
    // Zig 0.13 hashes a directory argument's path, not its contents.
    const wit = b.addWriteFiles();
    _ = wit.addCopyFile(b.path("wit/world.wit"), "world.wit");
    for ([_][]const u8{
        "deps/agent/essential.wit",
        "deps/agent/framed.wit",
        "deps/agent/mutation.wit",
        "deps/agent/lifecycle.wit",
        "deps/agent/round.wit",
        "deps/agent/collaboration.wit",
        "deps/agent/slash.wit",
        "deps/auxiliary/fs-lister.wit",
        "deps/auxiliary/process.wit",
        "deps/host/host.wit",
        "deps/session/session.wit",
    }) |file| {
        _ = wit.addCopyFile(b.path(b.fmt("wit/{s}", .{file})), file);
    }
    return wit.getDirectory();
}

const ComponentBuild = struct {
    artifact: std.Build.LazyPath,
    verified: *std.Build.Step,
};

fn addCodingComponent(
    b: *std.Build,
    wit: std.Build.LazyPath,
    world_name: []const u8,
    wasm: *std.Build.Step.Compile,
) ComponentBuild {
    const embed = b.addSystemCommand(&.{
        "wasm-tools", "component", "embed", "--world", world_name, "--encoding", "utf8",
    });
    embed.addDirectoryArg(wit);
    embed.addFileArg(wasm.getEmittedBin());
    embed.addArg("-o");
    const embedded = embed.addOutputFileArg("coding.embedded.wasm");

    const compose = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    compose.addFileArg(embedded);
    compose.addArg("-o");
    const artifact = compose.addOutputFileArg("coding.component.wasm");

    const validate = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    validate.addFileArg(artifact);
    const extract = b.addSystemCommand(&.{ "wasm-tools", "component", "wit" });
    extract.addFileArg(artifact);
    extract.addArg("-o");
    _ = extract.addOutputFileArg("coding.component.wit");

    const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    targets.addDirectoryArg(wit);
    targets.addArgs(&.{ "--world", world_name });
    targets.addFileArg(artifact);
    targets.step.dependOn(&validate.step);
    targets.step.dependOn(&extract.step);
    return .{ .artifact = artifact, .verified = &targets.step };
}

fn addComposedCodingComponent(
    b: *std.Build,
    shared: *std.Build.Dependency,
    wit: std.Build.LazyPath,
    raw_artifact: std.Build.LazyPath,
    fs_lister_aux: std.Build.LazyPath,
    process_aux: std.Build.LazyPath,
) ComponentBuild {
    const outer_embed = b.addSystemCommand(&.{
        "wasm-tools", "component", "embed", "--dummy-names", "legacy", "--async-stackful", "--world", "coding-outer", "--encoding", "utf8",
    });
    outer_embed.addDirectoryArg(wit);
    outer_embed.addArg("-o");
    const outer_dummy = outer_embed.addOutputFileArg("coding.outer.dummy.wasm");

    const outer_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    outer_comp.addFileArg(outer_dummy);
    outer_comp.addArg("-o");
    const outer_shell = outer_comp.addOutputFileArg("coding.outer.shell.wasm");

    const run_compose = b.addSystemCommand(&.{
        "cargo", "run", "--release", "--offline", "--locked", "--quiet", "--",
    });
    run_compose.setCwd(shared.builder.path("tools/compose"));
    run_compose.addArg("--catalog");
    run_compose.addFileArg(b.path("src/catalog.json"));
    run_compose.addFileArg(outer_shell);
    run_compose.addFileArg(fs_lister_aux);
    run_compose.addFileArg(process_aux);
    run_compose.addFileArg(raw_artifact);
    const artifact = run_compose.addOutputFileArg("coding.component.wasm");
    run_compose.has_side_effects = true;

    const validate = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    validate.addFileArg(artifact);

    const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    targets.addDirectoryArg(wit);
    targets.addArgs(&.{ "--world", "coding-outer" });
    targets.addFileArg(artifact);
    targets.step.dependOn(&validate.step);
    return .{ .artifact = artifact, .verified = &targets.step };
}

fn addCodingAbiStackful(wasm: *std.Build.Step.Compile, coding_abi: *std.Build.Module) void {
    wasm.root_module.addImport("coding_abi", coding_abi);
    wasm.root_module.export_symbol_names = &.{
        "cabi_realloc",
        "[async-lift-stackful]on-session-created",
        "[async-lift-stackful]resolve",
        "project-tools",
        "cabi_post_project-tools",
        "[async-lift-stackful]invoke",
        "[async-lift-stackful]microcrab:agent/framed-invoke@0.13.3#invoke-framed",
        "[async-lift-stackful]microcrab:agent/mutation@0.13.3#travel-mutation",
        "[async-lift-stackful]microcrab:agent/lifecycle@0.13.3#on-event",
        "[async-lift-stackful]microcrab:agent/slash@0.13.3#list-commands",
        "[async-lift-stackful]microcrab:agent/slash@0.13.3#execute-slash",
    };
}

fn requireAuxiliary(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dprocess-aux=/abs/path/to/process.component.wasm and -Dfs-lister-aux=/abs/path/to/fs-lister.component.wasm", .{});
}

fn requireCore(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dcore=/path/to/microcrab-core to check canonical WIT", .{});
}
