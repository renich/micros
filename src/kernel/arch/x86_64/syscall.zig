// MicrOS (µOS) x86_64 Fast Syscall (LSTAR/STAR) Substrate
// Provides fast userland syscall/sysret transitions with unforgeable stack isolation and CSpace gating.

const std = @import("std");
const builtin = @import("builtin");
const io = @import("io.zig");
const serial = @import("../../serial.zig");
const actor_mod = @import("../../actor.zig");
const cap_mod = @import("../../cap/capability.zig");
const CapType = cap_mod.CapType;
const Rights = cap_mod.Rights;
const vmm = @import("../../mem/vmm.zig");
pub const ipc_mod = @import("../../ipc/ring.zig");
const block_mod = @import("../../drivers/block.zig");
const net_device_mod = @import("../../boot_info.zig");
const fiber_mod = @import("../../../macros/fiber.zig");
const smp = @import("../../sched/smp.zig");
const gdt = @import("gdt.zig");

pub const SyscallNumber = enum(u64) {
    actor_count = 1,
    actor_spawn = 2,
    actor_wait = 3,
    actor_status = 4,
    actor_kill = 5,
    cap_grant = 6,
    cap_revoke = 7,
    mem_map = 8,
    mem_unmap = 9,
    storage_read = 10,
    storage_write = 11,
    ipc_send = 12,
    ipc_recv = 13,
    yield_cpu = 14,
    frame_info = 15,
    irq_ack = 16,
    reboot = 17,
    dev_read = 18,
    dev_write = 19,
    dev_sectors = 20,
    net_tx_frame = 21,
    net_rx_frame = 22,
    net_mac = 23,
    _,
};

pub const CpuControlBlock = extern struct {
    user_rsp: u64 align(8) = 0,
    kernel_rsp: u64 align(8) = 0,
    current_actor_id: u32 = 0,
    /// Set by the entry stub while GS_BASE points at this block; the IDT
    /// fault path uses it to un-swap GS after a trap inside a syscall.
    in_syscall: u32 = 0,
};

// syscall_entry.s addresses this block through raw GS offsets; lock the
// layout against drift (user_rsp 0, kernel_rsp 8, in_syscall 20).
comptime {
    std.debug.assert(@offsetOf(CpuControlBlock, "user_rsp") == 0);
    std.debug.assert(@offsetOf(CpuControlBlock, "kernel_rsp") == 8);
    std.debug.assert(@offsetOf(CpuControlBlock, "in_syscall") == 20);
}

pub var cpu_control_blocks: [smp.MAX_CORES]CpuControlBlock = [_]CpuControlBlock{.{}} ** smp.MAX_CORES;
var syscall_stacks: [smp.MAX_CORES][16384]u8 align(4096) = undefined;
pub var kernel_allocator: ?std.mem.Allocator = null;
pub var ring3_yield_total: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);
pub const MAX_IPC_PAYLOAD: usize = 48;
var ipc_inboxes: [actor_mod.MAX_ACTORS]?*ipc_mod.MpscRingBuffer =
    [_]?*ipc_mod.MpscRingBuffer{null} ** actor_mod.MAX_ACTORS;
var ipc_inbox_lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
var ipc_sequence: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub const MAX_DEV_SECTORS: usize = 8;
pub var block_device: ?*block_mod.BlockDevice = null;

pub fn setBlockDevice(dev: ?*block_mod.BlockDevice) void {
    block_device = dev;
}

pub const NET_FRAME_MAX: usize = 2048;
pub var net_device: ?*net_device_mod.NetDevice = null;

pub fn setNetDevice(dev: ?*net_device_mod.NetDevice) void {
    net_device = dev;
}

pub var frame_info_fn: ?*const fn (usize) ?u64 = null;
pub var irq_ack_fn: ?*const fn (u8) void = null;

pub fn setRegistry(registry: *actor_mod.ActorRegistry) void {
    actor_mod.active_registry = registry;
}

pub fn setAllocator(allocator: std.mem.Allocator) void {
    kernel_allocator = allocator;
}

pub fn setDeviceHandlers(
    info_fn: ?*const fn (usize) ?u64,
    ack_fn: ?*const fn (u8) void,
) void {
    frame_info_fn = info_fn;
    irq_ack_fn = ack_fn;
}

pub fn getCurrentActorId() u32 {
    const core = smp.global_topology.getCurrentCore();
    return cpu_control_blocks[core.core_id].current_actor_id;
}

pub fn setActorId(id: u32) void {
    const core = smp.global_topology.getCurrentCore();
    cpu_control_blocks[core.core_id].current_actor_id = id;
}

pub var nx_supported: bool = false;

