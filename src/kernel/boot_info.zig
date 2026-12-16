// MicrOS Boot Information Structure
// ABI contract between UEFI Bootloader (boot.efi) and Microkernel (kernel.elf)

pub const BOOT_INFO_MAGIC: u64 = 0x4D494352_4F534B45; // "MICROSKE"

/// Fixed user VA where the GOP scanout is mapped into the Ring-3
/// gopd daemon at spawn (framebuffer token mapping). Below the ELF
/// load base (0x6000_0000_0000) and the Ring-3 stack region.
pub const GOP_USER_VA: u64 = 0x5000_0000_0000;

pub const PixelFormat = enum(u32) {
    rgb_888 = 1,
    bgr_888 = 2,
    bitmask = 3,
    unknown = 4,
};

pub const FramebufferInfo = extern struct {
    base_addr: u64,
    size_bytes: usize,
    width: u32,
    height: u32,
    stride: u32,
    format: PixelFormat,
};

pub const MemoryDescriptorType = enum(u32) {
    reserved = 0,
    usable = 1,
    acpi_reclaimable = 2,
    acpi_nvs = 3,
    bad_memory = 4,
    bootloader_code = 5,
    bootloader_data = 6,
    kernel_code = 7,
    kernel_data = 8,
    framebuffer = 9,
};

pub const MemoryDescriptor = extern struct {
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    type: MemoryDescriptorType,
};

pub const BootInfo = extern struct {
    magic: u64,
    hhdm_offset: u64,
    framebuffer: FramebufferInfo,
    bundle_base: u64,
    bundle_size: usize,
    memory_map_entries: usize,
    memory_map_ptr: [*]const MemoryDescriptor,
    kernel_physical_base: u64,
    kernel_virtual_base: u64,
    kernel_size_bytes: usize,
};

/// Network device seam shared by the Ring-0 virtio-net driver
/// mechanism and the Ring-3 netd daemon policy stack. Part of the
/// public capability ABI surface (like this module's boot structs):
/// kernel and userland both import it without crossing the
/// architectural boundary rules.
pub const NetDevice = struct {
    ptr: *anyopaque,
    vtable: *const VTable,
    mac: [6]u8 = [_]u8{0} ** 6,

    pub const VTable = struct {
        sendPacket: *const fn (ctx: *anyopaque, frame: []const u8) anyerror!void,
        pollReceive: *const fn (ctx: *anyopaque, buf: []u8) ?usize,
    };

    pub fn sendPacket(self: *NetDevice, frame: []const u8) !void {
        return self.vtable.sendPacket(self.ptr, frame);
    }

    pub fn pollReceive(self: *NetDevice, buf: []u8) ?usize {
        return self.vtable.pollReceive(self.ptr, buf);
    }
};
