// MicrOS (µOS) P2P Cluster Mesh System ABI Bindings
// Exposes decentralized discovery, peer table introspection, and mesh state to Macros.
// Enforces CSpace capability isolation (CapType.network_device).
// Zero libc, freestanding.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const vm_mod = @import("../../macros/vm.zig");
const VM = vm_mod.VM;
const p2pd_mod = @import("p2p.zig");
const P2pDaemon = p2pd_mod.P2pDaemon;
const cap_mod = @import("../../kernel/cap/capability.zig");
const CapType = cap_mod.CapType;
const Rights = cap_mod.Rights;
const ring_mod = @import("../../kernel/ipc/ring.zig");
const fiber_mod = @import("../../macros/fiber.zig");
const bulk = @import("../../libmicros/bulk.zig");

// Excised daemon boundary: P2pDaemon and ReplicationManager state now
// live in the Ring-3 p2pd serving daemon. These bindings are bulk-RPC
// clients; every operation fails closed with its offline sentinel
// when the daemon is absent or unresponsive.
pub const BeaconOutcome = enum { ignored, handled, new_peer };

pub var caller_auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool = null;

pub fn getOwnedDaemon() ?*P2pDaemon {
    return null;
}

pub fn getActiveDaemon() ?*P2pDaemon {
    return null;
}

pub fn setP2pContext(auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool) void {
    caller_auth_fn = auth_fn;
}

pub fn clearP2pContext() void {
    caller_auth_fn = null;
}

pub fn handleUdpBeacon(src_ip: [4]u8, payload: []const u8, current_ticks: u64) BeaconOutcome {
    if (payload.len < 74) return .ignored;
    var data: [86]u8 = undefined;
    @memcpy(data[0..4], &src_ip);
    std.mem.writeInt(u64, data[4..12], current_ticks, .little);
    @memcpy(data[12..86], payload[0..74]);
    var out: [8]u8 = undefined;
    const reply = bridgeCall(7, &data, &out) orelse return .ignored;
    if (reply.status != 0 or reply.data_len < 1) return .ignored;
    return switch (out[0]) {
        2 => .new_peer,
        1 => .handled,
        else => .ignored,
    };
}

pub fn formatOwnBeacon(out_buf: *[74]u8) ?u16 {
    var data: [80]u8 = undefined;
    const reply = bridgeCall(8, "", &data) orelse return null;
    if (reply.status != 0 or reply.data_len < 76) return null;
    @memcpy(out_buf, data[2..76]);
    return std.mem.readInt(u16, data[0..2], .little);
}

fn checkCallerAuthority(cap_type: CapType, rights: u16) bool {
    if (caller_auth_fn) |auth| {
        return auth(cap_type, rights);
    }
    return false;
}

fn recvBridgeFrame(frame: *ring_mod.MessageFrame) bool {
    if (ring_mod.bridge_actor_id) |bid| return ring_mod.recvFromSlot(bid, frame);
    return ring_mod.recvForCaller(frame);
}

var req_counter: std.atomic.Value(u16) = std.atomic.Value(u16).init(1);

const BridgeReply = struct {
    status: u8,
    data_len: usize,
};

fn bridgeCall(kind: u8, data: []const u8, out: []u8) ?BridgeReply {
    const dest = ring_mod.p2pd_daemon_id orelse return null;
    const caller_id = ring_mod.bridge_actor_id orelse ring_mod.callerActorId() orelse return null;
    if (data.len > 509) return null;
    const req_id = req_counter.fetchAdd(1, .monotonic);
    var payload_buf: [512]u8 = undefined;
    payload_buf[0] = kind;
    payload_buf[1] = @truncate(caller_id);
    payload_buf[2] = @truncate(caller_id >> 8);
    @memcpy(payload_buf[3..][0..data.len], data);
    const payload = payload_buf[0 .. 3 + data.len];
    var offset: usize = 0;
    while (offset < payload.len) {
        const end = @min(offset + bulk.CHUNK_DATA_MAX, payload.len);
        var frame: [bulk.FRAME_PAYLOAD_MAX]u8 = undefined;
        const flen = bulk.encodeChunk(&frame, req_id, @intCast(offset), @intCast(payload.len), payload[offset..end]);
        if (!ring_mod.sendToActor(dest, frame[0..flen])) return null;
        offset = end;
    }
    var rx = bulk.Reassembler{};
    var wire: [512]u8 = undefined;
    var attempts: usize = 0;
    while (attempts < 4000) : (attempts += 1) {
        var frame: ring_mod.MessageFrame = undefined;
        if (recvBridgeFrame(&frame)) {
            const n: usize = @min(frame.payload_len, 48);
            const p = frame.payload[0..n];
            if (n > 0 and p[0] == bulk.BULK_KIND and rx.feed(p, &wire) == .complete) {
                if (rx.msg_id != req_id or wire[0] != kind or rx.total < 4) return null;
                const dn = @min(@as(usize, rx.total) - 4, out.len);
                @memcpy(out[0..dn], wire[4..][0..dn]);
                return .{ .status = wire[3], .data_len = dn };
            }
        }
        fiber_mod.yield();
    }
    return null;
}

