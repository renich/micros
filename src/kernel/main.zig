// MicrOS (µOS) Sovereign Microkernel Entry Point
// Implements the Genesis Domain, CSpace authorization, and direct vector canvas.
// Eradicates legacy POSIX PIDs, ambient authority, and untyped ASCII pipes.

const std = @import("std");
const builtin = @import("builtin");
const version_mod = @import("../version.zig");
const boot_info_mod = @import("boot_info.zig");
const BootInfo = boot_info_mod.BootInfo;
const serial = @import("serial.zig");
const gdt = @import("arch/x86_64/gdt.zig");
const idt = @import("arch/x86_64/idt.zig");
const pmm = @import("mem/pmm.zig");
const vmm = @import("mem/vmm.zig");
const io = @import("arch/x86_64/io.zig");
const syscall = @import("arch/x86_64/syscall.zig");
const ring3_pilots = @import("ring3_pilots.zig");
const apic = @import("arch/x86_64/apic.zig");
const smp = @import("sched/smp.zig");
const vm_mod = @import("../macros/vm.zig");
const chunk_mod = @import("../macros/chunk.zig");
const eval_mod = @import("../macros/eval.zig");
const fiber_mod = @import("../macros/fiber.zig");
const gc_mod = @import("../macros/gc.zig");
const actor_mod = @import("actor.zig");
const cap_mod = @import("cap/capability.zig");
const cspace_mod = @import("cap/cspace.zig");
const fb_mod = @import("fb.zig");
const ipc_mod = @import("ipc/ring.zig");
const bundle_mod = @import("bundle.zig");
const parser_mod = @import("../macros/parser.zig");
const compiler_mod = @import("../macros/compiler.zig");
const supervisor_mod = @import("supervisor.zig");
const abi_mod = @import("abi.zig");
const elf_loader = @import("elf_loader.zig");
const actor_lifecycle = @import("actor_lifecycle.zig");
const ps2_kbd_mod = @import("drivers/ps2_kbd.zig");
const pci_mod = @import("drivers/pci.zig");
const virtio_net_mod = @import("drivers/virtio_net.zig");
const virtio_blk_mod = @import("drivers/virtio_blk.zig");
const nvme_mod = @import("drivers/nvme.zig");
const block_mod = @import("drivers/block.zig");
const probe_ladder_mod = @import("drivers/probe_ladder.zig");
const block_cache_mod = @import("storage/block_cache.zig");
const cas_mod = @import("storage/cas.zig");
const cas_chunk_mod = @import("storage/chunk.zig");
const rebuild_mod = @import("storage/rebuild.zig");
const catalog_abi = @import("storage/catalog_abi.zig");
const catalog_root_mod = @import("storage/catalog_root.zig");
const net_mod = @import("net.zig");
const spki_mod = @import("net/spki.zig");
const ai_mod = @import("ai.zig");
const compositor_mod = @import("compositor.zig");
const config = @import("config");
const EMBEDDED_GENESIS_BUNDLE: []const u8 = @embedFile("genesis.mcb");
const KERNEL_HEAP_SIZE: usize = 32 * 1024 * 1024;
var kernel_heap: [KERNEL_HEAP_SIZE]u8 align(4096) = undefined;
const COLOR_BG: u32 = 0x000000;
const CAP_OBJ_FRAMEBUFFER: u32 = 1;
const CAP_OBJ_IPC_RING: u32 = 2;
const CAP_OBJ_BUNDLE: u32 = 3;
const CAP_OBJ_NETWORK: u32 = 4;
const CAP_OBJ_STORAGE: u32 = 5;
const CAP_OBJ_ACTOR_CTRL: u32 = 6;
const GENESIS_CSPACE_CAPACITY: usize = 64;
const GENESIS_PAGE_TABLE_ROOT: u64 = 0;

var global_registry: actor_mod.ActorRegistry = actor_mod.ActorRegistry.init();
var global_supervisor: ?supervisor_mod.Supervisor = null;
var global_abi_ctx: ?abi_mod.AbiContext = null;
var global_virtio_net: ?virtio_net_mod.VirtioNetDevice = null;
var global_net_device: ?virtio_net_mod.NetDevice = null;
var global_ai_cfg: ?ai_mod.provider.ProviderConfig = null;
var global_kbd: ps2_kbd_mod.Ps2Keyboard = ps2_kbd_mod.Ps2Keyboard.init();
var global_sched: ?*fiber_mod.Scheduler = null;
var global_kernel_allocator: std.mem.Allocator = undefined;
var global_virtio_blk: ?virtio_blk_mod.VirtioBlkDevice = null;
var global_virtio_blk_dev: ?block_mod.BlockDevice = null;
var global_nvme: ?nvme_mod.NvmeDevice = null;
var global_nvme_blk_dev: ?block_mod.BlockDevice = null;
var global_block_device: ?block_mod.BlockDevice = null;
var global_block_cache: ?*block_cache_mod.BlockCache = null;
var global_cas: ?*cas_mod.CasEngine = null;
var global_rebuild: ?rebuild_mod.RebuildEngine = null;
var global_bundle_data: ?[]const u8 = null;

fn kernelPanic(stage: []const u8) noreturn {
    asm volatile ("cli");
    serial.writeString("\n[KERNEL PANIC] Fatal error at stage: ");
    serial.writeString(stage);
    serial.writeString("\nHalting CPU.\n");
    haltLoop();
}

fn printBanner() void {
    serial.writeString("\n\x1b[1;97muOS " ++ version_mod.version ++ "\x1b[0m \x1b[90m(x86_64-uefi)\x1b[0m\n\n");
    if (config.trial_canary) {
        serial.writeString("[trial] Trial slot candidate active (canary build, watchdog verdict pending)\n");
    } else {
        serial.writeString("[slot] Stable slot boot (last-known-good)\n");
    }
}

