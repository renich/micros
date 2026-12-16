// libmicros: minimal freestanding Ring-3 runtime for MicrOS actors.
// SPEC-TECH-AGENT-001 Step 4: syscall wrappers, bounded arena allocator,
// and a cooperative fiber scheduler over the SysV context switch.
// Zero libc. All authority flows through kernel capability syscalls only.
const std = @import("std");

// Syscall numbers mirror kernel SyscallNumber (src/kernel/arch/x86_64/syscall.zig).
// The colocated test below locks the values so drift fails loudly.
pub const SyscallNumber = enum(u64) {
    actor_count = 1,
    actor_spawn = 2,
    actor_status = 4,
    cap_grant = 6,
    cap_revoke = 7,
    mem_map = 8,
    mem_unmap = 9,
    ipc_send = 12,
    ipc_recv = 13,
    yield_cpu = 14,
    frame_info = 15,
    reboot = 17,
    dev_read = 18,
    dev_write = 19,
    dev_sectors = 20,
    net_tx_frame = 21,
    net_rx_frame = 22,
    net_mac = 23,
    _,
};

/// Raw syscall. User ABI: rax = number, rdi/rsi/rdx/r10/r8 = args 1..5.
/// The kernel entry shim shuffles these into SysV dispatch registers.
pub fn raw(num: SyscallNumber, a1: u64, a2: u64, a3: u64, a4: u64, a5: u64) i64 {
    var ret: i64 = 0;
    asm volatile ("syscall"
        : [ret] "={rax}" (ret),
        : [num] "{rax}" (@intFromEnum(num)),
          [a1] "{rdi}" (a1),
          [a2] "{rsi}" (a2),
          [a3] "{rdx}" (a3),
          [a4] "{r10}" (a4),
          [a5] "{r8}" (a5),
          // The kernel return path zeroes every argument register
          // (syscall_entry.s) and the syscall instruction clobbers
          // rcx/r11: declare all of them clobbered so no live value is
          // allocated to an argument register across the call.
        : .{
          .rcx = true,
          .r11 = true,
          .rdi = true,
          .rsi = true,
          .rdx = true,
          .r10 = true,
          .r8 = true,
          .r9 = true,
          .memory = true,
        });
    return ret;
}

pub fn yieldCpu() i64 {
    return raw(.yield_cpu, 0, 0, 0, 0, 0);
}

pub fn actorCount() i64 {
    return raw(.actor_count, 0, 0, 0, 0, 0);
}

pub fn actorStatus(id: u64) i64 {
    return raw(.actor_status, id, 0, 0, 0, 0);
}

pub fn memMap(virt: u64, phys: u64, flags: u64) i64 {
    return raw(.mem_map, virt, phys, flags, 0, 0);
}

pub fn memUnmap(virt: u64) i64 {
    return raw(.mem_unmap, virt, 0, 0, 0, 0);
}

pub fn capGrant(target_actor: u64, cap_handle: u64) i64 {
    return raw(.cap_grant, target_actor, cap_handle, 0, 0, 0);
}

pub fn capRevoke(cap_handle: u64) i64 {
    return raw(.cap_revoke, cap_handle, 0, 0, 0, 0);
}

/// Send a payload (max 48 bytes, the kernel frame capacity) to an actor.
/// Returns the byte count sent, or a negative errno-style code.
pub fn ipcSend(dest_actor: u64, payload: []const u8) i64 {
    return raw(.ipc_send, dest_actor, @intFromPtr(payload.ptr), @intCast(payload.len), 0, 0);
}

pub const bulk = @import("bulk.zig");

/// Send a bulk message (any length up to 65535) as numbered IPC chunks.
/// Returns the total byte count sent, or a negative code on failure.
pub fn sendBulk(dest_actor: u64, msg_id: u16, data: []const u8) i64 {
    if (data.len == 0 or data.len > 0xFFFF) return -3;
    var offset: usize = 0;
    while (offset < data.len) {
        const end = @min(offset + bulk.CHUNK_DATA_MAX, data.len);
        var frame: [bulk.FRAME_PAYLOAD_MAX]u8 = undefined;
        const flen = bulk.encodeChunk(&frame, msg_id, @intCast(offset), @intCast(data.len), data[offset..end]);
        const sent = ipcSend(dest_actor, frame[0..flen]);
        if (sent != @as(i64, @intCast(flen))) return -1;
        offset = end;
    }
    return @intCast(data.len);
}

/// Receive the next queued payload into `buf`. Returns bytes copied,
/// or -1 when the caller's inbox is empty.
pub fn ipcRecv(buf: []u8) i64 {
    return raw(.ipc_recv, @intFromPtr(buf.ptr), @intCast(buf.len), 0, 0, 0);
}

/// Device-token sector read (max 8 sectors per call, 512B each).
/// Requires a storage_device READ capability in the caller's CSpace.
pub fn devRead(lba: u64, buf: []u8) i64 {
    return raw(.dev_read, lba, @intFromPtr(buf.ptr), @intCast(buf.len / 512), 0, 0);
}