fn replyText(vm: *VM, reply: ?BridgeReply, out: []const u8) !Value {
    const r = reply orelse return Value{ .string = "" };
    const duped = try vm.gcAllocator().dupe(u8, out[0..r.data_len]);
    return Value{ .string = duped };
}

pub fn nativeSysPeerCount(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .integer = -1 };
    var out: [8]u8 = undefined;
    const reply = bridgeCall(1, "", &out) orelse return Value{ .integer = 0 };
    if (reply.status != 0 or reply.data_len < 4) return Value{ .integer = 0 };
    return Value{ .integer = @intCast(std.mem.readInt(u32, out[0..4], .little)) };
}

pub fn nativeSysPeerInfo(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .string = "" };
    if (args[0].integer < 0) return Value{ .string = "" };

    var idx_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &idx_buf, @intCast(args[0].integer), .little);
    var out: [160]u8 = undefined;
    const reply = bridgeCall(2, &idx_buf, &out) orelse return Value{ .string = "" };
    if (reply.status != 0) return Value{ .string = "" };
    return replyText(vm, reply, &out);
}

pub fn nativeSysP2pStatus(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    _ = args;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .string = "AccessDenied" };
    var out: [160]u8 = undefined;
    const reply = bridgeCall(3, "", &out) orelse return Value{ .string = "Offline" };
    if (reply.status != 0) return Value{ .string = "Error" };
    return replyText(vm, reply, &out);
}

pub fn nativeSysMeshPublish(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .string = "[mesh] Access denied" };

    const arg_str = args[0].string;
    if (arg_str.len == 0) return Value{ .string = "[mesh] Usage: :mesh publish <hash|name>" };

    var out: [256]u8 = undefined;
    const reply = bridgeCall(4, arg_str, &out) orelse return Value{ .string = "[mesh] Error: P2P offline" };
    if (reply.status != 0) return Value{ .string = "[mesh] Error: P2P offline" };
    return replyText(vm, reply, &out);
}

pub fn nativeSysMeshPull(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .string = "[mesh] Access denied" };

    const arg_str = args[0].string;
    if (arg_str.len == 0) return Value{ .string = "[mesh] Usage: :mesh pull <hash>" };

    var out: [256]u8 = undefined;
    const reply = bridgeCall(5, arg_str, &out) orelse {
        var buf: [160]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "[mesh] Error: Artifact '{s}' not found on active peers.", .{arg_str}) catch "[mesh] Not found.";
        const duped = try vm.gcAllocator().dupe(u8, msg);
        return Value{ .string = duped };
    };
    if (reply.status != 0) return Value{ .string = "[mesh] Not found." };
    return replyText(vm, reply, &out);
}

pub fn nativeSysMeshUnpublish(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .string = "[mesh] Access denied" };

    const arg_str = args[0].string;
    if (arg_str.len == 0) return Value{ .string = "[mesh] Usage: :mesh unpublish <hash>" };

    var out: [256]u8 = undefined;
    const reply = bridgeCall(6, arg_str, &out) orelse return Value{ .string = "[mesh] Error: P2P offline" };
    if (reply.status != 0) return Value{ .string = "[mesh] Error: P2P offline" };
    return replyText(vm, reply, &out);
}

/// Boot-time transport proof over the bridge (no VM needed): count,
/// publish, pull, unpublish a probe artifact through the daemon.
pub fn bridgeSelfTest() bool {
    var out: [256]u8 = undefined;
    const count = bridgeCall(1, "", &out) orelse return false;
    if (count.status != 0) return false;
    const published = bridgeCall(4, "bridge/probe", &out) orelse return false;
    if (published.status != 0) return false;
    if (std.mem.indexOf(u8, out[0..published.data_len], "Published") == null) return false;
    const pulled = bridgeCall(5, "bridge/probe", &out) orelse return false;
    if (pulled.status != 0) return false;
    if (std.mem.indexOf(u8, out[0..pulled.data_len], "Pulled") == null) return false;
    const unpublished = bridgeCall(6, "bridge/probe", &out) orelse return false;
    if (unpublished.status != 0) return false;
    return std.mem.indexOf(u8, out[0..unpublished.data_len], "Unpublished") != null;
}

pub fn registerP2pSyscalls(vm: *VM) !void {
    try vm.globals.put("sys_peer_count", Value{ .native = nativeSysPeerCount });
    try vm.globals.put("sys_peer_info", Value{ .native = nativeSysPeerInfo });
    try vm.globals.put("sys_p2p_status", Value{ .native = nativeSysP2pStatus });
    try vm.globals.put("sys_mesh_publish", Value{ .native = nativeSysMeshPublish });
    try vm.globals.put("sys_mesh_pull", Value{ .native = nativeSysMeshPull });
    try vm.globals.put("sys_mesh_unpublish", Value{ .native = nativeSysMeshUnpublish });
}

