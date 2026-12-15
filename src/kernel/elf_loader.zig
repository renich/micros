// MicrOS (µOS) ELF64 Loader for Ring-3 Actor Images
// Parses ET_EXEC ELF64 images and maps PT_LOAD segments into a per-actor
// PML4 with W^X policy. All header arithmetic is checked (AGENTS §13).
// Freestanding, zero libc.

const std = @import("std");
const builtin = @import("builtin");
const pmm = @import("mem/pmm.zig");
const vmm = @import("mem/vmm.zig");

pub const USERLAND_MAX: u64 = 0x0000_7FFF_FFFF_FFFF;
pub const MAX_SEGMENTS: usize = 8;
/// Per-segment residency ceiling. Bounds the mapping loop (WCET) and PMM
/// exhaustion from a tiny header advertising a huge .bss.
pub const MAX_SEGMENT_MEMSZ: u64 = 64 << 20;

pub const SegmentPlan = struct {
    offset: u64,
    vaddr: u64,
    filesz: u64,
    memsz: u64,
    flags: u32,
};

pub const LoadedImage = struct {
    entry: u64,
    segments: [MAX_SEGMENTS]SegmentPlan,
    segment_count: usize,
};

const EHDR_SIZE: usize = 64;
const PHDR_SIZE: usize = 56;
const ET_EXEC: u16 = 2;
const ET_DYN: u16 = 3;
const EM_X86_64: u16 = 0x3E;
const PT_LOAD: u32 = 1;
const PF_X: u32 = 1;
const PF_W: u32 = 2;

fn rd16(bytes: []const u8, off: usize) u16 {
    return @as(u16, bytes[off]) | (@as(u16, bytes[off + 1]) << 8);
}

fn rd32(bytes: []const u8, off: usize) u32 {
    return @as(u32, bytes[off]) | (@as(u32, bytes[off + 1]) << 8) |
        (@as(u32, bytes[off + 2]) << 16) | (@as(u32, bytes[off + 3]) << 24);
}

fn rd64(bytes: []const u8, off: usize) u64 {
    var v: u64 = 0;
    for (0..8) |i| v |= @as(u64, bytes[off + i]) << @as(u6, @intCast(i * 8));
    return v;
}

fn checkedAdd(a: u64, b: u64) !u64 {
    return std.math.add(u64, a, b) catch return error.Overflow;
}

pub fn parseElf(elf: []const u8) !LoadedImage {
    if (elf.len < EHDR_SIZE + PHDR_SIZE) return error.TruncatedImage;
    if (elf[0] != 0x7F or elf[1] != 'E' or elf[2] != 'L' or elf[3] != 'F') return error.BadMagic;
    if (elf[4] != 2 or elf[5] != 1) return error.UnsupportedFormat;
    // ET_DYN is accepted when PT_LOAD vaddrs are absolute (linked at a
    // fixed high base): the loader maps vaddrs as-is either way, and PIC
    // codegen avoids truncating 32S absolute relocations at high bases.
    const etype = rd16(elf, 16);
    if ((etype != ET_EXEC and etype != ET_DYN) or rd16(elf, 18) != EM_X86_64) return error.UnsupportedFormat;
    if (rd16(elf, 52) != EHDR_SIZE or rd16(elf, 54) != PHDR_SIZE) return error.UnsupportedFormat;

    const phoff = rd64(elf, 32);
    const phnum = @as(usize, rd16(elf, 56));
    if (phnum == 0 or phnum > MAX_SEGMENTS) return error.UnsupportedFormat;
    const ph_bytes = try checkedAdd(phoff, std.math.mul(u64, @as(u64, phnum), PHDR_SIZE) catch return error.Overflow);
    if (ph_bytes > elf.len) return error.TruncatedImage;

    var image = LoadedImage{ .entry = rd64(elf, 24), .segments = undefined, .segment_count = 0 };
    var entry_executable = false;
    for (0..phnum) |i| {
        const base: usize = @intCast(phoff + @as(u64, @intCast(i * PHDR_SIZE)));
        if (rd32(elf, base) != PT_LOAD) continue;
        const seg = try validateSegment(elf, base);
        if (try collectSegment(&image, seg)) entry_executable = true;
    }
    if (image.segment_count == 0) return error.NoLoadSegments;
    if (!entry_executable) return error.EntryNotExecutable;
    return image;
}

fn validateSegment(elf: []const u8, base: usize) !SegmentPlan {
    const seg = SegmentPlan{
        .flags = rd32(elf, base + 4),
        .offset = rd64(elf, base + 8),
        .vaddr = rd64(elf, base + 16),
        .filesz = rd64(elf, base + 32),
        .memsz = rd64(elf, base + 40),
    };
    if (seg.memsz == 0 or seg.filesz > seg.memsz) return error.InvalidSegment;
    if (seg.memsz > MAX_SEGMENT_MEMSZ) return error.InvalidSegment;
    if (seg.vaddr < 0x1000) return error.InvalidSegment;
    // W^X: a segment is never both writable and executable.
    if ((seg.flags & PF_W) != 0 and (seg.flags & PF_X) != 0) return error.WritableExecutableSegment;
    if (try checkedAdd(seg.offset, seg.filesz) > elf.len) return error.TruncatedImage;
    if (try checkedAdd(seg.vaddr, seg.memsz) > USERLAND_MAX) return error.SegmentOutOfRange;
    return seg;
}

