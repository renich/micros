// MicrOS (µOS) Actor Lifecycle & Execution Runtime
// Handles compilation, fiber attachment, initial capability delegation,
// and execution state transitions for actors.

const std = @import("std");
const actor_mod = @import("actor.zig");
const cap_mod = @import("cap/capability.zig");
const chunk_mod = @import("../macros/chunk.zig");
const compiler_mod = @import("../macros/compiler.zig");
const parser_mod = @import("../macros/parser.zig");
const vm_mod = @import("../macros/vm.zig");
const gc_mod = @import("../macros/gc.zig");
const fiber_mod = @import("../macros/fiber.zig");
const vmm = @import("mem/vmm.zig");
const serial = @import("serial.zig");
const fb_mod = @import("fb.zig");
const boot_info_mod = @import("boot_info.zig");
const abi_mod = @import("abi.zig");
const window_abi_mod = @import("compositor/window_abi.zig");
const elf_loader = @import("elf_loader.zig");
const pmm = @import("mem/pmm.zig");
const syscall_mod = @import("arch/x86_64/syscall.zig");

pub const ActorThreadContext = struct {
    allocator: std.mem.Allocator,
    actor: *actor_mod.Actor,
    vm: *vm_mod.VM,
    owns_chunk: bool = true,
};

pub var global_sched: ?*fiber_mod.Scheduler = null;
pub var global_registry: ?*actor_mod.ActorRegistry = null;
pub var global_fb: ?*fb_mod.Framebuffer = null;
pub var bundle_read_fn: ?*const fn (name: []const u8) ?[]const u8 = null;

pub fn init(
    sched: *fiber_mod.Scheduler,
    registry: *actor_mod.ActorRegistry,
    fb: ?*fb_mod.Framebuffer,
    read_fn: ?*const fn (name: []const u8) ?[]const u8,
) void {
    global_sched = sched;
    global_registry = registry;
    global_fb = fb;
    bundle_read_fn = read_fn;
}

pub fn actorYieldCheck(vm: *vm_mod.VM) anyerror!void {
    if (vm.user_data) |ud| {
        const actor: *actor_mod.Actor = @ptrCast(@alignCast(ud));
        if (actor.state == .terminated) return error.ActorTerminated;
    }
}

fn cleanupActorThread(act_ctx: *ActorThreadContext, vm: *vm_mod.VM, actor: *actor_mod.Actor) void {
    if (actor.state == .paused) return;
    if (vm.gc_heap) |h| {
        h.deinit();
        act_ctx.allocator.destroy(h);
        vm.gc_heap = null;
    }
    vm.deinit();
    act_ctx.allocator.destroy(vm);
    if (act_ctx.owns_chunk) {
        vm.chunk.deinit(act_ctx.allocator);
        act_ctx.allocator.destroy(vm.chunk);
    }
    const actor_id = actor.id;
    const alloc = act_ctx.allocator;
    act_ctx.allocator.destroy(act_ctx);
    if (vmm.kernel_pml4_phys != 0 and vmm.readCr3() != vmm.kernel_pml4_phys) {
        vmm.switchAddressSpace(vmm.kernel_pml4_phys);
    }
    if (global_registry) |reg| {
        reg.terminate(alloc, actor_id) catch {
            actor.release();
        };
    } else {
        actor.release();
    }
}

fn logActorCrash(actor: *actor_mod.Actor, vm: *vm_mod.VM, err: anyerror) void {
    if (actor.state != .terminated) actor.state = .faulted;
    serial.writeString("[kernel] Spawned Actor crashed: ");
    serial.writeString(@errorName(err));
    if (err == vm_mod.InterpretError.RuntimeError and vm.last_missing_symbol != null) {
        serial.writeString(" [Undefined: '");
        serial.writeString(vm.last_missing_symbol.?);
        serial.writeString("']");
    }
    serial.writeString(" frames=");
    serial.writeDec(vm.frame_count);
    serial.writeString(" ip=");
    serial.writeHex(vm.ip);
    serial.writeString(" sp=");
    serial.writeHex(vm.sp);
    serial.writeString("\n");
}

