// MicrOS (µOS) Network Stack System ABI Bindings
// Exposes fast-path TCP listening, accepting, streaming I/O, and teardown to Macros.
// Enforces CSpace capability isolation (CapType.network_device).
// Zero libc, freestanding.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const vm_mod = @import("../../macros/vm.zig");
const VM = vm_mod.VM;
const net_stack_mod = @import("stack.zig");
const NetworkStack = net_stack_mod.NetworkStack;
const cap_mod = @import("../cap/capability.zig");
const CapType = cap_mod.CapType;
const Rights = cap_mod.Rights;

pub const NET_RECV_SCRATCH_SIZE: usize = 16384;

pub var active_net_stack: ?*NetworkStack = null;
pub var caller_auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool = null;
pub var caller_id_fn: ?*const fn () u32 = null;

const netd_mod = @import("../../userland/netd/netd.zig");
const ring_mod = @import("../ipc/ring.zig");
const bulk_mod = @import("../../libmicros/bulk.zig");
const fiber_mod = @import("../../macros/fiber.zig");
const virtio_net_mod = @import("../drivers/virtio_net.zig");

/// Genesis CSpace object ids for the network device (assigned in kernel main).
pub const NET_OBJECT_ID: u32 = 4;
pub const NET_IRQ_OBJECT_ID: u32 = 11;

// Excised daemon boundary: the runtime NetworkStack now lives in
// the Ring-3 netd serving daemon (src/ring3_netd_main.zig) over the
// cap-gated net_tx_frame/net_rx_frame/net_mac syscalls. The kernel
// keeps only the virtio-net driver mechanism. Every operation below
// is a fail-closed bulk-RPC bridge call preserving the historical
// sentinel values when the daemon is absent or unresponsive.
pub fn initDaemon(allocator: std.mem.Allocator, virt_dev: ?*virtio_net_mod.VirtioNetDevice) void {
    _ = allocator;
    _ = virt_dev;
}

pub fn deinitDaemon() void {}

pub fn getOwnedDaemon() ?*netd_mod.NetDaemon {
    return null;
}

pub fn getStack() ?*NetworkStack {
    return null;
}

pub const DhcpOutcome = enum { offline, bound, link_local };

pub fn startDhcp() DhcpOutcome {
    var out: [1]u8 = undefined;
    const n = bridgeCall(7, 0, "", &out) orelse return .offline;
    if (n != 1) return .offline;
    return switch (out[0]) {
        1 => .bound,
        2 => .link_local,
        else => .offline,
    };
}

pub fn setUdpBeaconHandler(handler: ?*const fn (ctx: ?*anyopaque, src_ip: [4]u8, payload: []const u8) void) void {
    // Beacons are received by the daemon-owned stack and forwarded
    // to genesis as bulk frames; the kernel handler slot is retired.
    _ = handler;
}

pub fn poll() usize {
    // The Ring-3 daemon polls its stack in its serving loop.
    return 0;
}

pub fn sendUdpBroadcast(port: u16, payload: []const u8) usize {
    if (payload.len + 4 > bridge_bc_buf.len) return 0;
    std.mem.writeInt(u32, bridge_bc_buf[0..4], port, .little);
    @memcpy(bridge_bc_buf[4..][0..payload.len], payload);
    var out: [1]u8 = undefined;
    const n = bridgeCall(6, 0, bridge_bc_buf[0 .. 4 + payload.len], &out) orelse return 0;
    return if (n == 1 and out[0] == 1) 1 else 0;
}

const BRIDGE_MAX: usize = 4104;

var bridge_req_counter: std.atomic.Value(u16) = std.atomic.Value(u16).init(1);
var bridge_reply_rx = bulk_mod.Reassembler{};
var bridge_req_buf: [BRIDGE_MAX]u8 = undefined;
var bridge_reply_buf: [BRIDGE_MAX]u8 = undefined;
var bridge_bc_buf: [BRIDGE_MAX]u8 = undefined;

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

