// MicrOS (µOS) Window Manager and Compositor Native ABI Bindings
// SPEC-TECH-COMP-001: Provides safe, capability-checked window and surface management to Macros.
// Zero libc, freestanding, bounds-checked arithmetic.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const compositor_mod = @import("../compositor.zig");
const WindowManager = compositor_mod.WindowManager;
const WindowMode = compositor_mod.WindowMode;
const Canvas = compositor_mod.Canvas;
const PointerState = compositor_mod.PointerState;
const cap_mod = @import("../cap/capability.zig");
const fb_mod = @import("../fb.zig");
const gopd_mod = @import("../../userland/gopd/gopd.zig");
const boot_info_mod = @import("../boot_info.zig");
const ring_mod = @import("../ipc/ring.zig");
const bulk_mod = @import("../../libmicros/bulk.zig");
const fiber_mod = @import("../../macros/fiber.zig");

pub const WindowContext = struct {
    wm: ?*WindowManager = null,
    canvas: ?*Canvas = null,
    pointer: ?*PointerState = null,
    framebuffer: ?*fb_mod.Framebuffer = null,
    supervisor_id: u32 = 0,
    check_auth_fn: ?*const fn (cap_type: cap_mod.CapType, rights: u16) bool = null,
};

// Excised daemon boundary: the window manager, canvas, and input
// mux now live in the Ring-3 gopd daemon (src/ring3_gopd_main.zig)
// over the spawn-mapped GOP scanout. The kernel retains only the
// stored boot framebuffer geometry (for spawn mapping/config) and
// this fail-closed bulk bridge preserving historical sentinels.
var stored_fb_info: ?boot_info_mod.FramebufferInfo = null;

/// Genesis CSpace object id for the framebuffer (assigned in kernel main).
pub const FB_OBJECT_ID: u32 = 1;

pub fn initDisplay(allocator: std.mem.Allocator, fb_info: boot_info_mod.FramebufferInfo) !void {
    _ = allocator;
    if (fb_info.base_addr == 0) return error.InvalidFramebuffer;
    if (stored_fb_info != null) return error.AlreadyInitialized;
    stored_fb_info = fb_info;
}

pub fn deinitDisplay() void {
    stored_fb_info = null;
}

pub fn getStoredFbInfo() ?boot_info_mod.FramebufferInfo {
    return stored_fb_info;
}

pub fn getFramebuffer() ?*fb_mod.Framebuffer {
    return null;
}

pub fn getWindowManager() ?*WindowManager {
    return null;
}

pub fn getCanvas() ?*Canvas {
    return null;
}

pub fn getPointer() ?*PointerState {
    return null;
}

pub fn pollDisplayed() usize {
    // The Ring-3 daemon composes and presents in its serving loop.
    return 0;
}

const BRIDGE_MAX: usize = 4104;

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

fn bridgePollReply(mailbox: u32, req_id: u16, kind: u8, out: []u8) BridgePoll {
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
    if (reply.len < 4 or reply[0] != kind or reply[3] != 0) return .failed;
    const dn = @min(reply.len - 4, out.len);
    @memcpy(out[0..dn], reply[4..][0..dn]);
    return .{ .complete = dn };
}

/// One bulk roundtrip to the Ring-3 gopd daemon. Request header:
/// [kind][mailbox u16 LE][caller u32 LE][data...]. Kinds: 1 create,
/// 2 close, 3 focus, 4 draw_rect, 5 draw_string, 6 commit,
/// 7 pointer_read, 8 fb_clear, 9 fb_draw_string, 10 fb_draw_rect.
/// Single-flight: cooperative callers must not overlap bridge calls.
pub fn bridgeCall(kind: u8, caller: u32, data: []const u8, out: []u8) ?usize {
    const dest = ring_mod.gopd_daemon_id orelse return null;
    const mailbox = ring_mod.bridge_actor_id orelse return null;
    if (data.len + 7 > BRIDGE_MAX) return null;
    const req_id = bridge_req_counter.fetchAdd(1, .monotonic);
    bridge_req_buf[0] = kind;
    bridge_req_buf[1] = @truncate(mailbox);
    bridge_req_buf[2] = @truncate(mailbox >> 8);
    std.mem.writeInt(u32, bridge_req_buf[3..7], caller, .little);
    @memcpy(bridge_req_buf[7..][0..data.len], data);
    if (!bridgeBulkSend(dest, req_id, bridge_req_buf[0 .. 7 + data.len])) return null;
    bridge_reply_rx = bulk_mod.Reassembler{};
    var attempts: usize = 0;
    while (attempts < 4000) : (attempts += 1) {
        switch (bridgePollReply(mailbox, req_id, kind, out)) {
            .pending => {},
            .failed => return null,
            .complete => |dn| return dn,
        }
        fiber_mod.yield();
    }
    return null;
}