fn pageRange(vaddr: u64, memsz: u64) struct { start: u64, end: u64 } {
    return .{
        .start = vaddr & ~@as(u64, 0xFFF),
        .end = (vaddr + memsz + 0xFFF) & ~@as(u64, 0xFFF),
    };
}

fn collectSegment(image: *LoadedImage, seg: SegmentPlan) !bool {
    const vend = try checkedAdd(seg.vaddr, seg.memsz);
    // Page-aligned overlap: byte-disjoint segments sharing a 4 KiB frame
    // would overwrite each other's PTE and leak the first frame.
    const mine = pageRange(seg.vaddr, seg.memsz);
    for (image.segments[0..image.segment_count]) |other| {
        const theirs = pageRange(other.vaddr, other.memsz);
        if (mine.start < theirs.end and theirs.start < mine.end) return error.OverlappingSegments;
    }
    const executable = image.entry >= seg.vaddr and image.entry < vend and (seg.flags & PF_X) != 0;
    image.segments[image.segment_count] = seg;
    image.segment_count += 1;
    return executable;
}

fn wr16(bytes: []u8, off: usize, v: u16) void {
    bytes[off] = @truncate(v);
    bytes[off + 1] = @truncate(v >> 8);
}

fn wr32(bytes: []u8, off: usize, v: u32) void {
    for (0..4) |i| bytes[off + i] = @truncate(v >> @as(u5, @intCast(i * 8)));
}

fn wr64(bytes: []u8, off: usize, v: u64) void {
    for (0..8) |i| bytes[off + i] = @truncate(v >> @as(u6, @intCast(i * 8)));
}

/// Build a minimal single-segment ET_EXEC image holding `code` at `vaddr`.
/// Used by the boot Ring-3 proof and by colocated parser tests.
pub fn buildMinimalElf(out: []u8, code: []const u8, vaddr: u64) ![]const u8 {
    const total = EHDR_SIZE + PHDR_SIZE + code.len;
    if (out.len < total) return error.BufferTooSmall;
    @memset(out[0 .. EHDR_SIZE + PHDR_SIZE], 0);
    out[0] = 0x7F;
    out[1] = 'E';
    out[2] = 'L';
    out[3] = 'F';
    out[4] = 2;
    out[5] = 1;
    out[6] = 1;
    wr16(out, 16, ET_EXEC);
    wr16(out, 18, EM_X86_64);
    wr32(out, 20, 1);
    wr64(out, 24, vaddr);
    wr64(out, 32, EHDR_SIZE);
    wr16(out, 52, EHDR_SIZE);
    wr16(out, 54, PHDR_SIZE);
    wr16(out, 56, 1);
    wr32(out, 64, PT_LOAD);
    wr32(out, 68, PF_X | 4);
    wr64(out, 72, EHDR_SIZE + PHDR_SIZE);
    wr64(out, 80, vaddr);
    wr64(out, 88, vaddr);
    wr64(out, 96, code.len);
    wr64(out, 104, code.len);
    wr64(out, 112, 0x1000);
    @memcpy(out[EHDR_SIZE + PHDR_SIZE .. total], code);
    return out[0..total];
}

fn segmentFlags(seg_flags: u32) u64 {
    var flags = vmm.PAGE_PRESENT | vmm.PAGE_USER | vmm.PAGE_ANON;
    if ((seg_flags & PF_W) != 0) flags |= vmm.PAGE_WRITABLE;
    if ((seg_flags & PF_X) == 0) flags |= vmm.PAGE_NO_EXECUTE;
    return flags;
}

/// Map every PT_LOAD segment into `pml4_phys` with W^X policy. Bare-metal
/// only: hosted tests cannot touch HHDM-backed page tables.
pub fn mapElf(pml4_phys: u64, elf: []const u8, image: LoadedImage) !void {
    if (builtin.is_test) return error.TestMode;
    if (pml4_phys == 0) return error.InvalidAddressSpace;
    for (image.segments[0..image.segment_count]) |seg| {
        try mapSegment(pml4_phys, elf, seg);
    }
}