fn cpuHasNx() bool {
    var eax: u32 = 0;
    var ebx: u32 = 0;
    var ecx: u32 = 0;
    var edx: u32 = 0;
    asm volatile ("cpuid"
        : [eax] "={eax}" (eax),
          [ebx] "={ebx}" (ebx),
          [ecx] "={ecx}" (ecx),
          [edx] "={edx}" (edx),
        : [leaf] "{eax}" (@as(u32, 0x8000_0001)),
    );
    return (edx & (1 << 20)) != 0;
}

/// Undo the entry stub's swapgs when a fault escaped from inside a
/// syscall dispatch. No-op on the normal trap path (in_syscall == 0).
pub fn recoverFromSyscallFault() void {
    if (builtin.is_test) return;
    const core = smp.global_topology.getCurrentCore();
    const ccb = &cpu_control_blocks[core.core_id];
    if (ccb.in_syscall == 0) return;
    ccb.in_syscall = 0;
    asm volatile ("swapgs");
}

pub fn getCallerActor() ?*actor_mod.Actor {
    const reg = actor_mod.active_registry orelse return null;
    return reg.get(getCurrentActorId());
}

fn releaseActorRef(actor: *actor_mod.Actor) void {
    actor.release();
}

pub fn checkCallerAuthority(cap_type: CapType, rights: u16) bool {
    const actor = getCallerActor() orelse return false;
    defer releaseActorRef(actor);
    if (actor.id == 0) return true;
    return actor.hasCap(cap_type, rights);
}

fn lockIpcInboxes() u64 {
    const flags = if (!builtin.is_test) io.pushfqAndCli() else 0;
    while (ipc_inbox_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
        if (!builtin.is_test) io.pause();
    }
    return flags;
}

fn unlockIpcInboxes(flags: u64) void {
    ipc_inbox_lock.store(0, .release);
    if (!builtin.is_test) io.popfq(flags);
}

fn inboxFor(id: u32) ?*ipc_mod.MpscRingBuffer {
    if (id >= actor_mod.MAX_ACTORS) return null;
    const flags = lockIpcInboxes();
    defer unlockIpcInboxes(flags);
    if (ipc_inboxes[id]) |existing| return existing;
    const alloc = kernel_allocator orelse return null;
    const created = ipc_mod.MpscRingBuffer.init(alloc, ipc_mod.DEFAULT_RING_CAPACITY) catch return null;
    ipc_inboxes[id] = created;
    return created;
}

/// Kernel-side drain of an actor inbox (supervisor mailbox in v1).
/// Returns false when the inbox is missing or empty. Inboxes are
/// created lazily on first send and intentionally leaked on actor
/// termination until a revocation-cleanup strike reclaims them.
pub fn popActorIpc(id: u32, frame: *ipc_mod.MessageFrame) bool {
    if (id >= actor_mod.MAX_ACTORS) return false;
    const flags = lockIpcInboxes();
    const inbox = ipc_inboxes[id];
    unlockIpcInboxes(flags);
    const found = inbox orelse return false;
    const popped = found.pop() orelse return false;
    frame.* = popped;
    return true;
}

/// Kernel-fiber IPC send used by in-kernel ABI bridges to Ring-3
/// daemons. Caller authority is enforced by the bridge before calling.
pub fn kernelSendIpc(dest: u32, payload: []const u8) bool {
    if (payload.len == 0 or payload.len > MAX_IPC_PAYLOAD) return false;
    const reg = actor_mod.active_registry orelse return false;
    const dest_actor = reg.get(dest) orelse return false;
    defer dest_actor.release();
    const inbox = inboxFor(dest) orelse return false;
    const seq = ipc_sequence.fetchAdd(1, .monotonic) +% 1;
    const frame = ipc_mod.MessageFrame.init(.user_data, seq, payload);
    return inbox.push(frame);
}

/// Kernel-fiber IPC receive for the currently scheduled actor.
pub fn kernelRecvIpcForCurrent(frame: *ipc_mod.MessageFrame) bool {
    const caller = getCallerActor() orelse return false;
    defer releaseActorRef(caller);
    return popActorIpc(caller.id, frame);
}

fn handleIpcSend(dest_id: u64, buf_ptr: u64, len: u64) i64 {
    if (!checkCallerAuthority(.actor_control, Rights.WRITE)) return -1;
    if (len == 0 or len > MAX_IPC_PAYLOAD) return -3;
    if (dest_id >= actor_mod.MAX_ACTORS) return -3;
    const USERLAND_MAX: u64 = 0x0000_7FFF_FFFF_FFFF;
    if (buf_ptr >= USERLAND_MAX or len > USERLAND_MAX - buf_ptr) return -3;
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (caller.page_table_base != 0 and
        !vmm.rangeIsUserAccessible(caller.page_table_base, buf_ptr, len)) return -3;
    const n_len: usize = @intCast(len);
    var payload: [MAX_IPC_PAYLOAD]u8 = undefined;
    const user_slice: []const u8 = @as([*]const u8, @ptrFromInt(buf_ptr))[0..n_len];
    @memcpy(payload[0..n_len], user_slice);
    const reg = actor_mod.active_registry orelse return -2;
    const dest: u32 = @intCast(dest_id);
    const dest_actor = reg.get(dest) orelse return -2;
    defer dest_actor.release();
    const inbox = inboxFor(dest) orelse return -2;
    const seq = ipc_sequence.fetchAdd(1, .monotonic) +% 1;
    const frame = ipc_mod.MessageFrame.init(.user_data, seq, payload[0..n_len]);
    if (!inbox.push(frame)) return -4;
    return @intCast(len);
}

