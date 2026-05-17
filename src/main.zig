const std = @import("std");
const jattach = @import("jattach.zig");
const build_opts = @import("build_opts");
const agent_embed = if (build_opts.static_build) @import("agent_embed") else struct { pub const data: []const u8 = &.{}; };

const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("fcntl.h");
    @cInclude("limits.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("string.h");
    @cInclude("sys/stat.h");
    @cInclude("unistd.h");
});

const Options = struct {
    pid: i32 = -1,
    output_path: ?[]const u8 = null,
    enable_native: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const allocator = init.gpa;
    const args_z = init.minimal.args.vector;

    const args = try allocator.alloc([]const u8, args_z.len);
    defer allocator.free(args);
    for (args_z, args) |src, *dst| {
        dst.* = std.mem.span(src);
    }

    if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
        try printUsage(args[0]);
        return if (args.len < 2) 1 else 0;
    }

    const opts = parseArgs(args) catch |err| {
        switch (err) {
            error.MissingPidArgument => try stderrPrint("Error: -p requires a PID argument\n", .{}),
            error.MissingOutputArgument => try stderrPrint("Error: -o requires a path argument\n", .{}),
            error.InvalidPid => try stderrPrint("Error: Invalid PID\n", .{}),
            error.UnknownArgument => try stderrPrint("Error: Unknown argument\n", .{}),
        }
        try printUsage(args[0]);
        return 1;
    };

    if (opts.pid < 0) {
        try stderrPrint("Error: -p <pid> is required\n", .{});
        try printUsage(args[0]);
        return 1;
    }

    if (!try isJvmProcess(opts.pid)) {
        try stderrPrint("Error: PID {} does not appear to be a Java process\n", .{opts.pid});
        return 1;
    }

    const agent_path = findAgentLib(allocator) catch |err| {
        if (err == error.AgentNotFound) {
            try stderrPrint("Error: Could not find libjallsyms.so\n", .{});
            try stderrPrint("Ensure libjallsyms.so is in the same directory as the binary\n", .{});
            return 1;
        }
        return err;
    };
    defer allocator.free(agent_path);

    if (c.getenv("JVM_MAP_DUMP_VERBOSE") != null) {
        try stderrPrint("Agent library: {s}\n", .{agent_path});
        try stderrPrint("Target PID: {}\n", .{opts.pid});
    }

    var temp_output_path: ?[]u8 = null;
    defer if (temp_output_path) |p| allocator.free(p);

    const out_file = if (opts.output_path) |path|
        try absoluteOutputPath(allocator, path)
    else blk: {
        const path = try createTempOutput(allocator, opts.pid);
        temp_output_path = path;
        break :blk path;
    };
    defer if (opts.output_path != null) allocator.free(out_file);

    const agent_opts = if (opts.enable_native)
        try std.fmt.allocPrint(allocator, "enable-native-library,output={s}", .{out_file})
    else
        try std.fmt.allocPrint(allocator, "output={s}", .{out_file});
    defer allocator.free(agent_opts);

    try stderrPrint("Attaching to JVM process {}...\n", .{opts.pid});

    if (jattach.loadAgent(opts.pid, agent_path, agent_opts)) {
        if (opts.output_path == null) {
            try streamFileToStdout(out_file);
            deleteFile(out_file);
            try stderrPrint("Done\n", .{});
        } else {
            try stderrPrint("Symbol map written to {s}\n", .{out_file});
        }
        return 0;
    } else |_| {
        try stderrPrint("\nAgent error log from output file (check target JVM stderr for more):\n", .{});
        streamFileToStdout(out_file) catch {};
        if (opts.output_path == null) deleteFile(out_file);
        return 1;
    }
}

fn parseArgs(args: []const []const u8) !Options {
    var opts = Options{};
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--enable-native-library")) {
            opts.enable_native = true;
        } else if (std.mem.eql(u8, arg, "-p")) {
            i += 1;
            if (i >= args.len) return error.MissingPidArgument;
            const parsed = std.fmt.parseInt(i64, args[i], 10) catch return error.InvalidPid;
            if (parsed <= 0 or parsed > std.math.maxInt(i32)) return error.InvalidPid;
            opts.pid = @intCast(parsed);
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingOutputArgument;
            opts.output_path = args[i];
        } else {
            return error.UnknownArgument;
        }
    }
    return opts;
}

fn printUsage(prog: []const u8) !void {
    std.debug.print("Usage: {s} -p <pid> [-o <path>] [--enable-native-library]\n\n", .{prog});
    std.debug.print("Dump JVM address-to-symbol mapping for a running Java process.\n", .{});
    std.debug.print("If -o is not specified, output is written to stdout.\n\n", .{});
    std.debug.print("Options:\n", .{});
    std.debug.print("  -p <pid>                  PID of the target JVM process (required)\n", .{});
    std.debug.print("  -o <path>                 Output file path (default: stdout)\n", .{});
    std.debug.print("  --enable-native-library   Parse symbols from loaded .so files\n\n", .{});
    std.debug.print("Example:\n", .{});
    std.debug.print("  {s} -p 12345\n", .{prog});
    std.debug.print("  {s} -p 12345 -o /tmp/perf.map\n", .{prog});
    std.debug.print("  {s} -p 12345 --enable-native-library -o /tmp/perf.map\n", .{prog});
}

