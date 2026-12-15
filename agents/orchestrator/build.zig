const std = @import("std");

comptime {
    const version = @import("builtin").zig_version;
    if (version.order(.{ .major = 0, .minor = 13, .patch = 0 }) != .eq)
        @compileError("MicroCrab Agents requires Zig 0.13.0");
}

pub fn build(b: *std.Build) void {
    const shared = b.dependency("shared", .{});
    const agent_abi = shared.module("agent_abi");
    const orchestrator_abi = b.createModule(.{
        .root_source_file = b.path("abi/root.zig"),
        .imports = &.{.{ .name = "agent_abi", .module = agent_abi }},
    });

    const tests = b.step("test", "Run native Orchestrator catalog, topology, Rhai, and ABI tests");
    b.default_step = tests;
    tests.dependOn(shared.builder.default_step);
    const layout_tests = b.addTest(.{
        .root_source_file = b.path("abi/types.zig"),
        .target = b.host,
        .optimize = .Debug,
    });
    layout_tests.root_module.addImport("agent_abi", agent_abi);
    tests.dependOn(&b.addRunArtifact(layout_tests).step);

    for ([_][]const u8{ "catalog_test", "topology_test", "rhai_emit_test" }) |name| {
        const unit = b.addTest(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = b.host,
            .optimize = .Debug,
        });
        unit.root_module.addImport("orchestrator_abi", orchestrator_abi);
        tests.dependOn(&b.addRunArtifact(unit).step);
    }

    const core = b.option([]const u8, "core", "Canonical microcrab-core checkout for WIT drift checks");
    const mcp_aux = b.option([]const u8, "mcp-aux", "Path to the built Core mcp auxiliary Component") orelse "";
    const drift = b.step("check-wit", "Fail on any byte drift from canonical Core WIT");
    const wit_resolve = b.addSystemCommand(&.{ "wasm-tools", "component", "wit" });
    wit_resolve.addDirectoryArg(b.path("wit"));
    wit_resolve.has_side_effects = true;
    if (core) |path| {
        const wit_parity = WitParityStep.create(b, path);
        wit_parity.step.dependOn(&wit_resolve.step);
        drift.dependOn(&wit_parity.step);
    } else {
        drift.makeFn = requireCore;
    }

    const guest = b.addExecutable(.{
        .name = "orchestrator",
        .root_source_file = b.path("src/main.zig"),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .ReleaseSmall,
    });
    guest.entry = .disabled;
    guest.export_memory = true;
    guest.root_module.addImport("orchestrator_abi", orchestrator_abi);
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
        "deps/auxiliary/mcp.wit",
        "deps/host/host.wit",
        "deps/session/session.wit",
    }) |file| {
        _ = wit.addCopyFile(b.path(b.fmt("wit/{s}", .{file})), file);
    }

    const embed = b.addSystemCommand(&.{ "wasm-tools", "component", "embed", "--world", "orchestrator", "--encoding", "utf8" });
    embed.addDirectoryArg(wit.getDirectory());
    embed.addFileArg(guest.getEmittedBin());
    embed.addArg("-o");
    const embedded = embed.addOutputFileArg("orchestrator.embedded.wasm");

    const raw_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    raw_comp.addFileArg(embedded);
    raw_comp.addArg("-o");
    const raw_artifact = raw_comp.addOutputFileArg("orchestrator.raw.component.wasm");

    const validate_inner = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    validate_inner.addFileArg(raw_artifact);
    const inner_targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    inner_targets.addDirectoryArg(wit.getDirectory());
    inner_targets.addArgs(&.{ "--world", "orchestrator" });
    inner_targets.addFileArg(raw_artifact);
    inner_targets.step.dependOn(&validate_inner.step);
    b.step("check-inner-component", "Validate the Orchestrator inner Component against vendored WIT").dependOn(&inner_targets.step);

    const outer_embed = b.addSystemCommand(&.{
        "wasm-tools", "component", "embed", "--dummy-names", "legacy", "--async-stackful", "--world", "orchestrator-outer", "--encoding", "utf8",
    });
    outer_embed.addDirectoryArg(wit.getDirectory());
    outer_embed.addArg("-o");
    const outer_dummy = outer_embed.addOutputFileArg("orchestrator.outer.dummy.wasm");

    const outer_comp = b.addSystemCommand(&.{ "wasm-tools", "component", "new" });
    outer_comp.addFileArg(outer_dummy);
    outer_comp.addArg("-o");
    const outer_shell = outer_comp.addOutputFileArg("orchestrator.outer.shell.wasm");

    const vendored = b.step("check-vendored-component", "Verify composed Orchestrator against vendored WIT only");
    const check_component = b.step("check-component", "Verify composed Orchestrator against canonical Core WIT");
    check_component.dependOn(drift);
    const component = b.step("component", "Build composed Orchestrator Component without staging it");
    component.dependOn(check_component);

    if (mcp_aux.len == 0) {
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
    run_compose.addFileArg(.{ .cwd_relative = mcp_aux });
    run_compose.addFileArg(raw_artifact);
    const artifact = run_compose.addOutputFileArg("orchestrator.component.wasm");
    run_compose.has_side_effects = true;

    const verify = b.addSystemCommand(&.{ "wasm-tools", "validate", "--features", "all" });
    verify.addFileArg(artifact);

    const targets = b.addSystemCommand(&.{ "wasm-tools", "component", "targets" });
    targets.addDirectoryArg(wit.getDirectory());
    targets.addArgs(&.{ "--world", "orchestrator-outer" });
    targets.addFileArg(artifact);
    targets.step.dependOn(&verify.step);

    vendored.dependOn(&targets.step);
    if (core != null) {
        check_component.dependOn(&targets.step);
        const output = b.addNamedWriteFiles("component");
        output.step.dependOn(check_component);
        const result = output.addCopyFile(artifact, "orchestrator.component.wasm");
        component.dependOn(&b.addInstallFile(result, "orchestrator.component.wasm").step);
    }
}