fn handleIpcRecv(buf_ptr: u64, buf_len: u64) i64 {
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (buf_len == 0) return -3;
    const want: usize = @intCast(@min(buf_len, @as(u64, MAX_IPC_PAYLOAD)));
    const USERLAND_MAX: u64 = 0x0000_7FFF_FFFF_FFFF;
    if (buf_ptr >= USERLAND_MAX or buf_len > USERLAND_MAX - buf_ptr) return -3;
    if (caller.page_table_base != 0 and
        !vmm.rangeIsUserAccessible(caller.page_table_base, buf_ptr, want)) return -3;
    var frame: ipc_mod.MessageFrame = undefined;
    if (!popActorIpc(caller.id, &frame)) return -1;
    const have: usize = @min(frame.payload_len, MAX_IPC_PAYLOAD);
    const n = @min(want, have);
    const user_dst: []u8 = @as([*]u8, @ptrFromInt(buf_ptr))[0..n];
    @memcpy(user_dst, frame.payload[0..n]);
    return @intCast(n);
}

/// Point the entry stub at a per-actor syscall stack. Required once
/// yield_cpu can yield mid-dispatch: the shared per-core stack would
/// collide when two Ring-3 actors interleave syscalls on one core.
pub fn setActiveSyscallRsp(rsp: u64) void {
    const core = smp.global_topology.getCurrentCore();
    cpu_control_blocks[core.core_id].kernel_rsp = rsp;
}

pub fn defaultSyscallRsp() u64 {
    const core = smp.global_topology.getCurrentCore();
    const stack = &syscall_stacks[core.core_id];
    return @intFromPtr(stack.ptr) + stack.len;
}

fn devUserRangeOk(buf_ptr: u64, len: usize) bool {
    const USERLAND_MAX: u64 = 0x0000_7FFF_FFFF_FFFF;
    if (buf_ptr >= USERLAND_MAX or len > USERLAND_MAX - buf_ptr) return false;
    const caller = getCallerActor() orelse return false;
    defer releaseActorRef(caller);
    if (caller.page_table_base == 0) return true;
    return vmm.rangeIsUserAccessible(caller.page_table_base, buf_ptr, len);
}

fn handleDevRead(lba: u64, buf_ptr: u64, sectors: u64) i64 {
    if (!checkCallerAuthority(.storage_device, Rights.READ)) return -1;
    if (sectors == 0 or sectors > MAX_DEV_SECTORS) return -3;
    const dev = block_device orelse return -2;
    if (lba >= dev.total_sectors or sectors > dev.total_sectors - lba) return -3;
    const count: usize = @intCast(sectors);
    const buf_len = count * block_mod.SECTOR_SIZE;
    if (!devUserRangeOk(buf_ptr, buf_len)) return -3;
    var bounce: [MAX_DEV_SECTORS * block_mod.SECTOR_SIZE]u8 = undefined;
    dev.readSectors(lba, count, bounce[0..buf_len]) catch return -4;
    const user_dst: []u8 = @as([*]u8, @ptrFromInt(buf_ptr))[0..buf_len];
    @memcpy(user_dst, bounce[0..buf_len]);
    return @intCast(sectors);
}

fn handleDevWrite(lba: u64, buf_ptr: u64, sectors: u64) i64 {
    if (!checkCallerAuthority(.storage_device, Rights.WRITE)) return -1;
    if (sectors == 0 or sectors > MAX_DEV_SECTORS) return -3;
    const dev = block_device orelse return -2;
    if (lba >= dev.total_sectors or sectors > dev.total_sectors - lba) return -3;
    const count: usize = @intCast(sectors);
    const buf_len = count * block_mod.SECTOR_SIZE;
    if (!devUserRangeOk(buf_ptr, buf_len)) return -3;
    var bounce: [MAX_DEV_SECTORS * block_mod.SECTOR_SIZE]u8 = undefined;
    const user_src: []const u8 = @as([*]const u8, @ptrFromInt(buf_ptr))[0..buf_len];
    @memcpy(bounce[0..buf_len], user_src);
    dev.writeSectors(lba, count, bounce[0..buf_len]) catch return -4;
    return @intCast(sectors);
}