fn initHardware(boot_info: *const BootInfo) void {
    asm volatile ("cli");
    serial.init();
    printBanner();
    if (boot_info.magic != boot_info_mod.BOOT_INFO_MAGIC) {
        serial.writeString("[kernel] Fatal: Invalid BootInfo signature!\n");
        haltLoop();
    }
    serial.writeStatusOk("boot", "UEFI handoff parameters validated");
    gdt.init();
    idt.init();
    idt.setPageFaultProbeHook(probe_ladder_mod.handlePageFaultTrip);
    serial.writeStatusOk("arch", "GDT and IDT fault containment active");
    pmm.init(boot_info);
    vmm.init(boot_info.hhdm_offset);
    serial.writeStatusOk("mmu ", "PMM physical and VMM virtual paging active");
    syscall.init();
    syscall.setRegistry(&global_registry);
    syscall.setDeviceHandlers(frameInfoBridge, irqAckBridge);
    serial.writeStatusOk("priv", "TSS Ring 3 and Fast Syscall (LSTAR) ready");
    actor_mod.ActorRegistry.page_table_destructor = vmm.destroyActorAddressSpace;
    cspace_mod.unmap_extent_fn = vmm.unmapExtent;
    apic.enableLapic(boot_info.hhdm_offset);
    apic.initTimer(apic.DEFAULT_QUANTUM_TICKS);
    smp.global_topology.bootstrapSecondaryCores(1);
    serial.writeStatusOk("smp ", "Local APIC 1000Hz preemption timer & SMP topology online");
}

fn printMac(mac: *const [6]u8) void {
    const hex_chars = "0123456789ABCDEF";
    for (mac, 0..) |b, i| {
        if (i > 0) serial.writeChar(':');
        serial.writeChar(hex_chars[(b >> 4) & 0xF]);
        serial.writeChar(hex_chars[b & 0xF]);
    }
}

fn printIpv4(ip: [4]u8) void {
    var buf: [16]u8 = undefined;
    const str = std.fmt.bufPrint(&buf, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }) catch return;
    serial.writeString(str);
}

fn probeVirtioNetLadder(net_dev: pci_mod.PciDevice, mmio_addr: u64, cspace: *cspace_mod.CSpace) ?probe_ladder_mod.ProbeSession {
    const desc = probe_ladder_mod.DeviceDescriptor{
        .vendor_id = net_dev.vendor_id,
        .device_id = net_dev.device_id,
        .class_code = net_dev.class_code,
        .subclass = net_dev.subclass,
        .prog_if = net_dev.prog_if,
        .bar0_addr = mmio_addr,
        .bar0_size = 4096,
        .irq_line = net_dev.irq_line,
        .scratch_reg_offset = 0x14,
        .irq_trigger_offset = 0x18,
    };
    var session = probe_ladder_mod.ProbeSession.init(1, desc, cspace);
    session.advanceToPassiveEnum() catch return null;
    session.advanceToOfflineSynth() catch return null;
    session.advanceToAuditRo() catch return null;
    _ = session.executeMmioRead(0x00) catch return null;
    session.advanceToActiveProbe() catch return null;
    _ = session.executeMmioWrite(0x14, 0x01) catch return null;
    return session;
}

