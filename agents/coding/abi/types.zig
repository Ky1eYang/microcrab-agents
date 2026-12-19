//! Zig-native values for the Core-owned Coding world (shared agent types + Host/tool DTOs).
const agent_abi = @import("agent_abi");
const shared = agent_abi.types;

pub const Result = shared.Result;
pub const ToolFailure = shared.ToolFailure;
pub const MediaAttachment = shared.MediaAttachment;
pub const FinalOutput = shared.FinalOutput;
pub const InitError = shared.InitError;
pub const InitResult = shared.InitResult;
pub const DescribeResult = shared.DescribeResult;
pub const CommunicationError = shared.CommunicationError;
pub const SessionError = shared.SessionError;
pub const CallFacts = shared.CallFacts;
pub const OperationError = shared.OperationError;
pub const HostError = shared.HostError;
pub const TravelDirection = shared.TravelDirection;
pub const TravelInvocation = shared.TravelInvocation;
pub const EvidenceRef = shared.EvidenceRef;
pub const TravelRequest = shared.TravelRequest;
pub const TravelFailure = shared.TravelFailure;
pub const TravelResult = shared.TravelResult;
pub const LifecycleFailure = shared.LifecycleFailure;
pub const TurnCompletionEvent = shared.TurnCompletionEvent;
pub const SlashVisibility = shared.SlashVisibility;
pub const SlashArgSpec = shared.SlashArgSpec;
pub const SlashCommandSpec = shared.SlashCommandSpec;
pub const SlashRequest = shared.SlashRequest;
pub const SlashDirectOutput = shared.SlashDirectOutput;
pub const SlashContinueLlm = shared.SlashContinueLlm;
pub const SlashExecution = shared.SlashExecution;

// --- microcrab:host/fs@0.2.0 types ---
pub const FileKind = enum { file, directory, symlink, other };
pub const OpenFlags = struct {
    read: bool = false,
    write: bool = false,
    create: bool = false,
    truncate: bool = false,
    append: bool = false,
    exclusive: bool = false,

    pub fn bits(self: OpenFlags) u32 {
        var mask: u32 = 0;
        if (self.read) mask |= 1 << 0;
        if (self.write) mask |= 1 << 1;
        if (self.create) mask |= 1 << 2;
        if (self.truncate) mask |= 1 << 3;
        if (self.append) mask |= 1 << 4;
        if (self.exclusive) mask |= 1 << 5;
        return mask;
    }
};
pub const FileMeta = struct { kind: FileKind, size: u64, modified_ms: ?u64 };
pub const DirEntry = struct { name: []const u8, kind: FileKind };
pub const ListOptions = struct { recursive: bool = false, include_hidden: bool = false };
pub const FileHandle = struct { id: u64 };

// --- microcrab:host/process@0.2.0 types ---
pub const ProcessHandle = struct { id: u64, pid: ?u32 };
pub const ProcessSignal = enum { term, kill, int, hup, usr1, usr2 };
pub const PtySize = struct { rows: u16, cols: u16 };
pub const CaptureMode = enum { pipes, private_bytes };
pub const EnvEntry = struct { key: []const u8, value: []const u8 };
pub const ProcessSpec = struct {
    program: []const u8,
    args: []const []const u8,
    cwd: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    pty: ?PtySize = null,
    capture: CaptureMode = .pipes,
    detach_descendants: bool = false,
};
pub const ExitStatus = struct { code: ?i32, signal: ?ProcessSignal };
pub const ProcessState = union(enum) { running: void, exited: ExitStatus, failed: []const u8 };
pub const ProcessStatus = struct { pid: ?u32, state: ProcessState, elapsed_s: f64 };

// --- Guest-internal tool DTOs (implemented over host/fs@0.2.0) ---
pub const ReadRequest = struct { path: []const u8, offset_line: u64, max_lines: u64, max_bytes: u64 };
pub const ReadOutput = struct {
    content: []const u8,
    start_line: u64,
    next_line: ?u64,
    truncated: bool,
    version: []const u8,
};
pub const WritePrecondition = union(enum) { missing: void, version: []const u8 };
pub const WriteRequest = struct {
    path: []const u8,
    content: []const u8,
    precondition: WritePrecondition,
};
pub const WriteOutput = struct { version: []const u8, bytes: u64 };
pub const DeleteRequest = struct { path: []const u8, expected_version: []const u8 };
pub const MoveRequest = struct {
    path: []const u8,
    destination: []const u8,
    expected_version: []const u8,
    content: []const u8,
};
pub const FileMutation = union(enum) { write: WriteRequest, delete: DeleteRequest, move: MoveRequest };
pub const MutationOutput = struct {
    version: ?[]const u8,
    bytes: u64,
    source_removed: bool,
    destination_written: bool,
    diagnostic: ?[]const u8,
};
pub const GlobRequest = struct {
    root: []const u8,
    pattern: []const u8,
    include_hidden: bool,
    include_directories: bool,
    max_results: u64,
};
pub const GlobEntry = struct { path: []const u8, kind: enum { file, directory, symlink } };
pub const GlobScanIncomplete = struct {
    reason: enum { entries, bytes },
    limit: usize,
    /// Lower bound, including the first omitted entry or byte.
    observed: usize,
    guidance: []const u8 = "Narrow root or use a literal directory prefix. Unexamined paths may still match.",
};
pub const GlobOutput = struct {
    entries: []const GlobEntry,
    truncated: bool,
    scan_incomplete: ?GlobScanIncomplete = null,
};
pub const GrepRequest = struct {
    root: []const u8,
    pattern: []const u8,
    include_glob: ?[]const u8,
    case_sensitive: bool,
    literal: bool,
    max_matches: u64,
    max_bytes: u64,
};
pub const GrepMatch = struct { path: []const u8, line: u64, text: []const u8 };
pub const GrepOutput = struct { matches: []const GrepMatch, truncated: bool };

test "Coding host records preserve wasm32 canonical ABI layout" {
    const expect = agent_abi.layout.expect;
    try expect(FileKind, 1, 1);
    try expect(FileMeta, 32, 8);
    try expect(DirEntry, 12, 4);
    try expect(FileHandle, 8, 8);
    try expect(Result(FileMeta, HostError), 40, 8);
    try expect(Result([]const DirEntry, HostError), 16, 4);
    try expect(Result(FileHandle, HostError), 24, 8);
    try expect(Result([]const u8, HostError), 16, 4);
    try expect(Result(u32, HostError), 16, 4);
    try expect(Result(void, HostError), 16, 4);
    try expect(ProcessHandle, 16, 8);
    try expect(ProcessStatus, 32, 8);
    try expect(Result(ProcessHandle, HostError), 24, 8);
    try expect(Result(ProcessStatus, HostError), 40, 8);
    try expect(Result(?[]const u8, HostError), 16, 4);
    try expect(ProcessSpec, 44, 4);
}