/// One bulk roundtrip to the Ring-3 netd daemon. Request header:
/// [kind][mailbox u16 LE][caller u32 LE][data...]. Kinds mirror the
/// daemon: 1 listen, 2 accept, 3 recv, 4 send, 5 close,
/// 6 udp_broadcast, 7 dhcp_status. Single-flight: cooperative
/// callers must not overlap bridge calls.
fn bridgeCall(kind: u8, caller: u32, data: []const u8, out: []u8) ?usize {
    const dest = ring_mod.netd_daemon_id orelse return null;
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

/// Boot-time transport proof: open a listener through the bridge
/// and verify accept reports no pending connection (-1 sentinel).
pub fn bridgeSelfTest() bool {
    var out: [4]u8 = undefined;
    const n = bridgeU32(1, 0, 18923, &out) orelse return false;
    if (n != 4) return false;
    const listener_id = replyU32(&out);
    var out2: [4]u8 = undefined;
    return bridgeU32(2, 0, listener_id, &out2) == null;
}

pub fn setNetworkContext(
    stack: ?*NetworkStack,
    auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool,
    id_fn: ?*const fn () u32,
) void {
    active_net_stack = stack;
    caller_auth_fn = auth_fn;
    caller_id_fn = id_fn;
}

pub fn clearNetworkContext() void {
    active_net_stack = null;
    caller_auth_fn = null;
    caller_id_fn = null;
}

fn checkCallerAuthority(cap_type: CapType, rights: u16) bool {
    if (caller_auth_fn) |auth| {
        return auth(cap_type, rights);
    }
    return false;
}

fn getCallerActorId() u32 {
    if (caller_id_fn) |id_fn| {
        return id_fn();
    }
    return 0;
}

fn castToU32(val: i64) ?u32 {
    if (val < 0 or val > std.math.maxInt(u32)) return null;
    return @intCast(val);
}

pub fn nativeSysNetListen(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .integer = -1 };
    const port = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    if (port == 0 or port > 65535) return Value{ .integer = -1 };
    var out: [4]u8 = undefined;
    const n = bridgeU32(1, getCallerActorId(), port, &out) orelse return Value{ .integer = -1 };
    if (n != 4) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(&out)) };
}

pub fn nativeSysNetAccept(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .integer = -1 };
    const listener_id = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    var out: [4]u8 = undefined;
    const n = bridgeU32(2, getCallerActorId(), listener_id, &out) orelse return Value{ .integer = -1 };
    if (n != 4) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(&out)) };
}

pub fn nativeSysNetRecv(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 2 or args[0] != .integer or args[1] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .string = "" };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .string = "" };
    const max_len_val = castToU32(args[1].integer) orelse return Value{ .string = "" };
    const to_read = @min(@as(usize, max_len_val), NET_RECV_SCRATCH_SIZE);
    if (to_read == 0) return Value{ .string = "" };
    const caller_id = getCallerActorId();

    var data: [8]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], conn_id, .little);
    std.mem.writeInt(u32, data[4..8], @intCast(to_read), .little);
    const cap = @min(to_read, BRIDGE_MAX - 4);
    const dyn_buf = try vm.gcAllocator().alloc(u8, cap);
    const n = bridgeCall(3, caller_id, &data, dyn_buf) orelse {
        vm.gcAllocator().free(dyn_buf);
        return Value{ .string = "" };
    };
    if (n == 0) {
        vm.gcAllocator().free(dyn_buf);
        return Value{ .string = "" };
    }
    if (n < cap) {
        const shrunk = try vm.gcAllocator().realloc(dyn_buf, n);
        return Value{ .string = shrunk };
    }
    return Value{ .string = dyn_buf };
}

pub fn nativeSysNetSend(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 2 or args[0] != .integer or args[1] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .integer = -1 };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    if (args[1].string.len + 4 > BRIDGE_MAX) return Value{ .integer = -1 };
    var data: [BRIDGE_MAX]u8 = undefined;
    std.mem.writeInt(u32, data[0..4], conn_id, .little);
    @memcpy(data[4..][0..args[1].string.len], args[1].string);
    var out: [4]u8 = undefined;
    const n = bridgeCall(4, getCallerActorId(), data[0 .. 4 + args[1].string.len], &out) orelse return Value{ .integer = -1 };
    if (n != 4) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(&out)) };
}

pub fn nativeSysNetClose(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .boolean = false };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .boolean = false };
    var out: [4]u8 = undefined;
    return Value{ .boolean = bridgeU32(5, getCallerActorId(), conn_id, &out) != null };
}