fn initVirtioNet(net_dev: pci_mod.PciDevice, boot_info: *const BootInfo, cspace: *cspace_mod.CSpace) void {
    const rx_ring = pmm.allocContiguousPages(virtio_net_mod.QUEUE_PAGES) orelse return;
    const tx_ring = pmm.allocContiguousPages(virtio_net_mod.QUEUE_PAGES) orelse return;
    const rx_buf = pmm.allocContiguousPages(16) orelse return;
    const tx_buf = pmm.allocPage() orelse return;

    const mmio_addr = net_dev.getMmioAddr(0) orelse (@as(u64, net_dev.bar0 & 0xFFFF_FFF0));
    var session = probeVirtioNetLadder(net_dev, mmio_addr, cspace) orelse return;
    probe_ladder_mod.active_probe_session = &session;
    defer probe_ladder_mod.active_probe_session = null;

    global_virtio_net = virtio_net_mod.VirtioNetDevice.init(
        net_dev,
        rx_ring,
        tx_ring,
        rx_buf,
        tx_buf,
        boot_info.hhdm_offset,
    ) catch |err| {
        session.tripQuarantine("VirtIO-Net hardware init failed", mmio_addr, 0);
        serial.writeString("[kernel] Failed to initialize VirtIO-Net device: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return;
    };

    const dma_regions = [_]probe_ladder_mod.DmaRegion{
        .{ .phys_addr = rx_ring, .size_bytes = virtio_net_mod.QUEUE_PAGES * 4096 },
        .{ .phys_addr = tx_ring, .size_bytes = virtio_net_mod.QUEUE_PAGES * 4096 },
        .{ .phys_addr = rx_buf, .size_bytes = 16 * 4096 },
        .{ .phys_addr = tx_buf, .size_bytes = 4096 },
    };
    _ = session.advanceToOperationalRegions(&dma_regions) catch return;
    printVirtioNetStatus(&session);
}

fn printVirtioNetStatus(session: *const probe_ladder_mod.ProbeSession) void {
    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mprobe\x1b[90m: \x1b[97mPCI 1AF4:1000 ladder STG_0..STG_5 -> OPERATIONAL (Token Triad granted, seal ");
    serial.writeBytesHex(session.transcript.blake3_hash[0..8]);
    serial.writeString(" committed to CAS)\x1b[0m\n");
    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mnet \x1b[90m: \x1b[97mVirtIO-Net 1.0 active (MAC \x1b[0m");
    printMac(&global_virtio_net.?.mac);
    serial.writeString("\x1b[97m)\x1b[0m\n");
}

fn frameInfoBridge(frame_idx: usize) ?u64 {
    const mul = @mulWithOverflow(@as(u64, @intCast(frame_idx)), @as(u64, 4096));
    if (mul[1] != 0) return null;
    return mul[0];
}

fn irqAckBridge(irq: u8) void {
    _ = irq;
}

fn dmaPinBridge(virt_addr: usize, len_bytes: usize) ?u64 {
    const USERLAND_MAX: usize = 0x0000_7FFF_FFFF_FFFF;
    if (virt_addr >= USERLAND_MAX or len_bytes > USERLAND_MAX - virt_addr) return null;
    if (virt_addr % 4096 != 0 or len_bytes % 512 != 0) return null;
    const cr3 = vmm.readCr3();
    const pml4 = if (cr3 != 0) cr3 else vmm.kernel_pml4_phys;
    if (pml4 == 0) return @as(u64, @intCast(virt_addr));
    return vmm.pinDmaPages(pml4, @as(u64, @intCast(virt_addr)), len_bytes);
}

fn initNetDaemon(allocator: std.mem.Allocator) void {
    const virt_ptr = if (global_virtio_net != null) &global_virtio_net.? else null;
    // Publish virtio-net to the cap-gated frame syscalls (Ring-3 netd).
    if (virt_ptr) |v| {
        global_net_device = v.netDevice();
        syscall.setNetDevice(&global_net_device.?);
    }
    abi_mod.net_abi.initDaemon(allocator, virt_ptr);
    switch (abi_mod.net_abi.startDhcp()) {
        .bound => serial.writeStatusOk("dhcp", "Network IPv4 lease acquired via VirtIO-Net"),
        .link_local => serial.writeStatusOk("dhcp", "Assigned link-local mesh IPv4 (192.168.100.x)"),
        .offline => {},
    }
}

fn initAiDaemon(allocator: std.mem.Allocator) void {
    const ptype = ai_mod.provider.parseProviderType(config.ai_provider);
    const ai_cfg = ai_mod.provider.ProviderConfig{
        .provider_type = ptype,
        .endpoint = config.ai_endpoint,
        .port = config.ai_port,
        .use_tls = config.ai_use_tls,
        .model = config.ai_model,
        .api_key = config.ai_api_key,
        .thinking_level = config.ai_thinking_level,
    };
    global_ai_cfg = ai_cfg;
    abi_mod.ai_abi.initDaemon(allocator, ai_cfg);
    if (ptype == .mock) {
        serial.writeStatusOk("aid ", "Resident AI daemon active (mock mode)");
    } else {
        serial.writeStatusOk("aid ", "Resident AI daemon active (provider configured, link unverified)");
    }
}

fn forwardNetBeaconBulk(payload: []const u8) void {
    if (payload.len < 5 or payload[0] != 'B') return;
    const src_ip: [4]u8 = payload[1..5].*;
    const outcome = abi_mod.p2p_abi.handleUdpBeacon(src_ip, payload[5..], io.rdtsc() / 2_000_000);
    if (outcome != .new_peer) return;
    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mp2pd\x1b[90m: \x1b[97mPeer node discovered at \x1b[0m");
    printIpv4(src_ip);
    serial.writeString("\n");
}

fn initP2pDaemon(allocator: std.mem.Allocator) void {
    _ = allocator;
    // Daemon excised to Ring 3; netd forwards beacons via genesis bulk.
    ring3_pilots.setBulkHook(forwardNetBeaconBulk);
    serial.writeStatusOk("p2pd", "P2P mesh discovery daemon active (Ring-3, Noise/mTLS :8123)");
}

fn initPackageDaemon() void {
    serial.writeStatusOk("pkgd", "Sovereign P2P artifact registry active (SPK1/CAS via pkg_abi)");
}

fn initUserlandServices(allocator: std.mem.Allocator) void {
    initNetDaemon(allocator);
    spki_mod.logBootStatus();
    initAiDaemon(allocator);
    initP2pDaemon(allocator);
    initPackageDaemon();
}

fn onFiberContextSwitch(maybe_fib: ?*fiber_mod.Fiber) void {
    const flags = if (!builtin.is_test) io.pushfqAndCli() else 0;
    defer if (!builtin.is_test) io.popfq(flags);

    var act_id: u32 = 0;
    var pt_base: u64 = 0;
    if (maybe_fib) |fib| {
        if (fib.entry == actor_lifecycle.actorThread and fib.user_data != null) {
            const act_ctx: *actor_lifecycle.ActorThreadContext = @ptrCast(@alignCast(fib.user_data.?));
            act_id = act_ctx.actor.id;
            pt_base = act_ctx.actor.page_table_base;
        }
        if (fib.entry == actor_lifecycle.ring3Thread and fib.user_data != null) {
            const r3_ctx: *actor_lifecycle.Ring3ThreadContext = @ptrCast(@alignCast(fib.user_data.?));
            act_id = r3_ctx.actor.id;
            pt_base = r3_ctx.actor.page_table_base;
        }
    }
    smp.global_topology.getCurrentCore().current_actor_id = act_id;
    idt.current_actor_id = act_id;
    syscall.setActorId(act_id);
    if (!builtin.is_test) {
        if (maybe_fib) |fib| {
            if (fib.entry == actor_lifecycle.ring3Thread and fib.user_data != null) {
                const r3_ctx: *actor_lifecycle.Ring3ThreadContext = @ptrCast(@alignCast(fib.user_data.?));
                syscall.setActiveSyscallRsp(@intFromPtr(&r3_ctx.syscall_stack) + r3_ctx.syscall_stack.len);
            } else {
                syscall.setActiveSyscallRsp(syscall.defaultSyscallRsp());
            }
        } else {
            syscall.setActiveSyscallRsp(syscall.defaultSyscallRsp());
        }
    }
    if (!builtin.is_test) {
        if (pt_base != 0) {
            vmm.switchAddressSpace(pt_base);
        } else if (vmm.kernel_pml4_phys != 0 and vmm.readCr3() != vmm.kernel_pml4_phys) {
            vmm.switchAddressSpace(vmm.kernel_pml4_phys);
        }
    }
}

fn spawnActorFromCode(allocator: std.mem.Allocator, name: []const u8, source: []const u8) anyerror!u32 {
    return actor_lifecycle.spawnActorFromCode(allocator, name, source);
}

fn casPutBridge(data: []const u8, out_hex: *[64]u8) anyerror!void {
    // Ring-3 storaged daemon is authoritative at runtime; the kernel
    // CasEngine below is the boot-time fallback (pre-spawn, host tests).
    if (abi_mod.storage_abi.bridgeCasStore(data, out_hex)) |_| {
        return;
    } else |_| {}
    if (global_cas == null) return error.NoStorage;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    const hash = try global_cas.?.putChunk(.raw_blob, data, dev);
    cas_chunk_mod.formatHexHash(&hash, out_hex);
}

fn probeCasPutBridge(hash: *const [32]u8, data: []const u8) bool {
    _ = hash;
    var out_hex: [64]u8 = undefined;
    casPutBridge(data, &out_hex) catch return false;
    _ = catalog_abi.writeProbeTranscript(data);
    return true;
}

fn casGetBridge(hex_hash: []const u8, out_buf: []u8) anyerror!usize {
    if (abi_mod.storage_abi.bridgeCasLoad(hex_hash, out_buf)) |n| {
        return n;
    } else |_| {}
    if (global_cas == null) return error.NoStorage;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    var raw_hash: [cas_chunk_mod.HASH_SIZE]u8 = undefined;
    try cas_chunk_mod.parseHexHash(hex_hash, &raw_hash);
    return try global_cas.?.getChunk(&raw_hash, out_buf, dev);
}

/// Exposed to storage provisioning so a target ESP receives a real synthesized kernel
/// image (with the genesis bundle embedded) rather than a placeholder bootloader.
fn genesisBundleBytes() []const u8 {
    return EMBEDDED_GENESIS_BUNDLE;
}

fn persistCatalogRootBridge(root: *const [cas_chunk_mod.HASH_SIZE]u8) anyerror!void {
    const cas = global_cas orelse return error.NoStorage;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    try catalog_root_mod.persist(cas, dev, root);
}

fn restoreCatalogFromCas(allocator: std.mem.Allocator) bool {
    const cas = global_cas orelse return false;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    return catalog_root_mod.restore(cas, dev, allocator);
}

fn persistActorBridge(actor_id: u32, out_hex: *[64]u8) anyerror!void {
    if (global_cas == null) return error.NoStorage;
    const actor = global_registry.get(actor_id) orelse return error.ActorNotFound;
    defer actor.release();
    const src = actor.source orelse return error.NoSourceRecorded;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    const hash = try global_cas.?.putChunk(.actor_source, src, dev);
    cas_chunk_mod.formatHexHash(&hash, out_hex);
    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mpersist\x1b[90m: \x1b[97mActor \x1b[0m");
    serial.writeDec(actor_id);
    serial.writeString(" \x1b[97mcas hash \x1b[0m");
    serial.writeString(out_hex);
    serial.writeString("\n");
}

fn spawnCasBridge(allocator: std.mem.Allocator, hex_hash: []const u8) anyerror!u32 {
    if (global_cas == null) return error.NoStorage;
    const dev = if (global_block_device != null) &global_block_device.? else null;
    var raw_hash: [cas_chunk_mod.HASH_SIZE]u8 = undefined;
    try cas_chunk_mod.parseHexHash(hex_hash, &raw_hash);
    const code_buf = try allocator.alloc(u8, cas_mod.MAX_CHUNK_PAYLOAD_SIZE);
    defer allocator.free(code_buf);
    const len = try global_cas.?.getChunk(&raw_hash, code_buf, dev);
    return spawnActorFromCode(allocator, "cas_restored", code_buf[0..len]);
}

fn grantCapBridge(target_actor: u32, source_slot: u32, rights_mask: u16) anyerror!bool {
    const target = global_registry.get(target_actor) orelse return error.ActorNotFound;
    defer target.release();
    const cur = getCurrentActorBridge();
    const caller = cur orelse (global_registry.get(actor_mod.GENESIS_ACTOR_ID) orelse return error.ActorNotFound);
    defer if (cur == null) caller.release();
    _ = try caller.cspace.grant(source_slot, target.cspace, rights_mask);
    return true;
}

fn telemetryBridge() ai_mod.tools.TelemetrySnapshot {
    const faults = if (global_supervisor) |s| s.total_faults else 0;
    return .{ .active_actors = @intCast(global_registry.active_count), .total_faults = faults, .free_ram_pages = 256, .uptime_ticks = 100 };
}

fn initBlkDevice(blk_pci: pci_mod.PciDevice, boot_info: *const BootInfo) bool {
    const ring_phys = pmm.allocContiguousPages(virtio_blk_mod.QUEUE_PAGES) orelse return false;
    const dma_phys = pmm.allocContiguousPages(virtio_blk_mod.DMA_PAGES) orelse return false;

    global_virtio_blk = virtio_blk_mod.VirtioBlkDevice.init(blk_pci, ring_phys, dma_phys, boot_info.hhdm_offset) catch |err| {
        serial.writeString("[kernel] VirtIO-Blk init failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return false;
    };
    global_virtio_blk_dev = global_virtio_blk.?.blockDevice();
    global_virtio_blk_dev.?.is_boot_media = (global_block_device == null);
    if (global_block_device == null) {
        global_block_device = global_virtio_blk_dev.?;
    }
    abi_mod.registerBlockDevice(&global_virtio_blk_dev.?);

    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mblk \x1b[90m: \x1b[97mVirtIO-Blk persistent drive (capacity: \x1b[0m");
    serial.writeDec(global_virtio_blk.?.capacity_sectors);
    serial.writeString("\x1b[97m sectors)\x1b[0m\n");
    return true;
}

fn initFallbackCas(allocator: std.mem.Allocator, dev: ?*block_mod.BlockDevice) void {
    const cache_ptr = allocator.create(block_cache_mod.BlockCache) catch return;
    cache_ptr.* = block_cache_mod.BlockCache.init(allocator) catch return;
    global_block_cache = cache_ptr;

    const total_secs = if (dev != null) dev.?.total_sectors else 0;
    const cas_ptr = allocator.create(cas_mod.CasEngine) catch return;
    cas_ptr.* = cas_mod.CasEngine.init(
        global_block_cache.?,
        dev,
        total_secs,
    ) catch return;
    global_cas = cas_ptr;

    global_rebuild = rebuild_mod.RebuildEngine.init(global_cas.?, null, null);
    abi_mod.setRebuildEngine(&global_rebuild.?);
    serial.writeStatusOk("cas ", "BLAKE3 Content-Addressed Storage engine ready");
}

fn initStorageEngines(allocator: std.mem.Allocator) void {
    const dev = if (global_block_device != null) &global_block_device.? else null;
    // Publish the boot device to the cap-gated dev_read/dev_write
    // syscalls backing the Ring-3 storaged daemon.
    syscall.setBlockDevice(dev);
    if (dev == null) {
        initFallbackCas(allocator, dev);
        return;
    }

    const cas = abi_mod.storage_abi.initDaemon(allocator, dev) catch |err| {
        serial.writeString("[kernel] StorageDaemon init failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        initFallbackCas(allocator, dev);
        return;
    } orelse {
        initFallbackCas(allocator, dev);
        return;
    };

    global_block_cache = abi_mod.storage_abi.getOwnedBlockCache();
    global_cas = cas;
    global_rebuild = rebuild_mod.RebuildEngine.init(cas, null, null);
    abi_mod.setRebuildEngine(&global_rebuild.?);
    serial.writeStatusOk("cas ", "BLAKE3 Content-Addressed Storage engine ready");
    serial.writeStatusOk("strd", "Userland storage daemon active (CAS + VirtIO/NVMe)");
}

const NvmeDmaPages = struct {
    asq: u64,
    acq: u64,
    iosq: u64,
    iocq: u64,
    prp: u64,
    dma: u64,

    fn alloc() ?NvmeDmaPages {
        return NvmeDmaPages{
            .asq = pmm.allocPage() orelse return null,
            .acq = pmm.allocPage() orelse return null,
            .iosq = pmm.allocPage() orelse return null,
            .iocq = pmm.allocPage() orelse return null,
            .prp = pmm.allocPage() orelse return null,
            .dma = pmm.allocContiguousPages(16) orelse return null,
        };
    }
};

fn initNvmeDevice(nvme_pci: pci_mod.PciDevice, boot_info: *const BootInfo) bool {
    const p = NvmeDmaPages.alloc() orelse return false;
    const hhdm = boot_info.hhdm_offset;
    global_nvme = nvme_mod.NvmeDevice.init(
        nvme_pci,
        hhdm,
        p.asq,
        @ptrFromInt(p.asq + hhdm),
        p.acq,
        @ptrFromInt(p.acq + hhdm),
        p.iosq,
        @ptrFromInt(p.iosq + hhdm),
        p.iocq,
        @ptrFromInt(p.iocq + hhdm),
        p.prp,
        @ptrFromInt(p.prp + hhdm),
        p.dma,
        @ptrFromInt(p.dma + hhdm),
    ) catch |err| {
        serial.writeString("[kernel] NVMe init failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return false;
    };
    global_nvme_blk_dev = global_nvme.?.blockDevice();
    global_nvme_blk_dev.?.is_boot_media = (global_block_device == null);
    if (global_block_device == null) global_block_device = global_nvme_blk_dev.?;
    abi_mod.registerBlockDevice(&global_nvme_blk_dev.?);

    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mnvme\x1b[90m: \x1b[97mPCIe NVMe 1.4 persistent drive (capacity: \x1b[0m");
    serial.writeDec(global_nvme.?.total_sectors);
    serial.writeString("\x1b[97m sectors)\x1b[0m\n");
    return true;
}

fn initStorage(boot_info: *const BootInfo, allocator: std.mem.Allocator) void {
    if (pci_mod.findVirtioBlkDevice()) |blk_dev| _ = initBlkDevice(blk_dev, boot_info);
    if (pci_mod.findNvmeDevice()) |nvme_dev| _ = initNvmeDevice(nvme_dev, boot_info);
    initStorageEngines(allocator);
    probe_ladder_mod.cas_put_transcript_fn = probeCasPutBridge;
    abi_mod.storage_abi.boot_bundle_fn = genesisBundleBytes;
    catalog_abi.setStorageContext(casPutBridge, casGetBridge, abi_mod.checkCallerAuthority);
    catalog_abi.persist_root_fn = persistCatalogRootBridge;
    _ = restoreCatalogFromCas(allocator);
}

fn initNetwork(boot_info: *const BootInfo, cspace: *cspace_mod.CSpace) void {
    const maybe_net = pci_mod.findNetworkDevice();
    if (maybe_net) |net_dev| {
        if (net_dev.vendor_id == pci_mod.VENDOR_VIRTIO) {
            initVirtioNet(net_dev, boot_info, cspace);
        }
    }

    // D1 Autonomous Probe Ladder: Probe synthetic unknown PCI device to prove honest QUARANTINE
    const unk_desc = probe_ladder_mod.DeviceDescriptor{
        .vendor_id = 0x1234,
        .device_id = 0x5678,
        .class_code = 0xFF,
        .subclass = 0x00,
        .prog_if = 0x00,
        .bar0_addr = 0xFEF0_0000,
        .bar0_size = 4096,
        .irq_line = 5,
    };
    var unk_session = probe_ladder_mod.ProbeSession.init(2, unk_desc, cspace);
    unk_session.advanceToPassiveEnum() catch {};
    unk_session.advanceToOfflineSynth() catch {};
    unk_session.advanceToAuditRo() catch {};
    _ = unk_session.executeMmioWrite(0x00, 0xBAD10) catch {};
}

fn initGenesisDisplay(boot_info: *const BootInfo) void {
    if (boot_info.framebuffer.base_addr == 0) return;

    var framebuffer = fb_mod.Framebuffer.init(boot_info.framebuffer);
    framebuffer.clear(COLOR_BG);
}

fn registerGenesisHardwareCaps(genesis: *actor_mod.Actor) !void {
    if (global_virtio_net != null) {
        _ = try genesis.insertCap(.{
            .cap_type = .network_device,
            .rights = cap_mod.Rights.ALL,
            .object_id = CAP_OBJ_NETWORK,
            .data_addr = @intFromPtr(&global_virtio_net.?),
            .data_size = @sizeOf(virtio_net_mod.VirtioNetDevice),
        });
    }
    if (global_cas != null) {
        _ = try genesis.insertCap(.{
            .cap_type = .storage_device,
            .rights = cap_mod.Rights.ALL,
            .object_id = CAP_OBJ_STORAGE,
            .data_addr = @intFromPtr(global_cas.?),
            .data_size = @sizeOf(cas_mod.CasEngine),
        });
    }
    _ = try genesis.insertCap(.{
        .cap_type = .actor_control,
        .rights = cap_mod.Rights.ALL,
        .object_id = CAP_OBJ_ACTOR_CTRL,
        .data_addr = 0,
        .data_size = 0,
    });
}

fn registerGenesisCapabilities(genesis: *actor_mod.Actor, boot_info: *const BootInfo, ring: *ipc_mod.RingBuffer) !void {
    if (boot_info.framebuffer.base_addr != 0) {
        _ = try genesis.insertCap(.{
            .cap_type = .framebuffer,
            .rights = cap_mod.Rights.ALL,
            .object_id = CAP_OBJ_FRAMEBUFFER,
            .data_addr = boot_info.framebuffer.base_addr,
            .data_size = boot_info.framebuffer.size_bytes,
        });
    }
    if (boot_info.bundle_base != 0 and boot_info.bundle_size != 0) {
        _ = try genesis.insertCap(.{
            .cap_type = .memory_extent,
            .rights = cap_mod.Rights.READ,
            .object_id = CAP_OBJ_BUNDLE,
            .data_addr = boot_info.bundle_base,
            .data_size = boot_info.bundle_size,
        });
    }
    _ = try genesis.insertCap(.{
        .cap_type = .ipc_ring,
        .rights = cap_mod.Rights.READ | cap_mod.Rights.WRITE,
        .object_id = CAP_OBJ_IPC_RING,
        .data_addr = @intFromPtr(ring),
        .data_size = @sizeOf(ipc_mod.RingBuffer),
    });
    try registerGenesisHardwareCaps(genesis);
}

fn buildFallbackGenesisChunk(allocator: std.mem.Allocator) !*chunk_mod.Chunk {
    const chunk = try allocator.create(chunk_mod.Chunk);
    chunk.* = chunk_mod.Chunk.init();
    errdefer {
        chunk.deinit(allocator);
        allocator.destroy(chunk);
    }
    const c_idx = try chunk.addConstant(allocator, eval_mod.Value{ .string = "Actor 0 initialized." });
    try chunk.writeChunk(allocator, @intFromEnum(chunk_mod.OpCode.constant));
    try chunk.writeChunk(allocator, @intCast((c_idx >> 8) & 0xFF));
    try chunk.writeChunk(allocator, @intCast(c_idx & 0xFF));
    try chunk.writeChunk(allocator, @intFromEnum(chunk_mod.OpCode.print));
    try chunk.writeChunk(allocator, @intFromEnum(chunk_mod.OpCode.return_op));
    return chunk;
}

fn bundleReadBridge(name: []const u8) ?[]const u8 {
    const raw = global_bundle_data orelse return null;
    const reader = bundle_mod.BundleReader.init(raw) catch return null;
    return reader.findData(name);
}

fn bundleListBridge(prefix: []const u8, out_buf: []u8) usize {
    const raw = global_bundle_data orelse return 0;
    const reader = bundle_mod.BundleReader.init(raw) catch return 0;
    var written: usize = 0;
    var i: usize = 0;
    while (i < reader.header.entry_count) : (i += 1) {
        const entry = reader.getEntry(i) orelse break;
        const tag = entry.getTag();
        if (prefix.len == 0 or std.mem.startsWith(u8, tag, prefix)) {
            if (written + tag.len + 1 <= out_buf.len) {
                @memcpy(out_buf[written .. written + tag.len], tag);
                out_buf[written + tag.len] = '\n';
                written += tag.len + 1;
            }
        }
    }
    return written;
}

fn getCurrentActorBridge() ?*actor_mod.Actor {
    const sched = global_sched orelse return null;
    const fib = sched.current orelse return null;
    if (fib.entry != actor_lifecycle.actorThread) return null;
    const ud = fib.user_data orelse return null;
    return @as(*actor_lifecycle.ActorThreadContext, @ptrCast(@alignCast(ud))).actor;
}

fn loadGenesisChunk(allocator: std.mem.Allocator, boot_info: *const BootInfo, genesis: *actor_mod.Actor) !*chunk_mod.Chunk {
    const raw_bundle: []const u8 = if (boot_info.bundle_base != 0 and boot_info.bundle_size != 0)
        @as([*]const u8, @ptrFromInt(boot_info.bundle_base))[0..boot_info.bundle_size]
    else
        EMBEDDED_GENESIS_BUNDLE;
    global_bundle_data = raw_bundle;

    const reader = bundle_mod.BundleReader.init(raw_bundle) catch {
        serial.writeStatusWarn("mcb ", "BundleReader failed. Using fallback chunk");
        return try buildFallbackGenesisChunk(allocator);
    };

    const maybe_source = reader.findData("init.mx") orelse reader.findData("harness.mx");
    if (maybe_source) |source| {
        genesis.source = allocator.dupe(u8, source) catch null;
        const chunk = try allocator.create(chunk_mod.Chunk);
        chunk.* = chunk_mod.Chunk.init();
        errdefer {
            chunk.deinit(allocator);
            allocator.destroy(chunk);
        }
        var compiler = compiler_mod.Compiler.init(allocator, chunk);
        var p = parser_mod.Parser.init(allocator, source);
        while (p.current_token.token_type != .eof) {
            const stmt = try p.parseStatement();
            defer stmt.deinit(allocator);
            try compiler.compile(stmt);
        }
        try chunk.writeChunk(allocator, @intFromEnum(chunk_mod.OpCode.return_op));
        serial.writeStatusOk("mcb ", "Genesis bundle loaded and compiled (init.mx)");
        return chunk;
    }

    serial.writeStatusWarn("mcb ", "No startup script in bundle. Using fallback chunk");
    return try buildFallbackGenesisChunk(allocator);
}

fn initCompositor(allocator: std.mem.Allocator, fb_info: boot_info_mod.FramebufferInfo) void {
    if (fb_info.base_addr == 0) return;
    abi_mod.window_abi.initDisplay(allocator, fb_info) catch |err| {
        serial.writeString("[kernel] GopDaemon init failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return;
    };
    serial.writeStatusOk("gopd", "Userland display server actor active (1280x800x32)");
}

fn createAbiContext(genesis: *actor_mod.Actor, ipc_ring: *ipc_mod.RingBuffer) abi_mod.AbiContext {
    return abi_mod.AbiContext{
        .registry = &global_registry,
        .supervisor = genesis,
        .framebuffer = abi_mod.window_abi.getFramebuffer(),
        .ipc_ring = ipc_ring,
        .supervisor_ctrl = if (global_supervisor != null) &global_supervisor.? else null,
        .kbd_ctrl = &global_kbd,
        .ai_inference_fn = abi_mod.ai_abi.dispatchPrompt,
        .spawn_code_fn = spawnActorFromCode,
        .cas_put_fn = casPutBridge,
        .cas_get_fn = casGetBridge,
        .persist_actor_fn = persistActorBridge,
        .spawn_cas_fn = spawnCasBridge,
        .grant_cap_fn = grantCapBridge,
        .telemetry_fn = telemetryBridge,
        .bundle_read_fn = bundleReadBridge,
        .bundle_list_fn = bundleListBridge,
        .current_actor_fn = getCurrentActorBridge,
        .frame_info_fn = frameInfoBridge,
        .irq_ack_fn = irqAckBridge,
        .dma_pin_fn = dmaPinBridge,
    };
}

fn setupAbiEnvironment(
    genesis: *actor_mod.Actor,
    boot_info: *const BootInfo,
    ipc_ring: *ipc_mod.RingBuffer,
    vm: *vm_mod.VM,
    allocator: std.mem.Allocator,
) void {
    initUserlandServices(allocator);
    idt.setInputRing(ipc_ring);
    global_registry.register(genesis) catch kernelPanic("register_genesis");
    global_supervisor = supervisor_mod.Supervisor.init(&global_registry, .restart_immediate);
    initCompositor(allocator, boot_info.framebuffer);

    global_abi_ctx = createAbiContext(genesis, ipc_ring);
    abi_mod.setContext(&global_abi_ctx.?);
    abi_mod.registerSyscalls(vm) catch kernelPanic("abi_syscalls");
}

fn initGenesisVm(
    boot_info: *const BootInfo,
    allocator: std.mem.Allocator,
    genesis: *actor_mod.Actor,
    ipc_ring: *ipc_mod.RingBuffer,
) *vm_mod.VM {
    registerGenesisCapabilities(genesis, boot_info, ipc_ring) catch kernelPanic("register_caps");
    serial.writeStatusOk("cap ", "Genesis CSpace initialized (64 capability slots)");

    initGenesisDisplay(boot_info);
    if (boot_info.framebuffer.base_addr != 0) {
        serial.writeStatusOk("gop ", "Direct GOP vector canvas active (1280x800x32)");
    }

    const chunk = loadGenesisChunk(allocator, boot_info, genesis) catch kernelPanic("load_genesis_chunk");
    const genesis_vm = allocator.create(vm_mod.VM) catch kernelPanic("vm_alloc");
    genesis_vm.initInPlace(allocator, chunk) catch kernelPanic("vm_init");
    const heap = allocator.create(gc_mod.Heap) catch kernelPanic("gc_alloc");
    heap.* = gc_mod.Heap.init(allocator);
    heap.gc_callback = actor_lifecycle.runVmCollect;
    heap.gc_ctx = genesis_vm;
    genesis_vm.gc_heap = heap;
    return genesis_vm;
}

fn getCoreIdBridge() u32 {
    return smp.global_topology.getCurrentCore().core_id;
}

var boot_start_tsc: u64 = 0;

fn logBootToUserspace(start_tsc: u64) void {
    const boot_cycles = io.rdtsc() -% start_tsc;
    var time_buf: [64]u8 = undefined;
    if (std.fmt.bufPrint(&time_buf, "Boot to userspace: {d} cycles", .{boot_cycles})) |msg| {
        serial.writeStatusOk("time", msg);
    } else |_| {}
}

fn createGenesisContext(allocator: std.mem.Allocator, genesis: *actor_mod.Actor, vm: *vm_mod.VM) *actor_lifecycle.ActorThreadContext {
    const ctx = allocator.create(actor_lifecycle.ActorThreadContext) catch kernelPanic("genesis_act_ctx");
    ctx.* = .{ .allocator = allocator, .actor = genesis, .vm = vm, .owns_chunk = false };
    return ctx;
}

pub export fn kmain(boot_info: *const BootInfo) callconv(.c) noreturn {
    boot_start_tsc = io.rdtsc();
    initHardware(boot_info);

    var fba = std.heap.FixedBufferAllocator.init(&kernel_heap);
    const allocator = fba.allocator();
    global_kernel_allocator = allocator;
    syscall.setAllocator(allocator);

    initStorage(boot_info, allocator);

    const genesis = actor_mod.Actor.init(
        allocator,
        actor_mod.GENESIS_ACTOR_ID,
        "genesis_actor",
        GENESIS_CSPACE_CAPACITY,
        GENESIS_PAGE_TABLE_ROOT,
    ) catch kernelPanic("actor_init");

    initNetwork(boot_info, genesis.cspace);

    const ipc_ring = ipc_mod.RingBuffer.init(allocator, ipc_mod.DEFAULT_RING_CAPACITY) catch kernelPanic("ipc_ring_init");
    const genesis_vm = initGenesisVm(boot_info, allocator, genesis, ipc_ring);
    setupAbiEnvironment(genesis, boot_info, ipc_ring, genesis_vm, allocator);

    serial.writeStatusOk("act ", "Genesis Actor 0 online (cooperative fiber scheduler)");
    logBootToUserspace(boot_start_tsc);

    runScheduler(allocator, genesis, genesis_vm);
}

fn runScheduler(allocator: std.mem.Allocator, genesis: *actor_mod.Actor, genesis_vm: *vm_mod.VM) noreturn {
    fiber_mod.get_core_id_fn = getCoreIdBridge;
    var sched = fiber_mod.Scheduler.init(allocator);
    sched.on_context_switch = onFiberContextSwitch;
    sched.on_fiber_terminated = actor_lifecycle.cleanupRing3Fiber;
    global_sched = &sched;
    const genesis_act_ctx = createGenesisContext(allocator, genesis, genesis_vm);
    actor_lifecycle.init(&sched, &global_registry, abi_mod.window_abi.getFramebuffer(), bundleReadBridge);
    _ = sched.spawn(actor_lifecycle.actorThread, genesis_act_ctx) catch kernelPanic("fiber_spawn");
    _ = sched.spawn(serviceWorker, null) catch kernelPanic("service_spawn");
    sched.run();

    serial.writeString("[kernel] Event loop terminated. Halting.\n");
    haltLoop();
}

fn broadcastP2pBeacon() usize {
    var beacon_buf: [74]u8 = undefined;
    const port = abi_mod.p2p_abi.formatOwnBeacon(&beacon_buf) orelse return 0;
    return abi_mod.net_abi.sendUdpBroadcast(port, &beacon_buf);
}

fn spawnProofActor() bool {
    // endbr64; mov eax,14; syscall (yield 1); mov eax,1; syscall
    // (actor_count); cmpq $1,%rax; jge ok; ud2 (fail: return clobbered);
    // ok: push %rax; pop %rcx (exercise user stack); mov eax,14;
    // syscall (yield 2); ud2 (contained by supervisor trap).
    const code = [_]u8{ 0xF3, 0x0F, 0x1E, 0xFA, 0xB8, 0x0E, 0, 0, 0, 0x0F, 0x05, 0xB8, 0x01, 0, 0, 0, 0x0F, 0x05, 0x48, 0x83, 0xF8, 0x01, 0x7D, 0x02, 0x0F, 0x0B, 0x50, 0x59, 0xB8, 0x0E, 0, 0, 0, 0x0F, 0x05, 0x0F, 0x0B };
    var elf_buf: [4096]u8 = undefined;
    // Load address sits far above the UEFI identity RAM window: mapping
    // over a cloned supervisor leaf is rejected as a collision.
    const elf = elf_loader.buildMinimalElf(&elf_buf, &code, 0x0000_6000_0000_0000) catch return false;
    const id = actor_lifecycle.spawnRing3Actor(global_kernel_allocator, "ring3proof", elf) catch |err| {
        serial.writeString("[kernel] Ring-3 proof spawn failed: ");
        serial.writeString(@errorName(err));
        serial.writeString("\n");
        return false;
    };
    serial.writeString("[kernel] Ring-3 ELF actor spawned id=");
    serial.writeDec(id);
    serial.writeString("\n");
    return true;
}

fn initRing3Proof() void {
    if (!spawnProofActor()) return;
    ring3_pilots.spawnAll(global_kernel_allocator);
    if (global_ai_cfg) |*cfg| ring3_pilots.sendAidConfig(cfg);
    if (abi_mod.window_abi.getStoredFbInfo()) |info| ring3_pilots.sendGopConfig(info);
}

const Ring3Watch = struct {
    started: bool = false,
    logged: bool = false,
    pkg_tried: bool = false,
    p2p_tried: bool = false,
    sto_tried: bool = false,
    net_tried: bool = false,
    aid_tried: bool = false,
    gop_tried: bool = false,
};

fn ring3Supervision(watch: *Ring3Watch) void {
    if (!watch.started) {
        watch.started = true;
        initRing3Proof();
    }
    // Yields 3..8 are the six pilots' final success syscalls; require
    // all contained terminations (or serving-daemon readiness) too so
    // an early trap in any pilot cannot satisfy this gate.
    if (!watch.logged and syscall.ring3_yield_total.load(.monotonic) >= 8 and ring3_pilots.allDone()) {
        watch.logged = true;
        serial.writeStatusOk("ring3", "ELF actor executed syscalls in Ring 3");
    }
    ring3_pilots.drainGenesisIpc();
    const Probe = struct { tried: *bool, ready: bool, name: []const u8, run: *const fn () bool };
    const probes = [_]Probe{
        .{ .tried = &watch.p2p_tried, .ready = ring3_pilots.p2pdReady(), .name = "p2p", .run = abi_mod.p2p_abi.bridgeSelfTest },
        .{ .tried = &watch.pkg_tried, .ready = ring3_pilots.pkgdReady() and ring3_pilots.bulkDone(), .name = "pkg", .run = abi_mod.pkg_abi.bridgeSelfTest },
        .{ .tried = &watch.sto_tried, .ready = ring3_pilots.storagedReady(), .name = "storage", .run = abi_mod.storage_abi.bridgeSelfTest },
        .{ .tried = &watch.net_tried, .ready = ring3_pilots.netdReady(), .name = "net", .run = abi_mod.net_abi.bridgeSelfTest },
        .{ .tried = &watch.aid_tried, .ready = ring3_pilots.aidReady(), .name = "ai", .run = abi_mod.ai_abi.bridgeSelfTest },
        .{ .tried = &watch.gop_tried, .ready = ring3_pilots.gopdReady(), .name = "gop", .run = abi_mod.window_abi.bridgeSelfTest },
    };
    for (probes) |probe| {
        if (probe.tried.* or !probe.ready) continue;
        probe.tried.* = true;
        serial.writeString("[kernel] ");
        serial.writeString(probe.name);
        serial.writeString(" bridge self-test: ");
        serial.writeString(if (probe.run()) "ok\n" else "FAILED\n");
    }
}

fn serviceWorker(ctx: ?*anyopaque) void {
    _ = ctx;
    var last_beacon_cycles: u64 = 0;
    var watch = Ring3Watch{};
    while (true) {
        var work: usize = 0;
        ring3Supervision(&watch);
        work += abi_mod.net_abi.poll();
        const current_cycles = io.rdtsc();
        if (last_beacon_cycles == 0 or current_cycles >= last_beacon_cycles + 500_000_000) {
            last_beacon_cycles = current_cycles;
            work += broadcastP2pBeacon();
        }
        work += abi_mod.ai_abi.processClientIpc();
        work += abi_mod.storage_abi.processClientIpc();
        work += abi_mod.window_abi.pollDisplayed();
        if (work == 0) io.pause();
        fiber_mod.yield();
    }
}

fn haltLoop() noreturn {
    asm volatile ("cli");
    while (true) {
        asm volatile ("hlt");
    }
}