fn mapSegment(pml4_phys: u64, elf: []const u8, seg: SegmentPlan) !void {
    const page_start = seg.vaddr & ~@as(u64, 0xFFF);
    const vend = try checkedAdd(seg.vaddr, seg.memsz);
    const page_end = (try checkedAdd(vend, 0xFFF)) & ~@as(u64, 0xFFF);
    const flags = segmentFlags(seg.flags);
    var virt = page_start;
    while (virt < page_end) : (virt += 4096) {
        if (!vmm.splitHugePages(pml4_phys, virt)) return error.OutOfMemory;
        // Any present leaf here is a collision: cloned kernel identity
        // pages or a frame from an earlier segment sharing this page.
        if ((vmm.pageTableEntry(pml4_phys, virt) & vmm.PAGE_PRESENT) != 0) {
            return error.AddressCollision;
        }
        const phys = pmm.allocPage() orelse return error.OutOfMemory;
        if (!vmm.mapPage(pml4_phys, virt, phys, flags)) {
            pmm.freePage(phys);
            return error.MapFailed;
        }
        if (!vmm.allowUserAccess(pml4_phys, virt)) {
            _ = vmm.unmapPage(pml4_phys, virt);
            return error.MapFailed;
        }
        const dst: *[4096]u8 = @ptrFromInt(phys + vmm.hhdm_base);
        @memset(dst, 0);
        copySegmentPage(elf, seg, virt, dst);
        const leaf = vmm.pageTableEntry(pml4_phys, virt);
        if ((leaf & 0x000F_FFFF_FFFF_F000) != phys) return error.MapFailed;
    }
}

fn copySegmentPage(elf: []const u8, seg: SegmentPlan, page_virt: u64, dst: *[4096]u8) void {
    const dst_off: usize = if (page_virt < seg.vaddr) @intCast(seg.vaddr - page_virt) else 0;
    const file_off: u64 = if (page_virt < seg.vaddr) seg.offset else seg.offset + (page_virt - seg.vaddr);
    const done: u64 = file_off - seg.offset;
    if (done >= seg.filesz) return;
    const n: usize = @intCast(@min(seg.filesz - done, @as(u64, 4096 - dst_off)));
    const src: usize = @intCast(file_off);
    @memcpy(dst[dst_off .. dst_off + n], elf[src .. src + n]);
}

test "elf loader parses minimal image built by buildMinimalElf" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{ 0xB8, 0x0E, 0, 0, 0, 0x0F, 0x05, 0x0F, 0x0B };
    const elf = try buildMinimalElf(&buf, &code, 0x400000);
    const image = try parseElf(elf);
    try std.testing.expectEqual(@as(u64, 0x400000), image.entry);
    try std.testing.expectEqual(@as(usize, 1), image.segment_count);
    try std.testing.expectEqual(@as(u64, code.len), image.segments[0].filesz);
}

test "elf loader rejects truncated and bad-magic images" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{0x90};
    const elf = try buildMinimalElf(&buf, &code, 0x400000);
    try std.testing.expectError(error.TruncatedImage, parseElf(elf[0..32]));
    var bad = buf;
    bad[1] = 'X';
    try std.testing.expectError(error.BadMagic, parseElf(bad[0..elf.len]));
}

test "elf loader rejects writable executable segments" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{0x90};
    _ = try buildMinimalElf(&buf, &code, 0x400000);
    wr32(&buf, 68, PF_W | PF_X);
    try std.testing.expectError(error.WritableExecutableSegment, parseElf(buf[0 .. EHDR_SIZE + PHDR_SIZE + 1]));
}

test "elf loader rejects oversized and null-address segments" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{0x90};
    _ = try buildMinimalElf(&buf, &code, 0x400000);
    wr64(&buf, 104, MAX_SEGMENT_MEMSZ + 1);
    try std.testing.expectError(error.InvalidSegment, parseElf(buf[0 .. EHDR_SIZE + PHDR_SIZE + 1]));
    _ = try buildMinimalElf(&buf, &code, 0);
    try std.testing.expectError(error.InvalidSegment, parseElf(buf[0 .. EHDR_SIZE + PHDR_SIZE + 1]));
}

test "elf loader rejects page-sharing segment pairs" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{0x90};
    _ = try buildMinimalElf(&buf, &code, 0x400000);
    wr64(&buf, 96, 0x100);
    wr64(&buf, 104, 0x100);
    wr16(&buf, 56, 2);
    const base2 = EHDR_SIZE + PHDR_SIZE;
    wr32(&buf, base2, PT_LOAD);
    wr32(&buf, base2 + 4, 4);
    wr64(&buf, base2 + 8, EHDR_SIZE + 2 * PHDR_SIZE);
    wr64(&buf, base2 + 16, 0x400800);
    wr64(&buf, base2 + 24, 0x400800);
    wr64(&buf, base2 + 32, 0x100);
    wr64(&buf, base2 + 40, 0x100);
    wr64(&buf, base2 + 48, 0x1000);
    try std.testing.expectError(error.OverlappingSegments, parseElf(buf[0..1024]));
}

test "elf loader rejects entry outside executable segments" {
    var buf: [4096]u8 = undefined;
    const code = [_]u8{0x90};
    _ = try buildMinimalElf(&buf, &code, 0x400000);
    wr64(&buf, 24, 0x401000);
    try std.testing.expectError(error.EntryNotExecutable, parseElf(buf[0 .. EHDR_SIZE + PHDR_SIZE + 1]));
}