fn handleDevSectors() i64 {
    if (!checkCallerAuthority(.storage_device, Rights.READ)) return -1;
    const dev = block_device orelse return -2;
    return @intCast(dev.total_sectors);
}

fn handleNetTx(buf_ptr: u64, len: u64) i64 {
    if (!checkCallerAuthority(.network_device, Rights.WRITE)) return -1;
    if (len == 0 or len > NET_FRAME_MAX) return -3;
    const dev = net_device orelse return -2;
    const n: usize = @intCast(len);
    if (!devUserRangeOk(buf_ptr, n)) return -3;
    var bounce: [NET_FRAME_MAX]u8 = undefined;
    const user_src: []const u8 = @as([*]const u8, @ptrFromInt(buf_ptr))[0..n];
    @memcpy(bounce[0..n], user_src);
    dev.sendPacket(bounce[0..n]) catch return -4;
    return @intCast(n);
}

fn handleNetRx(buf_ptr: u64, cap: u64) i64 {
    if (!checkCallerAuthority(.network_device, Rights.READ)) return -1;
    if (cap == 0 or cap > NET_FRAME_MAX) return -3;
    const dev = net_device orelse return -2;
    const buflen: usize = @intCast(cap);
    if (!devUserRangeOk(buf_ptr, buflen)) return -3;
    var bounce: [NET_FRAME_MAX]u8 = undefined;
    const n = dev.pollReceive(bounce[0..buflen]) orelse return 0;
    const user_dst: []u8 = @as([*]u8, @ptrFromInt(buf_ptr))[0..n];
    @memcpy(user_dst, bounce[0..n]);
    return @intCast(n);
}

fn handleNetMac(out_ptr: u64) i64 {
    if (!checkCallerAuthority(.network_device, Rights.READ)) return -1;
    const dev = net_device orelse return -2;
    if (!devUserRangeOk(out_ptr, 6)) return -3;
    const dst: *[6]u8 = @ptrFromInt(out_ptr);
    dst.* = dev.mac;
    return 0;
}

pub fn initCore(core_id: u32) void {
    if (builtin.is_test) return;
    const ccb = &cpu_control_blocks[core_id];
    ccb.kernel_rsp = @intFromPtr(&syscall_stacks[core_id]) + syscall_stacks[core_id].len;

    // 1. Enable SCE in IA32_EFER. NXE (bit 11) only when CPUID advertises
    // NX support; setting it on a CPU without NX raises #GP at boot, and
    // inventing XD bits without NXE turns them into reserved-bit faults.
    nx_supported = cpuHasNx();
    vmm.nx_enabled = nx_supported;
    const efer = io.rdmsr(io.MSR_EFER);
    var efer_val = efer | 1;
    if (nx_supported) efer_val |= @as(u64, 1) << 11;
    io.wrmsr(io.MSR_EFER, efer_val);

    // 2. Configure IA32_STAR from the live GDT layout. SYSRET loads
    // SS = user_base + 8 and CS = user_base + 16, so user_base carries
    // RPL=3 selector bits: SS = USER_DS|3 (0x23), CS = USER_CS64|3 (0x2B).
    // SYSCALL loads CS = kernel_base (0x08), SS = kernel_base + 8 (0x10).
    comptime {
        std.debug.assert(gdt.KERNEL_DS == gdt.KERNEL_CS + 8);
        std.debug.assert(gdt.USER_DS == gdt.USER_CS32 + 8);
        std.debug.assert(gdt.USER_CS64 == gdt.USER_CS32 + 16);
    }
    const star_user: u64 = gdt.USER_CS32 | 3;
    const star_kernel: u64 = gdt.KERNEL_CS;
    const star_val: u64 = (star_user << 48) | (star_kernel << 32);
    io.wrmsr(io.MSR_STAR, star_val);

    // 3. Configure IA32_LSTAR with assembly entry point address
    micros_syscall_dispatch_slot = &kernelSyscallDispatch;
    io.wrmsr(io.MSR_LSTAR, @intFromPtr(&micros_syscall_entry));

    // 4. SFMASK clears TF(0x100) IF(0x200) DF(0x400) NT(0x4000) AC(0x40000)
    // on syscall entry so Ring 0 never inherits user-controlled flags.
    io.wrmsr(io.MSR_SFMASK, 0x00044700);

    // 5. Configure IA32_KERNEL_GS_BASE to point to per-core CpuControlBlock
    io.wrmsr(io.MSR_KERNEL_GS_BASE, @intFromPtr(ccb));
}

pub fn init() void {
    initCore(smp.global_topology.getCurrentCore().core_id);
}

// Entry stub lives in syscall_entry.s: a naked Zig asm block cannot keep
// its operand loads from clobbering the syscall number register before the
// template runs. The stub calls through micros_syscall_dispatch_slot.
extern fn micros_syscall_entry() void;
extern var micros_syscall_dispatch_slot: ?*const fn (u64, u64, u64, u64, u64, u64) callconv(.{ .x86_64_sysv = .{} }) i64;