pub fn actorThread(ctx: ?*anyopaque) void {
    const act_ctx = @as(*ActorThreadContext, @ptrCast(@alignCast(ctx.?)));
    const actor = act_ctx.actor;
    var vm = act_ctx.vm;
    defer cleanupActorThread(act_ctx, vm, actor);
    if (actor.state == .terminated or actor.state == .faulted) return;
    actor.transitionTo(.running) catch return;
    vm.run(0) catch |err| {
        if (err == vm_mod.InterpretError.OutOfGas) {
            actor.state = .paused;
            serial.writeString("[kernel] Actor parked on OutOfGas\n");
            return;
        }
        logActorCrash(actor, vm, err);
        return;
    };
    actor.state = .terminated;
}

pub fn compileActorScript(allocator: std.mem.Allocator, name: []const u8, source: []const u8) anyerror!*chunk_mod.Chunk {
    const chunk = try allocator.create(chunk_mod.Chunk);
    chunk.* = chunk_mod.Chunk.init();
    errdefer {
        chunk.deinit(allocator);
        allocator.destroy(chunk);
    }
    var compiler = compiler_mod.Compiler.init(allocator, chunk);
    var p = parser_mod.Parser.init(allocator, source);
    while (p.current_token.token_type != .eof) {
        const stmt = p.parseStatement() catch |err| {
            serial.writeString("[kernel] Actor compilation failed for '");
            serial.writeString(name);
            serial.writeString("': ");
            serial.writeString(@errorName(err));
            serial.writeString("\n");
            return err;
        };
        defer stmt.deinit(allocator);
        try compiler.compile(stmt);
    }
    try chunk.writeChunk(allocator, @intFromEnum(chunk_mod.OpCode.return_op));
    return chunk;
}

pub fn logActorSpawn(id: u32, name: []const u8) void {
    serial.writeString("  [  \x1b[32mok\x1b[0m  ] spawn: Actor ");
    serial.writeDec(id);
    serial.writeString(" (");
    serial.writeString(name);
    serial.writeString("\x1b[97m) online\x1b[0m\n");
}

pub fn runVmCollect(ctx: *anyopaque) void {
    const vm_inst: *vm_mod.VM = @ptrCast(@alignCast(ctx));
    if (vm_inst.gc_heap) |h| vm_inst.collect(h);
}

pub fn attachActorVm(allocator: std.mem.Allocator, child: *actor_mod.Actor, chunk: *chunk_mod.Chunk) !void {
    const sched = global_sched orelse return error.SchedulerNotReady;
    const child_vm = try allocator.create(vm_mod.VM);
    try child_vm.initInPlace(allocator, chunk);
    errdefer {
        child_vm.deinit();
        allocator.destroy(child_vm);
    }
    const heap = try allocator.create(gc_mod.Heap);
    heap.* = gc_mod.Heap.init(allocator);
    heap.gc_callback = runVmCollect;
    heap.gc_ctx = child_vm;
    child_vm.gc_heap = heap;
    errdefer {
        heap.deinit();
        allocator.destroy(heap);
    }

    try abi_mod.registerSyscalls(child_vm);
    if (child.gas_budget > 0) {
        child_vm.setGasLimit(child.gas_budget);
    }
    child_vm.user_data = child;
    child_vm.yield_hook = actorYieldCheck;
    const act_ctx = try allocator.create(ActorThreadContext);
    act_ctx.* = .{
        .allocator = allocator,
        .actor = child,
        .vm = child_vm,
        .owns_chunk = true,
    };
    errdefer allocator.destroy(act_ctx);

    _ = child.ref_count.fetchAdd(1, .acquire);
    errdefer _ = child.ref_count.fetchSub(1, .release);

    const fib = try sched.spawn(actorThread, act_ctx);
    child.fiber_ctx = @ptrCast(fib);
}