pub fn registerNetworkSyscalls(vm: *VM) !void {
    try vm.globals.put("sys_net_listen", Value{ .native = nativeSysNetListen });
    try vm.globals.put("sys_net_accept", Value{ .native = nativeSysNetAccept });
    try vm.globals.put("sys_net_recv", Value{ .native = nativeSysNetRecv });
    try vm.globals.put("sys_net_send", Value{ .native = nativeSysNetSend });
    try vm.globals.put("sys_net_close", Value{ .native = nativeSysNetClose });
}

// === Colocated Unit Tests ===

fn testRejectAuth(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return false;
}

fn testAllowAuth(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return true;
}

test "network abi registration and unauthorized caller rejection" {
    const allocator = std.testing.allocator;
    var chunk = @import("../../macros/chunk.zig").Chunk.init();
    defer chunk.deinit(allocator);

    var vm = try VM.init(allocator, &chunk);
    defer vm.deinit();

    try registerNetworkSyscalls(&vm);
    try std.testing.expect(vm.globals.contains("sys_net_listen"));
    try std.testing.expect(vm.globals.contains("sys_net_accept"));
    try std.testing.expect(vm.globals.contains("sys_net_recv"));
    try std.testing.expect(vm.globals.contains("sys_net_send"));
    try std.testing.expect(vm.globals.contains("sys_net_close"));

    setNetworkContext(null, testRejectAuth, null);
    defer clearNetworkContext();

    var listen_args = [_]Value{Value{ .integer = 8080 }};
    const listen_res = try nativeSysNetListen(&vm, &listen_args);
    try std.testing.expectEqual(@as(i64, -1), listen_res.integer);

    var accept_args = [_]Value{Value{ .integer = 1 }};
    const accept_res = try nativeSysNetAccept(&vm, &accept_args);
    try std.testing.expectEqual(@as(i64, -1), accept_res.integer);

    var send_args = [_]Value{ Value{ .integer = 1 }, Value{ .string = "hello" } };
    const send_res = try nativeSysNetSend(&vm, &send_args);
    try std.testing.expectEqual(@as(i64, -1), send_res.integer);

    var recv_args = [_]Value{ Value{ .integer = 1 }, Value{ .integer = 100 } };
    const recv_res = try nativeSysNetRecv(&vm, &recv_args);
    try std.testing.expectEqualStrings("", recv_res.string);

    var close_args = [_]Value{Value{ .integer = 1 }};
    const close_res = try nativeSysNetClose(&vm, &close_args);
    try std.testing.expectEqual(false, close_res.boolean);

    // Context set with null auth callback -> must fail closed
    setNetworkContext(null, null, null);
    const null_listen = try nativeSysNetListen(&vm, &listen_args);
    try std.testing.expectEqual(@as(i64, -1), null_listen.integer);
}

test "network abi listen fails closed without daemon" {
    defer clearNetworkContext();
    setNetworkContext(null, testAllowAuth, null);

    var dummy: usize = 0;
    var listen_args = [_]Value{Value{ .integer = 8080 }};
    const listen_res = try nativeSysNetListen(&dummy, &listen_args);
    try std.testing.expectEqual(@as(i64, -1), listen_res.integer);

    var send_args = [_]Value{ Value{ .integer = 1 }, Value{ .string = "hello" } };
    const send_res = try nativeSysNetSend(&dummy, &send_args);
    try std.testing.expectEqual(@as(i64, -1), send_res.integer);
}

test "network abi daemon ownership fails closed offline" {
    defer deinitDaemon();

    try std.testing.expectEqual(@as(?*netd_mod.NetDaemon, null), getOwnedDaemon());
    try std.testing.expectEqual(@as(?*NetworkStack, null), getStack());
    try std.testing.expectEqual(DhcpOutcome.offline, startDhcp());
    try std.testing.expectEqual(@as(usize, 0), poll());
    try std.testing.expectEqual(@as(usize, 0), sendUdpBroadcast(8123, "beacon"));

    initDaemon(std.testing.allocator, null);
    try std.testing.expectEqual(@as(?*netd_mod.NetDaemon, null), getOwnedDaemon());
    try std.testing.expectEqual(@as(?*NetworkStack, null), getStack());
    try std.testing.expectEqual(DhcpOutcome.offline, startDhcp());
    try std.testing.expect(!bridgeSelfTest());
}
