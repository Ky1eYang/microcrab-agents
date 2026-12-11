//! Session-scoped mutation evidence, canonical state hashing, and Rhai bridge.
const builtin = @import("builtin");
const std = @import("std");
const abi = @import("coding_abi");
const types = abi.types;
const Allocator = std.mem.Allocator;

pub const max_evidence_chunk_bytes: usize = 512 * 1024;
pub const inline_span_limit: usize = 256 * 1024;

pub const ControlledEntry = struct {
    path: []const u8,
    version: ?[]const u8,
};

pub const ObservedPath = struct {
    path: []const u8,
    exists: bool,
    version: ?[]const u8,
    bytes: u64,
};

pub const SessionContext = struct {
    seed: []const u8,
    controlled: []const ControlledEntry,
};

pub const PlanFactsSnapshot = struct {
    session_id: []const u8,
    observed_at_unix_ms: u64,
    allow_other_session: bool = false,
};

pub const InverseSpan = struct {
    prefix: usize,
    after_len: usize,
    before_b64: []const u8,
};

pub const WriteManifest = struct {
    v: u32 = 1,
    tool: []const u8 = "write",
    path: []const u8,
    existed: bool,
    before_version: ?[]const u8 = null,
    after_version: []const u8,
    before_blob: ?types.EvidenceRef = null,
    plan_facts: ?PlanFactsSnapshot = null,
    prev_controlled: []const ControlledEntry,
    post_controlled: []const ControlledEntry,
    batch_before_root: ?[]const u8 = null,
    batch_after_root: ?[]const u8 = null,
};

pub const EditManifest = struct {
    v: u32 = 1,
    tool: []const u8,
    path: []const u8,
    before_version: []const u8,
    after_version: []const u8,
    inverse_span: ?InverseSpan = null,
    before_blob: ?types.EvidenceRef = null,
    plan_facts: ?PlanFactsSnapshot = null,
    prev_controlled: []const ControlledEntry,
    post_controlled: []const ControlledEntry,
    batch_before_root: ?[]const u8 = null,
    batch_after_root: ?[]const u8 = null,
};

pub const PatchOpKind = enum { add, delete, update, move };

pub const PatchOpRecord = struct {
    entry_index: usize = 0,
    kind: PatchOpKind,
    path: []const u8,
    destination: ?[]const u8 = null,
    before_version: ?[]const u8 = null,
    after_version: ?[]const u8 = null,
    source_removed: bool = false,
    destination_written: bool = false,
    inverse_span: ?InverseSpan = null,
    before_blob: ?types.EvidenceRef = null,
};

pub const ApplyPatchManifest = struct {
    v: u32 = 1,
    tool: []const u8 = "apply_patch",
    ops: []const PatchOpRecord,
    prev_controlled: []const ControlledEntry,
    post_controlled: []const ControlledEntry,
    batch_before_root: []const u8,
    batch_after_root: []const u8,
};

/// Live Session Rhai bridge using `microcrab:session/session@0.6.0`.
pub const LiveSession = struct {
    pub fn eval(_: @This(), scratch: Allocator, script: []const u8, args_json: ?[]const u8) types.Result([]const u8, types.SessionError) {
        if (comptime builtin.cpu.arch != .wasm32) {
            return .{ .err = .{ .code = .unavailable, .message = "LiveSession requires wasm32 guest runtime" } };
        } else {
            return abi.session.eval(scratch, script, args_json);
        }
    }
};

pub fn sessionToOperationError(err: types.SessionError) types.OperationError {
    return .{
        .code = switch (err.code) {
            .absent, .invalid_argument => .invalid_request,
            .unavailable => .unsupported,
            .denied => .denied,
            .limit => .limit,
            .cancelled => .cancelled,
            .script_error => .io,
        },
        .message = err.message,
    };
}

pub fn sha256Digest(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

pub fn sha256Hex(scratch: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const digest = sha256Digest(bytes);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return scratch.dupe(u8, &hex);
}

pub fn sortEntries(entries: []ControlledEntry) void {
    std.mem.sort(ControlledEntry, entries, {}, struct {
        fn less(_: void, lhs: ControlledEntry, rhs: ControlledEntry) bool {
            return std.mem.order(u8, lhs.path, rhs.path) == .lt;
        }
    }.less);
}

pub fn lookupControlled(entries: []const ControlledEntry, path: []const u8) ?[]const u8 {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry.version;
    }
    return null;
}