pub fn isVerifiedSystemScript(name: []const u8, source: []const u8) bool {
    const base = if (std.mem.endsWith(u8, name, ".mx")) name[0 .. name.len - 3] else name;
    const sys_names = [_][]const u8{ "ush", "harness", "installer", "rebuild", "httpd", "web", "vedit", "desk" };
    var is_sys = false;
    for (sys_names) |sname| {
        if (std.mem.eql(u8, base, sname)) {
            is_sys = true;
            break;
        }
    }
    if (!is_sys) return false;
    const read_fn = bundle_read_fn orelse return false;
    var mx_buf: [32]u8 = undefined;
    const bsrc = read_fn(name) orelse blk: {
        if (base.len + 3 > mx_buf.len) break :blk null;
        @memcpy(mx_buf[0..base.len], base);
        @memcpy(mx_buf[base.len .. base.len + 3], ".mx");
        break :blk read_fn(mx_buf[0 .. base.len + 3]);
    } orelse return false;
    return std.mem.eql(u8, bsrc, source);
}

pub fn delegateInitialCaps(child: *actor_mod.Actor, name: []const u8, source: []const u8) !void {
    if (child.supervisor_id != actor_mod.GENESIS_ACTOR_ID) return;
    if (global_fb) |fb| {
        _ = try child.insertCap(.{
            .cap_type = .framebuffer,
            .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
            .object_id = 1,
            .data_addr = @intFromPtr(fb),
            .data_size = @sizeOf(fb_mod.Framebuffer),
        });
    } else if (window_abi_mod.getStoredFbInfo()) |info| {
        // Gopd excised: authority token carries boot geometry; the
        // Ring-3 daemon owns the scanout, natives bridge to it.
        _ = try child.insertCap(.{
            .cap_type = .framebuffer,
            .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
            .object_id = 1,
            .data_addr = info.base_addr,
            .data_size = info.size_bytes,
        });
    }
    const is_ush = std.mem.eql(u8, name, "ush") or std.mem.eql(u8, name, "ush.mx");
    if (!is_ush and !isVerifiedSystemScript(name, source)) {
        // G3: Attenuated set for dynamic / AI-spawned actors:
        // Window/FB granted above (READ | WRITE).
        // CAS storage granted with restricted READ-only rights; no network, no actor control.
        _ = try child.insertCap(.{
            .cap_type = .storage_device,
            .rights = cap_mod.Rights.READ,
            .object_id = 5,
            .data_addr = 0,
            .data_size = 0,
        });
        return;
    }
    try grantVerifiedSystemCaps(child);

    // P4-C6: kernel-replacement authority is granted only to the pristine self-rebuild actor,
    // never to dynamic actors and never to the wider verified-script set.
    if (isRebuildActor(name)) try grantRebuildCaps(child);
}

fn isRebuildActor(name: []const u8) bool {
    return std.mem.eql(u8, name, "rebuild") or std.mem.eql(u8, name, "rebuild.mx");
}

fn grantVerifiedSystemCaps(child: *actor_mod.Actor) !void {
    _ = try child.insertCap(.{ .cap_type = .actor_control, .rights = cap_mod.Rights.ALL, .object_id = 6, .data_addr = 0, .data_size = 0 });
    // S3-F5: Explicit Genesis grant of storage_device (READ | WRITE) to ush at spawn
    _ = try child.insertCap(.{ .cap_type = .storage_device, .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE, .object_id = 5, .data_addr = 0, .data_size = 0 });
    _ = try child.insertCap(.{ .cap_type = .network_device, .rights = cap_mod.Rights.ALL, .object_id = 4, .data_addr = 0, .data_size = 0 });
}

