const std = @import("std");
const perf_map = @import("perf_map.zig");

const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("fcntl.h");
    @cInclude("limits.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("sys/mman.h");
    @cInclude("sys/stat.h");
    @cInclude("unistd.h");
});

const Elf64_Ehdr = extern struct {
    e_ident: [16]u8,
    e_type: u16,
    e_machine: u16,
    e_version: u32,
    e_entry: u64,
    e_phoff: u64,
    e_shoff: u64,
    e_flags: u32,
    e_ehsize: u16,
    e_phentsize: u16,
    e_phnum: u16,
    e_shentsize: u16,
    e_shnum: u16,
    e_shstrndx: u16,
};

const Elf64_Shdr = extern struct {
    sh_name: u32,
    sh_type: u32,
    sh_flags: u64,
    sh_addr: u64,
    sh_offset: u64,
    sh_size: u64,
    sh_link: u32,
    sh_info: u32,
    sh_addralign: u64,
    sh_entsize: u64,
};

const Elf64_Sym = extern struct {
    st_name: u32,
    st_info: u8,
    st_other: u8,
    st_shndx: u16,
    st_value: u64,
    st_size: u64,
};

extern fn __cxa_demangle(
    mangled_name: [*:0]const u8,
    output_buffer: ?[*]u8,
    length: ?*usize,
    status: *c_int,
) ?[*:0]u8;

const MapEntry = struct {
    start: u64,
    end: u64,
    file_offset: u64,
    inode: u64,
    path: []u8,
};

const Symbol = struct {
    addr: u64,
    size: u64,
    name: []u8,
};

pub fn parseNativeLibraries(map_file: ?*perf_map.File) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var entries: std.ArrayList(MapEntry) = .empty;
    parseProcMaps(allocator, &entries) catch {
        std.debug.print("Failed to parse /proc/self/maps\n", .{});
        return;
    };

    var symbols: std.ArrayList(Symbol) = .empty;
    for (entries.items, 0..) |entry, i| {
        if (entry.path.len == 0 or entry.path[0] != '/') continue;

        var is_dup = false;
        for (entries.items[0..i]) |prev| {
            if (prev.inode == entry.inode and std.mem.eql(u8, prev.path, entry.path)) {
                is_dup = true;
                break;
            }
        }
        if (is_dup) continue;

        parseElfSymbols(allocator, entry.path, entry.start, &symbols) catch {};
    }

    std.mem.sort(Symbol, symbols.items, {}, symbolLessThan);
    for (symbols.items) |sym| {
        perf_map.write(map_file, sym.addr, sym.size, sym.name);
    }
}

fn parseProcMaps(allocator: std.mem.Allocator, entries: *std.ArrayList(MapEntry)) !void {
    const f = c.fopen("/proc/self/maps", "r") orelse return error.OpenFailed;
    defer _ = c.fclose(f);

    var line_buf: [4096]u8 = undefined;
    while (c.fgets(line_buf[0..].ptr, @as(c_int, @intCast(line_buf.len)), f) != null) {
        const line = std.mem.sliceTo(&line_buf, 0);
        if (try parseMapLine(allocator, line)) |entry| {
            try entries.append(allocator, entry);
        }
    }
}

fn parseMapLine(allocator: std.mem.Allocator, line: []const u8) !?MapEntry {
    var fields = std.mem.tokenizeScalar(u8, line, ' ');
    const range = fields.next() orelse return null;
    const perms = fields.next() orelse return null;
    const offset_s = fields.next() orelse return null;
    _ = fields.next() orelse return null;
    const inode_s = fields.next() orelse return null;
    const path_s = fields.rest();

    if (perms.len < 3 or perms[2] != 'x') return null;
    if (path_s.len == 0) return null;

    const dash = std.mem.indexOfScalar(u8, range, '-') orelse return null;
    const start = std.fmt.parseInt(u64, range[0..dash], 16) catch return null;
    const end = std.fmt.parseInt(u64, range[dash + 1 ..], 16) catch return null;
    const file_offset = std.fmt.parseInt(u64, offset_s, 16) catch return null;
    const inode = std.fmt.parseInt(u64, inode_s, 10) catch return null;

    const trimmed_path = std.mem.trim(u8, path_s, " \t\r\n");
    if (trimmed_path.len == 0) return null;

    return MapEntry{
        .start = start,
        .end = end,
        .file_offset = file_offset,
        .inode = inode,
        .path = try allocator.dupe(u8, trimmed_path),
    };
}

