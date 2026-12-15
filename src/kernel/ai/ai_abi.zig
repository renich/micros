// MicrOS (µOS) AI Assistant and Tool Call Native ABI Bindings
// SPEC-TECH-AI-001: Exposes inference, tool dispatch, and code extraction syscalls to Macros.
// Zero libc, freestanding, capability-gated.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const vm_mod = @import("../../macros/vm.zig");
const VM = vm_mod.VM;
const ai_mod = @import("../ai.zig");
const cap_mod = @import("../cap/capability.zig");
const actor_mod = @import("../actor.zig");
const serial = @import("../serial.zig");
const aid_mod = @import("../../userland/aid/aid.zig");
const ring_mod = @import("../ipc/ring.zig");
const tls_stream_mod = @import("../net/tls_stream.zig");
const net_abi_mod = @import("../net/net_abi.zig");

pub const AiContext = struct {
    ai_inference_fn: ?*const fn (prompt_ptr: [*]const u8, prompt_len: usize, out_ptr: [*]u8, out_len: usize) callconv(.c) usize = null,
    spawn_code_fn: ?*const fn (allocator: std.mem.Allocator, name: []const u8, source: []const u8) anyerror!u32 = null,
    grant_cap_fn: ?*const fn (target_actor: u32, source_slot: u32, rights_mask: u16) anyerror!bool = null,
    cas_put_fn: ?*const fn (data: []const u8, out_hex: *[64]u8) anyerror!void = null,
    cas_get_fn: ?*const fn (hex_hash: []const u8, out_buf: []u8) anyerror!usize = null,
    telemetry_fn: ?*const fn () ai_mod.tools.TelemetrySnapshot = null,
    bundle_read_fn: ?*const fn (name: []const u8) ?[]const u8 = null,
    bundle_list_fn: ?*const fn (prefix: []const u8, out_buf: []u8) usize = null,
    current_actor_fn: ?*const fn () ?*actor_mod.Actor = null,
    supervisor: *actor_mod.Actor = undefined,
    check_auth_fn: ?*const fn (cap_type: cap_mod.CapType, rights: u16) bool = null,
};

var owned_daemon: ?aid_mod.AiDaemon = null;
var owned_tls_adapter: tls_stream_mod.TcpStreamAdapter = undefined;
/// Stack the TLS adapter is currently bound to. Adapter init resets any
/// in-flight TLS session, so refresh must rebind only on stack change.
var bound_stack: @TypeOf(net_abi_mod.getStack()) = null;
var owned_req_ring = ring_mod.SpscRingBuffer.init();
var owned_resp_ring = ring_mod.SpscRingBuffer.init();

pub fn initDaemon(allocator: std.mem.Allocator, cfg: ai_mod.provider.ProviderConfig) void {
    if (owned_daemon != null) return;
    const ipc_cap = cap_mod.Capability{
        .cap_type = .ipc_ring,
        .rights = cap_mod.Rights.ALL,
        .object_id = 1,
        .data_addr = @intFromPtr(&owned_req_ring),
        .data_size = @sizeOf(ring_mod.SpscRingBuffer),
    };
    owned_daemon = aid_mod.AiDaemon.init(allocator, cfg, net_abi_mod.getOwnedDaemon(), ipc_cap);
    const daemon = &(owned_daemon orelse return);
    daemon.setRings(&owned_req_ring, &owned_resp_ring);
    refreshNetRefs(daemon);
}

pub fn deinitDaemon() void {
    owned_daemon = null;
    bound_stack = null;
}

pub fn getOwnedDaemon() ?*aid_mod.AiDaemon {
    if (owned_daemon) |*daemon| return daemon;
    return null;
}

/// Re-point the daemon at the net stack's current daemon/stack. A
/// deinit+init cycle on net_abi replaces both; cached pointers from
/// ai init time would otherwise dangle into freed stack state.
fn refreshNetRefs(daemon: *aid_mod.AiDaemon) void {
    daemon.net_daemon = net_abi_mod.getOwnedDaemon();
    if (net_abi_mod.getStack()) |st| {
        // Rebind only when the stack identity changed (or first bind).
        // Unconditional init would wipe tls_client/connected and stream
        // offsets on every serviceWorker tick mid-handshake.
        if (daemon.tls_adapter == null or bound_stack != @as(@TypeOf(bound_stack), st)) {
            owned_tls_adapter.init(st);
            bound_stack = st;
        }
        daemon.tls_adapter = &owned_tls_adapter;
    } else {
        daemon.tls_adapter = null;
        bound_stack = null;
    }
}

pub fn processClientIpc() usize {
    var daemon = &(owned_daemon orelse return 0);
    refreshNetRefs(daemon);
    return daemon.processClientIpc();
}

