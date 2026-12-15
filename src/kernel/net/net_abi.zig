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
const virtio_net_mod = @import("../drivers/virtio_net.zig");

/// Genesis CSpace object ids for the network device (assigned in kernel main).
pub const NET_OBJECT_ID: u32 = 4;
pub const NET_IRQ_OBJECT_ID: u32 = 11;

var owned_daemon: ?netd_mod.NetDaemon = null;

pub const DhcpOutcome = enum { offline, bound, link_local };

pub fn initDaemon(allocator: std.mem.Allocator, virt_dev: ?*virtio_net_mod.VirtioNetDevice) void {
    if (owned_daemon != null) return;
    const net_cap = cap_mod.Capability{
        .cap_type = .network_device,
        .rights = Rights.ALL,
        .object_id = NET_OBJECT_ID,
        .data_addr = if (virt_dev != null) @intFromPtr(virt_dev.?) else 0,
        .data_size = if (virt_dev != null) @sizeOf(virtio_net_mod.VirtioNetDevice) else 0,
    };
    const irq_cap = cap_mod.Capability{
        .cap_type = .irq_endpoint,
        .rights = Rights.WRITE,
        .object_id = NET_IRQ_OBJECT_ID,
        .data_addr = 0,
        .data_size = 0,
    };
    owned_daemon = netd_mod.NetDaemon.init(allocator, virt_dev, net_cap, irq_cap);
}

pub fn deinitDaemon() void {
    if (owned_daemon) |*daemon| daemon.deinit();
    owned_daemon = null;
}

pub fn getOwnedDaemon() ?*netd_mod.NetDaemon {
    if (owned_daemon) |*daemon| return daemon;
    return null;
}

pub fn getStack() ?*NetworkStack {
    const daemon = owned_daemon orelse return null;
    return daemon.stack;
}

pub fn startDhcp() DhcpOutcome {
    var daemon = &(owned_daemon orelse return .offline);
    const vdev = daemon.virtio_dev orelse return .offline;
    const bound = daemon.startDhcp() catch false;
    if (bound) return .bound;
    if (daemon.stack) |st| {
        st.dhcp_config = .{
            .ip = [4]u8{ 192, 168, 100, vdev.mac[5] },
            .subnet_mask = [4]u8{ 255, 255, 255, 0 },
            .gateway = [4]u8{ 192, 168, 100, 1 },
            .dns_server = [4]u8{ 1, 1, 1, 1 },
            .server_id = [4]u8{ 192, 168, 100, 1 },
            .lease_seconds = 86400,
            .bound = true,
        };
    }
    return .link_local;
}

pub fn setUdpBeaconHandler(handler: ?*const fn (ctx: ?*anyopaque, src_ip: [4]u8, payload: []const u8) void) void {
    var daemon = &(owned_daemon orelse return);
    daemon.setUdpBeaconHandler(null, handler);
}

pub fn poll() usize {
    var daemon = &(owned_daemon orelse return 0);
    return daemon.poll();
}

pub fn sendUdpBroadcast(port: u16, payload: []const u8) usize {
    const stack = getStack() orelse return 0;
    stack.sendUdpBroadcast(port, port, payload) catch return 0;
    return 1;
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
    const net_stack = active_net_stack orelse return Value{ .integer = -1 };
    const port = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    if (port == 0 or port > 65535) return Value{ .integer = -1 };
    const caller_id = getCallerActorId();
    const id = net_stack.listen(@intCast(port), caller_id) catch return Value{ .integer = -1 };
    return Value{ .integer = @as(i64, id) };
}

pub fn nativeSysNetAccept(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .integer = -1 };
    const net_stack = active_net_stack orelse return Value{ .integer = -1 };
    const listener_id = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    const caller_id = getCallerActorId();
    const conn_id = net_stack.accept(listener_id, caller_id) orelse return Value{ .integer = -1 };
    return Value{ .integer = @as(i64, conn_id) };
}

