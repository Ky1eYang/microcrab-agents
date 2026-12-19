//! Shared Zig-native WIT types across MicroCrab Agents (no Coding-specific Host DTOs).
//! Keep record fields and variant cases in WIT order: the canonical encoder
//! uses declaration order, independently of Zig's in-memory representation.

pub fn Result(comptime Ok: type, comptime Err: type) type {
    return union(enum) { ok: Ok, err: Err };
}

pub const ToolFailure = struct {
    kind: enum { failed, timeout, cancelled },
    code: []const u8,
    message: []const u8,
    retryable: bool,
};

// A resource-table index is not the same as a Host process identity.
// Keep the two Agent resource transfer modes distinct at the Zig boundary.
pub const BorrowedBuffer = struct { index: u32 };
pub const OwnedBuffer = struct {
    index: ?u32,

    pub fn borrow(self: *const OwnedBuffer) BorrowedBuffer {
        return .{ .index = self.index orelse @trap() };
    }

    pub fn take(self: *OwnedBuffer) OwnedBuffer {
        const index = self.index orelse @trap();
        self.index = null;
        return .{ .index = index };
    }
};

pub const AttachmentType = enum { image, audio, video, binary };
pub const MediaAttachment = struct {
    attachment_type: AttachmentType,
    media_type: []const u8,
    data: []const u8,
};
pub const FinalOutput = struct {
    content: []const u8,
    failure: ?ToolFailure = null,
    attachments: []const MediaAttachment = &.{},
};
pub const BufferedOutput = struct { output: OwnedBuffer, include_initial: bool };
pub const ToolOutput = union(enum) { final: FinalOutput, buffered: BufferedOutput };
pub const ContentKind = union(enum) { text: void, bytes: []const u8 };
pub const OutputChannel = struct {
    name: []const u8,
    kind: ContentKind,

    pub fn text(name: []const u8) OutputChannel {
        return .{ .name = name, .kind = .{ .text = {} } };
    }
};
pub const ProcessSource = enum { raw_pipes, shell_text };
pub const DriverStep = struct { state: []const u8, wake_after_ms: u64, finished: bool };
pub const InitError = struct { code: []const u8, message: []const u8 };
pub const InitResult = union(enum) { ready: void, failed: InitError };
pub const DescribeResult = Result([]const u8, []const u8);
pub const InvokeResult = Result(ToolOutput, ToolFailure);
pub const DriveResult = Result(DriverStep, ToolFailure);
pub const CommunicationError = struct {
    code: enum { absent, unavailable, rejected, cancelled },
    message: []const u8,
};
pub const SessionError = struct {
    code: enum { absent, unavailable, denied, invalid_argument, limit, cancelled, script_error },
    message: []const u8,
};
pub const CallFacts = struct {
    session_id: []const u8,
    admitted_mode: ?[]const u8,
    observed_at_unix_ms: u64,
};

pub const OperationError = struct {
    code: enum { denied, invalid_request, unsupported, conflict, limit, cancelled, timeout, io },
    message: []const u8,
};
pub const HostError = struct {
    category: enum { not_found, permission, timeout, cancelled, conflict, unsupported, io },
    retryable: bool,
    message: []const u8,
};

pub const TravelDirection = enum { undo, redo };
pub const TravelInvocation = struct {
    epoch_id: u64,
    turn_id: u64,
    round_id: u64,
    call_id: []const u8,
    tool_name: []const u8,
};
pub const EvidenceRef = struct {
    sha256: []const u8,
    length: u64,
};
pub const TravelRequest = struct {
    direction: TravelDirection,
    invocation: TravelInvocation,
    arguments_json: []const u8,
    result_json: []const u8,
    before_sha256: []const u8,
    after_sha256: []const u8,
    evidence: []const EvidenceRef,
};
pub const TravelFailure = struct {
    code: []const u8,
    message: []const u8,
};
pub const TravelResult = Result(void, TravelFailure);

pub const CompactTrigger = enum { user, auto, self_triggered };
pub const EpochReason = enum { compact, rollback, environment_refresh, protocol_change, initial };
pub const CompactSummaryEvent = struct {
    trigger: CompactTrigger,
    summary: []const u8,
    instructions: ?[]const u8,
    hint_json: ?[]const u8,
};
pub const EnterEpochEvent = struct {
    epoch_id: u64,
    reason: EpochReason,
};
pub const SessionRestoredEvent = struct {
    epoch_id: u64,
};
pub const SessionCloseEvent = struct {
    epoch_id: u64,
};
pub const TurnOrigin = enum { user, framework, agent, external };
pub const TurnStartedEvent = struct {
    epoch_id: u64,
    turn_id: u64,
    origin: TurnOrigin,
};
pub const TurnSettlement = enum { completed, cancelled, failed, budget_ended };
pub const TurnEndedEvent = struct {
    epoch_id: u64,
    turn_id: u64,
    outcome: TurnSettlement,
};
pub const TurnCompletionEvent = struct {
    epoch_id: u64,
    turn_id: u64,
};
pub const ModeChangedEvent = struct {
    from_mode: ?[]const u8,
    to_mode: []const u8,
};
pub const LifecycleEvent = union(enum) {
    after_compact_summary: CompactSummaryEvent,
    before_enter_epoch: EnterEpochEvent,
    on_session_restored: SessionRestoredEvent,
    before_session_close: SessionCloseEvent,
    on_turn_ended: TurnEndedEvent,
    on_mode_changed: ModeChangedEvent,
    before_turn_complete: TurnCompletionEvent,
    on_turn_started: TurnStartedEvent,
};
pub const CompactDecision = struct {
    summary: ?[]const u8 = null,
};
pub const LifecycleOutcome = union(enum) {
    ack: void,
    compact: CompactDecision,
};
pub const LifecycleFailure = struct {
    code: []const u8,
    message: []const u8,
};
pub const LifecycleResult = Result(LifecycleOutcome, LifecycleFailure);

pub const SlashVisibility = enum { ephemeral, recorded };
pub const SlashArgSpec = struct {
    name: []const u8,
    description: []const u8,
    required: bool,
};
pub const SlashCommandSpec = struct {
    name: []const u8,
    description: []const u8,
    usage: []const u8,
    args: []const SlashArgSpec,
    allow_while_busy: bool,
};
pub const SlashRequest = struct {
    name: []const u8,
    raw_args: []const u8,
    epoch_id: u64,
    turn_id: u64,
    session_busy: bool,
    has_user_input: bool,
    batch_index: u32,
    batch_len: u32,
};
pub const SlashDirectOutput = struct {
    content: []const u8,
    visibility: SlashVisibility,
};
pub const SlashContinueLlm = struct {
    prompt: []const u8,
    preamble: ?[]const u8 = null,
};
pub const SlashExecution = union(enum) {
    direct_output: SlashDirectOutput,
    continue_with_llm: SlashContinueLlm,
    rejected: []const u8,
};