fn grantRebuildCaps(child: *actor_mod.Actor) !void {
    _ = try child.insertCap(.{
        .cap_type = .rebuild_control,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE | cap_mod.Rights.EXECUTE,
        .object_id = 0x0A,
        .data_addr = 0,
        .data_size = 0,
    });
}

pub fn spawnActorFromCode(allocator: std.mem.Allocator, name: []const u8, source: []const u8) anyerror!u32 {
    const reg = global_registry orelse return error.NoRegistry;
    const persistent_source = try allocator.dupe(u8, source);
    var source_owned_by_actor = false;
    errdefer if (!source_owned_by_actor) allocator.free(persistent_source);

    const chunk = try compileActorScript(allocator, name, persistent_source);
    errdefer {
        chunk.deinit(allocator);
        allocator.destroy(chunk);
    }

    const pml4_phys = vmm.createActorAddressSpace() orelse return error.OutOfMemory;
    var pml4_owned_by_actor = false;
    errdefer if (!pml4_owned_by_actor and pml4_phys != 0) {
        vmm.destroyActorAddressSpace(pml4_phys);
    };

    const child = try reg.spawn(allocator, actor_mod.GENESIS_ACTOR_ID, name, 16, pml4_phys);
    pml4_owned_by_actor = true;
    child.source = persistent_source;
    source_owned_by_actor = true;
    errdefer {
        reg.terminate(allocator, child.id) catch {};
    }

    try delegateInitialCaps(child, name, persistent_source);
    try attachActorVm(allocator, child, chunk);

    logActorSpawn(child.id, name);
    return child.id;
}

pub const Ring3ThreadContext = struct {
    allocator: std.mem.Allocator,
    actor: *actor_mod.Actor,
    entry: u64,
    user_rsp: u64,
    cleaned: bool = false,
    // Per-actor kernel syscall stack, selected by the context-switch
    // hook so yield_cpu can yield mid-dispatch without colliding
    // with another Ring-3 actor's in-flight syscall on this core.
    syscall_stack: [16384]u8 align(4096) = undefined,
};

fn finishRing3Thread(act_ctx: *Ring3ThreadContext) void {
    if (act_ctx.cleaned) return;
    act_ctx.cleaned = true;
    const actor = act_ctx.actor;
    const actor_id = actor.id;
    const alloc = act_ctx.allocator;
    // Refcount ledger: registry owns one ref while registered, this
    // context owns one. markActorFaulted is ref-neutral (its get/release
    // pair cancels), so terminate drops the registry ref if still
    // registered, and the unconditional release below drops ours exactly
    // once. Never condition a second release on the refcount: a live
    // caller's ref would be freed out from under it.
    if (global_registry) |reg| {
        reg.terminate(alloc, actor_id) catch {};
    }
    actor.release();
}

/// Scheduler termination hook entry: a CPU fault abandons the fiber frame,
/// so deferred cleanup never runs. This finishes the actor teardown and
/// reclaims the context the defer deliberately left allocated.
pub fn cleanupRing3Fiber(fib: *fiber_mod.Fiber) void {
    if (fib.entry != ring3Thread or fib.user_data == null) return;
    const act_ctx: *Ring3ThreadContext = @ptrCast(@alignCast(fib.user_data.?));
    const alloc = act_ctx.allocator;
    finishRing3Thread(act_ctx);
    alloc.destroy(act_ctx);
}