fn handleActorSpawn(name_ptr: u64, name_len: u64) i64 {
    if (!checkCallerAuthority(.actor_control, Rights.WRITE)) return -1;
    if (name_len == 0 or name_len > 32 or name_ptr == 0) return -3;
    const USERLAND_MAX: u64 = 0x0000_7FFF_FFFF_FFFF;
    if (name_ptr >= USERLAND_MAX or name_len > USERLAND_MAX - name_ptr) return -3;

    const caller = getCallerActor();
    if (caller) |c| {
        defer releaseActorRef(c);
        if (c.page_table_base != 0) {
            // Every level must be U/S=1: cloned kernel identity pages are
            // present below USERLAND_MAX but are supervisor mappings.
            if (!vmm.rangeIsUserAccessible(c.page_table_base, name_ptr, name_len)) {
                return -3;
            }
        }
    }

    const reg = actor_mod.active_registry orelse return -2;
    const alloc = kernel_allocator orelse return -2;

    var safe_name: [32]u8 = undefined;
    const n_len: usize = @intCast(name_len);
    const user_slice: []const u8 = @as([*]const u8, @ptrFromInt(name_ptr))[0..n_len];
    @memcpy(safe_name[0..n_len], user_slice);

    const pml4_phys = vmm.createActorAddressSpace() orelse (if (builtin.is_test) 0 else return -2);
    const child = reg.spawn(
        alloc,
        getCurrentActorId(),
        safe_name[0..n_len],
        16,
        pml4_phys,
    ) catch {
        vmm.destroyActorAddressSpace(pml4_phys);
        return -2;
    };
    return @intCast(child.id);
}

fn handleActorKill(id_val: u64) i64 {
    if (!checkCallerAuthority(.actor_control, Rights.REVOKE)) return -1;
    const reg = actor_mod.active_registry orelse return -2;
    const alloc = kernel_allocator orelse return -2;
    if (id_val > std.math.maxInt(u32)) return -3;
    const id: u32 = @intCast(id_val);
    if (id == actor_mod.GENESIS_ACTOR_ID) return -1;
    reg.terminate(alloc, id) catch return -4;
    return 0;
}

fn handleActorStatus(id_val: u64) i64 {
    if (!checkCallerAuthority(.actor_control, Rights.READ)) return -1;
    const reg = actor_mod.active_registry orelse return -1;
    if (id_val > std.math.maxInt(u32)) return -1;
    const actor = reg.get(@intCast(id_val)) orelse return -1;
    defer releaseActorRef(actor);
    return @intFromEnum(actor.state);
}

fn handleCapGrant(target_id: u64, cap_slot: u64, rights_mask: u64) i64 {
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (cap_slot > std.math.maxInt(u32) or target_id > std.math.maxInt(u32)) return -3;
    const slot: u32 = @intCast(cap_slot);
    const target: u32 = @intCast(target_id);

    const cap = caller.getCap(slot) orelse return -2;
    if (!cap.canGrant()) return -1;

    const reg = actor_mod.active_registry orelse return -4;
    const dest = reg.get(target) orelse return -4;
    defer releaseActorRef(dest);

    var granted = cap;
    granted.rights = cap.rights & @as(u16, @truncate(rights_mask));
    // Grant through the caller's CSpace so the child cap keeps revocation
    // lineage to the parent slot (insertCap would orphan it).
    const handle = caller.cspace.grant(slot, dest.cspace, granted.rights) catch return -5;
    return @intCast(handle);
}

fn handleCapRevoke(cap_slot: u64) i64 {
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (cap_slot > std.math.maxInt(u32)) return -3;
    const slot: u32 = @intCast(cap_slot);
    caller.revokeCap(slot) catch return -2;
    return 0;
}

fn handleMemMap(virt: u64, phys: u64, flags: u64) i64 {
    if ((phys & 0xFFF) != 0 or (virt & 0xFFF) != 0) return -4;
    if (virt == 0 or virt >= 0x0000_8000_0000_0000) return -4;
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (!caller.authorizesPhysicalExtent(phys, 4096, Rights.WRITE)) return -1;
    if (caller.page_table_base == 0) return -2;
    // Allowlist only: caller may ask for WRITABLE and/or NO_EXECUTE. Every
    // other bit (phys-field bits, HUGE, PINNED, GLOBAL) is dropped, so a
    // Ring-3 frame cannot smuggle an arbitrary physical base into the PTE.
    var sanitized_flags = vmm.PAGE_PRESENT | vmm.PAGE_USER | vmm.PAGE_MMIO;
    if ((flags & vmm.PAGE_WRITABLE) != 0) {
        sanitized_flags |= vmm.PAGE_WRITABLE | vmm.PAGE_NO_EXECUTE;
    } else if ((flags & vmm.PAGE_NO_EXECUTE) != 0) {
        sanitized_flags |= vmm.PAGE_NO_EXECUTE;
    }
    const ptb = caller.page_table_base;
    if (!vmm.splitHugePages(ptb, virt)) return -3;
    // Never map over an existing leaf: cloned kernel identity pages and
    // already-mapped user pages are both collisions in the actor space.
    if ((vmm.pageTableEntry(ptb, virt) & vmm.PAGE_PRESENT) != 0) return -3;
    if (!vmm.mapPage(ptb, virt, phys, sanitized_flags)) return -3;
    if (!vmm.allowUserAccess(ptb, virt)) {
        _ = vmm.unmapPage(ptb, virt);
        return -3;
    }
    return 0;
}