fn requireAuxiliary(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dmcp-aux=/abs/path/to/mcp.component.wasm", .{});
}

fn requireCore(step: *std.Build.Step, _: std.Progress.Node) !void {
    return step.fail("pass -Dcore=/abs/path/to/microcrab-core to check Orchestrator canonical WIT", .{});
}

const WitParityStep = struct {
    step: std.Build.Step,
    core_path: []const u8,

    const pairs = [_]struct { core_rel: []const u8, local_rel: []const u8 }{
        .{ .core_rel = "crates/agent/wit/agent/essential.wit", .local_rel = "wit/deps/agent/essential.wit" },
        .{ .core_rel = "crates/agent/wit/agent/framed.wit", .local_rel = "wit/deps/agent/framed.wit" },
        .{ .core_rel = "crates/agent/wit/agent/mutation.wit", .local_rel = "wit/deps/agent/mutation.wit" },
        .{ .core_rel = "crates/agent/wit/agent/lifecycle.wit", .local_rel = "wit/deps/agent/lifecycle.wit" },
        .{ .core_rel = "crates/agent/wit/agent/round.wit", .local_rel = "wit/deps/agent/round.wit" },
        .{ .core_rel = "crates/agent/wit/agent/collaboration.wit", .local_rel = "wit/deps/agent/collaboration.wit" },
        .{ .core_rel = "crates/agent/wit/auxiliary/mcp.wit", .local_rel = "wit/deps/auxiliary/mcp.wit" },
        .{ .core_rel = "crates/agent/wit/host/host.wit", .local_rel = "wit/deps/host/host.wit" },
        .{ .core_rel = "crates/agent/wit/session/session.wit", .local_rel = "wit/deps/session/session.wit" },
    };

    fn create(b: *std.Build, core_path: []const u8) *WitParityStep {
        const self = b.allocator.create(WitParityStep) catch @panic("OOM");
        self.* = .{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = "check-orchestrator-wit-parity",
                .owner = b,
                .makeFn = make,
            }),
            .core_path = b.dupe(core_path),
        };
        return self;
    }

    fn readNormalized(alloc: std.mem.Allocator, abs_path: []const u8) ![]u8 {
        const raw = try std.fs.cwd().readFileAlloc(alloc, abs_path, 4 * 1024 * 1024);
        var out = std.ArrayList(u8).init(alloc);
        for (raw) |byte| {
            if (byte != '\r') try out.append(byte);
        }
        return out.toOwnedSlice();
    }

    fn make(step: *std.Build.Step, _: std.Progress.Node) !void {
        const self: *WitParityStep = @fieldParentPtr("step", step);
        const b = step.owner;
        var arena = std.heap.ArenaAllocator.init(b.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        for (pairs) |pair| {
            const left_path = b.pathJoin(&.{ self.core_path, pair.core_rel });
            const right_path = b.pathFromRoot(pair.local_rel);
            const left = readNormalized(alloc, left_path) catch |err| {
                return step.fail("failed reading canonical WIT {s}: {s}", .{ left_path, @errorName(err) });
            };
            const right = readNormalized(alloc, right_path) catch |err| {
                return step.fail("failed reading vendored WIT {s}: {s}", .{ right_path, @errorName(err) });
            };
            if (!std.mem.eql(u8, left, right)) {
                return step.fail("Orchestrator WIT differs from Core: {s} != {s}", .{ pair.core_rel, pair.local_rel });
            }
        }
    }
};
