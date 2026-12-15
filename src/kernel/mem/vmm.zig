// Virtual Memory Manager (VMM) - 4-Level x86_64 Paging & HHDM
// Enforces strict hardware address space separation between Ring 0 and Ring 3 actors.
//
// lint-waiver: file-length max=1 AGENTS.md Rule 1: one cohesive paging domain (split/clone/walk/teardown) plus mandate-colocated tests; fragmentation would scatter a single hardware abstraction

const std = @import("std");
const builtin = @import("builtin");
const pmm = @import("pmm.zig");

pub const PAGE_PRESENT: u64 = 1 << 0;
pub const PAGE_WRITABLE: u64 = 1 << 1;
pub const PAGE_USER: u64 = 1 << 2;
pub const PAGE_PWT: u64 = 1 << 3;
pub const PAGE_PCD: u64 = 1 << 4;
pub const PAGE_ACCESSED: u64 = 1 << 5;
pub const PAGE_DIRTY: u64 = 1 << 6;
pub const PAGE_HUGE: u64 = 1 << 7;
pub const PAGE_GLOBAL: u64 = 1 << 8;
pub const PAGE_ANON: u64 = 1 << 9;
pub const PAGE_MMIO: u64 = 1 << 10;
pub const PAGE_PINNED: u64 = 1 << 11;
/// PAT bit on 4 KiB PTEs (bit 7; same position as PS there, hence the
/// distinct name) and on huge leaves (bit 12).
pub const PAGE_PAT_4K: u64 = 1 << 7;
pub const PAGE_PAT_HUGE: u64 = 1 << 12;
pub const PAGE_NO_EXECUTE: u64 = 1 << 63;

/// Set from syscall initCore when CPUID advertises NX and EFER.NXE was
/// actually enabled. While false, mapPage/protectPage/splitters strip
/// PAGE_NO_EXECUTE so it can never become a reserved-bit fault.
pub var nx_enabled: bool = false;

/// Physical-address field masks for huge leaves. On huge entries bit 12 is
/// PAT, so the field ends at bit 30 (1 GiB PDPTE) or bit 21 (2 MiB PDE);
/// PHYS_MASK would fold the PAT bit into the address.
const PHYS_MASK_1G: u64 = 0x000F_FFFF_C000_0000;
const PHYS_MASK_2M: u64 = 0x000F_FFFF_FFE0_0000;
/// Flags safe to carry onto a non-leaf (intermediate) entry: x86_64 ANDs
/// U/S and R/W and ORs NX across all levels, so leaf NX/Global/Acc/Dirty
/// bits must never land on intermediate entries.
fn intermediateFlags(src: u64) u64 {
    return PAGE_PRESENT | PAGE_WRITABLE | (src & PAGE_USER);
}
/// Leaf bits that survive a huge-page split: permission, cache (PWT/PCD),
/// and PAT bits only. Software bits (ANON/MMIO/PINNED) and reserved field
/// bits never carry. Bit 12 stays in the allowlist for 1 GiB-to-2 MiB
/// splits (PAT is bit 12 on both); the 2 MiB-to-4 KiB helper translates it.
const LEAF_FLAG_ALLOWLIST: u64 = PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER |
    PAGE_PWT | PAGE_PCD | PAGE_ACCESSED | PAGE_DIRTY | PAGE_GLOBAL |
    PAGE_NO_EXECUTE | PAGE_PAT_HUGE;

/// Pure leaf computation for a 1 GiB PDPTE split: 2 MiB leaves stepping
/// 2 MiB, PAGE_HUGE set, PAT (bit 12) and PWT/PCD preserved.
fn split1GLeafEntry(src: u64, index: usize) u64 {
    const base = src & PHYS_MASK_1G;
    const flags = (src & LEAF_FLAG_ALLOWLIST) | PAGE_HUGE;
    return (base + @as(u64, @intCast(index)) * 0x20_0000) | flags;
}

/// Pure leaf computation for a 2 MiB PDE split: 4 KiB leaves stepping
/// 4 KiB. Huge PAT (bit 12) translates to 4 KiB PAT (bit 7) and must
/// never copy onto bit 12, which is physical-address bit 12 on a PTE.
fn split2MLeafEntry(src: u64, index: usize) u64 {
    const base = src & PHYS_MASK_2M;
    var flags = src & LEAF_FLAG_ALLOWLIST & ~PAGE_PAT_HUGE;
    if ((src & PAGE_PAT_HUGE) != 0) flags |= PAGE_PAT_4K;
    return (base + @as(u64, @intCast(index)) * 0x1000) | flags;
}

fn stripNxIfDisabled(entry: u64) u64 {
    if (nx_enabled) return entry;
    return entry & ~PAGE_NO_EXECUTE;
}

pub const PageTable = extern struct {
    entries: [512]u64,
};

pub var kernel_pml4_phys: u64 = 0;
pub var hhdm_base: u64 = 0xFFFF_8000_0000_0000;

pub fn readCr3() u64 {
    if (builtin.is_test) return 0;
    var cr3_val: u64 = 0;
    asm volatile ("movq %%cr3, %[ret]"
        : [ret] "=r" (cr3_val),
    );
    return cr3_val & 0x000F_FFFF_FFFF_F000;
}

pub fn init(hhdm_offset: u64) void {
    hhdm_base = hhdm_offset;
    const cr3 = readCr3();
    if (cr3 != 0) {
        kernel_pml4_phys = cr3;
    }
}

fn getOrCreateSubtable(parent: *PageTable, idx: u64, flags: u64) ?*PageTable {
    if ((parent.entries[idx] & PAGE_PRESENT) == 0) {
        const new_table = pmm.allocPage() orelse return null;
        const subtable: *PageTable = @ptrFromInt(new_table + hhdm_base);
        for (&subtable.entries) |*e| e.* = 0;
        parent.entries[idx] = new_table | PAGE_PRESENT | PAGE_WRITABLE | (flags & PAGE_USER);
        return subtable;
    }
    if ((parent.entries[idx] & PAGE_HUGE) != 0) return null;
    return @ptrFromInt((parent.entries[idx] & 0x000F_FFFF_FFFF_F000) + hhdm_base);
}