fn handleMemUnmap(virt: u64) i64 {
    if ((virt & 0xFFF) != 0 or virt == 0 or virt >= 0x0000_8000_0000_0000) return -4;
    const caller = getCallerActor() orelse return -1;
    defer releaseActorRef(caller);
    if (!caller.hasCap(.memory_extent, Rights.WRITE) and caller.id != actor_mod.GENESIS_ACTOR_ID) return -1;
    if (caller.page_table_base == 0) return -2;
    const ptb = caller.page_table_base;
    if (!vmm.splitHugePages(ptb, virt)) return -3;
    const leaf = vmm.pageTableEntry(ptb, virt);
    // Cloned kernel identity leaves are supervisor mappings: unmapping one
    // from the actor space must never succeed.
    if ((leaf & vmm.PAGE_PRESENT) != 0 and (leaf & vmm.PAGE_USER) == 0) return -3;
    if (!vmm.unmapPage(ptb, virt)) {
        return -3;
    }
    return 0;
}

fn handleFrameInfo(frame_idx: u64) i64 {
    const has_net = checkCallerAuthority(.network_device, Rights.WRITE);
    const has_storage = checkCallerAuthority(.storage_device, Rights.WRITE);
    if (!has_net and !has_storage) return -1;

    if (frame_idx > std.math.maxInt(usize)) return -1;
    if (frame_info_fn) |info_fn| {
        const addr = info_fn(@intCast(frame_idx)) orelse return -1;
        return @as(i64, @bitCast(addr));
    }
    const mul = @mulWithOverflow(frame_idx, @as(u64, 4096));
    if (mul[1] != 0) return -1;
    return @as(i64, @bitCast(mul[0]));
}

fn handleIrqAck(irq: u64) i64 {
    if (!checkCallerAuthority(.irq_endpoint, Rights.WRITE)) return -1;
    if (irq_ack_fn) |ack_fn| {
        ack_fn(@intCast(irq & 0xFF));
        return 0;
    }
    return -2;
}

pub export fn kernelSyscallDispatch(
    num: u64,
    a1: u64,
    a2: u64,
    a3: u64,
    a4: u64,
    a5: u64,
) callconv(.{ .x86_64_sysv = .{} }) i64 {
    _ = a4;
    _ = a5;
    const sys_enum: SyscallNumber = @enumFromInt(num);
    return switch (sys_enum) {
        .yield_cpu => blk: {
            _ = ring3_yield_total.fetchAdd(1, .monotonic);
            // Return the CPU to the kernel scheduler so long-lived
            // Ring-3 daemons (IF-masked, no timer preemption) cannot
            // starve other fibers. Mid-dispatch yield safety: each
            // actor owns its syscall stack; the per-core CCB slots
            // (user_rsp, in_syscall) and the GS swap state are saved
            // across the yield so a nested syscall from another actor
            // cannot invert GS or steal this actor's return stack.
            if (!builtin.is_test) {
                const core = smp.global_topology.getCurrentCore();
                const ccb = &cpu_control_blocks[core.core_id];
                const saved_user_rsp = ccb.user_rsp;
                const saved_in_syscall = ccb.in_syscall;
                asm volatile ("swapgs");
                fiber_mod.yield();
                asm volatile ("swapgs");
                ccb.user_rsp = saved_user_rsp;
                ccb.in_syscall = saved_in_syscall;
            }
            break :blk @as(i64, 0);
        },
        .actor_count => blk: {
            if (!checkCallerAuthority(.actor_control, Rights.READ)) {
                break :blk @as(i64, -1);
            }
            if (actor_mod.active_registry) |reg| {
                break :blk @as(i64, @intCast(reg.active_count));
            }
            break :blk 0;
        },
        .actor_spawn => handleActorSpawn(a1, a2),
        .actor_kill => handleActorKill(a1),
        .actor_status => handleActorStatus(a1),
        .cap_grant => handleCapGrant(a1, a2, a3),
        .cap_revoke => handleCapRevoke(a1),
        .mem_map => handleMemMap(a1, a2, a3),
        .mem_unmap => handleMemUnmap(a1),
        .ipc_send => handleIpcSend(a1, a2, a3),
        .ipc_recv => handleIpcRecv(a1, a2),
        .frame_info => handleFrameInfo(a1),
        .irq_ack => handleIrqAck(a1),
        .dev_read => handleDevRead(a1, a2, a3),
        .dev_write => handleDevWrite(a1, a2, a3),
        .dev_sectors => handleDevSectors(),
        .net_tx_frame => handleNetTx(a1, a2),
        .net_rx_frame => handleNetRx(a1, a2),
        .net_mac => handleNetMac(a1),
        .reboot => blk: {
            if (!checkCallerAuthority(.actor_control, Rights.EXECUTE)) {
                break :blk @as(i64, -1);
            }
            break :blk @as(i64, 0);
        },
        else => -1,
    };
}