pub fn devWrite(lba: u64, buf: []const u8) i64 {
    return raw(.dev_write, lba, @intFromPtr(buf.ptr), @intCast(buf.len / 512), 0, 0);
}

pub fn devSectors() i64 {
    return raw(.dev_sectors, 0, 0, 0, 0, 0);
}

/// Send one Ethernet frame through the cap-gated network device.
/// Returns the frame length sent, or a negative sentinel.
pub fn netTx(buf: []const u8) i64 {
    return raw(.net_tx_frame, @intFromPtr(buf.ptr), @intCast(buf.len), 0, 0, 0);
}

/// Poll one received Ethernet frame. Returns its length, 0 when no
/// frame is queued, or a negative sentinel.
pub fn netRx(buf: []u8) i64 {
    return raw(.net_rx_frame, @intFromPtr(buf.ptr), @intCast(buf.len), 0, 0, 0);
}

/// Fetch the network device MAC address. Returns 0 on success.
pub fn netMac(out: *[6]u8) i64 {
    return raw(.net_mac, @intFromPtr(out), 0, 0, 0, 0);
}

pub fn frameInfo(frame_idx: u64) i64 {
    return raw(.frame_info, frame_idx, 0, 0, 0, 0);
}

/// Terminate this actor. No exit syscall exists yet, so the interim exit
/// path is a contained Ring-3 fault: the kernel terminates the actor and
/// reclaims its address space. Invariant: never returns.
pub fn exitNow() noreturn {
    asm volatile ("ud2");
    unreachable;
}

// --- Bounded arena allocator -------------------------------------------------
// Fixed static arena; allocation failure is OutOfMemory, never growth.
// Sized for pilot-scale Ring-3 daemons (Step 4); capability-backed heap
// growth via mem_map arrives with later strikes.

pub const ARENA_SIZE: usize = 1024 * 1024;

var arena_buf: [ARENA_SIZE]u8 align(16) = undefined;
var arena_off: usize = 0;

// Plain bump allocation over the static arena. ArenaAllocator over a
// FixedBufferAllocator was rejected: its exponential chunk requests
// fragment the fixed buffer and fail large allocations spuriously.
fn bumpAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    const self: *usize = @ptrCast(@alignCast(ctx));
    const aligned = std.mem.alignForward(usize, self.*, alignment.toByteUnits());
    if (aligned < self.*) return null;
    const end = aligned + len;
    if (end < aligned or end > ARENA_SIZE) return null;
    self.* = end;
    return arena_buf[aligned..end].ptr;
}

fn bumpResize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    _ = alignment;
    _ = ret_addr;
    const self: *usize = @ptrCast(@alignCast(ctx));
    const start = @intFromPtr(buf.ptr) - @intFromPtr(&arena_buf);
    if (new_len <= buf.len) {
        if (start + buf.len == self.*) self.* = start + new_len;
        return true;
    }
    if (start + buf.len != self.*) return false;
    const end = start + new_len;
    if (end < start or end > ARENA_SIZE) return false;
    self.* = end;
    return true;
}

fn bumpRemap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    _ = ctx;
    _ = buf;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return null;
}

fn bumpFree(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = ctx;
    _ = buf;
    _ = alignment;
    _ = ret_addr;
}

const bump_vtable = std.mem.Allocator.VTable{
    .alloc = bumpAlloc,
    .resize = bumpResize,
    .remap = bumpRemap,
    .free = bumpFree,
};

/// Runtime-built allocator. The comptime-constant allocator value can be
/// materialized as a 16-byte constant-pool copy whose absolute reference
/// truncates under the small addressing the compiler picks for struct
/// constants, while field-wise stores and loads through a mutable
/// variable use full-width absolutes. Call initRuntime() once first.
var runtime_allocator: std.mem.Allocator = undefined;

pub fn initRuntime() void {
    runtime_allocator.ptr = @ptrCast(&arena_off);
    runtime_allocator.vtable = &bump_vtable;
}

pub fn makeAllocator() std.mem.Allocator {
    return runtime_allocator;
}

// --- Cooperative fiber scheduler ---------------------------------------------
// Tasks run until they yieldNow() or complete. Stacks come from the
// caller-supplied allocator and are never returned (arena discipline).

pub const MAX_TASKS: usize = 8;
pub const TASK_STACK_SIZE: usize = 256 * 1024;

pub const TaskFn = *const fn (arg: ?*anyopaque) void;

extern fn switchContextSysV(save_rsp: *usize, load_rsp: usize) void;

pub const Task = struct {
    rsp: usize = 0,
    done: bool = false,
    entry: TaskFn = undefined,
    arg: ?*anyopaque = null,
    stack: []u8 = &.{},

    fn initStack(self: *Task) void {
        const top = @intFromPtr(self.stack.ptr) + self.stack.len;
        var sp = std.mem.alignBackward(usize, top, 16);
        sp -= 8;
        @as(*usize, @ptrFromInt(sp)).* = 0;
        sp -= 8;
        @as(*usize, @ptrFromInt(sp)).* = @intFromPtr(&taskTrampoline);
        for (0..6) |_| {
            sp -= 8;
            @as(*usize, @ptrFromInt(sp)).* = 0;
        }
        self.rsp = sp;
    }
};