/// SYSRET transition template. One pointer operand copied to RBX first:
/// separate register operands can be allocated to RCX/R11 and clobber
/// each other mid-template. Interrupts stay off across the RSP switch,
/// and every other GPR plus DS/ES/FS/GS selectors are zeroed so no
/// Ring-0 value leaks into Ring 3. RFLAGS.IF is cleared for the whole
/// Ring-3 residency (mirrored in syscall_entry.s): there is no async
/// IRQ delivery to Ring 3 yet, and masking prevents preemption from
/// clobbering live XMM state, which entry paths do not yet save.
const RING3_TRANSITION =
    "cli\n" ++
    "movq %[ctx], %%rbx\n" ++
    std.fmt.comptimePrint("movq {d}(%%rbx), %%rcx\n", .{@offsetOf(Ring3ThreadContext, "entry")}) ++
    std.fmt.comptimePrint("movq {d}(%%rbx), %%rsp\n", .{@offsetOf(Ring3ThreadContext, "user_rsp")}) ++
    "movq $0x2, %%r11\n" ++
    "xorq %%rax, %%rax\n" ++
    "xorq %%rbx, %%rbx\n" ++
    "xorq %%rdx, %%rdx\n" ++
    "xorq %%rsi, %%rsi\n" ++
    "xorq %%rdi, %%rdi\n" ++
    "xorq %%r8, %%r8\n" ++
    "xorq %%r9, %%r9\n" ++
    "xorq %%r10, %%r10\n" ++
    "xorq %%r12, %%r12\n" ++
    "xorq %%r13, %%r13\n" ++
    "xorq %%r14, %%r14\n" ++
    "xorq %%r15, %%r15\n" ++
    "xorq %%rbp, %%rbp\n" ++
    "movw %%ax, %%ds\n" ++
    "movw %%ax, %%es\n" ++
    "movw %%ax, %%fs\n" ++
    "movw %%ax, %%gs\n" ++
    "sysretq";

fn enterRing3(act_ctx: *Ring3ThreadContext) void {
    // STAR supplies the user CS/SS selectors (0x2B/0x23). The
    // context-switch hook has already loaded this actor's PML4 into CR3.
    // RBP is zeroed in the template but deliberately has no output
    // constraint: pinning it alongside r12-r15 trips the UEFI allocator
    // ("Interference usage of base pointer"), and SYSRET never returns
    // control into this frame.
    const transition = RING3_TRANSITION;
    var d_rax: u64 = undefined;
    var d_rbx: u64 = undefined;
    var d_rcx: u64 = undefined;
    var d_rdx: u64 = undefined;
    var d_rsi: u64 = undefined;
    var d_rdi: u64 = undefined;
    var d_r8: u64 = undefined;
    var d_r9: u64 = undefined;
    var d_r10: u64 = undefined;
    var d_r11: u64 = undefined;
    var d_r12: u64 = undefined;
    var d_r13: u64 = undefined;
    var d_r14: u64 = undefined;
    var d_r15: u64 = undefined;
    asm volatile (transition
        : [o_rax] "={rax}" (d_rax),
          [o_rbx] "={rbx}" (d_rbx),
          [o_rcx] "={rcx}" (d_rcx),
          [o_rdx] "={rdx}" (d_rdx),
          [o_rsi] "={rsi}" (d_rsi),
          [o_rdi] "={rdi}" (d_rdi),
          [o_r8] "={r8}" (d_r8),
          [o_r9] "={r9}" (d_r9),
          [o_r10] "={r10}" (d_r10),
          [o_r11] "={r11}" (d_r11),
          [o_r12] "={r12}" (d_r12),
          [o_r13] "={r13}" (d_r13),
          [o_r14] "={r14}" (d_r14),
          [o_r15] "={r15}" (d_r15),
        : [ctx] "r" (act_ctx),
        : .{ .memory = true });
    _ = .{ d_rax, d_rbx, d_rcx, d_rdx, d_rsi, d_rdi, d_r8, d_r9, d_r10, d_r11, d_r12, d_r13, d_r14, d_r15 };
}

pub fn ring3Thread(ctx: ?*anyopaque) void {
    const act_ctx = @as(*Ring3ThreadContext, @ptrCast(@alignCast(ctx.?)));
    const actor = act_ctx.actor;
    defer finishRing3Thread(act_ctx);
    if (actor.state == .terminated or actor.state == .faulted) return;
    actor.transitionTo(.running) catch return;
    syscall_mod.setActorId(actor.id);
    enterRing3(act_ctx);
    while (true) asm volatile ("hlt");
}