test "syscall control block alignment and msr constants" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(CpuControlBlock));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(CpuControlBlock));

    const cb: CpuControlBlock = .{
        .user_rsp = 0x0000_7FFF_FFFF_0000,
        .kernel_rsp = 0xFFFF_8000_0001_0000,
        .current_actor_id = 42,
    };
    try std.testing.expect(cb.user_rsp == 0x0000_7FFF_FFFF_0000);
    try std.testing.expect(cb.kernel_rsp == 0xFFFF_8000_0001_0000);
    try std.testing.expect(cb.current_actor_id == 42);

    const star_calc: u64 = ((@as(u64, gdt.USER_CS32) | 3) << 48) | (@as(u64, gdt.KERNEL_CS) << 32);
    try std.testing.expectEqual(@as(u64, 0x001B000800000000), star_calc);
}

test "syscall dispatch: invalid and unimplemented numbers return -1" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    setActorId(0);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }
    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    try std.testing.expectEqual(@as(i64, -1), kernelSyscallDispatch(0, 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -1), kernelSyscallDispatch(@intFromEnum(SyscallNumber.actor_wait), 0, 0, 0, 0, 0));
    // ipc_send is implemented; a zero-length payload fails validation.
    try std.testing.expectEqual(@as(i64, -3), kernelSyscallDispatch(@intFromEnum(SyscallNumber.ipc_send), 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -1), kernelSyscallDispatch(std.math.maxInt(u64), 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -1), kernelSyscallDispatch(1 << 52, 0, 0, 0, 0, 0));
}

test "dev syscalls fail closed without a registered device" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    setActorId(0);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
        block_device = null;
        net_device = null;
    }
    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    var buf: [512]u8 = undefined;
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.dev_sectors), 0, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.dev_read), 0, @intFromPtr(&buf), 1, 0, 0));
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.dev_write), 0, @intFromPtr(&buf), 1, 0, 0));
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.net_tx_frame), @intFromPtr(&buf), 4, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.net_rx_frame), @intFromPtr(&buf), 4, 0, 0, 0));
    try std.testing.expectEqual(@as(i64, -2), kernelSyscallDispatch(@intFromEnum(SyscallNumber.net_mac), @intFromPtr(&buf), 0, 0, 0, 0));
}

test "ipc send/recv loopback roundtrip" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    setActorId(0);
    defer {
        if (ipc_inboxes[0]) |ib| {
            ib.deinit(allocator);
            ipc_inboxes[0] = null;
        }
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    var msg: [5]u8 = .{ 'h', 'e', 'l', 'l', 'o' };
    const sent = kernelSyscallDispatch(
        @intFromEnum(SyscallNumber.ipc_send),
        0,
        @intFromPtr(&msg),
        5,
        0,
        0,
    );
    try std.testing.expectEqual(@as(i64, 5), sent);

    var buf: [48]u8 = undefined;
    const got = kernelSyscallDispatch(
        @intFromEnum(SyscallNumber.ipc_recv),
        @intFromPtr(&buf),
        48,
        0,
        0,
        0,
    );
    try std.testing.expectEqual(@as(i64, 5), got);
    try std.testing.expectEqualSlices(u8, "hello", buf[0..5]);

    const empty_again = kernelSyscallDispatch(
        @intFromEnum(SyscallNumber.ipc_recv),
        @intFromPtr(&buf),
        48,
        0,
        0,
        0,
    );
    try std.testing.expectEqual(@as(i64, -1), empty_again);
}

