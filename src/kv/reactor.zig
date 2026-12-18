const std = @import("std");
const linux = std.os.linux;

const fd_t = linux.fd_t;

pub const Reactor = struct {
    const Self = @This();

    server_fd: fd_t,
    port: u32,

    fn listen(self: Self, ip: []const u8, port: u32) !void {
        if (self.server_fd >= 0) {
            return error.AlreadyListened;
        }

        const bind_all = (ip.len == 0) or (std.mem.eql(u8, ip, "0.0.0.0"));
        const ip_addr = if (bind_all) 0 else try getIpAddr();

        const socket_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        var err = linux.errno(socket_rc);
        if (err != .SUCCESS) {
            logErrno("socket", err);
            return error.SocketFailed;
        }
        const server_fd: fd_t = @intCast(socket_rc);
        defer _ = linux.close(server_fd);

        const opt: i32 = 1;
        const opt_rc = linux.setsockopt(
            server_fd,
            linux.SOL.SOCKET,
            linux.SO.REUSEADDR,
            std.mem.asBytes(&opt),
            @sizeOf(opt),
        );
        err = linux.errno(opt_rc);
        if (err != .SUCCESS) {
            logErrno("setsockopt", err);
            return error.SetSockOptFailed;
        }

        const addr = linux.sockaddr.in{
            .addr = ip_addr,
            .port = std.mem.nativeToBig(u16, port),
        };
        const bind_rc = linux.bind(server_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
        err = linux.errno(bind_rc);
        if (err != .SUCCESS) {
            logErrno("bind", err);
            return error.BindFailed;
        }

        const listen_rc = linux.listen(server_fd, 128);
        err = linux.errno(listen_rc);
        if (err != .SUCCESS) {
            logErrno("listen", err);
            return error.ListenFailed;
        }

        self.server_fd = server_fd;
        self.port = port;
    }
};

fn logErrno(comptime info: []const u8, err: linux.E) void {
    std.debug.print("{} failed due to {}.\n", .{ info, @tagName(err) });
}

fn getIpAddr(ip: []const u8) !u32 {
    if (ip.len == 0 or std.mem.eql(u8, ip, "0.0.0.0")) return 0;
    const addr = std.Io.net.Ip4Address.parse(ip, 0) catch error.ParseIpv4Address;
    return @intCast(addr.bytes);
}

test "tcp server" {}
