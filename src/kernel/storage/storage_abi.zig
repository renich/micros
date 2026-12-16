// MicrOS (µOS) Storage & Rebuild System ABI Bindings
// Exposes hardware block enumeration, GPT partitioning, FAT32 ESP delivery, and CAS rebuild to Macros.
// Enforces live boot media protection and capability safety.
// Zero libc, freestanding.

const std = @import("std");
const eval = @import("../../macros/eval.zig");
const Value = eval.Value;
const vm_mod = @import("../../macros/vm.zig");
const VM = vm_mod.VM;
const block = @import("../drivers/block.zig");
const gpt = @import("../drivers/gpt.zig");
const fat32 = @import("fat32.zig");
const cas_mod = @import("cas.zig");
const cas_chunk_mod = @import("chunk.zig");
const catalog_root_mod = @import("catalog_root.zig");
const bundle_mod = @import("../bundle.zig");
const actor_mod = @import("../actor.zig");
const serial = @import("../serial.zig");
const rebuild = @import("rebuild.zig");
const pe_emitter = @import("../../boot/pe_emitter.zig");
const bundle_writer = @import("bundle_writer.zig");
const kernel_synthesizer = @import("kernel_synthesizer.zig");
const io = @import("../arch/x86_64/io.zig");
const cap_mod = @import("../cap/capability.zig");
const CapType = cap_mod.CapType;
const Rights = cap_mod.Rights;
const block_cache_mod = @import("block_cache.zig");
const ring_mod = @import("../ipc/ring.zig");
const bulk_mod = @import("../../libmicros/bulk.zig");
const fiber_mod = @import("../../macros/fiber.zig");

/// Genesis CSpace object id for the storage device (assigned in kernel main).
pub const STORAGE_OBJECT_ID: u32 = 5;
pub const STORAGE_IRQ_OBJECT_ID: u32 = 14;

// Excised daemon boundary: the runtime CAS engine now lives in the
// Ring-3 storaged serving daemon (src/ring3_storaged_main.zig).
// initDaemon reports absence so boot retains the kernel CasEngine as
// the fallback mechanism; runtime CAS traffic uses the bulk bridge
// below and fails closed when the daemon is absent or unresponsive.
pub fn initDaemon(allocator: std.mem.Allocator, dev: ?*block.BlockDevice) !?*cas_mod.CasEngine {
    _ = allocator;
    _ = dev;
    return null;
}

pub fn deinitDaemon() void {}

/// Boot fallback CAS engine (mechanism retained in Ring 0 for
/// pre-spawn boot). The Ring-3 storaged daemon is authoritative at
/// runtime once spawned; bridges try it first, then this engine.
pub var fallback_cas: ?*cas_mod.CasEngine = null;
var fallback_cache: ?*block_cache_mod.BlockCache = null;
var block_device_ref: ?*block.BlockDevice = null;
var genesis_bundle_data: ?[]const u8 = null;

pub fn setBlockDeviceRef(dev: ?*block.BlockDevice) void {
    block_device_ref = dev;
}

pub fn setBundleData(data: ?[]const u8) void {
    genesis_bundle_data = data;
}

pub fn initFallbackCas(allocator: std.mem.Allocator, dev: ?*block.BlockDevice) ?*cas_mod.CasEngine {
    const cache_ptr = allocator.create(block_cache_mod.BlockCache) catch return null;
    cache_ptr.* = block_cache_mod.BlockCache.init(allocator) catch return null;
    fallback_cache = cache_ptr;
    const total_secs = if (dev != null) dev.?.total_sectors else 0;
    const cas_ptr = allocator.create(cas_mod.CasEngine) catch return null;
    cas_ptr.* = cas_mod.CasEngine.init(fallback_cache.?, dev, total_secs) catch return null;
    fallback_cas = cas_ptr;
    serial.writeStatusOk("cas ", "BLAKE3 Content-Addressed Storage engine ready");
    return cas_ptr;
}