const RING3_STACK_BASE: u64 = 0x0000_7FFF_F000_0000;
const RING3_STACK_PAGES: u64 = 16;

fn mapRing3Stack(pml4_phys: u64) !u64 {
    // XD bit is a reserved-bit fault when NXE is disabled: only set it when
    // the CPU advertised NX and initCore actually enabled NXE.
    const nx_bit: u64 = if (syscall_mod.nx_supported) vmm.PAGE_NO_EXECUTE else 0;
    const flags = vmm.PAGE_PRESENT | vmm.PAGE_USER | vmm.PAGE_ANON | vmm.PAGE_WRITABLE | nx_bit;
    for (0..RING3_STACK_PAGES) |i| {
        const phys = pmm.allocPage() orelse return error.OutOfMemory;
        const virt = RING3_STACK_BASE + i * 4096;
        if (!vmm.mapPage(pml4_phys, virt, phys, flags)) {
            pmm.freePage(phys);
            return error.MapFailed;
        }
        if (!vmm.allowUserAccess(pml4_phys, virt)) {
            _ = vmm.unmapPage(pml4_phys, virt);
            return error.MapFailed;
        }
        const page: *[4096]u8 = @ptrFromInt(phys + vmm.hhdm_base);
        @memset(page, 0);
    }
    return (RING3_STACK_BASE + RING3_STACK_PAGES * 4096 - 16) & ~@as(u64, 0xF);
}

fn segmentOverlapsRing3Stack(image: elf_loader.LoadedImage) bool {
    const stack_end = RING3_STACK_BASE + RING3_STACK_PAGES * 4096;
    for (image.segments[0..image.segment_count]) |seg| {
        const vend = seg.vaddr + seg.memsz;
        if (seg.vaddr < stack_end and RING3_STACK_BASE < vend) return true;
    }
    return false;
}

pub fn spawnRing3Actor(allocator: std.mem.Allocator, name: []const u8, elf_bytes: []const u8) !u32 {
    return spawnRing3ActorImpl(allocator, name, elf_bytes, .{});
}

/// Serving-daemon variant: the child also receives the genesis
/// storage_device capability (READ|WRITE, object 5) so its cap-gated
/// dev_read/dev_write syscalls reach the boot block device.
pub fn spawnRing3StoragedActor(allocator: std.mem.Allocator, name: []const u8, elf_bytes: []const u8) !u32 {
    return spawnRing3ActorImpl(allocator, name, elf_bytes, .{ .grant_storage = true });
}

/// Serving-daemon variant: the child also receives the genesis
/// network_device capability (READ|WRITE, object 4) so its cap-gated
/// net_tx_frame/net_rx_frame/net_mac syscalls reach the virtio-net
/// driver mechanism.
pub fn spawnRing3NetdActor(allocator: std.mem.Allocator, name: []const u8, elf_bytes: []const u8) !u32 {
    return spawnRing3ActorImpl(allocator, name, elf_bytes, .{ .grant_network = true });
}

const SpawnOpts = struct {
    grant_storage: bool = false,
    grant_network: bool = false,
    fb_phys: u64 = 0,
    fb_size: usize = 0,
};

/// Serving-daemon variant: the GOP scanout physical range is mapped
/// user-writable at boot_info.GOP_USER_VA in the child address space
/// (framebuffer token mapping for the Ring-3 display daemon).
pub fn spawnRing3GopdActor(allocator: std.mem.Allocator, name: []const u8, elf_bytes: []const u8, fb_phys: u64, fb_size: usize) !u32 {
    return spawnRing3ActorImpl(allocator, name, elf_bytes, .{ .fb_phys = fb_phys, .fb_size = fb_size });
}

