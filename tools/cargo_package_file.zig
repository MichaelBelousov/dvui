//! Copies a file out of the source of a package that a cargo manifest
//! depends on.
//!
//! cargo_package_file <output of cargo metadata> <package> <path in the package> <output>

const std = @import("std");

const Metadata = struct {
    packages: []const struct {
        name: []const u8,
        manifest_path: []const u8,
    },
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5) return error.BadArguments;
    const package_name = args[2];

    const cwd: std.Io.Dir = .cwd();
    const json = try cwd.readFileAlloc(io, args[1], arena, .unlimited);
    const metadata = try std.json.parseFromSliceLeaky(Metadata, arena, json, .{ .ignore_unknown_fields = true });

    for (metadata.packages) |package| {
        if (!std.mem.eql(u8, package.name, package_name)) continue;
        const dir = std.fs.path.dirname(package.manifest_path) orelse return error.BadManifestPath;
        const source = try std.fs.path.join(arena, &.{ dir, args[3] });
        try cwd.copyFile(source, cwd, args[4], io, .{});
        return;
    }

    std.log.err("the cargo metadata has no package {s}", .{package_name});
    return error.PackageNotFound;
}
