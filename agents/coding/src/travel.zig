//! Coding Guest inverse/forward mutation replay for conversation history travel.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("coding_abi");
const types = abi.types;
const mutation = @import("mutation.zig");
const fs_tools = @import("fs_tools.zig");
const text = @import("text.zig");
const patch = @import("apply_patch.zig");
const plan = @import("plan.zig");
const Allocator = std.mem.Allocator;

pub fn travelMutation(scratch: Allocator, request: types.TravelRequest) types.TravelResult {
    if (comptime builtin.cpu.arch != .wasm32) {
        return .{ .err = .{ .code = "mutation_unavailable", .message = "live travelMutation requires wasm32 runtime" } };
    } else {
        return travelMutationWith(scratch, request, .{ .fs = abi.host.fs }, mutation.LiveSession{});
    }
}

fn fail(code: []const u8, message: []const u8) types.TravelResult {
    return .{ .err = .{ .code = code, .message = message } };
}

fn failOp(err: types.OperationError) types.TravelResult {
    return fail(@tagName(err.code), err.message);
}

fn drift(message: []const u8) types.TravelResult {
    return fail("state_drift", message);
}

fn versionMatches(actual: ?[]const u8, expected: ?[]const u8) bool {
    if (actual == null and expected == null) return true;
    const a = actual orelse return false;
    const e = expected orelse return false;
    return std.ascii.eqlIgnoreCase(a, e);
}