// === Colocated Unit Tests ===

fn mockAuthAllow(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return true;
}

fn mockAuthDeny(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return false;
}

test "P2P ABI capability gating and peer table introspection" {
    defer clearP2pContext();

    const chunk_mod = @import("../../macros/chunk.zig");
    var chunk = chunk_mod.Chunk.init();
    defer chunk.deinit(std.testing.allocator);
    var vm = try VM.init(std.testing.allocator, &chunk);
    defer vm.deinit();

    try registerP2pSyscalls(&vm);

    // Auth denied test
    setP2pContext(mockAuthDeny);
    const denied_count = try nativeSysPeerCount(&vm, &[_]Value{});
    try std.testing.expectEqual(@as(i64, -1), denied_count.integer);

    var idx_arg = [_]Value{Value{ .integer = 0 }};
    const denied_info = try nativeSysPeerInfo(&vm, &idx_arg);
    try std.testing.expectEqualStrings("", denied_info.string);

    // Auth allowed, empty peers test
    setP2pContext(mockAuthAllow);
    const count_zero = try nativeSysPeerCount(&vm, &[_]Value{});
    try std.testing.expectEqual(@as(i64, 0), count_zero.integer);

    const info_empty = try nativeSysPeerInfo(&vm, &idx_arg);
    try std.testing.expectEqualStrings("", info_empty.string);

    // Daemon excised to Ring 3: offline status string, no allocation.
    const status_val = try nativeSysP2pStatus(&vm, &[_]Value{});
    try std.testing.expectEqualStrings("Offline", status_val.string);

    // Beacon forwarding fails closed while the daemon is absent.
    var beacon_buf: [74]u8 = undefined;
    try std.testing.expectEqual(BeaconOutcome.ignored, handleUdpBeacon([_]u8{ 192, 168, 100, 2 }, &beacon_buf, 100));
    const count_still_zero = try nativeSysPeerCount(&vm, &[_]Value{});
    try std.testing.expectEqual(@as(i64, 0), count_still_zero.integer);
}

test "p2p abi denies without auth callback" {
    defer clearP2pContext();

    const chunk_mod = @import("../../macros/chunk.zig");
    var chunk = chunk_mod.Chunk.init();
    defer chunk.deinit(std.testing.allocator);
    var vm = try VM.init(std.testing.allocator, &chunk);
    defer vm.deinit();

    // Context set with null auth callback -> must fail closed (deny)
    setP2pContext(null);
    const count = try nativeSysPeerCount(&vm, &[_]Value{});
    try std.testing.expectEqual(@as(i64, -1), count.integer);

    var idx_arg = [_]Value{Value{ .integer = 0 }};
    const info = try nativeSysPeerInfo(&vm, &idx_arg);
    try std.testing.expectEqualStrings("", info.string);
}

test "P2P ABI mesh publish, pull, and signed unpublish lifecycle" {
    defer clearP2pContext();

    const chunk_mod = @import("../../macros/chunk.zig");
    var chunk = chunk_mod.Chunk.init();
    defer chunk.deinit(std.testing.allocator);
    var vm = try VM.init(std.testing.allocator, &chunk);
    defer vm.deinit();

    setP2pContext(mockAuthAllow);

    var pub_arg = [_]Value{Value{ .string = "test_mesh_app" }};
    const pub_res = try nativeSysMeshPublish(&vm, &pub_arg);
    try std.testing.expect(std.mem.indexOf(u8, pub_res.string, "P2P offline") != null);

    var pull_arg = [_]Value{Value{ .string = "test_mesh_app" }};
    const pull_res = try nativeSysMeshPull(&vm, &pull_arg);
    defer vm.gcAllocator().free(pull_res.string);
    try std.testing.expect(std.mem.indexOf(u8, pull_res.string, "not found on active peers") != null);

    var unpub_arg = [_]Value{Value{ .string = "test_mesh_app" }};
    const unpub_res = try nativeSysMeshUnpublish(&vm, &unpub_arg);
    try std.testing.expect(std.mem.indexOf(u8, unpub_res.string, "P2P offline") != null);

    const pull_tomb_res = try nativeSysMeshPull(&vm, &pull_arg);
    defer vm.gcAllocator().free(pull_tomb_res.string);
    try std.testing.expect(std.mem.indexOf(u8, pull_tomb_res.string, "not found on active peers") != null);
}

test "p2p abi beacon handling fails closed while offline" {
    defer clearP2pContext();

    var buf: [74]u8 = undefined;
    try std.testing.expectEqual(BeaconOutcome.ignored, handleUdpBeacon([_]u8{ 10, 0, 2, 2 }, &buf, 1));
    try std.testing.expectEqual(@as(?u16, null), formatOwnBeacon(&buf));

    // Daemon lives in Ring 3; absent on host the beacon stays null.
    setP2pContext(mockAuthAllow);
    try std.testing.expectEqual(@as(?u16, null), formatOwnBeacon(&buf));
}
