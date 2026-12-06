//! Zig-native values for CoMux (`agent@0.11.0` + `host/process@0.2.0`).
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

test "CoMux process records preserve wasm32 canonical ABI layout" {
    const expect = agent_abi.layout.expect;
    try expect(ProcessHandle, 16, 8);
    try expect(ProcessStatus, 32, 8);
    try expect(Result(ProcessHandle, HostError), 24, 8);
    try expect(Result(ProcessStatus, HostError), 40, 8);
    try expect(ProcessSpec, 44, 4);
}