fn addUniquePath(list: *std.ArrayList([]const u8), path: []const u8) !void {
    for (list.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    try list.append(path);
}

const ReplacementItem = struct {
    old_string: []const u8,
    new_string: []const u8,
    replace_all: bool = false,
};

fn replayTextEdit(
    scratch: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
    original_content: []const u8,
    plan_facts: ?mutation.PlanFactsSnapshot,
) ![]const u8 {
    var body = original_content;
    var header_prefix: []const u8 = "";
    if (plan_facts) |pf| {
        const verified_body = if (pf.allow_other_session)
            (try plan.inspect(scratch, original_content)).body
        else
            (try plan.verify(scratch, original_content, pf.session_id)).body;
        header_prefix = original_content[0 .. original_content.len - verified_body.len];
        body = verified_body;
    }

    var items = std.ArrayList(ReplacementItem).init(scratch);
    if (std.mem.eql(u8, tool_name, "edit")) {
        const EditArgs = struct {
            old_string: []const u8,
            new_string: []const u8,
            replace_all: bool = false,
        };
        const a = try std.json.parseFromSliceLeaky(EditArgs, scratch, arguments_json, .{ .ignore_unknown_fields = true });
        try items.append(.{
            .old_string = a.old_string,
            .new_string = a.new_string,
            .replace_all = a.replace_all,
        });
    } else if (std.mem.eql(u8, tool_name, "patch")) {
        const PatchArgs = struct {
            replacements: []const ReplacementItem,
        };
        const a = try std.json.parseFromSliceLeaky(PatchArgs, scratch, arguments_json, .{ .ignore_unknown_fields = true });
        try items.appendSlice(a.replacements);
    } else {
        return error.UnsupportedTool;
    }

    var workspace: text.LiteralWorkspace = .{};
    defer workspace.deinit(scratch);
    var buffers: [2]std.ArrayListUnmanaged(u8) = .{ .{}, .{} };
    defer for (&buffers) |*buffer| buffer.deinit(scratch);
    var current = body;
    for (items.items, 0..) |r, i| {
        const buf = &buffers[i % 2];
        switch (try workspace.replace(scratch, current, r.old_string, r.new_string, r.replace_all, buf)) {
            .ok => {},
            .err => return error.ReplayEditFailed,
        }
        current = buf.items;
    }

    if (plan_facts) |pf| {
        const next = try std.mem.concat(scratch, u8, &.{ header_prefix, current });
        const prepared = try plan.prepare(scratch, next, .{
            .session_id = pf.session_id,
            .admitted_mode = "plan",
            .observed_at_unix_ms = pf.observed_at_unix_ms,
        });
        return prepared.refreshed;
    }
    return scratch.dupe(u8, current);
}

pub fn travelMutationWith(
    scratch: Allocator,
    request: types.TravelRequest,
    host: anytype,
    bridge: anytype,
) types.TravelResult {
    return travelInner(scratch, request, host, bridge) catch .{
        .err = .{ .code = "internal_error", .message = "out of memory during mutation travel" },
    };
}

fn travelInner(
    scratch: Allocator,
    request: types.TravelRequest,
    host: anytype,
    bridge: anytype,
) Allocator.Error!types.TravelResult {
    const mctx = switch (mutation.probeSession(scratch, bridge)) {
        .ok => |maybe| maybe orelse return fail("mutation_unavailable", "mutation scope or seed is unavailable"),
        .err => |err| return failOp(err),
    };

    const expected_pre_digest = if (request.direction == .undo) request.after_sha256 else request.before_sha256;
    const expected_post_digest = if (request.direction == .undo) request.before_sha256 else request.after_sha256;
    const actual_pre_digest = try mutation.computeStateDigest(scratch, mctx.seed, mctx.controlled);
    if (!std.ascii.eqlIgnoreCase(actual_pre_digest, expected_pre_digest)) {
        return drift("Session controlled state digest does not match expected checkpoint");
    }

    if (request.evidence.len == 0) {
        return fail("missing_evidence", "travel request contains no evidence references");
    }
    const manifest_ref = request.evidence[request.evidence.len - 1];
    const manifest_bytes = switch (mutation.readEvidenceAll(scratch, bridge, manifest_ref)) {
        .ok => |bytes| bytes,
        .err => |err| return failOp(err),
    };

    const Header = struct { v: u32, tool: []const u8 };
    const header = std.json.parseFromSliceLeaky(Header, scratch, manifest_bytes, .{ .ignore_unknown_fields = true }) catch {
        return fail("invalid_manifest", "corrupt mutation manifest JSON");
    };
    if (header.v != 1 or !std.mem.eql(u8, header.tool, request.invocation.tool_name)) {
        return fail("invalid_manifest", "mutation manifest version or tool does not match invocation");
    }

    if (std.mem.eql(u8, header.tool, "write")) {
        const m = std.json.parseFromSliceLeaky(mutation.WriteManifest, scratch, manifest_bytes, .{ .ignore_unknown_fields = true }) catch {
            return fail("invalid_manifest", "corrupt write mutation manifest");
        };
        const obs = switch (mutation.observePath(scratch, bridge, m.path)) {
            .ok => |v| v,
            .err => |err| return failOp(err),
        };
        switch (request.direction) {
            .undo => {
                if (!obs.exists or !versionMatches(obs.version, m.after_version)) {
                    return drift("workspace file drifted from recorded post-write state");
                }
            },
            .redo => {
                if (obs.exists != m.existed or !versionMatches(obs.version, m.before_version)) {
                    return drift("workspace file drifted from recorded pre-write state");
                }
            },
        }

        // Reconstruct/verify payload BEFORE registering travel intent.
        var target_bytes: []const u8 = "";
        if (request.direction == .undo) {
            if (m.existed) {
                const blob_ref = m.before_blob orelse return fail("missing_evidence", "missing pre-image blob for write undo");
                target_bytes = switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                    .ok => |bytes| bytes,
                    .err => |err| return failOp(err),
                };
                const actual_hex = try mutation.sha256Hex(scratch, target_bytes);
                if (!versionMatches(actual_hex, m.before_version)) {
                    return fail("corrupt_evidence", "write pre-image hash mismatch");
                }
            }
        } else {
            const WriteArgs = struct { content: []const u8 };
            const a = std.json.parseFromSliceLeaky(WriteArgs, scratch, request.arguments_json, .{ .ignore_unknown_fields = true }) catch {
                return fail("invalid_arguments", "cannot parse write arguments_json during redo");
            };
            if (m.plan_facts) |pf| {
                const prepared = plan.prepare(scratch, a.content, .{
                    .session_id = pf.session_id,
                    .admitted_mode = "plan",
                    .observed_at_unix_ms = pf.observed_at_unix_ms,
                }) catch return fail("invalid_plan", "cannot reconstruct PLAN metadata for write redo");
                target_bytes = prepared.refreshed;
            } else {
                target_bytes = a.content;
            }
            const actual_hex = try mutation.sha256Hex(scratch, target_bytes);
            if (!std.ascii.eqlIgnoreCase(actual_hex, m.after_version)) {
                return fail("corrupt_evidence", "reconstructed write redo content does not match after_version");
            }
        }

        switch (mutation.registerIntent(scratch, bridge, &.{m.path}, expected_pre_digest, null, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }

        if (request.direction == .undo and !m.existed) {
            const out = switch (try fs_tools.casDelete(scratch, host.fs, m.path, m.after_version)) {
                .ok => |v| v,
                .err => |err| return failOp(err),
            };
            if (!out.source_removed) return fail("host_error", "write undo delete did not remove file");
        } else {
            const precondition: types.WritePrecondition = switch (request.direction) {
                .undo => .{ .version = m.after_version },
                .redo => if (m.existed) .{ .version = m.before_version.? } else .missing,
            };
            _ = switch (try fs_tools.casWrite(scratch, host.fs, .{
                .path = m.path,
                .content = target_bytes,
                .precondition = precondition,
            })) {
                .ok => |v| v,
                .err => |err| return failOp(err),
            };
        }

        const obs_after = switch (mutation.observePath(scratch, bridge, m.path)) {
            .ok => |v| v,
            .err => |err| return failOp(err),
        };
        switch (request.direction) {
            .undo => {
                if (obs_after.exists != m.existed or !versionMatches(obs_after.version, m.before_version)) {
                    return drift("post-undo write verification failed");
                }
            },
            .redo => {
                if (!obs_after.exists or !versionMatches(obs_after.version, m.after_version)) {
                    return drift("post-redo write verification failed");
                }
            },
        }

        const controlled_updates = if (request.direction == .undo) m.prev_controlled else m.post_controlled;
        const next_controlled = try mutation.mergeControlled(scratch, mctx.controlled, controlled_updates);
        const actual_post_digest = try mutation.computeStateDigest(scratch, mctx.seed, next_controlled);
        if (!std.ascii.eqlIgnoreCase(actual_post_digest, expected_post_digest)) {
            return drift("post-write controlled state digest mismatch");
        }
        switch (mutation.submitCheckpoint(scratch, bridge, expected_pre_digest, actual_post_digest, null, null, controlled_updates, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }
        return .{ .ok = {} };
    }

    if (std.mem.eql(u8, header.tool, "edit") or std.mem.eql(u8, header.tool, "patch")) {
        const m = std.json.parseFromSliceLeaky(mutation.EditManifest, scratch, manifest_bytes, .{ .ignore_unknown_fields = true }) catch {
            return fail("invalid_manifest", "corrupt edit/patch mutation manifest");
        };
        const expected_cur_version = if (request.direction == .undo) m.after_version else m.before_version;
        const expected_next_version = if (request.direction == .undo) m.before_version else m.after_version;
        const obs = switch (mutation.observePath(scratch, bridge, m.path)) {
            .ok => |v| v,
            .err => |err| return failOp(err),
        };
        if (!obs.exists or !versionMatches(obs.version, expected_cur_version)) {
            return drift("workspace file drifted from expected edit/patch checkpoint");
        }

        const observed_read = switch (try fs_tools.readFileCompleteText(scratch, host.fs, m.path)) {
            .ok => |r| r,
            .err => |err| return failOp(err),
        };
        if (!versionMatches(observed_read.version, expected_cur_version)) {
            return drift("workspace file contents drifted or exceeded bounded read during edit/patch travel");
        }

        const target_bytes: []const u8 = if (request.direction == .undo) blk: {
            const bytes = if (m.inverse_span) |span|
                mutation.applyInverseSpan(scratch, observed_read.content, span) catch {
                    return fail("corrupt_evidence", "invalid inverse span for edit/patch undo");
                }
            else if (m.before_blob) |blob_ref|
                switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                    .ok => |b| b,
                    .err => |err| return failOp(err),
                }
            else
                return fail("missing_evidence", "edit/patch manifest lacks inverse evidence");
            const hex = try mutation.sha256Hex(scratch, bytes);
            if (!std.ascii.eqlIgnoreCase(hex, expected_next_version)) {
                return fail("corrupt_evidence", "reconstructed edit/patch undo bytes do not match before_version");
            }
            break :blk bytes;
        } else blk: {
            const bytes = replayTextEdit(scratch, header.tool, request.arguments_json, observed_read.content, m.plan_facts) catch {
                return fail("replay_failed", "cannot replay edit/patch arguments onto current file");
            };
            const hex = try mutation.sha256Hex(scratch, bytes);
            if (!std.ascii.eqlIgnoreCase(hex, expected_next_version)) {
                return drift("replayed edit/patch redo bytes do not match recorded after_version");
            }
            break :blk bytes;
        };

        switch (mutation.registerIntent(scratch, bridge, &.{m.path}, expected_pre_digest, null, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }

        _ = switch (try fs_tools.casWrite(scratch, host.fs, .{
            .path = m.path,
            .content = target_bytes,
            .precondition = .{ .version = expected_cur_version },
        })) {
            .ok => |v| v,
            .err => |err| return failOp(err),
        };

        const obs_after = switch (mutation.observePath(scratch, bridge, m.path)) {
            .ok => |v| v,
            .err => |err| return failOp(err),
        };
        if (!obs_after.exists or !versionMatches(obs_after.version, expected_next_version)) {
            return drift("post-travel edit/patch verification failed");
        }

        const controlled_updates = if (request.direction == .undo) m.prev_controlled else m.post_controlled;
        const next_controlled = try mutation.mergeControlled(scratch, mctx.controlled, controlled_updates);
        const actual_post_digest = try mutation.computeStateDigest(scratch, mctx.seed, next_controlled);
        if (!std.ascii.eqlIgnoreCase(actual_post_digest, expected_post_digest)) {
            return drift("post-edit/patch controlled state digest mismatch");
        }
        switch (mutation.submitCheckpoint(scratch, bridge, expected_pre_digest, actual_post_digest, null, null, controlled_updates, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }
        return .{ .ok = {} };
    }

    if (std.mem.eql(u8, header.tool, "apply_patch")) {
        const m = std.json.parseFromSliceLeaky(mutation.ApplyPatchManifest, scratch, manifest_bytes, .{ .ignore_unknown_fields = true }) catch {
            return fail("invalid_manifest", "corrupt apply_patch mutation manifest");
        };
        if (m.ops.len == 0) {
            return fail("invalid_manifest", "apply_patch manifest has zero settled operations");
        }

        const batch_before = if (request.direction == .undo) m.batch_after_root else m.batch_before_root;
        const batch_after = if (request.direction == .undo) m.batch_before_root else m.batch_after_root;

        var unique_paths = std.ArrayList([]const u8).init(scratch);
        for (m.ops) |op| {
            try addUniquePath(&unique_paths, op.path);
            if (op.destination) |dst| try addUniquePath(&unique_paths, dst);
        }

        // Pre-effect verification and mutation request construction (ZERO writes before registerIntent).
        var muts = std.ArrayList(types.FileMutation).init(scratch);
        const op_count = m.ops.len;
        var idx: usize = 0;
        while (idx < op_count) : (idx += 1) {
            const op = if (request.direction == .undo) m.ops[op_count - 1 - idx] else m.ops[idx];
            switch (op.kind) {
                .add => {
                    const obs = switch (mutation.observePath(scratch, bridge, op.path)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    if (request.direction == .undo) {
                        if (!obs.exists or !versionMatches(obs.version, op.after_version)) {
                            return drift("apply_patch add target drifted before undo");
                        }
                        try muts.append(.{ .delete = .{ .path = op.path, .expected_version = op.after_version.? } });
                    } else {
                        if (obs.exists) return drift("apply_patch add target exists before redo");
                        const content = patch.replayEntryContent(scratch, request.arguments_json, op.entry_index, null) catch {
                            return fail("replay_failed", "cannot reconstruct add payload for apply_patch redo");
                        };
                        const hex = try mutation.sha256Hex(scratch, content);
                        if (!versionMatches(hex, op.after_version)) {
                            return fail("corrupt_evidence", "reconstructed add payload hash mismatch");
                        }
                        try muts.append(.{ .write = .{ .path = op.path, .content = content, .precondition = .missing } });
                    }
                },
                .delete => {
                    const obs = switch (mutation.observePath(scratch, bridge, op.path)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    if (request.direction == .undo) {
                        if (obs.exists) return drift("apply_patch deleted path reappeared before undo");
                        const blob_ref = op.before_blob orelse return fail("missing_evidence", "missing before_blob for delete undo");
                        const before_bytes = switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                            .ok => |b| b,
                            .err => |err| return failOp(err),
                        };
                        const hex = try mutation.sha256Hex(scratch, before_bytes);
                        if (!versionMatches(hex, op.before_version)) {
                            return fail("corrupt_evidence", "delete before_blob hash mismatch");
                        }
                        try muts.append(.{ .write = .{ .path = op.path, .content = before_bytes, .precondition = .missing } });
                    } else {
                        if (!obs.exists or !versionMatches(obs.version, op.before_version)) {
                            return drift("apply_patch delete source drifted before redo");
                        }
                        try muts.append(.{ .delete = .{ .path = op.path, .expected_version = op.before_version.? } });
                    }
                },
                .update => {
                    const obs = switch (mutation.observePath(scratch, bridge, op.path)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    const cur_v = if (request.direction == .undo) op.after_version.? else op.before_version.?;
                    const target_v = if (request.direction == .undo) op.before_version.? else op.after_version.?;
                    if (!obs.exists or !versionMatches(obs.version, cur_v)) {
                        return drift("apply_patch update file drifted before travel");
                    }
                    const read_page = switch (try fs_tools.readFileCompleteText(scratch, host.fs, op.path)) {
                        .ok => |r| r,
                        .err => |err| return failOp(err),
                    };
                    if (!versionMatches(read_page.version, cur_v)) {
                        return drift("apply_patch update file contents drifted");
                    }
                    const next_bytes = if (request.direction == .undo) blk: {
                        const bytes = if (op.inverse_span) |span|
                            mutation.applyInverseSpan(scratch, read_page.content, span) catch {
                                return fail("corrupt_evidence", "invalid inverse span in apply_patch manifest");
                            }
                        else if (op.before_blob) |blob_ref|
                            switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                                .ok => |b| b,
                                .err => |err| return failOp(err),
                            }
                        else
                            return fail("missing_evidence", "missing update undo evidence");
                        break :blk bytes;
                    } else patch.replayEntryContent(scratch, request.arguments_json, op.entry_index, read_page.content) catch {
                        return fail("replay_failed", "cannot replay update hunk during apply_patch redo");
                    };
                    const hex = try mutation.sha256Hex(scratch, next_bytes);
                    if (!std.ascii.eqlIgnoreCase(hex, target_v)) {
                        return fail("corrupt_evidence", "reconstructed update bytes hash mismatch");
                    }
                    try muts.append(.{ .write = .{ .path = op.path, .content = next_bytes, .precondition = .{ .version = cur_v } } });
                },
                .move => {
                    const dst = op.destination orelse return fail("invalid_manifest", "move record missing destination");
                    const obs_src = switch (mutation.observePath(scratch, bridge, op.path)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    const obs_dst = switch (mutation.observePath(scratch, bridge, dst)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    if (op.source_removed and op.destination_written) {
                        if (request.direction == .undo) {
                            if (obs_src.exists or !obs_dst.exists or !versionMatches(obs_dst.version, op.after_version)) {
                                return drift("apply_patch move target/source drifted before undo");
                            }
                            const read_dst = switch (try fs_tools.readFileCompleteText(scratch, host.fs, dst)) {
                                .ok => |r| r,
                                .err => |err| return failOp(err),
                            };
                            if (!versionMatches(read_dst.version, op.after_version)) {
                                return drift("apply_patch move destination contents drifted");
                            }
                            const before_bytes = if (op.inverse_span) |span|
                                mutation.applyInverseSpan(scratch, read_dst.content, span) catch {
                                    return fail("corrupt_evidence", "invalid move inverse span");
                                }
                            else if (op.before_blob) |blob_ref|
                                switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                                    .ok => |b| b,
                                    .err => |err| return failOp(err),
                                }
                            else
                                return fail("missing_evidence", "missing move undo evidence");
                            const hex = try mutation.sha256Hex(scratch, before_bytes);
                            if (!versionMatches(hex, op.before_version)) {
                                return fail("corrupt_evidence", "reconstructed move before bytes hash mismatch");
                            }
                            try muts.append(.{ .move = .{ .path = dst, .destination = op.path, .expected_version = op.after_version.?, .content = before_bytes } });
                        } else {
                            if (obs_dst.exists or !obs_src.exists or !versionMatches(obs_src.version, op.before_version)) {
                                return drift("apply_patch move source/destination drifted before redo");
                            }
                            const read_src = switch (try fs_tools.readFileCompleteText(scratch, host.fs, op.path)) {
                                .ok => |r| r,
                                .err => |err| return failOp(err),
                            };
                            if (!versionMatches(read_src.version, op.before_version)) {
                                return drift("apply_patch move source contents drifted");
                            }
                            const after_bytes = patch.replayEntryContent(scratch, request.arguments_json, op.entry_index, read_src.content) catch {
                                return fail("replay_failed", "cannot replay move hunks during redo");
                            };
                            const hex = try mutation.sha256Hex(scratch, after_bytes);
                            if (!versionMatches(hex, op.after_version)) {
                                return fail("corrupt_evidence", "reconstructed move after bytes hash mismatch");
                            }
                            try muts.append(.{ .move = .{ .path = op.path, .destination = dst, .expected_version = op.before_version.?, .content = after_bytes } });
                        }
                    } else if (op.destination_written and !op.source_removed) {
                        if (!obs_src.exists or !versionMatches(obs_src.version, op.before_version)) {
                            return drift("apply_patch partial-move source drifted before travel");
                        }
                        if (request.direction == .undo) {
                            if (!obs_dst.exists or !versionMatches(obs_dst.version, op.after_version)) {
                                return drift("apply_patch partial-move destination drifted before undo");
                            }
                            try muts.append(.{ .delete = .{ .path = dst, .expected_version = op.after_version.? } });
                        } else {
                            if (obs_dst.exists) return drift("apply_patch partial-move destination exists before redo");
                            const read_src = switch (try fs_tools.readFileCompleteText(scratch, host.fs, op.path)) {
                                .ok => |r| r,
                                .err => |err| return failOp(err),
                            };
                            const after_bytes = patch.replayEntryContent(scratch, request.arguments_json, op.entry_index, read_src.content) catch {
                                return fail("replay_failed", "cannot replay partial-move hunks during redo");
                            };
                            const hex = try mutation.sha256Hex(scratch, after_bytes);
                            if (!versionMatches(hex, op.after_version)) {
                                return fail("corrupt_evidence", "reconstructed partial-move destination hash mismatch");
                            }
                            try muts.append(.{ .write = .{ .path = dst, .content = after_bytes, .precondition = .missing } });
                        }
                    } else if (!op.destination_written and op.source_removed) {
                        if (obs_dst.exists) return drift("apply_patch source-removed move destination unexpectedly exists");
                        if (request.direction == .undo) {
                            if (obs_src.exists) return drift("apply_patch source-removed move source unexpectedly exists");
                            const blob_ref = op.before_blob orelse return fail("missing_evidence", "missing before_blob for partial move undo");
                            const before_bytes = switch (mutation.readEvidenceAll(scratch, bridge, blob_ref)) {
                                .ok => |b| b,
                                .err => |err| return failOp(err),
                            };
                            try muts.append(.{ .write = .{ .path = op.path, .content = before_bytes, .precondition = .missing } });
                        } else {
                            if (!obs_src.exists or !versionMatches(obs_src.version, op.before_version)) {
                                return drift("apply_patch source-removed move source drifted before redo");
                            }
                            try muts.append(.{ .delete = .{ .path = op.path, .expected_version = op.before_version.? } });
                        }
                    }
                },
            }
        }

        switch (mutation.registerIntent(scratch, bridge, unique_paths.items, expected_pre_digest, batch_before, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }

        for (muts.items) |req| {
            const outcome: types.MutationOutput = switch (req) {
                .write => |w| switch (try fs_tools.casWrite(scratch, host.fs, w)) {
                    .ok => |v| .{
                        .version = v.version,
                        .bytes = v.bytes,
                        .source_removed = false,
                        .destination_written = true,
                        .diagnostic = null,
                    },
                    .err => |err| return failOp(err),
                },
                .delete => |d| switch (try fs_tools.casDelete(scratch, host.fs, d.path, d.expected_version)) {
                    .ok => |v| v,
                    .err => |err| return failOp(err),
                },
                .move => |mv| switch (try fs_tools.casMove(scratch, host.fs, mv)) {
                    .ok => |v| v,
                    .err => |err| return failOp(err),
                },
            };
            if (outcome.diagnostic != null) {
                return fail("partial_travel_effect", "Host reported partial mutation during apply_patch travel");
            }
            switch (req) {
                .write => if (!outcome.destination_written) return fail("host_error", "write during travel did not commit"),
                .delete => if (!outcome.source_removed) return fail("host_error", "delete during travel did not remove file"),
                .move => if (!outcome.source_removed or !outcome.destination_written) return fail("partial_travel_effect", "move during travel was incomplete"),
            }
        }

        // Verify post-travel on-disk states for all touched ops.
        for (m.ops) |op| {
            const obs_src = switch (mutation.observePath(scratch, bridge, op.path)) {
                .ok => |v| v,
                .err => |err| return failOp(err),
            };
            switch (op.kind) {
                .add => {
                    if (request.direction == .undo) {
                        if (obs_src.exists) return drift("post-undo add verification failed: file still exists");
                    } else {
                        if (!obs_src.exists or !versionMatches(obs_src.version, op.after_version)) {
                            return drift("post-redo add verification failed");
                        }
                    }
                },
                .delete => {
                    if (request.direction == .undo) {
                        if (!obs_src.exists or !versionMatches(obs_src.version, op.before_version)) {
                            return drift("post-undo delete verification failed");
                        }
                    } else {
                        if (obs_src.exists) return drift("post-redo delete verification failed: file still exists");
                    }
                },
                .update => {
                    const expected_v = if (request.direction == .undo) op.before_version else op.after_version;
                    if (!obs_src.exists or !versionMatches(obs_src.version, expected_v)) {
                        return drift("post-travel apply_patch update verification failed");
                    }
                },
                .move => {
                    const dst = op.destination.?;
                    const obs_dst = switch (mutation.observePath(scratch, bridge, dst)) {
                        .ok => |v| v,
                        .err => |err| return failOp(err),
                    };
                    if (request.direction == .undo) {
                        if (!obs_src.exists or !versionMatches(obs_src.version, op.before_version) or obs_dst.exists) {
                            return drift("post-undo move verification failed");
                        }
                    } else {
                        const exp_src = if (op.source_removed) null else op.before_version;
                        const exp_dst = if (op.destination_written) op.after_version else null;
                        if (!versionMatches(obs_src.version, exp_src) or !versionMatches(obs_dst.version, exp_dst)) {
                            return drift("post-redo move verification failed");
                        }
                    }
                },
            }
        }

        const controlled_updates = if (request.direction == .undo) m.prev_controlled else m.post_controlled;
        const next_controlled = try mutation.mergeControlled(scratch, mctx.controlled, controlled_updates);
        const actual_post_digest = try mutation.computeStateDigest(scratch, mctx.seed, next_controlled);
        if (!std.ascii.eqlIgnoreCase(actual_post_digest, expected_post_digest)) {
            return drift("post-apply_patch controlled state digest mismatch");
        }
        switch (mutation.submitCheckpoint(scratch, bridge, expected_pre_digest, actual_post_digest, batch_before, batch_after, controlled_updates, request.evidence)) {
            .ok => {},
            .err => |err| return failOp(err),
        }
        return .{ .ok = {} };
    }

    return fail("unsupported_tool", "unknown tool in mutation manifest");
}
