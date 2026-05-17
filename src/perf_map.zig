const std = @import("std");
const builtin = @import("builtin");

const c = @cImport({
    @cInclude("stdio.h");
});

pub const File = c.FILE;

pub fn open(path: ?[*:0]const u8) ?*File {
    if (path) |p| {
        const f = c.fopen(p, "w");
        if (f == null) {
            std.debug.print("jallsyms agent: failed to open output: {s}\n", .{std.mem.span(p)});
        }
        return f;
    }
    return if (comptime builtin.target.os.tag == .macos) c.stdout() else c.stdout;
}

pub fn write(f: ?*File, addr: u64, size: u64, name: []const u8) void {
    if (f == null or name.len == 0) return;
    _ = c.fprintf(
        f.?,
        "%lx %lx %.*s\n",
        @as(c_ulong, @intCast(addr)),
        @as(c_ulong, @intCast(size)),
        @as(c_int, @intCast(name.len)),
        name.ptr,
    );
}

pub fn writeHeader(f: ?*File, pid: c_int, opts: []const u8) void {
    if (f == null) return;
    _ = c.fprintf(f.?, "# jallsyms agent pid=%d\n", pid);
    _ = c.fprintf(f.?, "# opts: %.*s\n", @as(c_int, @intCast(opts.len)), opts.ptr);
}

pub fn writeError(f: ?*File, msg: []const u8) void {
    if (f == null) return;
    _ = c.fprintf(f.?, "# ERROR: %.*s\n", @as(c_int, @intCast(msg.len)), msg.ptr);
}

pub fn close(f: ?*File) void {
    if (f == null) return;
    if (f.? == (if (comptime builtin.target.os.tag == .macos) c.stdout() else c.stdout)) {
        _ = c.fflush(f.?);
    } else {
        _ = c.fflush(f.?);
        _ = c.fclose(f.?);
    }
}