fn bridgeU32(kind: u8, caller: u32, arg: u32, out: []u8) ?usize {
    var data: [4]u8 = undefined;
    std.mem.writeInt(u32, &data, arg, .little);
    return bridgeCall(kind, caller, &data, out);
}

fn replyU32(bytes: []const u8) u32 {
    var raw: [4]u8 = [_]u8{0} ** 4;
    @memcpy(raw[0..@min(bytes.len, 4)], bytes[0..@min(bytes.len, 4)]);
    return std.mem.readInt(u32, &raw, .little);
}

fn putU32(buf: []u8, off: usize, v: u32) void {
    std.mem.writeInt(u32, buf[off..][0..4], v, .little);
}

/// Boot-time transport proof: commit roundtrip succeeds.
pub fn bridgeSelfTest() bool {
    var out: [1]u8 = undefined;
    const n = bridgeCall(6, 0, "", &out) orelse return false;
    return n == 1 and out[0] == 1;
}

var active_win_ctx: ?*WindowContext = null;

pub fn setWindowContext(ctx: *WindowContext) void {
    active_win_ctx = ctx;
}

pub fn clearWindowContext() void {
    active_win_ctx = null;
}

fn checkAuth(cap_type: cap_mod.CapType, rights: u16) bool {
    const ctx = active_win_ctx orelse return false;
    const auth_fn = ctx.check_auth_fn orelse return false;
    return auth_fn(cap_type, rights);
}

fn castToU32(val: i64) ?u32 {
    if (val < 0 or val > std.math.maxInt(u32)) return null;
    return @intCast(val);
}

fn bridgeCaller() u32 {
    const ctx = active_win_ctx orelse return 0;
    return ctx.supervisor_id;
}

pub fn nativeSysWindowCreate(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 4 or args[0] != .string or args[1] != .integer or
        args[2] != .integer or args[3] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .integer = -1 };

    const w = castToU32(args[1].integer) orelse return error.InvalidArgs;
    const h = castToU32(args[2].integer) orelse return error.InvalidArgs;
    const mode: u32 = if (args[3].integer == 1) 1 else 0;

    var data: [BRIDGE_MAX]u8 = undefined;
    if (args[0].string.len + 14 > data.len) return Value{ .integer = -1 };
    std.mem.writeInt(u16, data[0..2], @intCast(args[0].string.len), .little);
    @memcpy(data[2..][0..args[0].string.len], args[0].string);
    const off = 2 + args[0].string.len;
    putU32(&data, off, w);
    putU32(&data, off + 4, h);
    putU32(&data, off + 8, mode);
    var out: [4]u8 = undefined;
    const n = bridgeCall(1, bridgeCaller(), data[0 .. off + 12], &out) orelse return Value{ .integer = -1 };
    if (n != 4) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(&out)) };
}

pub fn nativeSysWindowClose(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .boolean = false };
    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;
    var out: [4]u8 = undefined;
    return Value{ .boolean = bridgeU32(2, bridgeCaller(), win_id, &out) != null };
}

pub fn nativeSysWindowFocus(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .boolean = false };
    const win_id = castToU32(args[0].integer) orelse return error.InvalidArgs;
    var out: [4]u8 = undefined;
    return Value{ .boolean = bridgeU32(3, bridgeCaller(), win_id, &out) != null };
}

