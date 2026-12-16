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
const bulk_mod = @import("../../libmicros/bulk.zig");
const fiber_mod = @import("../../macros/fiber.zig");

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

// Excised daemon boundary: the LLM provider clients, TLS transport,
// and prompt dispatch now live in the Ring-3 aid daemon
// (src/ring3_aid_main.zig), configured at spawn from the kernel
// build config. dispatchPrompt is a fail-closed bulk bridge (kind 1
// prompt -> text); tool-call parsing/dispatch below stays kernel-side
// mechanism because it invokes substrate spawn/CAS/grant services.
pub var pending_cfg: ?ai_mod.provider.ProviderConfig = null;

pub fn initDaemon(allocator: std.mem.Allocator, cfg: ai_mod.provider.ProviderConfig) void {
    _ = allocator;
    pending_cfg = cfg;
}

pub fn deinitDaemon() void {
    pending_cfg = null;
}

pub fn getOwnedDaemon() ?*aid_mod.AiDaemon {
    return null;
}

pub fn processClientIpc() usize {
    return 0;
}

const BRIDGE_MAX: usize = 16392;

var bridge_req_counter: std.atomic.Value(u16) = std.atomic.Value(u16).init(1);
var bridge_reply_rx = bulk_mod.Reassembler{};
var bridge_req_buf: [BRIDGE_MAX]u8 = undefined;
var bridge_reply_buf: [BRIDGE_MAX]u8 = undefined;

fn bridgeBulkSend(dest: u32, msg_id: u16, payload: []const u8) bool {
    var offset: usize = 0;
    while (offset < payload.len) {
        const end = @min(offset + bulk_mod.CHUNK_DATA_MAX, payload.len);
        var frame: [bulk_mod.FRAME_PAYLOAD_MAX]u8 = undefined;
        const flen = bulk_mod.encodeChunk(
            &frame,
            msg_id,
            @intCast(offset),
            @intCast(payload.len),
            payload[offset..end],
        );
        if (!ring_mod.sendToActor(dest, frame[0..flen])) return false;
        offset = end;
    }
    return true;
}

const BridgePoll = union(enum) { pending, failed, complete: usize };

fn bridgePollReply(mailbox: u32, req_id: u16, out: []u8) BridgePoll {
    var frame: ring_mod.MessageFrame = undefined;
    if (!ring_mod.recvFromSlot(mailbox, &frame)) return .pending;
    const n: usize = @min(frame.payload_len, frame.payload.len);
    const p = frame.payload[0..n];
    if (n == 0 or p[0] != bulk_mod.BULK_KIND) return .pending;
    if (bridge_reply_rx.feed(p, &bridge_reply_buf) != .complete) return .pending;
    const reply = bridge_reply_buf[0..bridge_reply_rx.total];
    const done_id = bridge_reply_rx.msg_id;
    bridge_reply_rx = bulk_mod.Reassembler{};
    if (done_id != req_id) return .pending;
    if (reply.len < 4 or reply[0] != 1 or reply[3] != 0) return .failed;
    const dn = @min(reply.len - 4, out.len);
    @memcpy(out[0..dn], reply[4..][0..dn]);
    return .{ .complete = dn };
}

/// One prompt roundtrip to the Ring-3 aid daemon (kind 1). Returns
/// the response length copied into `out`, or null when the daemon
/// is absent, unresponsive, or the prompt exceeds the bridge cap.
/// Single-flight guard: the aid daemon demultiplexes one mailbox for
/// prompt intake and netd replies, so overlapping prompts (boot
/// self-test racing a shell prompt) would interleave destructively.
var bridge_locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn bridgePrompt(prompt: []const u8, out: []u8) ?usize {
    const dest = ring_mod.aid_daemon_id orelse return null;
    const mailbox = ring_mod.bridge_actor_id orelse return null;
    if (prompt.len + 3 > BRIDGE_MAX) return null;
    while (bridge_locked.swap(true, .acquire)) {
        fiber_mod.yield();
    }
    defer bridge_locked.store(false, .release);
    const req_id = bridge_req_counter.fetchAdd(1, .monotonic);
    bridge_req_buf[0] = 1;
    bridge_req_buf[1] = @truncate(mailbox);
    bridge_req_buf[2] = @truncate(mailbox >> 8);
    @memcpy(bridge_req_buf[3..][0..prompt.len], prompt);
    if (!bridgeBulkSend(dest, req_id, bridge_req_buf[0 .. 3 + prompt.len])) return null;
    bridge_reply_rx = bulk_mod.Reassembler{};
    var attempts: usize = 0;
    while (attempts < 100_000) : (attempts += 1) {
        switch (bridgePollReply(mailbox, req_id, out)) {
            .pending => {},
            .failed => return null,
            .complete => |n| return n,
        }
        fiber_mod.yield();
    }
    return null;
}

pub fn dispatchPrompt(prompt_ptr: [*]const u8, prompt_len: usize, out_ptr: [*]u8, out_len: usize) callconv(.c) usize {
    const prompt = prompt_ptr[0..prompt_len];
    const out = out_ptr[0..out_len];
    return bridgePrompt(prompt, out) orelse 0;
}

/// Boot-time transport proof: prompt roundtrip returns mock text.
pub fn bridgeSelfTest() bool {
    var out: [256]u8 = undefined;
    const n = bridgePrompt("status", &out) orelse return false;
    return n > 0;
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
    try std.testing.expectEqual(@as(?*aid_mod.AiDaemon, null), getOwnedDaemon());
    try std.testing.expectEqual(@as(usize, 0), processClientIpc());
    try std.testing.expect(pending_cfg != null);

    var out_buf: [4096]u8 = undefined;
    const prompt = "hello";
    const written = dispatchPrompt(prompt.ptr, prompt.len, &out_buf, out_buf.len);
    try std.testing.expectEqual(@as(usize, 0), written);
    try std.testing.expect(!bridgeSelfTest());
}