pub const Scheduler = struct {
    tasks: [MAX_TASKS]Task = undefined,
    count: usize = 0,
    saved_rsp: usize = 0,

    pub fn addTask(
        self: *Scheduler,
        alloc: std.mem.Allocator,
        entry: TaskFn,
        arg: ?*anyopaque,
    ) !void {
        if (self.count >= MAX_TASKS) return error.TooManyTasks;
        const stack = try alloc.alloc(u8, TASK_STACK_SIZE);
        var task = Task{ .entry = entry, .arg = arg, .stack = stack };
        task.initStack();
        self.tasks[self.count] = task;
        self.count += 1;
    }

    pub fn run(self: *Scheduler) void {
        active_scheduler = self;
        defer active_scheduler = null;
        while (true) {
            var remaining = false;
            for (self.tasks[0..self.count]) |*task| {
                if (task.done) continue;
                remaining = true;
                current_task = task;
                switchContextSysV(&self.saved_rsp, task.rsp);
            }
            if (!remaining) break;
        }
        current_task = null;
    }
};

var active_scheduler: ?*Scheduler = null;
var current_task: ?*Task = null;

fn taskTrampoline() void {
    const sched = active_scheduler.?;
    const task = current_task.?;
    task.entry(task.arg);
    task.done = true;
    switchContextSysV(&task.rsp, sched.saved_rsp);
    // Invariant: scheduler never re-enters a done task, so the switch
    // above never returns here.
    unreachable;
}

/// Cooperatively yield to the scheduler. No-op outside a scheduled task.
pub fn yieldNow() void {
    const sched = active_scheduler orelse return;
    const task = current_task orelse return;
    switchContextSysV(&task.rsp, sched.saved_rsp);
}

// --- Host tests --------------------------------------------------------------
// Syscall wrappers are compile-checked but not executed on the host; the
// allocator and scheduler run for real against the SysV context switch.

test "syscall numbers mirror the kernel ABI" {
    try std.testing.expectEqual(@as(u64, 1), @intFromEnum(SyscallNumber.actor_count));
    try std.testing.expectEqual(@as(u64, 6), @intFromEnum(SyscallNumber.cap_grant));
    try std.testing.expectEqual(@as(u64, 8), @intFromEnum(SyscallNumber.mem_map));
    try std.testing.expectEqual(@as(u64, 12), @intFromEnum(SyscallNumber.ipc_send));
    try std.testing.expectEqual(@as(u64, 13), @intFromEnum(SyscallNumber.ipc_recv));
    try std.testing.expectEqual(@as(u64, 14), @intFromEnum(SyscallNumber.yield_cpu));
    try std.testing.expectEqual(@as(u64, 15), @intFromEnum(SyscallNumber.frame_info));
    try std.testing.expectEqual(@as(u64, 17), @intFromEnum(SyscallNumber.reboot));
    try std.testing.expectEqual(@as(u64, 18), @intFromEnum(SyscallNumber.dev_read));
    try std.testing.expectEqual(@as(u64, 20), @intFromEnum(SyscallNumber.dev_sectors));
}

test "arena allocator serves bounded allocations and fails closed" {
    initRuntime();
    const a = makeAllocator();
    const s = try a.dupe(u8, "libmicros");
    try std.testing.expectEqualStrings("libmicros", s);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, ARENA_SIZE * 2));
    const grown = try a.alloc(u8, 16);
    try std.testing.expectEqual(@as(usize, 16), grown.len);
}

var sched_log: [32]u32 = undefined;
var sched_log_len: usize = 0;

fn pushLog(v: u32) void {
    sched_log[sched_log_len] = v;
    sched_log_len += 1;
}

fn taskA(arg: ?*anyopaque) void {
    _ = arg;
    for (0..3) |_| {
        pushLog(1);
        yieldNow();
    }
}

fn taskB(arg: ?*anyopaque) void {
    _ = arg;
    for (0..3) |_| {
        pushLog(2);
        yieldNow();
    }
}

test "scheduler round-robins tasks deterministically" {
    sched_log_len = 0;
    var buf: [512 * 1024]u8 align(16) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    var sched = Scheduler{};
    try sched.addTask(fba.allocator(), taskA, null);
    try sched.addTask(fba.allocator(), taskB, null);
    sched.run();
    try std.testing.expectEqual(@as(usize, 6), sched_log_len);
    const expected = [_]u32{ 1, 2, 1, 2, 1, 2 };
    try std.testing.expectEqualSlices(u32, &expected, sched_log[0..sched_log_len]);
    try std.testing.expect(sched.tasks[0].done and sched.tasks[1].done);
}
