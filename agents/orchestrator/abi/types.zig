//! Zig-native values for Orchestrator (`agent@0.11.0` + `microcrab:mcp/client@0.1.0`).
//! Keep record fields and variant cases in exact WIT declaration order.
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

pub const ErrorCode = enum {
    invalid_request,
    unsupported,
    denied,
    auth_failed,
    discovery_failed,
    http_status,
    protocol_error,
    timeout,
    cancelled,
    limit,
    closed,
    io,
};

pub const McpError = struct {
    code: ErrorCode,
    status: ?u16,
    message: []const u8,
    retryable: bool,
};

pub const HttpConfig = struct {
    endpoint: []const u8,
    protocol_version: ?[]const u8 = null,
    timeout_ms: ?u32 = null,
    max_response_bytes: ?u32 = null,
};

pub const EnvEntry = struct {
    key: []const u8,
    value: []const u8,
};

pub const StdioConfig = struct {
    program: []const u8,
    args: []const []const u8 = &.{},
    cwd: ?[]const u8 = null,
    env: []const EnvEntry = &.{},
    timeout_ms: ?u32 = null,
    max_response_bytes: ?u32 = null,
};

pub const TransportConfig = union(enum) {
    streamable_http: HttpConfig,
    stdio: StdioConfig,
};

pub const HeaderTokenAuth = struct {
    header_name: []const u8,
    prefix: ?[]const u8 = null,
    token: []const u8,
};

pub const OAuthClientConfig = struct {
    client_id: []const u8,
    client_secret: []const u8,
    token_endpoint: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},
    resource: ?[]const u8 = null,
};

pub const AuthConfig = union(enum) {
    none: void,
    header_token: HeaderTokenAuth,
    oauth_client_credentials: OAuthClientConfig,
};

pub const ConnectSpec = struct {
    transport: TransportConfig,
    auth: AuthConfig,
    client_name: []const u8,
    client_version: []const u8,
};

pub const SessionInfo = struct {
    connection_id: []const u8,
    protocol_version: []const u8,
    mcp_session_id: ?[]const u8,
    server_info_json: []const u8,
    capabilities_json: []const u8,
};

test "Orchestrator MCP records preserve wasm32 canonical ABI layout" {
    const expect = agent_abi.layout.expect;
    try expect(ErrorCode, 1, 1);
    try expect(?u16, 4, 2);
    try expect(McpError, 20, 4);
    try expect(HttpConfig, 36, 4);
    try expect(EnvEntry, 16, 4);
    try expect(StdioConfig, 52, 4);
    try expect(TransportConfig, 56, 4);
    try expect(HeaderTokenAuth, 28, 4);
    try expect(OAuthClientConfig, 48, 4);
    try expect(AuthConfig, 52, 4);
    try expect(ConnectSpec, 124, 4);
    try expect(SessionInfo, 44, 4);
    try expect(Result(SessionInfo, McpError), 48, 4);
    try expect(Result([]const u8, McpError), 24, 4);
    try expect(Result(void, McpError), 24, 4);
}