pub fn mergeControlled(
    scratch: Allocator,
    base: []const ControlledEntry,
    updates: []const ControlledEntry,
) Allocator.Error![]ControlledEntry {
    var map = std.StringHashMapUnmanaged(?[]const u8){};
    for (base) |entry| {
        try map.put(scratch, entry.path, entry.version);
    }
    for (updates) |entry| {
        try map.put(scratch, entry.path, entry.version);
    }
    var out = std.ArrayList(ControlledEntry).init(scratch);
    try out.ensureTotalCapacity(map.count());
    var iter = map.iterator();
    while (iter.next()) |kv| {
        out.appendAssumeCapacity(.{ .path = kv.key_ptr.*, .version = kv.value_ptr.* });
    }
    const slice = try out.toOwnedSlice();
    sortEntries(slice);
    return slice;
}

/// Deterministic SHA-256 over `seed` and sorted non-null `(path, version)` pairs.
/// Entries with `version == null` are omitted so absent and null-tombstoned paths
/// hash identically across Undo/Redo transitions.
pub fn computeStateDigest(scratch: Allocator, seed: []const u8, entries: []const ControlledEntry) Allocator.Error![]const u8 {
    const sorted = try scratch.dupe(ControlledEntry, entries);
    sortEntries(sorted);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("microcrab-state-v1\n");
    hasher.update(seed);
    hasher.update("\n");
    for (sorted) |entry| {
        const version = entry.version orelse continue;
        hasher.update(entry.path);
        hasher.update("\x00");
        hasher.update(version);
        hasher.update("\n");
    }
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return scratch.dupe(u8, &hex);
}

/// Deterministic promote-odd SHA-256 Merkle root over sorted unique `(path, version)` leaves.
pub fn computeMerkleRoot(scratch: Allocator, leaves: []const ControlledEntry) Allocator.Error![]const u8 {
    if (leaves.len == 0) {
        return sha256Hex(scratch, "empty");
    }
    const sorted = try scratch.dupe(ControlledEntry, leaves);
    sortEntries(sorted);

    var level = try scratch.alloc([32]u8, sorted.len);
    for (sorted, 0..) |entry, i| {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update("leaf\x00");
        hasher.update(entry.path);
        hasher.update("\x00");
        hasher.update(entry.version orelse "ABSENT");
        hasher.final(&level[i]);
    }
    var len = sorted.len;
    while (len > 1) {
        var next_len: usize = 0;
        var i: usize = 0;
        while (i < len) : (i += 2) {
            if (i + 1 < len) {
                var hasher = std.crypto.hash.sha2.Sha256.init(.{});
                hasher.update("node\x00");
                hasher.update(&level[i]);
                hasher.update(&level[i + 1]);
                hasher.final(&level[next_len]);
            } else {
                level[next_len] = level[i];
            }
            next_len += 1;
        }
        len = next_len;
    }
    const hex = std.fmt.bytesToHex(level[0], .lower);
    return scratch.dupe(u8, &hex);
}

pub fn encodeBase64(scratch: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const encoded_len = std.base64.standard.Encoder.calcSize(raw.len);
    const buf = try scratch.alloc(u8, encoded_len);
    return std.base64.standard.Encoder.encode(buf, raw);
}

pub fn decodeBase64(scratch: Allocator, b64: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, b64, " \r\n\t");
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(trimmed);
    const buf = try scratch.alloc(u8, decoded_len);
    try std.base64.standard.Decoder.decode(buf, trimmed);
    return buf;
}

pub fn computeInverseSpan(scratch: Allocator, before: []const u8, after: []const u8) Allocator.Error!InverseSpan {
    const min_len = @min(before.len, after.len);
    var prefix: usize = 0;
    while (prefix < min_len and before[prefix] == after[prefix]) : (prefix += 1) {}

    var suffix: usize = 0;
    const rem_before = before.len - prefix;
    const rem_after = after.len - prefix;
    const max_suffix = @min(rem_before, rem_after);
    while (suffix < max_suffix and before[before.len - 1 - suffix] == after[after.len - 1 - suffix]) : (suffix += 1) {}

    const before_mid = before[prefix .. before.len - suffix];
    const after_len = after.len - prefix - suffix;
    return .{
        .prefix = prefix,
        .after_len = after_len,
        .before_b64 = try encodeBase64(scratch, before_mid),
    };
}