pub fn casPutBridge(data: []const u8, out_hex: *[64]u8) anyerror!void {
    if (bridgeCasStore(data, out_hex)) |_| {
        return;
    } else |_| {}
    const cas = fallback_cas orelse return error.NoStorage;
    const hash = try cas.putChunk(.raw_blob, data, block_device_ref);
    cas_chunk_mod.formatHexHash(&hash, out_hex);
}

pub fn casGetBridge(hex_hash: []const u8, out_buf: []u8) anyerror!usize {
    if (bridgeCasLoad(hex_hash, out_buf)) |n| {
        return n;
    } else |_| {}
    const cas = fallback_cas orelse return error.NoStorage;
    var raw_hash: [cas_chunk_mod.HASH_SIZE]u8 = undefined;
    try cas_chunk_mod.parseHexHash(hex_hash, &raw_hash);
    return try cas.getChunk(&raw_hash, out_buf, block_device_ref);
}

pub fn persistCatalogRootBridge(root: *const [cas_chunk_mod.HASH_SIZE]u8) anyerror!void {
    // The Ring-3 storaged daemon owns the superblock once spawned;
    // writing the root directory from the fallback engine would race
    // its generation counter. Bridge first, fallback only pre-spawn.
    var scratch: [1]u8 = undefined;
    if (bridgeBulkCall(5, root[0..32], &scratch) != null) return;
    const cas = fallback_cas orelse return error.NoStorage;
    try catalog_root_mod.persist(cas, block_device_ref, root);
}

pub fn restoreCatalogFromCas(allocator: std.mem.Allocator) bool {
    const cas = fallback_cas orelse return false;
    return catalog_root_mod.restore(cas, block_device_ref, allocator);
}

pub fn persistActorBridge(registry: *actor_mod.ActorRegistry, actor_id: u32, out_hex: *[64]u8) anyerror!void {
    const cas = fallback_cas orelse return error.NoStorage;
    const actor = registry.get(actor_id) orelse return error.ActorNotFound;
    defer actor.release();
    const src = actor.source orelse return error.NoSourceRecorded;
    const hash = try cas.putChunk(.actor_source, src, block_device_ref);
    cas_chunk_mod.formatHexHash(&hash, out_hex);
    serial.writeString("  \x1b[90m[\x1b[92m  ok  \x1b[90m]\x1b[0m \x1b[96mpersist\x1b[90m: \x1b[97mActor \x1b[0m");
    serial.writeDec(actor_id);
    serial.writeString(" \x1b[97mcas hash \x1b[0m");
    serial.writeString(out_hex);
    serial.writeString("\n");
}

pub fn bundleReadBridge(name: []const u8) ?[]const u8 {
    const raw = genesis_bundle_data orelse return null;
    const reader = bundle_mod.BundleReader.init(raw) catch return null;
    return reader.findData(name);
}

