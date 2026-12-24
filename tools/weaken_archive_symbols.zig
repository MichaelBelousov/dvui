//! Copies an archive of object files. In the copy, an object that defines
//! symbols of a library's API has everything else it defines made weak.
//!
//! A static library made by rust keeps a few of rust's own symbols global,
//! like rust_eh_personality. They are the same in every such library, so two
//! of them only link into one executable if one's copies give way.
//!
//! weaken_archive_symbols <archive> <api prefix> <output>

const std = @import("std");
const elf = std.elf;
const macho = std.macho;

comptime {
    // objects are read as they are
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return error.BadArguments;

    const cwd: std.Io.Dir = .cwd();
    const archive = try cwd.readFileAlloc(io, args[1], arena, .unlimited);
    try weakenArchive(archive, args[2]);
    try cwd.writeFile(io, .{ .sub_path = args[3], .data = archive });
}

fn weakenArchive(archive: []u8, api_prefix: []const u8) !void {
    const magic = "!<arch>\n";
    if (!std.mem.startsWith(u8, archive, magic)) return error.NotAnArchive;

    const header_len = 60;
    var pos: usize = magic.len;
    while (pos + header_len <= archive.len) {
        const header = archive[pos..][0..header_len];
        const size = try std.fmt.parseInt(usize, std.mem.trimEnd(u8, header[48..58], " "), 10);
        var member = archive[pos + header_len ..][0..size];
        // BSD archives have a long name in front of the member
        if (std.mem.startsWith(u8, header, "#1/")) {
            member = member[try std.fmt.parseInt(usize, std.mem.trimEnd(u8, header[3..16], " "), 10)..];
        }

        if (std.mem.startsWith(u8, member, elf.MAGIC)) {
            const ident: *align(1) const elf.Ident = @ptrCast(member[0..@sizeOf(elf.Ident)]);
            if (ident.data != .@"2LSB") return error.UnsupportedObject;
            switch (ident.class) {
                .@"32" => weakenElf(elf.Elf32, member, api_prefix),
                .@"64" => weakenElf(elf.Elf64, member, api_prefix),
                else => return error.UnsupportedObject,
            }
        } else if (member.len >= 4 and std.mem.readInt(u32, member[0..4], .little) == macho.MH_MAGIC_64) {
            weakenMachO(member, api_prefix);
        }

        pos += header_len + size + (size & 1);
    }
}

fn isApi(name: []const u8, api_prefix: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(name, api_prefix);
}

fn weakenElf(comptime Elf: type, object: []u8, api_prefix: []const u8) void {
    const ehdr: *align(1) const Elf.Ehdr = @ptrCast(object[0..@sizeOf(Elf.Ehdr)]);
    const shdrs_bytes = object[@intCast(ehdr.shoff)..];
    const first: *align(1) const Elf.Shdr = @ptrCast(shdrs_bytes[0..@sizeOf(Elf.Shdr)]);
    // a count too large for the header is in the first section
    const shnum: usize = if (ehdr.shnum != 0) ehdr.shnum else @intCast(first.size);
    const shdrs = std.mem.bytesAsSlice(Elf.Shdr, shdrs_bytes[0 .. shnum * @sizeOf(Elf.Shdr)]);

    for (shdrs) |shdr| {
        if (shdr.type != .SYMTAB) continue;
        const strings_shdr = shdrs[shdr.link];
        const strings = object[@intCast(strings_shdr.offset)..][0..@intCast(strings_shdr.size)];
        const symbols = std.mem.bytesAsSlice(Elf.Sym, object[@intCast(shdr.offset)..][0..@intCast(shdr.size)]);

        var has_api = false;
        for (symbols) |symbol| {
            if (symbol.info.bind != .GLOBAL or symbol.shndx == elf.SHN_UNDEF) continue;
            if (isApi(std.mem.sliceTo(strings[symbol.name..], 0), api_prefix)) has_api = true;
        }
        if (!has_api) continue;

        for (symbols) |*symbol| {
            if (symbol.info.bind != .GLOBAL or symbol.shndx == elf.SHN_UNDEF) continue;
            if (!isApi(std.mem.sliceTo(strings[symbol.name..], 0), api_prefix)) symbol.info.bind = .WEAK;
        }
    }
}

fn weakenMachO(object: []u8, api_prefix: []const u8) void {
    const header: *align(1) const macho.mach_header_64 = @ptrCast(object[0..@sizeOf(macho.mach_header_64)]);

    var pos: usize = @sizeOf(macho.mach_header_64);
    for (0..header.ncmds) |_| {
        const command: *align(1) const macho.load_command = @ptrCast(object[pos..][0..@sizeOf(macho.load_command)]);
        defer pos += command.cmdsize;
        if (command.cmd != .SYMTAB) continue;

        const symtab: *align(1) const macho.symtab_command = @ptrCast(object[pos..][0..@sizeOf(macho.symtab_command)]);
        const strings = object[symtab.stroff..][0..symtab.strsize];
        const symbols = std.mem.bytesAsSlice(macho.nlist_64, object[symtab.symoff..][0 .. symtab.nsyms * @sizeOf(macho.nlist_64)]);

        var has_api = false;
        for (symbols) |symbol| {
            if (!machODefinesGlobal(symbol)) continue;
            if (isApi(machOName(strings, symbol), api_prefix)) has_api = true;
        }
        if (!has_api) continue;

        for (symbols) |*symbol| {
            if (!machODefinesGlobal(symbol.*)) continue;
            if (!isApi(machOName(strings, symbol.*), api_prefix)) symbol.n_desc.weak_def_or_ref_to_weak = true;
        }
    }
}

fn machODefinesGlobal(symbol: macho.nlist_64) bool {
    const bits = symbol.n_type.bits;
    return bits.is_stab == 0 and bits.ext and bits.type == .sect;
}

/// Without the underscore that Mach-O puts in front of a C name
fn machOName(strings: []const u8, symbol: macho.nlist_64) []const u8 {
    const name = std.mem.sliceTo(strings[symbol.n_strx..], 0);
    return name[@intFromBool(std.mem.startsWith(u8, name, "_"))..];
}
