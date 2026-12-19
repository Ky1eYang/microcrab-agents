//! Shared payload transfer for the maintained stackful Agent entrypoints.
const std = @import("std");
const types = @import("agent_types.zig");
const codec = @import("codec.zig");
const wire = @import("imports.zig");
const legacy = @import("async_abi.zig").wasm;

pub fn ForVersion(comptime version: []const u8) type {
    return struct {
        pub const framed_export = "[async-lift-stackful]microcrab:agent/framed-invoke@" ++ version ++ "#invoke-framed";
        const content_module = "microcrab:agent/tool-content@" ++ version;
        const frame_size = 64 * 1024;
        const TransferError = enum { unavailable, invalid, limit, cancelled };
        const returnFramed = wire.function(
            @typeInfo(@TypeOf(&legacy.@"[task-return]invoke")).Pointer.child,
            "[export]microcrab:agent/framed-invoke@" ++ version,
            "[task-return]invoke-framed",
        );

        pub const Invocation = struct {
            /// The existing inline entrypoint supplies no borrowed resource.
            call: ?u32 = null,

            pub fn readArguments(self: @This(), scratch: std.mem.Allocator) types.Result([]const u8, types.ToolFailure) {
                const call = self.call orelse unreachable;
                const read = wire.function(fn (u32, u32, u32) callconv(.C) void, content_module, "read-arguments");
                // Read the canonical list in place and release each Host allocation after copying.
                const ReadResult = types.Result([]const u8, TransferError);
                var arguments = std.ArrayListUnmanaged(u8){};
                while (true) {
                    var result: [12]u8 align(4) = undefined;
                    read(call, frame_size, codec.pointer(&result));
                    switch (result[0]) {
                        0 => {},
                        1 => return .{ .err = transferFailure("read arguments", std.meta.intToEnum(TransferError, result[4]) catch @trap()) },
                        else => @trap(),
                    }
                    comptime std.debug.assert(@import("layout.zig").of(ReadResult).size == 12);
                    const ptr = std.mem.readInt(u32, result[4..8], .little);
                    const len = std.mem.readInt(u32, result[8..12], .little);
                    defer codec.releaseInput(ptr, len);
                    if (len == 0) break;
                    if (len > frame_size) return .{ .err = transferFailure("read arguments", .limit) };
                    arguments.appendSlice(scratch, codec.view(ptr, len)) catch return .{ .err = .{
                        .kind = .failed,
                        .code = "out_of_memory",
                        .message = "Out of memory reading invocation arguments.",
                        .retryable = false,
                    } };
                }
                if (!std.unicode.utf8ValidateSlice(arguments.items)) return .{ .err = .{
                    .kind = .failed,
                    .code = "invalid_argument_encoding",
                    .message = "Invocation arguments must be UTF-8.",
                    .retryable = false,
                } };
                return .{ .ok = arguments.items };
            }

            pub fn returnInvokeError(self: @This(), kind: u32, code: []const u8, message: []const u8, retryable: bool) void {
                if (self.call) |call| {
                    dropBorrow(call);
                    legacy.returnInvokeErrorTo(returnFramed, kind, code, message, retryable);
                } else {
                    legacy.returnInvokeError(kind, code, message, retryable);
                }
            }

            pub fn returnFailure(self: @This(), failure: types.ToolFailure) void {
                self.returnInvokeError(@intFromEnum(failure.kind), failure.code, failure.message, failure.retryable);
            }

            pub fn returnInvokeFinal(self: @This(), content: []const u8) void {
                self.returnInvokeFinalWithFailure(content, null);
            }

            pub fn returnInvokeFinalWithFailure(self: @This(), content: []const u8, failure: ?types.ToolFailure) void {
                const call = self.call orelse return legacy.returnInvokeFinalWithFailure(content, failure);
                var remaining = content;
                while (remaining.len != 0) {
                    const frame = remaining[0..@min(remaining.len, frame_size)];
                    if (writeText(call, frame)) |err| return self.returnFailure(transferFailure("write result", err));
                    remaining = remaining[frame.len..];
                }
                dropBorrow(call);
                if (failure) |f| {
                    const code = wire.slice(f.code);
                    const message = wire.slice(f.message);
                    returnFramed(0, 0, 1, @intFromEnum(f.kind), code[0], code[1], message[0], message[1], @intFromBool(f.retryable), 0, 0, 0, 0, 0);
                } else {
                    returnFramed(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
                }
            }

            pub fn returnInvokeProcessJob(
                self: @This(),
                handle_id: u64,
                pid: ?u32,
                initial_stdout: []const u8,
                initial_stderr: []const u8,
                truncated: bool,
                include_initial: bool,
                private_media_type: ?[]const u8,
            ) void {
                legacy.returnInvokeProcessJobTo(self.jobReturn(), handle_id, pid, initial_stdout, initial_stderr, truncated, include_initial, private_media_type);
            }

            pub fn returnInvokeStreamJob(self: @This(), initial: []const u8, events: u32, terminal: u32) void {
                legacy.returnInvokeStreamJobTo(self.jobReturn(), initial, events, terminal);
            }

            fn jobReturn(self: @This()) @TypeOf(returnFramed) {
                const call = self.call orelse return &legacy.@"[task-return]invoke";
                dropBorrow(call);
                return returnFramed;
            }
        };

        fn dropBorrow(call: u32) void {
            const drop = wire.function(fn (u32) callconv(.C) void, content_module, "[resource-drop]invocation");
            drop(call);
        }

        fn writeText(call: u32, frame: []const u8) ?TransferError {
            const write = wire.function(fn (u32, u32, u32, u32, u32, u32) callconv(.C) void, content_module, "write-result");
            const bytes = wire.slice(frame);
            const outcome = wire.call(types.Result(void, TransferError), std.heap.wasm_allocator, write, .{ call, @as(u32, 0), bytes[0], bytes[1], @as(u32, 0) });
            return switch (outcome) {
                .ok => null,
                .err => |err| err,
            };
        }

        fn transferFailure(comptime action: []const u8, err: TransferError) types.ToolFailure {
            return .{
                .kind = if (err == .cancelled) .cancelled else .failed,
                .code = @tagName(err),
                .message = switch (err) {
                    .unavailable => "Unable to " ++ action ++ ": payload transfer unavailable.",
                    .invalid => "Unable to " ++ action ++ ": invalid payload transfer.",
                    .limit => "Unable to " ++ action ++ ": payload transfer limit exceeded.",
                    .cancelled => "Unable to " ++ action ++ ": payload transfer cancelled.",
                },
                .retryable = false,
            };
        }
    };
}

const v0132 = ForVersion("0.13.2");
pub const v0133 = ForVersion("0.13.3");
pub const framed_export = v0132.framed_export;
pub const Invocation = v0132.Invocation;