pub fn nativeSysWindowDrawRect(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 6 or args[0] != .integer or args[1] != .integer or
        args[2] != .integer or args[3] != .integer or args[4] != .integer or
        args[5] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .nil = {} };
    var data: [24]u8 = undefined;
    putU32(&data, 0, castToU32(args[0].integer) orelse return error.InvalidArgs);
    putU32(&data, 4, castToU32(args[1].integer) orelse return error.InvalidArgs);
    putU32(&data, 8, castToU32(args[2].integer) orelse return error.InvalidArgs);
    putU32(&data, 12, castToU32(args[3].integer) orelse return error.InvalidArgs);
    putU32(&data, 16, castToU32(args[4].integer) orelse return error.InvalidArgs);
    putU32(&data, 20, castToU32(args[5].integer) orelse return error.InvalidArgs);
    var out: [4]u8 = undefined;
    _ = bridgeCall(4, bridgeCaller(), &data, &out);
    return Value{ .nil = {} };
}

pub fn nativeSysWindowDrawString(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 6 or args[0] != .integer or args[1] != .integer or
        args[2] != .integer or args[3] != .string or args[4] != .integer or
        args[5] != .integer)
    {
        return error.InvalidArgs;
    }
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .nil = {} };
    if (args[3].string.len + 20 > BRIDGE_MAX) return Value{ .nil = {} };
    var data: [BRIDGE_MAX]u8 = undefined;
    putU32(&data, 0, castToU32(args[0].integer) orelse return error.InvalidArgs);
    putU32(&data, 4, castToU32(args[1].integer) orelse return error.InvalidArgs);
    putU32(&data, 8, castToU32(args[2].integer) orelse return error.InvalidArgs);
    putU32(&data, 12, castToU32(args[4].integer) orelse return error.InvalidArgs);
    putU32(&data, 16, castToU32(args[5].integer) orelse return error.InvalidArgs);
    @memcpy(data[20..][0..args[3].string.len], args[3].string);
    var out: [4]u8 = undefined;
    _ = bridgeCall(5, bridgeCaller(), data[0 .. 20 + args[3].string.len], &out);
    return Value{ .nil = {} };
}

pub fn nativeSysWindowCommit(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkAuth(.framebuffer, cap_mod.Rights.WRITE)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .boolean = false };
    var out: [1]u8 = undefined;
    const n = bridgeCall(6, bridgeCaller(), "", &out) orelse return Value{ .boolean = false };
    return Value{ .boolean = n == 1 and out[0] == 1 };
}

pub fn nativeSysCompositorFlush(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    return nativeSysWindowCommit(vm_ptr, args);
}

pub fn nativeSysPointerRead(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkAuth(.framebuffer, cap_mod.Rights.READ)) return error.PermissionDenied;
    if (active_win_ctx == null) return Value{ .integer = -1 };
    var out: [4]u8 = undefined;
    const n = bridgeCall(7, bridgeCaller(), "", &out) orelse return Value{ .integer = -1 };
    if (n != 4) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(&out)) };
}

test "window abi display ownership fails closed offline" {
    defer deinitDisplay();

    try std.testing.expectEqual(@as(?*WindowManager, null), getWindowManager());
    try std.testing.expectEqual(@as(?*Canvas, null), getCanvas());
    try std.testing.expectEqual(@as(?*PointerState, null), getPointer());
    try std.testing.expectEqual(@as(usize, 0), pollDisplayed());

    const zero_info = std.mem.zeroes(boot_info_mod.FramebufferInfo);
    try std.testing.expectError(error.InvalidFramebuffer, initDisplay(std.testing.allocator, zero_info));
    try std.testing.expectEqual(@as(?*fb_mod.Framebuffer, null), getFramebuffer());
    try std.testing.expectEqual(@as(?*WindowManager, null), getWindowManager());
    try std.testing.expectEqual(@as(usize, 0), pollDisplayed());
}