test "syscall dispatch: genesis actor has root authority" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    setActorId(0);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    // Yield
    try std.testing.expectEqual(@as(i64, 0), kernelSyscallDispatch(@intFromEnum(SyscallNumber.yield_cpu), 0, 0, 0, 0, 0));

    // Actor count
    try std.testing.expectEqual(@as(i64, 1), kernelSyscallDispatch(@intFromEnum(SyscallNumber.actor_count), 0, 0, 0, 0, 0));

    // Actor status
    try std.testing.expectEqual(@as(i64, @intFromEnum(actor_mod.ActorState.ready)), kernelSyscallDispatch(@intFromEnum(SyscallNumber.actor_status), genesis.id, 0, 0, 0, 0));

    // Frame info
    try std.testing.expectEqual(@as(i64, 4096), kernelSyscallDispatch(@intFromEnum(SyscallNumber.frame_info), 1, 0, 0, 0, 0));

    // Reboot
    try std.testing.expectEqual(@as(i64, 0), kernelSyscallDispatch(@intFromEnum(SyscallNumber.reboot), 0, 0, 0, 0, 0));
}

test "syscall dispatch: capability gating rejects untrusted actor without capabilities" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    // Spawn Genesis actor at ID 0 first
    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    // Spawn untrusted actor (will receive ID 1)
    const untrusted = try registry.spawn(allocator, genesis.id, "untrusted", 16, 0);
    defer registry.terminate(allocator, untrusted.id) catch {};

    try std.testing.expect(untrusted.id != 0);
    setActorId(untrusted.id);

    // Untrusted actor cannot spawn without actor_control capability
    const spawn_res = kernelSyscallDispatch(@intFromEnum(SyscallNumber.actor_spawn), @intFromPtr("test"), 4, 0, 0, 0);
    try std.testing.expectEqual(@as(i64, -1), spawn_res);

    // Untrusted actor cannot query frame_info without network_device or storage_device capability
    const frame_res = kernelSyscallDispatch(@intFromEnum(SyscallNumber.frame_info), 1, 0, 0, 0, 0);
    try std.testing.expectEqual(@as(i64, -1), frame_res);

    // Untrusted actor cannot ack IRQ without irq_endpoint capability
    const irq_res = kernelSyscallDispatch(@intFromEnum(SyscallNumber.irq_ack), 10, 0, 0, 0, 0);
    try std.testing.expectEqual(@as(i64, -1), irq_res);

    // Grant actor network_device capability and verify frame_info succeeds
    const net_cap = cap_mod.Capability{
        .cap_type = .network_device,
        .rights = Rights.READ | Rights.WRITE,
        .object_id = 1,
        .data_addr = 0,
        .data_size = 0,
    };
    _ = try untrusted.insertCap(net_cap);

    const authorized_frame = kernelSyscallDispatch(@intFromEnum(SyscallNumber.frame_info), 2, 0, 0, 0, 0);
    try std.testing.expectEqual(@as(i64, 8192), authorized_frame);
}

test "handleMemMap capability extent check and PAGE_ANON sanitization" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};

    const actor = try registry.spawn(allocator, genesis.id, "worker", 16, 0);
    defer registry.terminate(allocator, actor.id) catch {};

    const mem_cap = cap_mod.Capability{
        .cap_type = .memory_extent,
        .rights = Rights.READ | Rights.WRITE,
        .object_id = 0,
        .data_addr = 0x100000,
        .data_size = 0x2000,
    };
    _ = try actor.insertCap(mem_cap);
    setActorId(actor.id);

    // Physical extent outside capability range is rejected
    const unauth_res = handleMemMap(0x400000, 0x200000, vmm.PAGE_ANON);
    try std.testing.expectEqual(@as(i64, -1), unauth_res);

    // Authorized extent passes capability check (fails with -2 due to null page_table_base in mock)
    const auth_res = handleMemMap(0x400000, 0x100000, vmm.PAGE_ANON);
    try std.testing.expectEqual(@as(i64, -2), auth_res);
}

test "handleActorSpawn rejects kernel virtual addresses" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};
    setActorId(0);

    const kernel_ptr: u64 = 0xFFFF_8000_0000_1000;
    const res = handleActorSpawn(kernel_ptr, 10);
    try std.testing.expectEqual(@as(i64, -3), res);
}

test "handleActorSpawn safe user copy and spawn" {
    const allocator = std.testing.allocator;
    var registry = actor_mod.ActorRegistry.init();
    setRegistry(&registry);
    setAllocator(allocator);
    defer {
        actor_mod.active_registry = null;
        kernel_allocator = null;
    }

    const genesis = try registry.spawn(allocator, 0, "genesis", 16, 0);
    defer registry.terminate(allocator, genesis.id) catch {};
    setActorId(0);

    const test_name = "test_worker";
    const name_ptr: u64 = @intFromPtr(test_name.ptr);
    const child_id = handleActorSpawn(name_ptr, test_name.len);
    try std.testing.expect(child_id > 0);
    defer registry.terminate(allocator, @intCast(child_id)) catch {};

    const child = registry.get(@intCast(child_id)).?;
    defer releaseActorRef(child);
    try std.testing.expectEqualStrings("test_worker", child.getName());
}