pub fn dispatchPrompt(prompt_ptr: [*]const u8, prompt_len: usize, out_ptr: [*]u8, out_len: usize) callconv(.c) usize {
    if (owned_daemon) |*daemon| {
        refreshNetRefs(daemon);
        return daemon.dispatchPrompt(prompt_ptr[0..prompt_len], out_ptr[0..out_len]);
    }
    return ai_mod.mock.generateResponse(prompt_ptr[0..prompt_len], out_ptr[0..out_len]) catch 0;
}

var active_ai_ctx: ?*AiContext = null;
var ai_prompt_resp_buf: [16384]u8 = undefined;
var ai_tool_scratch: [8192]u8 = undefined;
var ai_tool_res_buf: [16384]u8 = undefined;
var ai_tool_storage_buf: [16384]u8 = undefined;

pub fn setAiContext(ctx: *AiContext) void {
    active_ai_ctx = ctx;
}

pub fn clearAiContext() void {
    active_ai_ctx = null;
}

pub fn nativeSysAiPrompt(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    const ctx = active_ai_ctx orelse return error.NoContext;
    if (ctx.check_auth_fn) |check_fn| {
        if (!check_fn(.network_device, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    }
    const infer_fn = ctx.ai_inference_fn orelse return error.NoAiHandler;
    const prompt = args[0].string;
    const len = infer_fn(prompt.ptr, prompt.len, &ai_prompt_resp_buf, ai_prompt_resp_buf.len);
    if (len == 0) return Value{ .string = "" };

    if (aid_mod.extractCodeBlock(ai_prompt_resp_buf[0..len], &ai_tool_scratch)) |code_len| {
        const duped = try vm.gcAllocator().dupe(u8, ai_tool_scratch[0..code_len]);
        return Value{ .string = duped };
    }

    const duped = try vm.gcAllocator().dupe(u8, ai_prompt_resp_buf[0..len]);
    return Value{ .string = duped };
}

pub fn nativeSysAiToolCall(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    const resp = args[0].string;
    const ctx = active_ai_ctx orelse return error.NoContext;

    const call = ai_mod.tool_parser.extractToolCall(resp, &ai_tool_scratch) orelse {
        return Value{ .string = "" };
    };

    const caller = if (ctx.current_actor_fn) |get_fn| (get_fn() orelse return error.PermissionDenied) else ctx.supervisor;
    const disp_ctx = ai_mod.dispatcher.DispatcherContext{
        .spawn_fn = ctx.spawn_code_fn,
        .grant_fn = ctx.grant_cap_fn,
        .cas_put_fn = ctx.cas_put_fn,
        .cas_get_fn = ctx.cas_get_fn,
        .telemetry_fn = ctx.telemetry_fn,
        .bundle_read_fn = ctx.bundle_read_fn,
        .bundle_list_fn = ctx.bundle_list_fn,
    };
    const disp = ai_mod.dispatcher.ToolDispatcher.init(
        caller.cspace,
        vm.allocator,
        disp_ctx,
        &ai_tool_storage_buf,
    );

    const result = disp.dispatch(call);
    const len = ai_mod.tool_parser.formatResultJson(result, &ai_tool_res_buf) catch |err| blk: {
        serial.writeString("[kernel] formatResultJson error: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        const fallback = "{\"status\":\"error\",\"message\":\"result buffer overflow\"}";
        @memcpy(ai_tool_res_buf[0..fallback.len], fallback);
        break :blk fallback.len;
    };
    const duped = try vm.gcAllocator().dupe(u8, ai_tool_res_buf[0..len]);
    return Value{ .string = duped };
}

test "ai abi daemon ownership fails closed offline" {
    defer deinitDaemon();

    try std.testing.expectEqual(@as(?*aid_mod.AiDaemon, null), getOwnedDaemon());
    try std.testing.expectEqual(@as(usize, 0), processClientIpc());

    const cfg = ai_mod.provider.ProviderConfig{
        .provider_type = ai_mod.provider.parseProviderType("mock"),
        .endpoint = "",
        .port = 0,
        .use_tls = false,
        .model = "",
        .api_key = "",
        .thinking_level = "",
    };
    initDaemon(std.testing.allocator, cfg);
    try std.testing.expect(getOwnedDaemon() != null);
    try std.testing.expectEqual(@as(usize, 0), processClientIpc());

    var out_buf: [4096]u8 = undefined;
    const prompt = "hello";
    const written = dispatchPrompt(prompt.ptr, prompt.len, &out_buf, out_buf.len);
    try std.testing.expect(written > 0);
}