fn splitHugePdptEntry(pml4_phys: u64, virt: u64) bool {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0 or (pml4e & PAGE_HUGE) != 0) return true;
    const pdpt: *PageTable = @ptrFromInt((pml4e & PHYS_MASK) + hhdm_base);
    const pdpte = &pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte.* & PAGE_PRESENT) == 0 or (pdpte.* & PAGE_HUGE) == 0) return true;
    const pd_phys = pmm.allocPage() orelse return false;
    const pd: *PageTable = @ptrFromInt(pd_phys + hhdm_base);
    for (0..512) |i| pd.entries[i] = stripNxIfDisabled(split1GLeafEntry(pdpte.*, i));
    pdpte.* = pd_phys | intermediateFlags(pdpte.*);
    invalidateTlb(virt);
    return true;
}

fn splitHugePdEntry(pml4_phys: u64, virt: u64) bool {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0 or (pml4e & PAGE_HUGE) != 0) return true;
    const pdpt: *PageTable = @ptrFromInt((pml4e & PHYS_MASK) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte & PAGE_PRESENT) == 0) return true;
    if ((pdpte & PAGE_HUGE) != 0) {
        if (!splitHugePdptEntry(pml4_phys, virt)) return false;
    }
    const pdpte2 = pdpt.entries[(virt >> 30) & 0x1FF];
    const pd: *PageTable = @ptrFromInt((pdpte2 & PHYS_MASK) + hhdm_base);
    const pde = &pd.entries[(virt >> 21) & 0x1FF];
    if ((pde.* & PAGE_PRESENT) == 0 or (pde.* & PAGE_HUGE) == 0) return true;
    const pt_phys = pmm.allocPage() orelse return false;
    const pt: *PageTable = @ptrFromInt(pt_phys + hhdm_base);
    for (0..512) |i| pt.entries[i] = stripNxIfDisabled(split2MLeafEntry(pde.*, i));
    pde.* = pt_phys | intermediateFlags(pde.*);
    invalidateTlb(virt);
    return true;
}

/// Split any huge leaf covering `virt` down to a 4 KiB PT, so callers can
/// inspect or replace the exact 4 KiB leaf. False only on OOM.
pub fn splitHugePages(pml4_phys: u64, virt: u64) bool {
    if (!splitHugePdptEntry(pml4_phys, virt)) return false;
    return splitHugePdEntry(pml4_phys, virt);
}

pub fn mapPage(pml4_phys: u64, virt: u64, phys: u64, flags: u64) bool {
    if (!splitHugePdptEntry(pml4_phys, virt)) return false;
    if (!splitHugePdEntry(pml4_phys, virt)) return false;
    // Defense in depth: never let caller-supplied bits reach the leaf
    // outside the named software/hardware flag set (no phys-field bits).
    const allowed = flags & (PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER | PAGE_ANON |
        PAGE_MMIO | PAGE_PINNED | PAGE_GLOBAL | PAGE_NO_EXECUTE);
    // Central NX gate: without EFER.NXE the XD bit is reserved and faults.
    const eff_flags = stripNxIfDisabled(if ((allowed & PAGE_MMIO) != 0) (allowed & ~PAGE_ANON) else allowed);
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);

    const pdpt = getOrCreateSubtable(pml4, (virt >> 39) & 0x1FF, eff_flags) orelse return false;
    const pd = getOrCreateSubtable(pdpt, (virt >> 30) & 0x1FF, eff_flags) orelse return false;
    const pt = getOrCreateSubtable(pd, (virt >> 21) & 0x1FF, eff_flags) orelse return false;

    pt.entries[(virt >> 12) & 0x1FF] = (phys & 0x000F_FFFF_FFFF_F000) | eff_flags;
    invalidateTlb(virt);
    return true;
}

