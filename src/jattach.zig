    const std = @import("std");
const builtin = @import("builtin");

const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("errno.h");
    @cInclude("fcntl.h");
    @cInclude("signal.h");
    @cInclude("stdio.h");
    @cInclude("string.h");
    @cInclude("sys/socket.h");
    @cInclude("sys/stat.h");
    @cInclude("sys/types.h");
    @cInclude("sys/un.h");
    @cInclude("time.h");
    @cInclude("unistd.h");
});

var tmp_path: [256]u8 = undefined;
var tmp_path_len: usize = 0;

pub fn loadAgent(pid: i32, agent_path: []const u8, options: []const u8) !void {
    getTmpPath(pid);
    const nspid = pid;

    if (checkSocket(nspid) != 0) {
        try stderrPrint("Starting attach mechanism for PID {}...\n", .{pid});
        if (startAttachMechanism(pid, nspid) != 0) {
            try stderrPrint("Failed to start attach mechanism for PID {}.\n", .{pid});
            try stderrPrint("Ensure the target JVM supports dynamic attach.\n", .{});
            return error.AttachStartFailed;
        }
    }

    const sock = connectSocket(nspid) catch {
        try stderrPrint("Failed to connect to {s}/.java_pid{}\n", .{ tmpPath(), nspid });
        return error.ConnectFailed;
    };
    defer _ = c.close(sock);

    var payload: [8192]u8 = undefined;
    var pos: usize = 0;
    try appendByte(&payload, &pos, '1');
    try appendByte(&payload, &pos, 0);
    try appendCString(&payload, &pos, "load");
    try appendCString(&payload, &pos, agent_path);
    try appendCString(&payload, &pos, if (agent_path.len > 0 and agent_path[0] == '/') "true" else "false");
    try appendCString(&payload, &pos, options);

    var written: usize = 0;
    while (written < pos) {
        const n = c.write(sock, payload[written..pos].ptr, pos - written);
        if (n <= 0) return error.WriteFailed;
        written += @as(usize, @intCast(n));
    }

    var response: [8192]u8 = undefined;
    var total_read: usize = 0;
    while (total_read < response.len - 1) {
        const n = c.read(sock, response[total_read .. response.len - 1].ptr, response.len - 1 - total_read);
        if (n <= 0) break;
        total_read += @as(usize, @intCast(n));
    }

    if (total_read == 0) {
        try stderrPrint("No response from target JVM\n", .{});
        return error.NoResponse;
    }

    const result = parseAttachResult(response[0..total_read]);
    if (result != 0) {
        if (std.mem.indexOfScalar(u8, response[0..total_read], '\n')) |idx| {
            if (idx + 1 < total_read) {
                try stderrPrint("Target JVM returned error: {s}", .{response[idx + 1 .. total_read]});
            } else {
                try stderrPrint("Target JVM returned error code: {}\n", .{result});
            }
        } else {
            try stderrPrint("Target JVM returned error code: {}\n", .{result});
        }
        return error.TargetJvmError;
    }
}

fn getTmpPath(pid: i32) void {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.fmt.bufPrintZ(&path_buf, "/proc/{}/root/tmp", .{pid})) |path| {
        var st: c.struct_stat = undefined;
        if (c.stat(path.ptr, &st) == 0 and isDir(st.st_mode)) {
            setTmpPath(path);
            return;
        }
    } else |_| {}
    setTmpPath("/tmp");
}

fn checkSocket(pid: i32) i32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "{s}/.java_pid{}", .{ tmpPath(), pid }) catch return -1;

    var st: c.struct_stat = undefined;
    if (c.stat(path.ptr, &st) == 0 and isSock(st.st_mode)) return 0;
    return -1;
}