pub fn bundleListBridge(prefix: []const u8, out_buf: []u8) usize {
    const raw = genesis_bundle_data orelse return 0;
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

pub fn getOwnedBlockCache() ?*block_cache_mod.BlockCache {
    return null;
}

pub fn processClientIpc() usize {
    return 0;
}

pub const BRIDGE_MAX_PAYLOAD: usize = 4096;

var bridge_req_counter: std.atomic.Value(u16) = std.atomic.Value(u16).init(1);
var bridge_reply_rx = bulk_mod.Reassembler{};
var bridge_reply_buf: [BRIDGE_MAX_PAYLOAD + 8]u8 = undefined;
var bridge_req_buf: [BRIDGE_MAX_PAYLOAD + 8]u8 = undefined;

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

/// One bulk roundtrip to the Ring-3 storaged daemon. Kinds: 1 = CAS
/// store (data -> hex64 reply), 2 = CAS load (hex64 -> data reply).
/// Returns the reply data length copied into `out`, or null when the
/// daemon is absent, unresponsive, or reports failure. Single-flight:
/// cooperative callers must not overlap bridge calls.
fn bridgeBulkCall(kind: u8, data: []const u8, out: []u8) ?usize {
    const dest = ring_mod.storaged_daemon_id orelse return null;
    const mailbox = ring_mod.bridge_actor_id orelse return null;
    if (data.len > BRIDGE_MAX_PAYLOAD) return null;
    const req_id = bridge_req_counter.fetchAdd(1, .monotonic);
    bridge_req_buf[0] = kind;
    bridge_req_buf[1] = @truncate(mailbox);
    bridge_req_buf[2] = @truncate(mailbox >> 8);
    @memcpy(bridge_req_buf[3..][0..data.len], data);
    if (!bridgeBulkSend(dest, req_id, bridge_req_buf[0 .. 3 + data.len])) return null;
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

pub fn bridgeCasStore(data: []const u8, out_hex: *[64]u8) !void {
    const n = bridgeBulkCall(1, data, out_hex) orelse return error.StorageUnavailable;
    if (n != 64) return error.StorageUnavailable;
}

pub fn bridgeCasLoad(hex_hash: []const u8, out_buf: []u8) !usize {
    if (hex_hash.len != 64) return error.InvalidArgs;
    return bridgeBulkCall(2, hex_hash, out_buf) orelse return error.StorageUnavailable;
}

/// Boot-time transport proof: store a probe payload through the
/// bridge and verify the load roundtrip returns identical bytes.
pub fn bridgeSelfTest() bool {
    const probe = "micros-storaged-bridge-selftest";
    var hex_buf: [64]u8 = undefined;
    bridgeCasStore(probe, &hex_buf) catch return false;
    var loaded: [probe.len]u8 = undefined;
    const n = bridgeCasLoad(&hex_buf, &loaded) catch return false;
    return n == probe.len and std.mem.eql(u8, probe, loaded[0..n]);
}

pub const MAX_BLOCK_DEVICES: usize = 8;
var registered_devices: [MAX_BLOCK_DEVICES]?*block.BlockDevice = [_]?*block.BlockDevice{null} ** MAX_BLOCK_DEVICES;
var registered_count: usize = 0;
var active_rebuild_engine: ?*rebuild.RebuildEngine = null;
pub var caller_auth_fn: ?*const fn (cap_type: CapType, rights: u16) bool = null;

fn verifyStorageAuthority() !void {
    const auth = caller_auth_fn orelse return error.PermissionDenied;
    if (!auth(.storage_device, Rights.WRITE)) return error.PermissionDenied;
}

fn verifyRebuildAuthority(rights: u16) !void {
    const auth = caller_auth_fn orelse return error.PermissionDenied;
    if (!auth(.rebuild_control, rights)) return error.PermissionDenied;
}

fn verifyRebootAuthority() !void {
    const auth = caller_auth_fn orelse return error.PermissionDenied;
    if (!auth(.actor_control, Rights.EXECUTE)) return error.PermissionDenied;
}

pub fn registerBlockDevice(dev: *block.BlockDevice) void {
    if (registered_count < MAX_BLOCK_DEVICES) {
        registered_devices[registered_count] = dev;
        registered_count += 1;
    }
}

pub fn clearBlockDevices() void {
    registered_devices = [_]?*block.BlockDevice{null} ** MAX_BLOCK_DEVICES;
    registered_count = 0;
}

pub fn getBlockDevice(idx: usize) ?*block.BlockDevice {
    if (idx >= registered_count) return null;
    return registered_devices[idx];
}

pub fn getDeviceCount() usize {
    return registered_count;
}

pub fn setRebuildEngine(engine: *rebuild.RebuildEngine) void {
    active_rebuild_engine = engine;
}

fn castToUsize(val: i64) ?usize {
    if (val < 0 or val > std.math.maxInt(usize)) return null;
    return @intCast(val);
}

fn castToU64(val: i64) ?u64 {
    if (val < 0 or val > std.math.maxInt(u64)) return null;
    return @intCast(val);
}

fn nativeSysBlockDevCount(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    return Value{ .integer = @intCast(registered_count) };
}

fn nativeSysBlockDevName(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    const idx = castToUsize(args[0].integer) orelse return error.InvalidArgs;
    const dev = getBlockDevice(idx) orelse return error.DeviceNotFound;
    const len = std.mem.indexOfScalar(u8, &dev.name, 0) orelse dev.name.len;
    const duped = try vm.gcAllocator().dupe(u8, dev.name[0..len]);
    return Value{ .string = duped };
}

fn nativeSysBlockDevSectors(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    const idx = castToUsize(args[0].integer) orelse return error.InvalidArgs;
    const dev = getBlockDevice(idx) orelse return error.DeviceNotFound;
    return Value{ .integer = @intCast(dev.total_sectors) };
}

fn nativeSysBlockDevIsBoot(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    if (args.len != 1 or args[0] != .integer) return error.InvalidArgs;
    const idx = castToUsize(args[0].integer) orelse return error.InvalidArgs;
    const dev = getBlockDevice(idx) orelse return error.DeviceNotFound;
    return Value{ .boolean = dev.is_boot_media };
}

/// The active genesis bundle, provided by the boot substrate. Provisioning embeds it into
/// a synthesized kernel image so the target ESP boots standalone with no host assistance.
pub var boot_bundle_fn: ?*const fn () []const u8 = null;

fn writeEspBootloader(allocator: std.mem.Allocator, part: *block.PartitionBlockDevice) !void {
    const bundle_fn = boot_bundle_fn orelse return error.BootBundleUnavailable;
    const bundle_bytes = bundle_fn();
    if (bundle_bytes.len == 0) return error.BootBundleUnavailable;

    const pe_bin = try kernel_synthesizer.synthesizeKernel(allocator, bundle_bytes);
    defer allocator.free(pe_bin);

    try fat32.writeFile(part.blockDevice(), "/EFI/BOOT/BOOTX64.EFI", pe_bin);
}

fn nativeSysDiskProvision(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    try verifyStorageAuthority();
    if (args.len != 2 or args[0] != .integer or args[1] != .string) return error.InvalidArgs;
    if (!std.mem.eql(u8, args[1].string, "CONFIRM OVERWRITE")) return error.PermissionDenied;
    const idx = castToUsize(args[0].integer) orelse return error.InvalidArgs;
    const dev = getBlockDevice(idx) orelse return error.DeviceNotFound;
    if (dev.is_boot_media) return error.LiveBootMedia;

    // FAT32 refuses volumes below 65,525 clusters; with the substrate's 4 KiB clusters that
    // sets a floor of roughly 256 MiB for the ESP, so provisioning reserves it with margin and
    // fails loudly when the target cannot also hold a CAS partition.
    const esp_sectors: u64 = 700_000;
    const min_cas_sectors: u64 = 400_000;
    if (dev.total_sectors < esp_sectors + min_cas_sectors) return error.TargetTooSmall;
    try gpt.formatDisk(dev, esp_sectors);

    const tbl = try gpt.readGptTable(dev);
    const esp_idx = tbl.findByType(&gpt.ESP_GUID) orelse return error.PartitionNotFound;
    const esp_entry = tbl.entries[esp_idx];
    var esp_part = try block.PartitionBlockDevice.init(dev, esp_entry.starting_lba, esp_entry.sectorCount(), "esp");

    try fat32.formatEsp(esp_part.blockDevice());
    try writeEspBootloader(vm.allocator, &esp_part);

    const cas_idx = tbl.findByType(&gpt.CAS_GUID) orelse return error.PartitionNotFound;
    const cas_entry = tbl.entries[cas_idx];
    const sector_count = cas_entry.sectorCount();
    var cas_part = try block.PartitionBlockDevice.init(dev, cas_entry.starting_lba, sector_count, "cas");

    var cache = try @import("block_cache.zig").BlockCache.init(vm.allocator);
    defer cache.deinit();

    _ = try cas_mod.CasEngine.init(&cache, cas_part.blockDevice(), sector_count);
    return Value{ .boolean = true };
}

fn nativeSysCasConfirmBoot(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    if (active_rebuild_engine) |engine| {
        const promoted = engine.confirmBoot() catch return Value{ .boolean = false };
        return Value{ .boolean = promoted };
    }
    return Value{ .boolean = false };
}

fn nativeSysKernelSynthesize(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    try verifyRebuildAuthority(Rights.WRITE | Rights.EXECUTE);
    if (args.len != 1 or args[0] != .string) return error.InvalidArgs;
    const bundle_bytes = args[0].string;

    const kernel_bytes = try kernel_synthesizer.synthesizeKernel(vm.gcAllocator(), bundle_bytes);
    return Value{ .string = kernel_bytes };
}

fn nativeSysKernelStageUpdate(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    try verifyRebuildAuthority(Rights.WRITE);
    if (args.len != 2 or args[0] != .string or args[1] != .string) return error.InvalidArgs;
    const kernel_data = args[0].string;
    const bundle_data = args[1].string;

    const engine = active_rebuild_engine orelse return error.RebuildEngineNotInitialized;
    const manifest_hash = try engine.stageSystemUpdate(kernel_data, bundle_data, "", 0);

    const hex_slice = try vm.gcAllocator().alloc(u8, 64);
    @import("chunk.zig").formatHexHash(&manifest_hash, hex_slice[0..64]);
    return Value{ .string = hex_slice };
}

fn nativeSysRebuildStatus(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    const vm: *VM = @ptrCast(@alignCast(vm_ptr));
    _ = args;
    try verifyRebuildAuthority(Rights.READ);
    const engine = active_rebuild_engine orelse return error.RebuildEngineNotInitialized;
    const manifest = try engine.getActiveManifest();

    var fields = try vm.gcAllocator().alloc(Value, 4);
    fields[0] = Value{ .integer = @intCast(manifest.generation) };
    fields[1] = Value{ .boolean = manifest.isTrial() };
    fields[2] = Value{ .boolean = manifest.isStable() };

    const k_hash_hex = try vm.gcAllocator().alloc(u8, 64);
    @import("chunk.zig").formatHexHash(&manifest.kernel_hash, k_hash_hex[0..64]);
    fields[3] = Value{ .string = k_hash_hex };

    return Value{ .array = fields };
}

fn nativeSysReboot(vm_ptr: *anyopaque, args: []Value) anyerror!Value {
    _ = vm_ptr;
    _ = args;
    try verifyRebootAuthority();
    asm volatile ("cli");
    io.outb(0x64, 0xFE);
    while (true) {
        asm volatile ("hlt");
    }
}

pub fn registerStorageSyscalls(vm: *VM) !void {
    try vm.globals.put("sys_block_dev_count", Value{ .native = nativeSysBlockDevCount });
    try vm.globals.put("sys_block_dev_name", Value{ .native = nativeSysBlockDevName });
    try vm.globals.put("sys_block_dev_sectors", Value{ .native = nativeSysBlockDevSectors });
    try vm.globals.put("sys_block_dev_is_boot", Value{ .native = nativeSysBlockDevIsBoot });
    try vm.globals.put("sys_disk_provision", Value{ .native = nativeSysDiskProvision });
    try vm.globals.put("sys_cas_confirm_boot", Value{ .native = nativeSysCasConfirmBoot });
    try vm.globals.put("sys_kernel_synthesize", Value{ .native = nativeSysKernelSynthesize });
    try vm.globals.put("sys_kernel_stage_update", Value{ .native = nativeSysKernelStageUpdate });
    try vm.globals.put("sys_rebuild_status", Value{ .native = nativeSysRebuildStatus });
    try vm.globals.put("sys_reboot", Value{ .native = nativeSysReboot });
}

test "storage abi registration and live boot media protection" {
    clearBlockDevices();
    caller_auth_fn = testAllowAuth;
    defer caller_auth_fn = null;

    const mock_vtable = block.BlockDevice.VTable{
        .readSector = testMockRead,
        .writeSector = testMockWrite,
        .readSectors = testMockReads,
        .writeSectors = testMockWrites,
        .flush = testMockFlush,
    };

    var boot_dev = block.BlockDevice{
        .ptr = undefined,
        .vtable = &mock_vtable,
        .total_sectors = 100000,
        .is_boot_media = true,
    };
    @memcpy(boot_dev.name[0..4], "usb0");

    var target_dev = block.BlockDevice{
        .ptr = undefined,
        .vtable = &mock_vtable,
        .total_sectors = 2000000,
        .is_boot_media = false,
    };
    @memcpy(target_dev.name[0..5], "nvme0");

    registerBlockDevice(&boot_dev);
    registerBlockDevice(&target_dev);

    try std.testing.expectEqual(@as(usize, 2), getDeviceCount());
    try std.testing.expect(getBlockDevice(0).?.is_boot_media);
    try std.testing.expect(!getBlockDevice(1).?.is_boot_media);

    var dummy: usize = 0;
    var prov_args = [_]Value{ Value{ .integer = 0 }, Value{ .string = "CONFIRM OVERWRITE" } };
    try std.testing.expectError(error.LiveBootMedia, nativeSysDiskProvision(&dummy, &prov_args));
}

fn testMockRead(ctx: *anyopaque, lba: u64, buf: *[block.SECTOR_SIZE]u8) anyerror!void {
    _ = ctx;
    _ = lba;
    @memset(buf, 0);
}

fn testMockWrite(ctx: *anyopaque, lba: u64, buf: *const [block.SECTOR_SIZE]u8) anyerror!void {
    _ = ctx;
    _ = lba;
    _ = buf;
}

fn testMockReads(ctx: *anyopaque, lba: u64, count: usize, buf: []u8) anyerror!void {
    _ = ctx;
    _ = lba;
    _ = count;
    @memset(buf, 0);
}

fn testMockWrites(ctx: *anyopaque, lba: u64, count: usize, buf: []const u8) anyerror!void {
    _ = ctx;
    _ = lba;
    _ = count;
    _ = buf;
}

fn testMockFlush(ctx: *anyopaque) anyerror!void {
    _ = ctx;
}

test "storage abi sys_kernel_synthesize generates valid PE image" {
    caller_auth_fn = testAllowAuth;
    defer caller_auth_fn = null;

    const allocator = std.testing.allocator;
    var chunk = @import("../../macros/chunk.zig").Chunk.init();
    defer chunk.deinit(allocator);

    var vm = try VM.init(allocator, &chunk);
    defer vm.deinit();

    const bundle_bytes = try bundle_writer.packBundle(allocator, &[_]bundle_writer.EntryInput{
        .{ .tag = "init.mx", .data = "print(1);" },
    });
    defer allocator.free(bundle_bytes);

    var synth_args = [_]Value{Value{ .string = bundle_bytes }};
    const kernel_res = try nativeSysKernelSynthesize(&vm, &synth_args);
    defer allocator.free(kernel_res.string);

    try kernel_synthesizer.validatePeImage(kernel_res.string);
    try std.testing.expect(kernel_res.string.len >= 512);
    try std.testing.expectEqual(@as(usize, 0), kernel_res.string.len % pe_emitter.FILE_ALIGNMENT);
}

fn testAllowAuth(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return true;
}

fn testRejectAuth(cap_type: CapType, rights: u16) bool {
    _ = cap_type;
    _ = rights;
    return false;
}

test "storage abi rejects unprivileged callers" {
    caller_auth_fn = testRejectAuth;
    defer {
        caller_auth_fn = null;
    }

    var dummy: usize = 0;
    var args = [_]Value{ Value{ .integer = 1 }, Value{ .string = "CONFIRM OVERWRITE" } };
    try std.testing.expectError(error.PermissionDenied, nativeSysDiskProvision(&dummy, &args));
    try std.testing.expectError(error.PermissionDenied, nativeSysReboot(&dummy, &args));

    // When auth callback is null, it must fail closed as well
    caller_auth_fn = null;
    try std.testing.expectError(error.PermissionDenied, nativeSysDiskProvision(&dummy, &args));
    try std.testing.expectError(error.PermissionDenied, nativeSysReboot(&dummy, &args));
}

test "storage abi sys_disk_provision denies invalid confirmation phrase" {
    caller_auth_fn = testAllowAuth;
    defer caller_auth_fn = null;
    var dummy: usize = 0;
    var bad_args = [_]Value{ Value{ .integer = 1 }, Value{ .string = "NO_CONFIRM" } };
    try std.testing.expectError(error.PermissionDenied, nativeSysDiskProvision(&dummy, &bad_args));
}

test "storage abi excised syscalls absent from vm globals" {
    const allocator = std.testing.allocator;
    var chunk = @import("../../macros/chunk.zig").Chunk.init();
    defer chunk.deinit(allocator);
    var vm = try VM.init(allocator, &chunk);
    defer vm.deinit();

    try registerStorageSyscalls(&vm);
    // sys_bundle_pack is no longer excised: it is registered by abi.registerSyscalls under
    // rebuild_control authority (see nativeSysBundlePack).
    try std.testing.expect(!vm.globals.contains("sys_disk_gpt_format"));
    try std.testing.expect(!vm.globals.contains("sys_disk_esp_format"));
    try std.testing.expect(!vm.globals.contains("sys_disk_esp_write"));
    try std.testing.expect(!vm.globals.contains("sys_disk_esp_stage_bootloader"));
    try std.testing.expect(!vm.globals.contains("sys_disk_cas_format"));
    try std.testing.expect(vm.globals.contains("sys_disk_provision"));
}

fn testOnlyStorageAuth(cap_type: CapType, rights: u16) bool {
    _ = rights;
    return cap_type == .storage_device;
}

test "storage abi sys_kernel_synthesize denies callers without rebuild_control" {
    caller_auth_fn = testOnlyStorageAuth;
    defer caller_auth_fn = null;
    var dummy: usize = 0;
    var synth_args = [_]Value{Value{ .string = "test_bundle" }};
    // Caller holding only storage_device (0x0007) is denied because rebuild_control (0x000A) is strictly required (P4-C6)
    try std.testing.expectError(error.PermissionDenied, nativeSysKernelSynthesize(&dummy, &synth_args));
    var stage_args = [_]Value{ Value{ .string = "k" }, Value{ .string = "b" } };
    try std.testing.expectError(error.PermissionDenied, nativeSysKernelStageUpdate(&dummy, &stage_args));
}

test "storage abi daemon ownership fails closed offline" {
    defer deinitDaemon();

    try std.testing.expectEqual(@as(usize, 0), processClientIpc());
    try std.testing.expectEqual(@as(?*block_cache_mod.BlockCache, null), getOwnedBlockCache());

    const cas = try initDaemon(std.testing.allocator, null);
    try std.testing.expectEqual(@as(?*cas_mod.CasEngine, null), cas);
    try std.testing.expectEqual(@as(?*block_cache_mod.BlockCache, null), getOwnedBlockCache());
    try std.testing.expectEqual(@as(usize, 0), processClientIpc());
}

test "storage abi bulk bridge fails closed offline" {
    var hex_buf: [64]u8 = undefined;
    try std.testing.expectError(error.StorageUnavailable, bridgeCasStore("probe", &hex_buf));
    var out: [16]u8 = undefined;
    try std.testing.expectError(error.StorageUnavailable, bridgeCasLoad(&hex_buf, &out));
    try std.testing.expect(!bridgeSelfTest());
}
