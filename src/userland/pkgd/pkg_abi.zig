// MicrOS (µOS) Package Registry ABI Bindings (pkg_abi.zig)
// SPEC-TECH-P2P-002 & DELIB-STAGE4-DECOUPLE-001
// Exposes decentralized package manifests, dependency resolution, and artifact queries to Macros.
// Enforces CSpace capability isolation (CapType.storage_device).
// Zero libc, freestanding.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const vm_mod = @import("../../macros/vm.zig");
const VM = vm_mod.VM;
const cap_mod = @import("../../kernel/cap/capability.zig");
const CapType = cap_mod.CapType;
const Rights = cap_mod.Rights;
const ring_mod = @import("../../kernel/ipc/ring.zig");
const fiber_mod = @import("../../macros/fiber.zig");

// Excised daemon boundary: the package registry now lives in the
// Ring-3 pkgd serving daemon. These bindings are IPC clients; every
// operation fails closed (same sentinel values as authority denial)
// when the daemon is absent or unresponsive.
pub var caller_auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool = null;

pub fn setPkgContext(auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool) void {
    caller_auth_fn = auth_fn;
}

pub fn clearPkgContext() void {
    caller_auth_fn = null;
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

fn bridgeCall(kind: u8, data: []const u8, out: *[44]u8) ?BridgeReply {
    const dest = ring_mod.pkgd_daemon_id orelse return null;
    const caller_id = ring_mod.bridge_actor_id orelse ring_mod.callerActorId() orelse return null;
    if (data.len > 43) return null;
    const req_id = req_counter.fetchAdd(1, .monotonic);
    var payload: [48]u8 = undefined;
    payload[0] = kind;
    payload[1] = @truncate(req_id);
    payload[2] = @truncate(req_id >> 8);
    payload[3] = @truncate(caller_id);
    payload[4] = @truncate(caller_id >> 8);
    @memcpy(payload[5..][0..data.len], data);
    if (!ring_mod.sendToActor(dest, payload[0 .. 5 + data.len])) return null;
    var attempts: usize = 0;
    while (attempts < 2000) : (attempts += 1) {
        var frame: ring_mod.MessageFrame = undefined;
        if (recvBridgeFrame(&frame)) {
            const n: usize = @min(frame.payload_len, 48);
            const p = frame.payload[0..n];
            if (p.len >= 4 and p[0] == kind and le16(p[1..3]) == req_id) {
                const dn = @min(p.len - 4, out.len);
                @memcpy(out[0..dn], p[4..][0..dn]);
                return .{ .status = p[3], .data_len = dn };
            }
        }
        fiber_mod.yield();
    }
    return null;
}

fn le16(bytes: []const u8) u16 {
    return @as(u16, bytes[0]) | (@as(u16, bytes[1]) << 8);
}

fn replyU32(data: []const u8) u32 {
    var raw: [4]u8 = [_]u8{0} ** 4;
    @memcpy(raw[0..@min(data.len, 4)], data[0..@min(data.len, 4)]);
    return std.mem.readInt(u32, &raw, .little);
}

pub fn nativeSysPkgCount(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (!checkCallerAuthority(.storage_device, Rights.READ)) return Value{ .integer = -1 };
    var out: [44]u8 = undefined;
    const reply = bridgeCall(1, "", &out) orelse return Value{ .integer = -1 };
    if (reply.status != 0) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(out[0..reply.data_len])) };
}

pub fn nativeSysPkgQuery(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.storage_device, Rights.READ)) return Value{ .string = "" };

    const name_str = args[0].string;
    var out: [44]u8 = undefined;
    const reply = bridgeCall(2, name_str, &out) orelse return Value{ .string = "" };
    if (reply.status != 0) return Value{ .string = "" };

    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    const duped = try vm.gcAllocator().dupe(u8, out[0..reply.data_len]);
    return Value{ .string = duped };
}

pub fn nativeSysPkgRegister(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len < 2 or args[0] != .string or args[1] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.storage_device, Rights.WRITE)) return Value{ .boolean = false };

    const name = args[0].string;
    const semver = args[1].string;
    if (name.len + 1 + semver.len > 43) return Value{ .boolean = false };
    var data: [43]u8 = undefined;
    @memcpy(data[0..name.len], name);
    data[name.len] = 0;
    @memcpy(data[name.len + 1 ..][0..semver.len], semver);
    var out: [44]u8 = undefined;
    const reply = bridgeCall(3, data[0 .. name.len + 1 + semver.len], &out) orelse return Value{ .boolean = false };
    return Value{ .boolean = reply.status == 0 };
}