fn parseElfSymbols(
    allocator: std.mem.Allocator,
    lib_path: []const u8,
    base_addr: u64,
    symbols: *std.ArrayList(Symbol),
) !void {
    const path_z = try allocator.dupeZ(u8, lib_path);
    const fd = c.open(path_z.ptr, c.O_RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);

    var st: c.struct_stat = undefined;
    if (c.fstat(fd, &st) < 0) return error.StatFailed;
    const file_size: usize = @intCast(st.st_size);
    if (file_size < @sizeOf(Elf64_Ehdr)) return;

    const mapped_opt = c.mmap(null, file_size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (mapped_opt == c.MAP_FAILED) return error.MmapFailed;
    const mapped = mapped_opt orelse return error.MmapFailed;
    defer _ = c.munmap(mapped, file_size);

    const bytes = @as([*]const u8, @ptrCast(mapped))[0..file_size];
    if (bytes[0] != 0x7f or
        bytes[1] != 'E' or
        bytes[2] != 'L' or
        bytes[3] != 'F')
    {
        return;
    }
    if (bytes[4] != 2) return;

    const ehdr: *const Elf64_Ehdr = @ptrCast(@alignCast(mapped));
    const shoff: usize = @intCast(ehdr.e_shoff);
    if (shoff == 0 or shoff >= file_size) return;

    var section_count: usize = @intCast(ehdr.e_shnum);
    var shstrndx: usize = @intCast(ehdr.e_shstrndx);
    if (shoff + section_count * @sizeOf(Elf64_Shdr) > file_size) return;

    const shdrs = @as([*]const Elf64_Shdr, @ptrCast(@alignCast(bytes.ptr + shoff)));
    if (section_count == 0 and shdrs[0].sh_size > 0) {
        section_count = @intCast(shdrs[0].sh_size);
        if (shoff + section_count * @sizeOf(Elf64_Shdr) > file_size) return;
    }
    if (shstrndx == 0xffff and section_count > 0) {
        shstrndx = @intCast(shdrs[0].sh_link);
    }
    if (shstrndx >= section_count) return;

    const shstr = shdrs[shstrndx];
    if (!inRange(file_size, @intCast(shstr.sh_offset), @intCast(shstr.sh_size))) return;

    var symtab_hdr: ?*const Elf64_Shdr = null;
    var strtab_hdr: ?*const Elf64_Shdr = null;
    var dynsym_hdr: ?*const Elf64_Shdr = null;
    var dynstr_hdr: ?*const Elf64_Shdr = null;

    for (0..section_count) |i| {
        const hdr = &shdrs[i];
        switch (hdr.sh_type) {
            2 => { // SHT_SYMTAB
                symtab_hdr = hdr;
                const linked = @as(usize, @intCast(hdr.sh_link));
                if (linked < section_count) strtab_hdr = &shdrs[linked];
            },
            11 => { // SHT_DYNSYM
                dynsym_hdr = hdr;
                const linked = @as(usize, @intCast(hdr.sh_link));
                if (linked < section_count) dynstr_hdr = &shdrs[linked];
            },
            else => {},
        }
    }

    var parsed_any = false;
    try parseSymbolTable(allocator, bytes, file_size, base_addr, symtab_hdr, strtab_hdr, symbols, &parsed_any);
    if (!parsed_any) {
        try parseSymbolTable(allocator, bytes, file_size, base_addr, dynsym_hdr, dynstr_hdr, symbols, &parsed_any);
    }
}

fn parseSymbolTable(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    file_size: usize,
    base_addr: u64,
    sym_hdr_opt: ?*const Elf64_Shdr,
    str_hdr_opt: ?*const Elf64_Shdr,
    symbols: *std.ArrayList(Symbol),
    parsed_any: *bool,
) !void {
    const sym_hdr = sym_hdr_opt orelse return;
    const str_hdr = str_hdr_opt orelse return;

    const sym_off: usize = @intCast(sym_hdr.sh_offset);
    const sym_size: usize = @intCast(sym_hdr.sh_size);
    const sym_entsize: usize = @intCast(sym_hdr.sh_entsize);
    const str_off: usize = @intCast(str_hdr.sh_offset);
    const str_size: usize = @intCast(str_hdr.sh_size);

    if (sym_entsize == 0) return;
    if (!inRange(file_size, sym_off, sym_size)) return;
    if (!inRange(file_size, str_off, str_size)) return;

    const num_syms = sym_size / sym_entsize;
    const strtab = bytes[str_off .. str_off + str_size];

    for (0..num_syms) |i| {
        const sym_pos = sym_off + i * sym_entsize;
        if (!inRange(file_size, sym_pos, @sizeOf(Elf64_Sym))) continue;
        const sym: *const Elf64_Sym = @ptrCast(@alignCast(bytes.ptr + sym_pos));

        const sym_type = sym.st_info & 0x0f;
        const sym_bind = sym.st_info >> 4;
        if (sym.st_value == 0 or sym.st_size == 0) continue;
        if (sym_type != 2 and sym_type != 10 and sym_type != 1) continue;
        if (sym_bind != 1 and sym_bind != 2 and sym_bind != 0) continue;
        const name_offset = @as(usize, @intCast(sym.st_name));
        if (name_offset >= str_size) continue;

        const raw_name = cStringSlice(strtab[name_offset..]);
        if (raw_name.len == 0) continue;

        const name = try demangleOrCopy(allocator, raw_name);
        try symbols.append(allocator, .{
            .addr = base_addr + sym.st_value,
            .size = sym.st_size,
            .name = name,
        });
        parsed_any.* = true;
    }
}

fn demangleOrCopy(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const name_z = try allocator.dupeZ(u8, name);
    var status: c_int = -1;
    const demangled = __cxa_demangle(name_z.ptr, null, null, &status);
    if (status == 0 and demangled != null) {
        defer c.free(@ptrCast(demangled.?));
        return allocator.dupe(u8, std.mem.span(demangled.?));
    }
    return allocator.dupe(u8, name);
}

fn cStringSlice(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..end];
}

fn inRange(file_size: usize, off: usize, size: usize) bool {
    return off < file_size and size <= file_size - off;
}

fn symbolLessThan(_: void, a: Symbol, b: Symbol) bool {
    return a.addr < b.addr;
}