fn mapFramebuffer(pml4_phys: u64, fb_phys: u64, fb_size: usize) !void {
    if (fb_phys == 0 or fb_size == 0) return;
    if ((fb_phys & 0xFFF) != 0) return error.MapFailed;
    if (fb_size > 64 * 1024 * 1024) return error.MapFailed;
    const nx_bit: u64 = if (syscall_mod.nx_supported) vmm.PAGE_NO_EXECUTE else 0;
    const flags = vmm.PAGE_PRESENT | vmm.PAGE_USER | vmm.PAGE_WRITABLE | vmm.PAGE_MMIO | nx_bit;
    const pages = (fb_size + 4095) / 4096;
    for (0..pages) |i| {
        const virt = boot_info_mod.GOP_USER_VA + @as(u64, @intCast(i)) * 4096;
        const phys = fb_phys + @as(u64, @intCast(i)) * 4096;
        if (!vmm.mapPage(pml4_phys, virt, phys, flags)) return error.MapFailed;
        if (!vmm.allowUserAccess(pml4_phys, virt)) return error.MapFailed;
    }
}

fn grantDaemonDeviceCaps(child: *actor_mod.Actor, grant_storage: bool, grant_network: bool) !void {
    if (grant_storage) {
        _ = try child.insertCap(.{
            .cap_type = .storage_device,
            .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
            .object_id = 5,
            .data_addr = 0,
            .data_size = 0,
        });
    }
    if (grant_network) {
        _ = try child.insertCap(.{
            .cap_type = .network_device,
            .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
            .object_id = 4,
            .data_addr = 0,
            .data_size = 0,
        });
    }
}

fn spawnRing3ActorImpl(allocator: std.mem.Allocator, name: []const u8, elf_bytes: []const u8, opts: SpawnOpts) !u32 {
    const reg = global_registry orelse return error.NoRegistry;
    const sched = global_sched orelse return error.SchedulerNotReady;
    const image = try elf_loader.parseElf(elf_bytes);
    if (segmentOverlapsRing3Stack(image)) return error.OverlappingSegments;
    const pml4_phys = vmm.createActorAddressSpace() orelse return error.OutOfMemory;
    var owned = false;
    errdefer if (!owned) vmm.destroyActorAddressSpace(pml4_phys);
    try elf_loader.mapElf(pml4_phys, elf_bytes, image);
    const user_rsp = try mapRing3Stack(pml4_phys);
    try mapFramebuffer(pml4_phys, opts.fb_phys, opts.fb_size);
    const child = try reg.spawn(allocator, actor_mod.GENESIS_ACTOR_ID, name, 16, pml4_phys);
    owned = true;
    errdefer reg.terminate(allocator, child.id) catch {};
    _ = try child.insertCap(.{
        .cap_type = .actor_control,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = 0,
        .data_addr = 0,
        .data_size = 0,
    });
    try grantDaemonDeviceCaps(child, opts.grant_storage, opts.grant_network);
    const act_ctx = try allocator.create(Ring3ThreadContext);
    errdefer allocator.destroy(act_ctx);
    act_ctx.* = .{ .allocator = allocator, .actor = child, .entry = image.entry, .user_rsp = user_rsp };
    _ = child.ref_count.fetchAdd(1, .acquire);
    errdefer _ = child.ref_count.fetchSub(1, .release);
    const fib = try sched.spawn(ring3Thread, act_ctx);
    child.fiber_ctx = @ptrCast(fib);
    logActorSpawn(child.id, name);
    return child.id;
}

var test_bundle_source: ?[]const u8 = null;

fn testBundleRead(_: []const u8) ?[]const u8 {
    return test_bundle_source;
}