fn startAttachMechanism(pid: i32, nspid: i32) i32 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path = std.fmt.bufPrintZ(&path_buf, "/proc/{}/cwd/.attach_pid{}", .{ nspid, nspid }) catch return -1;

    var fd = c.creat(path.ptr, 0o660);
    if (fd == -1) {
        path = std.fmt.bufPrintZ(&path_buf, "{s}/.attach_pid{}", .{ tmpPath(), nspid }) catch return -1;
        fd = c.creat(path.ptr, 0o660);
        if (fd == -1) return -1;
    }
    _ = c.close(fd);

    if (c.kill(pid, c.SIGQUIT) != 0) {
        _ = c.unlink(path.ptr);
        return -1;
    }

    var delay_ms: i32 = 20;
    var result: i32 = -1;
    while (delay_ms <= 6000 and c.kill(pid, 0) == 0) : (delay_ms += 20) {
        var ts = c.struct_timespec{
            .tv_sec = @intCast(@divTrunc(delay_ms, 1000)),
            .tv_nsec = @intCast(@mod(delay_ms, 1000) * 1000000),
        };
        _ = c.nanosleep(&ts, null);
        result = checkSocket(nspid);
        if (result == 0) break;
    }

    _ = c.unlink(path.ptr);
    return result;
}

fn connectSocket(pid: i32) !c_int {
    const fd = c.socket(c.PF_UNIX, c.SOCK_STREAM, 0);
    if (fd < 0) return error.SocketFailed;
    errdefer _ = c.close(fd);

    var sock_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const sock_path = std.fmt.bufPrintZ(&sock_path_buf, "{s}/.java_pid{}", .{ tmpPath(), pid }) catch return error.PathTooLong;

    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    if (sock_path.len >= addr.sun_path.len) return error.PathTooLong;
    for (sock_path, 0..) |ch, i| {
        addr.sun_path[i] = ch;
    }
    addr.sun_path[sock_path.len] = 0;

    const rc = if (comptime @hasDecl(c, "__CONST_SOCKADDR_ARG"))
        c.connect(fd, @as(c.__CONST_SOCKADDR_ARG, .{ .__sockaddr__ = @ptrCast(&addr) }), @as(c.socklen_t, @intCast(@sizeOf(c.struct_sockaddr_un))))
    else
        c.connect(fd, @as(*const c.struct_sockaddr, @ptrCast(&addr)), @as(c.socklen_t, @intCast(@sizeOf(c.struct_sockaddr_un))));
    if (rc < 0) return error.ConnectFailed;
    return fd;
}

fn parseAttachResult(response: []const u8) i32 {
    var result = parseIntPrefix(response);

    if (result == 0 and response.len >= 2) {
        const second = response[2..];
        if (std.mem.startsWith(u8, second, "return code: ")) {
            result = parseIntPrefix(response[15..]);
        } else if (second.len > 0 and (std.ascii.isDigit(second[0]) or second[0] == '-')) {
            result = parseIntPrefix(second);
        }
    }

    return result;
}

fn parseIntPrefix(bytes: []const u8) i32 {
    var i: usize = 0;
    var negative = false;
    if (i < bytes.len and bytes[i] == '-') {
        negative = true;
        i += 1;
    }

    var value: i32 = 0;
    while (i < bytes.len and std.ascii.isDigit(bytes[i])) : (i += 1) {
        value = value * 10 + @as(i32, @intCast(bytes[i] - '0'));
    }
    return if (negative) -value else value;
}

fn appendCString(buf: []u8, pos: *usize, value: []const u8) !void {
    if (pos.* + value.len + 1 > buf.len) return error.PayloadTooLarge;
    @memcpy(buf[pos.* .. pos.* + value.len], value);
    pos.* += value.len;
    buf[pos.*] = 0;
    pos.* += 1;
}

fn appendByte(buf: []u8, pos: *usize, value: u8) !void {
    if (pos.* + 1 > buf.len) return error.PayloadTooLarge;
    buf[pos.*] = value;
    pos.* += 1;
}

fn setTmpPath(path: []const u8) void {
    tmp_path_len = @min(path.len, tmp_path.len - 1);
    @memcpy(tmp_path[0..tmp_path_len], path[0..tmp_path_len]);
    tmp_path[tmp_path_len] = 0;
}

fn tmpPath() []const u8 {
    return tmp_path[0..tmp_path_len];
}

fn isDir(mode: c.mode_t) bool {
    return (mode & c.S_IFMT) == c.S_IFDIR;
}

fn isSock(mode: c.mode_t) bool {
    return (mode & c.S_IFMT) == c.S_IFSOCK;
}

fn stderrPrint(comptime fmt: []const u8, args: anytype) !void {
    std.debug.print(fmt, args);
}