pub fn nativeSysNetRecv(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 2 or args[0] != .integer or args[1] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.READ)) return Value{ .string = "" };
    const net_stack = active_net_stack orelse return Value{ .string = "" };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .string = "" };
    const max_len_val = castToU32(args[1].integer) orelse return Value{ .string = "" };
    const to_read = @min(@as(usize, max_len_val), NET_RECV_SCRATCH_SIZE);
    if (to_read == 0) return Value{ .string = "" };
    const caller_id = getCallerActorId();

    var stack_buf: [1500]u8 = undefined;
    if (to_read <= stack_buf.len) {
        const n = net_stack.recvServer(conn_id, caller_id, stack_buf[0..to_read]);
        if (n == 0) return Value{ .string = "" };
        const duped = try vm.gcAllocator().dupe(u8, stack_buf[0..n]);
        return Value{ .string = duped };
    }

    const dyn_buf = try vm.gcAllocator().alloc(u8, to_read);
    const n = net_stack.recvServer(conn_id, caller_id, dyn_buf);
    if (n == 0) {
        vm.gcAllocator().free(dyn_buf);
        return Value{ .string = "" };
    }
    if (n < to_read) {
        const shrunk = try vm.gcAllocator().realloc(dyn_buf, n);
        return Value{ .string = shrunk };
    }
    return Value{ .string = dyn_buf };
}

pub fn nativeSysNetSend(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 2 or args[0] != .integer or args[1] != .string) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .integer = -1 };
    const net_stack = active_net_stack orelse return Value{ .integer = -1 };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .integer = -1 };
    const caller_id = getCallerActorId();
    const sent = net_stack.sendServer(conn_id, caller_id, args[1].string) catch return Value{ .integer = -1 };
    return Value{ .integer = @as(i64, @intCast(sent)) };
}

pub fn nativeSysNetClose(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return Value{ .boolean = false };
    const net_stack = active_net_stack orelse return Value{ .boolean = false };
    const conn_id = castToU32(args[0].integer) orelse return Value{ .boolean = false };
    const caller_id = getCallerActorId();
    net_stack.closeServer(conn_id, caller_id) catch return Value{ .boolean = false };
    return Value{ .boolean = true };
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

test "network abi listen and accept with dummy stack" {
    const allocator = std.testing.allocator;
    var chunk = @import("../../macros/chunk.zig").Chunk.init();
    defer chunk.deinit(allocator);

    var vm = try VM.init(allocator, &chunk);
    defer vm.deinit();

    var dummy_dev: @import("../drivers/virtio_net.zig").VirtioNetDevice = undefined;
    var stack = NetworkStack.init(&dummy_dev);

    setNetworkContext(&stack, testAllowAuth, null);
    defer clearNetworkContext();

    // Listen on 8080
    var listen_args = [_]Value{Value{ .integer = 8080 }};
    const listen_res = try nativeSysNetListen(&vm, &listen_args);
    try std.testing.expect(listen_res.integer >= 0);

    // Accept when no connections exist -> returns -1
    var accept_args = [_]Value{listen_res};
    const accept_res = try nativeSysNetAccept(&vm, &accept_args);
    try std.testing.expectEqual(@as(i64, -1), accept_res.integer);

    // Invalid port -> returns -1
    var invalid_port = [_]Value{Value{ .integer = 70000 }};
    const invalid_res = try nativeSysNetListen(&vm, &invalid_port);
    try std.testing.expectEqual(@as(i64, -1), invalid_res.integer);
}

test "network abi daemon ownership fails closed offline" {
    defer deinitDaemon();

    try std.testing.expectEqual(@as(?*netd_mod.NetDaemon, null), getOwnedDaemon());
    try std.testing.expectEqual(@as(?*NetworkStack, null), getStack());
    try std.testing.expectEqual(DhcpOutcome.offline, startDhcp());
    try std.testing.expectEqual(@as(usize, 0), poll());
    try std.testing.expectEqual(@as(usize, 0), sendUdpBroadcast(8123, "beacon"));

    initDaemon(std.testing.allocator, null);
    try std.testing.expect(getOwnedDaemon() != null);
    try std.testing.expectEqual(@as(?*NetworkStack, null), getStack());
    try std.testing.expectEqual(DhcpOutcome.offline, startDhcp());
}