pub fn nativeSysPkgResolve(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.storage_device, Rights.READ)) return Value{ .integer = -1 };

    const name = args[0].string;
    var out: [44]u8 = undefined;
    const reply = bridgeCall(4, name, &out) orelse return Value{ .integer = -1 };
    if (reply.status == 2) return Value{ .integer = 0 };
    if (reply.status != 0) return Value{ .integer = -1 };
    return Value{ .integer = @intCast(replyU32(out[0..reply.data_len])) };
}

/// Boot-time transport proof: register a probe package through the
/// bridge and verify count/resolve track it. Authority is temporarily
/// allow-all for the probe only; real callers keep their auth fn.
pub fn bridgeSelfTest() bool {
    const prev = caller_auth_fn;
    caller_auth_fn = mockAuthAllow;
    defer caller_auth_fn = prev;
    var dummy: usize = 0;
    const dp: *anyopaque = @ptrCast(&dummy);
    const before = nativeSysPkgCount(dp, &[_]Value{}) catch return false;
    if (before.integer < 0) return false;
    var reg_args = [_]Value{
        Value{ .string = "bridge/selftest" },
        Value{ .string = "9.9.9" },
    };
    const registered = nativeSysPkgRegister(dp, &reg_args) catch return false;
    if (!registered.boolean) return false;
    const after = nativeSysPkgCount(dp, &[_]Value{}) catch return false;
    if (after.integer != before.integer + 1) return false;
    var resolve_args = [_]Value{Value{ .string = "bridge/selftest" }};
    const resolved = nativeSysPkgResolve(dp, &resolve_args) catch return false;
    return resolved.integer == 1;
}

pub fn registerPkgSyscalls(vm: *VM) !void {
    try vm.globals.put("sys_pkg_count", Value{ .native = nativeSysPkgCount });
    try vm.globals.put("sys_pkg_query", Value{ .native = nativeSysPkgQuery });
    try vm.globals.put("sys_pkg_register", Value{ .native = nativeSysPkgRegister });
    try vm.globals.put("sys_pkg_resolve", Value{ .native = nativeSysPkgResolve });
}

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

test "pkg_abi: capability gating and package registry operations" {
    clearPkgContext();
    defer clearPkgContext();

    setPkgContext(mockAuthDeny);
    var dummy: usize = 0;
    var args = [_]Value{ Value{ .string = "core.net" }, Value{ .string = "1.0.0" } };

    // 1. Unprivileged actor denied registration
    const res_denied = try nativeSysPkgRegister(&dummy, &args);
    try std.testing.expectEqual(false, res_denied.boolean);

    // 2. Authorized but daemon excised to Ring 3 and absent on host:
    // bridge fails closed exactly like denial.
    setPkgContext(mockAuthAllow);
    const res_allowed = try nativeSysPkgRegister(&dummy, &args);
    try std.testing.expectEqual(false, res_allowed.boolean);

    // 3. Count fails closed without the daemon.
    const count_res = try nativeSysPkgCount(&dummy, &[_]Value{});
    try std.testing.expectEqual(@as(i64, -1), count_res.integer);

    // 4. Query fails closed without the daemon (no allocation made).
    var query_args = [_]Value{Value{ .string = "core.net" }};
    const query_res = try nativeSysPkgQuery(&dummy, &query_args);
    try std.testing.expectEqualStrings("", query_res.string);
}

test "pkg_abi: registration into Macros VM globals" {
    clearPkgContext();
    defer clearPkgContext();

    var chunk = @import("../../macros/chunk.zig").Chunk.init();
    defer chunk.deinit(std.testing.allocator);
    var vm = try VM.init(std.testing.allocator, &chunk);
    defer vm.deinit();

    try registerPkgSyscalls(&vm);
    try std.testing.expect(vm.globals.contains("sys_pkg_count"));
    try std.testing.expect(vm.globals.contains("sys_pkg_query"));
    try std.testing.expect(vm.globals.contains("sys_pkg_register"));
    try std.testing.expect(vm.globals.contains("sys_pkg_resolve"));
}