pub fn applyInverseSpan(scratch: Allocator, after: []const u8, span: InverseSpan) ![]const u8 {
    if (span.prefix > after.len or span.after_len > after.len - span.prefix) {
        return error.InvalidSpan;
    }
    const before_mid = try decodeBase64(scratch, span.before_b64);
    const suffix_start = span.prefix + span.after_len;
    return std.mem.concat(scratch, u8, &.{
        after[0..span.prefix],
        before_mid,
        after[suffix_start..],
    });
}

fn evalJson(
    scratch: Allocator,
    bridge: anytype,
    comptime T: type,
    script: []const u8,
    args_json: ?[]const u8,
) types.Result(T, types.SessionError) {
    const payload = switch (bridge.eval(scratch, script, args_json)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    const parsed = std.json.parseFromSliceLeaky(T, scratch, payload, .{ .ignore_unknown_fields = true }) catch |err| {
        return .{ .err = .{
            .code = .script_error,
            .message = std.fmt.allocPrint(scratch, "invalid session mutation payload: {s}", .{@errorName(err)}) catch "invalid session mutation payload",
        } };
    };
    return .{ .ok = parsed };
}

fn evalUnit(
    scratch: Allocator,
    bridge: anytype,
    script: []const u8,
    args_json: ?[]const u8,
) types.Result(void, types.SessionError) {
    return switch (bridge.eval(scratch, script, args_json)) {
        .ok => .{ .ok = {} },
        .err => |err| .{ .err = err },
    };
}

pub fn confirmConditional(
    scratch: Allocator,
    bridge: anytype,
    claim: []const u8,
    reason: []const u8,
) types.Result(bool, types.SessionError) {
    const args_json = std.json.stringifyAlloc(scratch, .{
        .claim = claim,
        .reason = reason,
    }, .{}) catch {
        return .{ .err = .{ .code = .invalid_argument, .message = "failed to encode conditional confirmation arguments" } };
    };
    return evalJson(scratch, bridge, bool, "session::confirm_conditional(args.claim, args.reason)", args_json);
}

pub fn getControlledState(scratch: Allocator, bridge: anytype) types.Result([]ControlledEntry, types.SessionError) {
    const payload = switch (bridge.eval(scratch, "mutation::controlled_state()", null)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, payload, .{}) catch |err| {
        return .{ .err = .{
            .code = .script_error,
            .message = std.fmt.allocPrint(scratch, "invalid controlled_state json: {s}", .{@errorName(err)}) catch "invalid controlled_state json",
        } };
    };
    if (parsed != .object) {
        return .{ .err = .{ .code = .script_error, .message = "controlled_state must be a JSON object" } };
    }
    var list = std.ArrayList(ControlledEntry).init(scratch);
    var iter = parsed.object.iterator();
    while (iter.next()) |kv| {
        const version: ?[]const u8 = switch (kv.value_ptr.*) {
            .null => null,
            .string => |s| s,
            else => return .{ .err = .{ .code = .script_error, .message = "controlled_state entry must be string or null" } },
        };
        list.append(.{ .path = kv.key_ptr.*, .version = version }) catch {
            return .{ .err = .{ .code = .limit, .message = "out of memory parsing controlled_state" } };
        };
    }
    const slice = list.toOwnedSlice() catch return .{ .err = .{ .code = .limit, .message = "out of memory parsing controlled_state" } };
    sortEntries(slice);
    return .{ .ok = slice };
}

pub fn getSeed(scratch: Allocator, bridge: anytype) types.Result([]const u8, types.SessionError) {
    return evalJson(scratch, bridge, []const u8, "mutation::seed()", null);
}

/// Probe active Session mutation tracking. Returns `null` when Session scope is absent
/// (`.unavailable` from `mutation::controlled_state`), propagating any real authorization/ledger fault.
pub fn probeSession(scratch: Allocator, bridge: anytype) types.Result(?SessionContext, types.OperationError) {
    const controlled = switch (getControlledState(scratch, bridge)) {
        .ok => |entries| entries,
        .err => |err| {
            if (err.code == .unavailable) return .{ .ok = null };
            return .{ .err = sessionToOperationError(err) };
        },
    };
    const seed = switch (getSeed(scratch, bridge)) {
        .ok => |s| s,
        .err => |err| return .{ .err = sessionToOperationError(err) },
    };
    return .{ .ok = .{ .seed = seed, .controlled = controlled } };
}

pub fn observePath(scratch: Allocator, bridge: anytype, path: []const u8) types.Result(ObservedPath, types.OperationError) {
    const args_json = std.json.stringifyAlloc(scratch, .{ .path = path }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode observe_path arguments" } };
    };
    return switch (evalJson(scratch, bridge, ObservedPath, "mutation::observe_path(args.path)", args_json)) {
        .ok => |obs| .{ .ok = obs },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}

pub fn reserveEvidence(scratch: Allocator, bridge: anytype, bytes: u64) types.Result(void, types.OperationError) {
    const args_json = std.json.stringifyAlloc(scratch, .{ .bytes = bytes }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode reserve_evidence arguments" } };
    };
    return switch (evalUnit(scratch, bridge, "mutation::reserve_evidence(args.bytes); ()", args_json)) {
        .ok => .{ .ok = {} },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}

pub fn captureEvidence(scratch: Allocator, bridge: anytype, path: []const u8, expected_sha256: []const u8) types.Result(types.EvidenceRef, types.OperationError) {
    const args_json = std.json.stringifyAlloc(scratch, .{
        .path = path,
        .expected_sha256 = expected_sha256,
    }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode capture_evidence arguments" } };
    };
    return switch (evalJson(scratch, bridge, types.EvidenceRef, "mutation::capture_evidence(args.path, args.expected_sha256)", args_json)) {
        .ok => |ref| .{ .ok = ref },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}

pub fn putEvidence(scratch: Allocator, bridge: anytype, bytes: []const u8) types.Result(types.EvidenceRef, types.OperationError) {
    const b64 = encodeBase64(scratch, bytes) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to base64-encode evidence payload" } };
    };
    const args_json = std.json.stringifyAlloc(scratch, .{
        .encoding = "base64",
        .data = b64,
    }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode put_evidence arguments" } };
    };
    return switch (evalJson(scratch, bridge, types.EvidenceRef, "mutation::put_evidence(args)", args_json)) {
        .ok => |ref| .{ .ok = ref },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}

const EvidenceChunk = struct {
    sha256: []const u8,
    total_length: u64,
    offset: u64,
    encoding: []const u8,
    data: []const u8,
    eof: bool,
};

pub fn readEvidenceAll(scratch: Allocator, bridge: anytype, ref: types.EvidenceRef) types.Result([]const u8, types.OperationError) {
    if (ref.length > 4 * 1024 * 1024) {
        return .{ .err = .{ .code = .limit, .message = "evidence blob exceeds bounded read limit" } };
    }
    var out = std.ArrayList(u8).init(scratch);
    out.ensureTotalCapacity(@intCast(ref.length)) catch {
        return .{ .err = .{ .code = .limit, .message = "out of memory allocating evidence buffer" } };
    };
    var offset: u64 = 0;
    while (true) {
        const args_json = std.json.stringifyAlloc(scratch, .{
            .sha256 = ref.sha256,
            .offset = offset,
            .max_bytes = max_evidence_chunk_bytes,
        }, .{}) catch {
            return .{ .err = .{ .code = .limit, .message = "failed to encode read_evidence arguments" } };
        };
        const chunk = switch (evalJson(scratch, bridge, EvidenceChunk, "mutation::read_evidence(args.sha256, args.offset, args.max_bytes)", args_json)) {
            .ok => |c| c,
            .err => |err| return .{ .err = sessionToOperationError(err) },
        };
        if (!std.ascii.eqlIgnoreCase(chunk.sha256, ref.sha256) or chunk.total_length != ref.length or chunk.offset != offset) {
            return .{ .err = .{ .code = .invalid_request, .message = "evidence chunk metadata mismatch" } };
        }
        if (!std.mem.eql(u8, chunk.encoding, "base64")) {
            return .{ .err = .{ .code = .invalid_request, .message = "unsupported evidence encoding" } };
        }
        const decoded = decodeBase64(scratch, chunk.data) catch {
            return .{ .err = .{ .code = .invalid_request, .message = "corrupt base64 evidence chunk" } };
        };
        if (offset + decoded.len > ref.length) {
            return .{ .err = .{ .code = .invalid_request, .message = "evidence chunk exceeded declared length" } };
        }
        out.appendSlice(decoded) catch {
            return .{ .err = .{ .code = .limit, .message = "out of memory reading evidence" } };
        };
        offset += decoded.len;
        if (chunk.eof or offset >= ref.length) break;
        if (decoded.len == 0) {
            return .{ .err = .{ .code = .invalid_request, .message = "empty non-terminal evidence chunk" } };
        }
    }
    if (out.items.len != ref.length) {
        return .{ .err = .{ .code = .invalid_request, .message = "evidence length mismatch after read" } };
    }
    const actual_hex = sha256Hex(scratch, out.items) catch {
        return .{ .err = .{ .code = .limit, .message = "out of memory verifying evidence hash" } };
    };
    if (!std.ascii.eqlIgnoreCase(actual_hex, ref.sha256)) {
        return .{ .err = .{ .code = .invalid_request, .message = "evidence SHA-256 verification failed" } };
    }
    return .{ .ok = out.items };
}

const ControlledUpdatesJson = struct {
    entries: []const ControlledEntry,

    pub fn jsonStringify(self: @This(), jws: anytype) !void {
        try jws.beginObject();
        for (self.entries) |entry| {
            try jws.objectField(entry.path);
            try jws.write(entry.version);
        }
        try jws.endObject();
    }
};

pub fn registerIntent(
    scratch: Allocator,
    bridge: anytype,
    paths: []const []const u8,
    before_sha256: []const u8,
    batch_before_root: ?[]const u8,
    evidence: []const types.EvidenceRef,
) types.Result(void, types.OperationError) {
    const Payload = struct {
        paths: []const []const u8,
        before_sha256: []const u8,
        batch_before_root: ?[]const u8,
        evidence: []const types.EvidenceRef,

        pub fn jsonStringify(self: @This(), jws: anytype) !void {
            try jws.beginObject();
            try jws.objectField("paths");
            try jws.write(self.paths);
            try jws.objectField("before_sha256");
            try jws.write(self.before_sha256);
            if (self.batch_before_root) |root| {
                try jws.objectField("batch_before_root");
                try jws.write(root);
            }
            try jws.objectField("evidence");
            try jws.write(self.evidence);
            try jws.endObject();
        }
    };
    const args_json = std.json.stringifyAlloc(scratch, Payload{
        .paths = paths,
        .before_sha256 = before_sha256,
        .batch_before_root = batch_before_root,
        .evidence = evidence,
    }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode register_intent arguments" } };
    };
    return switch (evalUnit(scratch, bridge, "mutation::register_intent(args); ()", args_json)) {
        .ok => .{ .ok = {} },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}

pub fn submitCheckpoint(
    scratch: Allocator,
    bridge: anytype,
    before_sha256: []const u8,
    after_sha256: []const u8,
    batch_before_root: ?[]const u8,
    batch_after_root: ?[]const u8,
    controlled_updates: []const ControlledEntry,
    evidence: []const types.EvidenceRef,
) types.Result(void, types.OperationError) {
    const Payload = struct {
        before_sha256: []const u8,
        after_sha256: []const u8,
        batch_before_root: ?[]const u8,
        batch_after_root: ?[]const u8,
        controlled_updates: ControlledUpdatesJson,
        evidence: []const types.EvidenceRef,

        pub fn jsonStringify(self: @This(), jws: anytype) !void {
            try jws.beginObject();
            try jws.objectField("before_sha256");
            try jws.write(self.before_sha256);
            try jws.objectField("after_sha256");
            try jws.write(self.after_sha256);
            if (self.batch_before_root) |root| {
                try jws.objectField("batch_before_root");
                try jws.write(root);
            }
            if (self.batch_after_root) |root| {
                try jws.objectField("batch_after_root");
                try jws.write(root);
            }
            try jws.objectField("controlled_updates");
            try jws.write(self.controlled_updates);
            try jws.objectField("evidence");
            try jws.write(self.evidence);
            try jws.endObject();
        }
    };
    const args_json = std.json.stringifyAlloc(scratch, Payload{
        .before_sha256 = before_sha256,
        .after_sha256 = after_sha256,
        .batch_before_root = batch_before_root,
        .batch_after_root = batch_after_root,
        .controlled_updates = .{ .entries = controlled_updates },
        .evidence = evidence,
    }, .{}) catch {
        return .{ .err = .{ .code = .limit, .message = "failed to encode submit_checkpoint arguments" } };
    };
    return switch (evalUnit(scratch, bridge, "mutation::submit_checkpoint(args); ()", args_json)) {
        .ok => .{ .ok = {} },
        .err => |err| .{ .err = sessionToOperationError(err) },
    };
}