fn isJvmProcess(pid: i32) !bool {
    var status_path_buf: [64]u8 = undefined;
    const status_path = try std.fmt.bufPrintZ(&status_path_buf, "/proc/{}/status", .{pid});
    if (c.access(status_path.ptr, c.F_OK) != 0) return false;

    var cmdline_path_buf: [64]u8 = undefined;
    const cmdline_path = try std.fmt.bufPrintZ(&cmdline_path_buf, "/proc/{}/cmdline", .{pid});
    const cmd_fd = c.open(cmdline_path.ptr, c.O_RDONLY);
    if (cmd_fd >= 0) {
        defer _ = c.close(cmd_fd);
        var buf: [4096]u8 = undefined;
        const n = c.read(cmd_fd, buf[0..].ptr, buf.len);
        if (n > 0 and std.mem.indexOf(u8, buf[0..@as(usize, @intCast(n))], "java") != null) return true;
    }

    var exe_path_buf: [64]u8 = undefined;
    const exe_path = try std.fmt.bufPrintZ(&exe_path_buf, "/proc/{}/exe", .{pid});
    var target_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink(exe_path.ptr, target_buf[0..].ptr, target_buf.len - 1);
    if (n > 0) {
        const target = target_buf[0..@as(usize, @intCast(n))];
        if (std.mem.indexOf(u8, target, "java") != null) return true;
    }

    return false;
}

fn findAgentLib(allocator: std.mem.Allocator) ![]u8 {
    if (build_opts.static_build) {
        var buf: [128]u8 align(@alignOf(c_int)) = undefined;
        const template = try std.fmt.bufPrintZ(&buf, "/tmp/.jallsyms-XXXXXX", .{});
        const fd = c.mkstemp(template.ptr);
        if (fd < 0) return error.AgentNotFound;
        defer _ = c.close(fd);

        const written = c.write(fd, agent_embed.data.ptr, @as(c_int, @intCast(agent_embed.data.len)));
        if (written < 0 or @as(usize, @intCast(written)) != agent_embed.data.len) {
            _ = c.unlink(template.ptr);
            return error.AgentNotFound;
        }

        _ = c.fchmod(fd, @as(c.mode_t, 0o755));

        return allocator.dupe(u8, template[0..template.len]);
    }

    var self_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = c.readlink("/proc/self/exe", self_path_buf[0..].ptr, self_path_buf.len - 1);
    if (n > 0) {
        const self_path = self_path_buf[0..@as(usize, @intCast(n))];
        if (std.fs.path.dirname(self_path)) |dir| {
            const path = try std.fs.path.join(allocator, &.{ dir, "libjallsyms.so" });
            if (exists(path)) return path;
            allocator.free(path);

            const installed_path = try std.fs.path.resolve(allocator, &.{ dir, "..", "lib", "libjallsyms.so" });
            if (exists(installed_path)) return installed_path;
            allocator.free(installed_path);
        }
    }

    const cwd = try getcwdAlloc(allocator);
    defer allocator.free(cwd);
    const fallback = try std.fs.path.join(allocator, &.{ cwd, "libjallsyms.so" });
    if (exists(fallback)) return fallback;
    allocator.free(fallback);
    return error.AgentNotFound;
}

fn getcwdAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const ptr = c.getcwd(buf[0..].ptr, buf.len) orelse return error.GetcwdFailed;
    return allocator.dupe(u8, std.mem.span(@as([*:0]u8, @ptrCast(ptr))));
}

fn absoluteOutputPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);

    const cwd = try getcwdAlloc(allocator);
    defer allocator.free(cwd);
    return std.fs.path.join(allocator, &.{ cwd, path });
}

fn createTempOutput(allocator: std.mem.Allocator, pid: i32) ![]u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const template = try std.fmt.bufPrintZ(&buf, "/tmp/.jallsyms-{}-XXXXXX", .{pid});
    const fd = c.mkstemp(template.ptr);
    if (fd < 0) return error.TempFileFailed;
    _ = c.fchmod(fd, @as(c.mode_t, 0o666));
    _ = c.close(fd);
    return allocator.dupe(u8, template[0..template.len]);
}

fn streamFileToStdout(path: []const u8) !void {
    const path_z = try std.heap.c_allocator.dupeZ(u8, path);
    defer std.heap.c_allocator.free(path_z);

    const fd = c.open(path_z.ptr, c.O_RDONLY);
    if (fd < 0) return error.OpenFailed;
    defer _ = c.close(fd);

    var buf: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, buf[0..].ptr, buf.len);
        if (n < 0) return error.ReadFailed;
        if (n == 0) break;
        var written: usize = 0;
        const chunk = buf[0..@as(usize, @intCast(n))];
        while (written < chunk.len) {
            const out_n = c.write(c.STDOUT_FILENO, chunk[written..].ptr, chunk.len - written);
            if (out_n <= 0) return error.WriteFailed;
            written += @as(usize, @intCast(out_n));
        }
    }
}

fn deleteFile(path: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    _ = c.unlink(path_z.ptr);
}

fn exists(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return false;
    return c.access(path_z.ptr, c.F_OK) == 0;
}

fn stderrPrint(comptime fmt: []const u8, args: anytype) !void {
    std.debug.print(fmt, args);
}