test "rebuild authority is granted only to the pristine rebuild actor" {
    const allocator = std.testing.allocator;
    const rebuild_src = "fn main() { return 0; }";
    test_bundle_source = rebuild_src;
    bundle_read_fn = testBundleRead;
    defer {
        bundle_read_fn = null;
        test_bundle_source = null;
    }

    const rebuild_actor = try actor_mod.Actor.init(allocator, 7, "rebuild", 16, 0);
    defer rebuild_actor.deinit(allocator);
    rebuild_actor.supervisor_id = actor_mod.GENESIS_ACTOR_ID;
    try delegateInitialCaps(rebuild_actor, "rebuild", rebuild_src);
    try std.testing.expect(rebuild_actor.cspace.lookupWithRights(.rebuild_control, cap_mod.Rights.WRITE | cap_mod.Rights.EXECUTE) != null);

    // Another verified system script must not inherit kernel-replacement authority.
    const desk_src = "sys_serial_write(\"desk\");";
    test_bundle_source = desk_src;
    const desk_actor = try actor_mod.Actor.init(allocator, 8, "desk", 16, 0);
    defer desk_actor.deinit(allocator);
    desk_actor.supervisor_id = actor_mod.GENESIS_ACTOR_ID;
    try delegateInitialCaps(desk_actor, "desk", desk_src);
    try std.testing.expect(desk_actor.cspace.lookup(.actor_control) != null);
    try std.testing.expect(desk_actor.cspace.lookup(.rebuild_control) == null);

    // Dynamic actors receive the attenuated set only.
    const dynamic_actor = try actor_mod.Actor.init(allocator, 9, "dynamic_probe", 16, 0);
    defer dynamic_actor.deinit(allocator);
    dynamic_actor.supervisor_id = actor_mod.GENESIS_ACTOR_ID;
    try delegateInitialCaps(dynamic_actor, "dynamic_probe", "sys_yield();");
    try std.testing.expect(dynamic_actor.cspace.lookup(.rebuild_control) == null);
}

test "delegateInitialCaps attenuates capabilities for dynamic actors" {
    const allocator = std.testing.allocator;
    var fake_buf = [_]u8{0} ** 4096;
    var fake_fb = fb_mod.Framebuffer{
        .base = fake_buf[0..].ptr,
        .size_bytes = fake_buf.len,
        .width = 32,
        .height = 32,
        .stride = 32,
        .format = .bgr_888,
    };
    global_fb = &fake_fb;
    defer global_fb = null;

    const child = try actor_mod.Actor.init(allocator, 5, "harness_exec", 16, 0);
    defer child.deinit(allocator);
    child.supervisor_id = actor_mod.GENESIS_ACTOR_ID;

    try delegateInitialCaps(child, "harness_exec", "sys_window_draw_rect(1,0,0,10,10,0);");

    // Framebuffer has READ | WRITE
    try std.testing.expect(child.cspace.lookup(.framebuffer) != null);
    try std.testing.expect(child.cspace.lookupWithRights(.framebuffer, cap_mod.Rights.READ | cap_mod.Rights.WRITE) != null);

    // Storage is attenuated to READ-only
    try std.testing.expect(child.cspace.lookup(.storage_device) != null);
    try std.testing.expect(child.cspace.lookupWithRights(.storage_device, cap_mod.Rights.READ) != null);
    try std.testing.expect(child.cspace.lookupWithRights(.storage_device, cap_mod.Rights.WRITE) == null);

    // Network and Actor Control are strictly denied
    try std.testing.expect(child.cspace.lookup(.actor_control) == null);
    try std.testing.expect(child.cspace.lookup(.network_device) == null);
}

test "live-synth: G4 budget containment" {
    const allocator = std.testing.allocator;
    const actor = try actor_mod.Actor.init(allocator, 10, "loop_synth", 16, 0);
    defer actor.deinit(allocator);

    const source = "while (true) { x = 1; }";
    const chunk = try compileActorScript(allocator, "loop_synth", source);
    defer {
        chunk.deinit(allocator);
        allocator.destroy(chunk);
    }

    actor.gas_budget = 500;

    var vm = try vm_mod.VM.init(allocator, chunk);
    defer vm.deinit();
    vm.setGasLimit(actor.gas_budget);

    const run_res = vm.run(0);
    try std.testing.expectError(vm_mod.InterpretError.OutOfGas, run_res);
}