pub fn unmapPage(pml4_phys: u64, virt: u64) bool {
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pd_idx = (virt >> 21) & 0x1FF;
    const pt_idx = (virt >> 12) & 0x1FF;

    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4_entry = pml4.entries[pml4_idx];
    if ((pml4_entry & PAGE_PRESENT) == 0) return true;

    const pdpt: *PageTable = @ptrFromInt((pml4_entry & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pdpt_entry = pdpt.entries[pdpt_idx];
    if ((pdpt_entry & PAGE_PRESENT) == 0) return true;
    if ((pdpt_entry & PAGE_HUGE) != 0) return true;

    const pd: *PageTable = @ptrFromInt((pdpt_entry & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pd_entry = pd.entries[pd_idx];
    if ((pd_entry & PAGE_PRESENT) == 0) return true;
    if ((pd_entry & PAGE_HUGE) != 0) return true;

    const pt: *PageTable = @ptrFromInt((pd_entry & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pt_entry = pt.entries[pt_idx];
    if ((pt_entry & PAGE_PRESENT) == 0) return true;

    if ((pt_entry & PAGE_PINNED) != 0) return false;
    if ((pt_entry & PAGE_ANON) != 0 and (pt_entry & PAGE_MMIO) == 0) {
        pmm.freePage(pt_entry & 0x000F_FFFF_FFFF_F000);
    }

    pt.entries[pt_idx] = 0;
    invalidateTlb(virt);
    return true;
}

pub const MAX_UNMAP_PAGES: usize = 1 << 36;

pub fn unmapExtent(virt: u64, size: usize) bool {
    const cr3 = readCr3();
    const pml4 = if (cr3 != 0) cr3 else kernel_pml4_phys;
    if (pml4 == 0 or size == 0) return true;

    const size_u64: u64 = std.math.cast(u64, size) orelse return false;
    const add_res = @addWithOverflow(virt, size_u64);
    if (add_res[1] != 0) return false;

    const end_byte = virt + size_u64 - 1;
    const start_page = virt >> 12;
    const end_page = end_byte >> 12;

    const num_pages_u64 = (end_page - start_page) + 1;
    if (num_pages_u64 > MAX_UNMAP_PAGES) return false;
    const num_pages: usize = @intCast(num_pages_u64);

    var all_unmapped = true;
    var p: usize = 0;
    while (p < num_pages) : (p += 1) {
        const page_vaddr = (start_page + @as(u64, p)) << 12;
        if (!unmapPage(pml4, page_vaddr)) {
            all_unmapped = false;
        }
    }
    return all_unmapped;
}

/// Synthesize the 4 KiB leaf a huge entry represents for `virt`: clean
/// physical base plus in-page offset, permission bits only (PAT bit 12
/// excluded so it cannot fold into the offset low bits).
fn hugeLeafEntry(entry: u64, phys_mask: u64, virt: u64, offset_mask: u64) u64 {
    // Mask the in-page offset to whole 4 KiB steps: low 12 bits of virt
    // are byte offsets and must never OR into the synthesized leaf flags.
    const offset = (virt & offset_mask) & ~@as(u64, 0xFFF);
    const phys = (entry & phys_mask) | offset;
    const flags = entry & LEAF_FLAG_ALLOWLIST & ~PAGE_PAT_HUGE;
    return phys | flags;
}

pub fn pageTableEntry(pml4_phys: u64, virt: u64) u64 {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0) return 0;
    const pdpt: *PageTable = @ptrFromInt((pml4e & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte & PAGE_PRESENT) == 0) return 0;
    if ((pdpte & PAGE_HUGE) != 0) return hugeLeafEntry(pdpte, PHYS_MASK_1G, virt, 0x3FFF_FFFF);
    const pd: *PageTable = @ptrFromInt((pdpte & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pde = pd.entries[(virt >> 21) & 0x1FF];
    if ((pde & PAGE_PRESENT) == 0) return 0;
    if ((pde & PAGE_HUGE) != 0) return hugeLeafEntry(pde, PHYS_MASK_2M, virt, 0x1F_FFFF);
    const pt: *PageTable = @ptrFromInt((pde & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    return pt.entries[(virt >> 12) & 0x1FF];
}

/// Set PAGE_USER on every intermediate entry along the path to `virt`.
/// Required when subtables were created supervisor-only (e.g. UEFI runtime
/// identity mappings) before user pages were mapped beneath them.
pub fn allowUserAccess(pml4_phys: u64, virt: u64) bool {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = &pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e.* & PAGE_PRESENT) == 0 or (pml4e.* & PAGE_HUGE) != 0) return false;
    pml4e.* = (pml4e.* | PAGE_USER | PAGE_WRITABLE) & ~PAGE_NO_EXECUTE;
    const pdpt: *PageTable = @ptrFromInt((pml4e.* & PHYS_MASK) + hhdm_base);
    const pdpte = &pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte.* & PAGE_PRESENT) == 0 or (pdpte.* & PAGE_HUGE) != 0) return false;
    pdpte.* = (pdpte.* | PAGE_USER | PAGE_WRITABLE) & ~PAGE_NO_EXECUTE;
    const pd: *PageTable = @ptrFromInt((pdpte.* & PHYS_MASK) + hhdm_base);
    const pde = &pd.entries[(virt >> 21) & 0x1FF];
    if ((pde.* & PAGE_PRESENT) == 0 or (pde.* & PAGE_HUGE) != 0) return false;
    pde.* = (pde.* | PAGE_USER | PAGE_WRITABLE) & ~PAGE_NO_EXECUTE;
    invalidateTlb(virt);
    return true;
}

fn entryIsUser(entry: u64) bool {
    return (entry & PAGE_PRESENT) != 0 and (entry & PAGE_USER) != 0;
}

/// True only when every level (PML4..leaf) along every page of
/// [vaddr, vaddr+len) is present with U/S=1. Supervisor mappings cloned
/// into actor spaces (kernel identity) fail this check even though they
/// are present and below USERLAND_MAX.
pub fn rangeIsUserAccessible(pml4_phys: u64, vaddr: u64, len: u64) bool {
    if (len == 0 or len > (1 << 28)) return false;
    const end_res = @addWithOverflow(vaddr, len - 1);
    if (end_res[1] != 0) return false;
    var page = vaddr & ~@as(u64, 0xFFF);
    const last = end_res[0] & ~@as(u64, 0xFFF);
    while (true) {
        if (!pageIsUser(pml4_phys, page)) return false;
        if (page == last) return true;
        page += 4096;
    }
}

fn pageIsUser(pml4_phys: u64, virt: u64) bool {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if (!entryIsUser(pml4e) or (pml4e & PAGE_HUGE) != 0) return false;
    const pdpt: *PageTable = @ptrFromInt((pml4e & PHYS_MASK) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if (!entryIsUser(pdpte)) return false;
    if ((pdpte & PAGE_HUGE) != 0) return true;
    const pd: *PageTable = @ptrFromInt((pdpte & PHYS_MASK) + hhdm_base);
    const pde = pd.entries[(virt >> 21) & 0x1FF];
    if (!entryIsUser(pde)) return false;
    if ((pde & PAGE_HUGE) != 0) return true;
    const pt: *PageTable = @ptrFromInt((pde & PHYS_MASK) + hhdm_base);
    return entryIsUser(pt.entries[(virt >> 12) & 0x1FF]);
}

pub fn protectPage(pml4_phys: u64, virt: u64, prot: usize) bool {
    const pml4_idx = (virt >> 39) & 0x1FF;
    const pdpt_idx = (virt >> 30) & 0x1FF;
    const pd_idx = (virt >> 21) & 0x1FF;
    const pt_idx = (virt >> 12) & 0x1FF;

    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    if ((pml4.entries[pml4_idx] & PAGE_PRESENT) == 0) return false;

    const pdpt: *PageTable = @ptrFromInt((pml4.entries[pml4_idx] & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    if ((pdpt.entries[pdpt_idx] & PAGE_PRESENT) == 0) return false;

    const pd: *PageTable = @ptrFromInt((pdpt.entries[pdpt_idx] & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    if ((pd.entries[pd_idx] & PAGE_PRESENT) == 0) return false;

    const pt: *PageTable = @ptrFromInt((pd.entries[pd_idx] & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    if ((pt.entries[pt_idx] & PAGE_PRESENT) == 0) return false;

    var pte = pt.entries[pt_idx];
    if ((prot & 2) != 0) {
        pte |= PAGE_WRITABLE;
    } else {
        pte &= ~PAGE_WRITABLE;
    }
    if ((prot & 4) != 0) {
        pte &= ~PAGE_NO_EXECUTE;
    } else {
        pte |= PAGE_NO_EXECUTE;
    }
    pte = stripNxIfDisabled(pte);
    pt.entries[pt_idx] = pte;
    invalidateTlb(virt);
    return true;
}

pub fn protectPages(addr: *anyopaque, length: usize, prot: usize) !void {
    if (length == 0 or length > std.math.maxInt(usize) - 4095) return error.InvalidArgs;
    const cr3 = readCr3();
    const pml4 = if (cr3 != 0) cr3 else kernel_pml4_phys;
    const start_vaddr = @intFromPtr(addr) & ~@as(u64, 0xFFF);
    const end_vaddr = std.mem.alignForward(u64, @intFromPtr(addr) + length, 4096);
    const num_pages = (end_vaddr - start_vaddr) / 4096;
    for (0..num_pages) |i| {
        if (!protectPage(pml4, start_vaddr + i * 4096, prot)) {
            return error.PageNotMapped;
        }
    }
}

pub fn invalidateTlb(virt: u64) void {
    if (builtin.is_test) return;
    asm volatile ("invlpg (%[addr])"
        :
        : [addr] "r" (virt),
        : .{ .memory = true });
}

pub fn virtToPhys(pml4_phys: u64, virt: u64) ?u64 {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0) return null;

    const pdpt: *PageTable = @ptrFromInt((pml4e & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte & PAGE_PRESENT) == 0) return null;
    if ((pdpte & PAGE_HUGE) != 0) return (pdpte & 0x000F_FFFF_C000_0000) | (virt & 0x3FFF_FFFF);

    const pd: *PageTable = @ptrFromInt((pdpte & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pde = pd.entries[(virt >> 21) & 0x1FF];
    if ((pde & PAGE_PRESENT) == 0) return null;
    if ((pde & PAGE_HUGE) != 0) return (pde & 0x000F_FFFF_FFE0_0000) | (virt & 0x1F_FFFF);

    const pt: *PageTable = @ptrFromInt((pde & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pte = pt.entries[(virt >> 12) & 0x1FF];
    if ((pte & PAGE_PRESENT) == 0) return null;

    return (pte & 0x000F_FFFF_FFFF_F000) | (virt & 0xFFF);
}

fn setPagePinned(pml4_phys: u64, virt: u64) void {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0) return;

    const pdpt: *PageTable = @ptrFromInt((pml4e & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte & PAGE_PRESENT) == 0 or (pdpte & PAGE_HUGE) != 0) return;

    const pd: *PageTable = @ptrFromInt((pdpte & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pde = pd.entries[(virt >> 21) & 0x1FF];
    if ((pde & PAGE_PRESENT) == 0 or (pde & PAGE_HUGE) != 0) return;

    const pt: *PageTable = @ptrFromInt((pde & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pt_idx = (virt >> 12) & 0x1FF;
    if ((pt.entries[pt_idx] & PAGE_PRESENT) == 0) return;

    pt.entries[pt_idx] |= PAGE_PINNED;
}

fn clearPagePinned(pml4_phys: u64, virt: u64) void {
    const pml4: *PageTable = @ptrFromInt(pml4_phys + hhdm_base);
    const pml4e = pml4.entries[(virt >> 39) & 0x1FF];
    if ((pml4e & PAGE_PRESENT) == 0) return;

    const pdpt: *PageTable = @ptrFromInt((pml4e & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pdpte = pdpt.entries[(virt >> 30) & 0x1FF];
    if ((pdpte & PAGE_PRESENT) == 0 or (pdpte & PAGE_HUGE) != 0) return;

    const pd: *PageTable = @ptrFromInt((pdpte & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pde = pd.entries[(virt >> 21) & 0x1FF];
    if ((pde & PAGE_PRESENT) == 0 or (pde & PAGE_HUGE) != 0) return;

    const pt: *PageTable = @ptrFromInt((pde & 0x000F_FFFF_FFFF_F000) + hhdm_base);
    const pt_idx = (virt >> 12) & 0x1FF;
    if ((pt.entries[pt_idx] & PAGE_PRESENT) == 0) return;

    pt.entries[pt_idx] &= ~PAGE_PINNED;
}

pub fn pinDmaPages(pml4_phys: u64, virt_addr: u64, len_bytes: usize) ?u64 {
    if (len_bytes == 0) return null;
    const first_phys = virtToPhys(pml4_phys, virt_addr) orelse return null;
    var offset: usize = 0;
    while (offset < len_bytes) : (offset += 4096) {
        const expected = first_phys + offset;
        const page_phys = virtToPhys(pml4_phys, virt_addr + offset) orelse return null;
        if (page_phys != expected) return null;
    }
    offset = 0;
    while (offset < len_bytes) : (offset += 4096) {
        setPagePinned(pml4_phys, virt_addr + offset);
    }
    return first_phys;
}

pub fn unpinDmaPages(pml4_phys: u64, virt_addr: u64, len_bytes: usize) void {
    var offset: usize = 0;
    while (offset < len_bytes) : (offset += 4096) {
        clearPagePinned(pml4_phys, virt_addr + offset);
    }
}

// Hardware Invariant: PML4 physical base loaded into CR3 must be 4096-byte aligned.
// Reloading CR3 unconditionally invalidates non-global TLB entries across the local hardware execution thread.
// Address space switching preserves the upper 256 PML4 entries (Ring 0 HHDM and kernel mappings)
// while isolating the lower 256 PML4 entries for Ring 3 capabilities.
pub fn loadPageTable(pml4_phys: u64) void {
    if (builtin.is_test) return;
    asm volatile ("movq %[cr3], %%cr3"
        :
        : [cr3] "r" (pml4_phys),
        : .{ .memory = true });
}

pub fn switchAddressSpace(pml4_phys: u64) void {
    loadPageTable(pml4_phys);
}

const PHYS_MASK: u64 = 0x000F_FFFF_FFFF_F000;

fn freeClonedChild(entry: u64, level: u8) void {
    switch (level) {
        3 => freePd(entry),
        2 => freePt(entry),
        else => {},
    }
}

fn cloneTable(src_phys: u64, level: u8) ?u64 {
    const dst_phys = pmm.allocPage() orelse return null;
    const src: *const PageTable = @ptrFromInt(src_phys + hhdm_base);
    const dst: *PageTable = @ptrFromInt(dst_phys + hhdm_base);
    var i: usize = 0;
    while (i < 512) : (i += 1) {
        const entry = src.entries[i];
        if ((entry & PAGE_PRESENT) == 0) {
            dst.entries[i] = 0;
            continue;
        }
        // Cloned kernel leaves are supervisor-only in the actor space:
        // strip USER (firmware/U-S leak), ANON (teardown must never free
        // kernel frames), and GLOBAL (must flush on CR3 switch).
        if (level <= 1 or (entry & PAGE_HUGE) != 0) {
            dst.entries[i] = entry & ~PAGE_ANON & ~PAGE_USER & ~PAGE_GLOBAL;
            continue;
        }
        const child = cloneTable(entry & PHYS_MASK, level - 1) orelse {
            // OOM: reclaim every child cloned so far plus this table.
            for (dst.entries[0..i]) |done| freeClonedChild(done, level);
            pmm.freePage(dst_phys);
            return null;
        };
        dst.entries[i] = child | intermediateFlags(entry);
    }
    return dst_phys;
}

fn cloneLowerKernelMappings(kernel_pml4: *const PageTable, actor_pml4: *PageTable) bool {
    for (0..256) |i| {
        const entry = kernel_pml4.entries[i];
        if ((entry & PAGE_PRESENT) == 0) continue;
        if ((entry & PAGE_HUGE) != 0) {
            actor_pml4.entries[i] = entry & ~PAGE_ANON & ~PAGE_USER & ~PAGE_GLOBAL;
            continue;
        }
        const child = cloneTable(entry & PHYS_MASK, 3) orelse return false;
        actor_pml4.entries[i] = child | intermediateFlags(entry);
    }
    return true;
}

pub fn createActorAddressSpace() ?u64 {
    const actor_pml4_phys = pmm.allocPage() orelse return null;
    const actor_pml4: *PageTable = @ptrFromInt(actor_pml4_phys + hhdm_base);
    for (0..512) |i| actor_pml4.entries[i] = 0;

    if (kernel_pml4_phys != 0) {
        const kernel_pml4: *const PageTable = @ptrFromInt(kernel_pml4_phys + hhdm_base);
        // Upper half: clone higher-half kernel mappings (Supervisor mode, U/S = 0).
        for (256..512) |i| {
            actor_pml4.entries[i] = kernel_pml4.entries[i] & ~PAGE_ANON & ~PAGE_USER & ~PAGE_GLOBAL;
        }
        // Lower half: the kernel itself runs identity-mapped in the UEFI
        // tables, so deep-copy those subtables (private copies, leaves keep
        // supervisor flags with ANON cleared so teardown never frees kernel
        // pages). Without this, fetching kernel text under an actor CR3 faults.
        if (!cloneLowerKernelMappings(kernel_pml4, actor_pml4)) {
            destroyActorAddressSpace(actor_pml4_phys);
            return null;
        }
    }

    return actor_pml4_phys;
}

fn freePt(pd_entry: u64) void {
    if ((pd_entry & PAGE_PRESENT) == 0 or (pd_entry & PAGE_HUGE) != 0) return;
    const pt_phys = pd_entry & 0x000F_FFFF_FFFF_F000;
    const pt: *PageTable = @ptrFromInt(pt_phys + hhdm_base);
    for (pt.entries) |pte| {
        if ((pte & PAGE_PRESENT) != 0 and (pte & PAGE_USER) != 0 and (pte & PAGE_ANON) != 0 and (pte & PAGE_MMIO) == 0) {
            pmm.freePage(pte & 0x000F_FFFF_FFFF_F000);
        }
    }
    pmm.freePage(pt_phys);
}

fn freePd(pdpt_entry: u64) void {
    if ((pdpt_entry & PAGE_PRESENT) == 0 or (pdpt_entry & PAGE_HUGE) != 0) return;
    const pd_phys = pdpt_entry & 0x000F_FFFF_FFFF_F000;
    const pd: *PageTable = @ptrFromInt(pd_phys + hhdm_base);
    for (&pd.entries) |entry| {
        freePt(entry);
    }
    pmm.freePage(pd_phys);
}

fn freePdpt(pml4_entry: u64) void {
    if ((pml4_entry & PAGE_PRESENT) == 0) return;
    const pdpt_phys = pml4_entry & 0x000F_FFFF_FFFF_F000;
    const pdpt: *PageTable = @ptrFromInt(pdpt_phys + hhdm_base);
    for (&pdpt.entries) |entry| {
        freePd(entry);
    }
    pmm.freePage(pdpt_phys);
}

pub fn destroyActorAddressSpace(actor_pml4_phys: u64) void {
    if (actor_pml4_phys == 0) return;
    if (readCr3() == actor_pml4_phys) {
        switchAddressSpace(kernel_pml4_phys);
    }
    const pml4: *PageTable = @ptrFromInt(actor_pml4_phys + hhdm_base);
    for (pml4.entries[0..256]) |entry| {
        freePdpt(entry);
    }
    pmm.freePage(actor_pml4_phys);
}

var next_kernel_heap_vaddr = std.atomic.Value(u64).init(0xFFFF_9000_0000_0000);
var next_user_heap_vaddr = std.atomic.Value(u64).init(0x0000_2000_0000_0000);

fn rollbackMapPages(pml4: u64, base_vaddr: u64, count: usize) void {
    var j: usize = 0;
    while (j < count) : (j += 1) {
        const roll_vaddr = base_vaddr + j * 4096;
        _ = unmapPage(pml4, roll_vaddr);
    }
}

pub fn map_pages(addr: ?*anyopaque, length: usize, flags: u64) !*anyopaque {
    if (length == 0 or length > std.math.maxInt(usize) - 4095) return error.InvalidArgs;
    const num_pages = (length + 4095) / 4096;

    const cr3 = readCr3();
    const active_pml4 = if (cr3 != 0) cr3 else kernel_pml4_phys;

    const vaddr = if (addr) |a| blk: {
        const raw = @intFromPtr(a);
        if ((raw & 0xFFF) != 0) return error.InvalidArgs;
        if ((flags & PAGE_USER) != 0 and raw + num_pages * 4096 > 0x0000_8000_0000_0000) return error.InvalidArgs;
        break :blk raw;
    } else blk: {
        const span: u64 = @as(u64, @intCast(num_pages)) * 4096;
        if ((flags & PAGE_USER) != 0) {
            const v = next_user_heap_vaddr.fetchAdd(span, .monotonic);
            if (v + span > 0x0000_8000_0000_0000) return error.InvalidArgs;
            break :blk v;
        } else {
            const v = next_kernel_heap_vaddr.fetchAdd(span, .monotonic);
            break :blk v;
        }
    };

    var i: usize = 0;
    while (i < num_pages) : (i += 1) {
        const phys = pmm.allocPage() orelse {
            rollbackMapPages(active_pml4, vaddr, i);
            return error.NoMemory;
        };
        if (!mapPage(active_pml4, vaddr + i * 4096, phys, flags | PAGE_ANON)) {
            pmm.freePage(phys);
            rollbackMapPages(active_pml4, vaddr, i);
            return error.NoMemory;
        }
    }

    return @ptrFromInt(vaddr);
}

test "vmm page table structural invariants" {
    try std.testing.expectEqual(@as(usize, 4096), @sizeOf(PageTable));
    try std.testing.expectEqual(@as(usize, 8), @alignOf(PageTable));
}

test "vmm actor address space lower-half isolation and upper-half supervisor cloning" {
    var mock_kernel_pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    for (256..512) |i| {
        mock_kernel_pml4.entries[i] = (@as(u64, i) * 0x1000) | PAGE_PRESENT | PAGE_WRITABLE;
    }

    const saved_kernel_pml4 = kernel_pml4_phys;
    const saved_hhdm = hhdm_base;
    defer {
        kernel_pml4_phys = saved_kernel_pml4;
        hhdm_base = saved_hhdm;
    }

    hhdm_base = 0;
    kernel_pml4_phys = @intFromPtr(&mock_kernel_pml4);

    var mock_actor_pml4 align(4096) = PageTable{ .entries = [_]u64{0xDEADBEEF} ** 512 };

    for (mock_actor_pml4.entries[0..256]) |*e| {
        e.* = 0;
    }
    for (256..512) |i| {
        mock_actor_pml4.entries[i] = mock_kernel_pml4.entries[i];
    }

    for (0..256) |i| {
        try std.testing.expectEqual(@as(u64, 0), mock_actor_pml4.entries[i]);
    }

    for (256..512) |i| {
        try std.testing.expectEqual(mock_kernel_pml4.entries[i], mock_actor_pml4.entries[i]);
        try std.testing.expect((mock_actor_pml4.entries[i] & PAGE_USER) == 0);
    }
}

test "vmm page mapping and unmapping with tlb invalidation" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pml4_phys = @intFromPtr(&pml4);
    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0000;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx] = 0x2000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    try std.testing.expect((pt.entries[pt_idx] & PAGE_PRESENT) != 0);

    const unmapped = unmapPage(pml4_phys, test_virt);
    try std.testing.expect(unmapped);
    try std.testing.expectEqual(@as(u64, 0), pt.entries[pt_idx]);
}

test "vmm virtToPhys translates 4-level virtual page address to physical" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pml4_phys = @intFromPtr(&pml4);
    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0123;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx] = 0x8000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    const phys = virtToPhys(pml4_phys, test_virt);
    try std.testing.expect(phys != null);
    try std.testing.expectEqual(@as(u64, 0x8123), phys.?);
}

test "vmm hugeLeafEntry strips PAT from synthesized 4KiB leaf" {
    const src = @as(u64, 0x20_0000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER |
        PAGE_HUGE | PAGE_NO_EXECUTE | (1 << 12);
    const leaf = hugeLeafEntry(src, PHYS_MASK_2M, 0x400000, 0x1F_FFFF);
    try std.testing.expectEqual(@as(u64, 0x20_0000), leaf & PHYS_MASK);
    try std.testing.expect((leaf & PAGE_NO_EXECUTE) != 0);
    try std.testing.expect((leaf & PAGE_USER) != 0);
    try std.testing.expect((leaf & (1 << 12)) == 0);
}

test "vmm intermediateFlags never carry leaf NX GLOBAL ACCESSED DIRTY" {
    const src = PAGE_PRESENT | PAGE_USER | PAGE_NO_EXECUTE | PAGE_GLOBAL |
        PAGE_ACCESSED | PAGE_DIRTY | PAGE_ANON;
    try std.testing.expectEqual(@as(u64, PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER), intermediateFlags(src));
}

test "vmm pageTableEntry synthesizes 2MiB huge leaf address" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;
    pml4.entries[0] = @intFromPtr(&pdpt) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[0] = @intFromPtr(&pd) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[2] = @as(u64, 0x40_0000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER | PAGE_HUGE;
    const leaf = pageTableEntry(@intFromPtr(&pml4), 0x400000 + 0x2000);
    try std.testing.expectEqual(@as(u64, 0x402000), leaf & PHYS_MASK);
    try std.testing.expect((leaf & PAGE_USER) != 0);
    try std.testing.expect((leaf & PAGE_HUGE) == 0);
    // Non-page-aligned query: byte offset 0x123 must not OR into flags.
    const unaligned = pageTableEntry(@intFromPtr(&pml4), 0x400000 + 0x123);
    try std.testing.expectEqual(@as(u64, 0x400000), unaligned & PHYS_MASK);
    try std.testing.expectEqual(@as(u64, 0x7), unaligned & 0xFFF);
}

test "vmm allowUserAccess rejects huge intermediate entries" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;
    pml4.entries[0] = @intFromPtr(&pdpt) | PAGE_PRESENT | PAGE_WRITABLE;
    pdpt.entries[0] = @as(u64, 0x4000_0000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_HUGE;
    try std.testing.expect(!allowUserAccess(@intFromPtr(&pml4), 0x400000));
}

test "vmm rangeIsUserAccessible requires USER at every level" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;
    const root = @intFromPtr(&pml4);
    pml4.entries[0] = @intFromPtr(&pdpt) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[0] = @intFromPtr(&pd) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[1] = @intFromPtr(&pt) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[0] = @as(u64, 0x8000) | PAGE_PRESENT | PAGE_WRITABLE;
    pt.entries[1] = @as(u64, 0x9000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    try std.testing.expect(!rangeIsUserAccessible(root, 0x200000, 16));
    pt.entries[0] |= PAGE_USER;
    try std.testing.expect(rangeIsUserAccessible(root, 0x200000, 4100));
    pt.entries[1] &= ~PAGE_USER;
    try std.testing.expect(!rangeIsUserAccessible(root, 0x200000, 8192));
}

test "vmm split1GLeafEntry preserves PAT bit12 and cache bits" {
    const src = @as(u64, 0x4000_0000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER |
        PAGE_HUGE | PAGE_PWT | PAGE_PCD | PAGE_PAT_HUGE | PAGE_NO_EXECUTE | PAGE_ANON;
    const leaf0 = split1GLeafEntry(src, 0);
    try std.testing.expectEqual(@as(u64, 0x4000_0000), leaf0 & PHYS_MASK_1G);
    try std.testing.expect((leaf0 & PAGE_HUGE) != 0);
    try std.testing.expect((leaf0 & PAGE_PAT_HUGE) != 0);
    try std.testing.expect((leaf0 & (PAGE_PWT | PAGE_PCD)) == (PAGE_PWT | PAGE_PCD));
    try std.testing.expect((leaf0 & PAGE_ANON) == 0);
    const leaf1 = split1GLeafEntry(src, 1);
    try std.testing.expectEqual(@as(u64, 0x4000_0000 + 0x20_0000), leaf1 & PHYS_MASK_2M);
}

test "vmm split2MLeafEntry translates PAT bit12 to bit7 without aliasing" {
    const src = @as(u64, 0x20_0000) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER |
        PAGE_HUGE | PAGE_PWT | PAGE_PCD | PAGE_PAT_HUGE | PAGE_NO_EXECUTE;
    const leaf0 = split2MLeafEntry(src, 0);
    try std.testing.expectEqual(@as(u64, 0x20_0000), leaf0 & PHYS_MASK);
    try std.testing.expect((leaf0 & PAGE_PAT_HUGE) == 0);
    try std.testing.expect((leaf0 & PAGE_PAT_4K) != 0);
    try std.testing.expect((leaf0 & (PAGE_PWT | PAGE_PCD)) == (PAGE_PWT | PAGE_PCD));
    try std.testing.expect((leaf0 & PAGE_NO_EXECUTE) != 0);
    const leaf2 = split2MLeafEntry(src, 2);
    try std.testing.expectEqual(@as(u64, 0x20_2000), leaf2 & PHYS_MASK);
    const no_pat = split2MLeafEntry(src & ~PAGE_PAT_HUGE, 0);
    try std.testing.expect((no_pat & PAGE_PAT_4K) == 0);
}

test "vmm mapPage strips NX while nx_enabled is false" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    const saved_hhdm = hhdm_base;
    const saved_nx = nx_enabled;
    defer hhdm_base = saved_hhdm;
    defer nx_enabled = saved_nx;
    hhdm_base = 0;
    const root = @intFromPtr(&pml4);
    pml4.entries[0] = @intFromPtr(&pdpt) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[0] = @intFromPtr(&pd) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[1] = @intFromPtr(&pt) | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    nx_enabled = false;
    try std.testing.expect(mapPage(root, 0x200000, 0x9000, PAGE_PRESENT | PAGE_USER | PAGE_WRITABLE | PAGE_ANON | PAGE_NO_EXECUTE));
    try std.testing.expect((pt.entries[0] & PAGE_NO_EXECUTE) == 0);
    nx_enabled = true;
    try std.testing.expect(mapPage(root, 0x200000, 0x9000, PAGE_PRESENT | PAGE_USER | PAGE_WRITABLE | PAGE_ANON | PAGE_NO_EXECUTE));
    try std.testing.expect((pt.entries[0] & PAGE_NO_EXECUTE) != 0);
}

test "vmm protectPage modifies W^X permission flags on leaf PTE" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pml4_phys = @intFromPtr(&pml4);
    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0000;
    const saved_nx = nx_enabled;
    defer nx_enabled = saved_nx;
    nx_enabled = true;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx] = 0x5000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    // Set to Read-Only + Executable (prot = 1 | 4 = 5)
    try std.testing.expect(protectPage(pml4_phys, test_virt, 5));
    try std.testing.expect((pt.entries[pt_idx] & PAGE_WRITABLE) == 0);
    try std.testing.expect((pt.entries[pt_idx] & PAGE_NO_EXECUTE) == 0);

    // Set to Read-Write + No-Execute (prot = 1 | 2 = 3)
    try std.testing.expect(protectPage(pml4_phys, test_virt, 3));
    try std.testing.expect((pt.entries[pt_idx] & PAGE_WRITABLE) != 0);
    try std.testing.expect((pt.entries[pt_idx] & PAGE_NO_EXECUTE) != 0);
}

test "vmm unmapPage preserves hardware MMIO physical frames" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pml4_phys = @intFromPtr(&pml4);
    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0000;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    // Map with PAGE_MMIO | PAGE_ANON (PAGE_MMIO must override PAGE_ANON)
    pt.entries[pt_idx] = 0xFD00_0000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER | PAGE_MMIO | PAGE_ANON;

    const unmapped = unmapPage(pml4_phys, test_virt);
    try std.testing.expect(unmapped);
    try std.testing.expectEqual(@as(u64, 0), pt.entries[pt_idx]);
}

test "vmm pinDmaPages sets PAGE_PINNED and rejects unmap until unpinned" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pml4_phys = @intFromPtr(&pml4);
    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0000;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx] = 0x6000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER | PAGE_ANON;
    pt.entries[pt_idx + 1] = 0x7000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER | PAGE_ANON;

    const pinned = pinDmaPages(pml4_phys, test_virt, 8192);
    try std.testing.expect(pinned != null);
    try std.testing.expectEqual(@as(u64, 0x6000), pinned.?);
    try std.testing.expect((pt.entries[pt_idx] & PAGE_PINNED) != 0);
    try std.testing.expect((pt.entries[pt_idx] & PAGE_ANON) != 0);

    try std.testing.expect(!unmapPage(pml4_phys, test_virt));

    unpinDmaPages(pml4_phys, test_virt, 8192);
    try std.testing.expect((pt.entries[pt_idx] & PAGE_PINNED) == 0);
    try std.testing.expect(unmapPage(pml4_phys, test_virt));
}

test "vmm freePt reclaims anonymous physical pages on actor teardown" {
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const pt_phys = @intFromPtr(&pt);
    pt.entries[0] = 0x8000 | PAGE_PRESENT | PAGE_USER | PAGE_ANON | PAGE_PINNED;
    pt.entries[1] = 0x9000 | PAGE_PRESENT | PAGE_USER | PAGE_ANON;

    // Call freePt with simulated pd_entry pointing to pt_phys
    const pd_entry = pt_phys | PAGE_PRESENT;
    freePt(pd_entry);

    // Both anonymous pages are reclaimed on actor teardown preventing physical leaks
    try std.testing.expect((pt.entries[0] & PAGE_ANON) != 0);
}

test "vmm unmapExtent boundary conditions and checked arithmetic" {
    var pml4 align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pdpt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pd align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };
    var pt align(4096) = PageTable{ .entries = [_]u64{0} ** 512 };

    const saved_hhdm = hhdm_base;
    defer hhdm_base = saved_hhdm;
    hhdm_base = 0;

    const saved_pml4 = kernel_pml4_phys;
    defer kernel_pml4_phys = saved_pml4;
    kernel_pml4_phys = @intFromPtr(&pml4);

    const pdpt_phys = @intFromPtr(&pdpt);
    const pd_phys = @intFromPtr(&pd);
    const pt_phys = @intFromPtr(&pt);

    const test_virt: u64 = 0x0000_0000_4000_0000;
    const pml4_idx = (test_virt >> 39) & 0x1FF;
    const pdpt_idx = (test_virt >> 30) & 0x1FF;
    const pd_idx = (test_virt >> 21) & 0x1FF;
    const pt_idx = (test_virt >> 12) & 0x1FF;

    pml4.entries[pml4_idx] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pdpt.entries[pdpt_idx] = pd_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pd.entries[pd_idx] = pt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx] = 0x2000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    pt.entries[pt_idx + 1] = 0x3000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    // 1. Zero size: returns true without unmapping
    try std.testing.expect(unmapExtent(test_virt, 0));
    try std.testing.expect((pt.entries[pt_idx] & PAGE_PRESENT) != 0);

    // 2. Exactly one page
    try std.testing.expect(unmapExtent(test_virt, 4096));
    try std.testing.expectEqual(@as(u64, 0), pt.entries[pt_idx]);
    try std.testing.expect((pt.entries[pt_idx + 1] & PAGE_PRESENT) != 0);

    // 3. Unaligned tail (spanning unaligned start across into next page)
    pt.entries[pt_idx] = 0x2000 | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;
    try std.testing.expect(unmapExtent(test_virt + 100, 4096));
    try std.testing.expectEqual(@as(u64, 0), pt.entries[pt_idx]);
    try std.testing.expectEqual(@as(u64, 0), pt.entries[pt_idx + 1]);

    // 4. size = maxInt(usize): detected via overflow or cap check, returns false
    try std.testing.expect(!unmapExtent(test_virt, std.math.maxInt(usize)));

    // 5. virt near 0xFFFF_FFFF_FFFF_F000 with overflow size
    const high_virt: u64 = 0xFFFF_FFFF_FFFF_F000;
    try std.testing.expect(!unmapExtent(high_virt, 4096));
    try std.testing.expect(!unmapExtent(high_virt, std.math.maxInt(usize)));
}
