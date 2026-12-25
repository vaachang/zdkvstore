const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const fd_t = linux.fd_t;

const Config = struct {
    ip: []const u8 = "0.0.0.0",
    port: u16 = 22333,
};

pub const Reactor = struct {
    const Self = @This();

    server_fd: fd_t = -1,
    listen_port: u16,
    epfd: fd_t,
    allocator: Allocator,

    fn FullTest(config: *Config) void {
        const gpa = std.testing.allocator;
        const instance = init(gpa);
        instance.listen(config.ip, config.port);
        const ev: linux.epoll_event = .{ .data = instance.server_fd, .events = linux.EPOLL.IN };
        const epoll_ctl_rc = linux.epoll_ctl(instance.epfd, linux.EPOLL.CTL_ADD, instance.server_fd, ev);
        const err = linux.errno(epoll_ctl_rc);
        if (err != .SUCCESS) {
            logErrno("epoll_ctl", err);
            return error.EpollCtlFailed;
        }
    }

    pub fn init(allocator: Allocator) Self {
        const epoll_create_rc = linux.epoll_create1(0);
        const err = linux.errno(epoll_create_rc);
        if (err != .SUCCESS) {
            logErrno("epoll_create", err);
            return error.EpollCreateFailed;
        }
        return .{
            .epfd = @intCast(epoll_create_rc),
            .allocator = allocator,
        };
    }

    pub fn start(self: *Self) void {
        try self.listen();
        const ev = linux.epoll_event{
            .events = linux.EPOLL.IN,
            .data = self.server_fd,
        };

        linux.epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, self.server_fd, &ev);
        const epoll_events = linux.epoll_events;
        linux.epoll_wait(self.epfd, epoll_events, 1024, -1);
    }

    pub fn listen(self: *Self, ip_str: []const u8, port: u16) !void {
        if (self.server_fd >= 0) return error.AlreadyListening;

        const bind_all = (ip_str.len == 0) or (std.mem.eql(u8, ip_str, "0.0.0.0"));
        const ip_addr = if (bind_all) 0 else try parseIpv4Address(ip_str);

        const socket_rc = linux.socket(
            linux.AF.INET,
            linux.SOCK.STREAM,
            0,
        );
        var err = linux.errno(socket_rc);
        if (err != .SUCCESS) {
            logErrno("socket", err);
            return error.SocketFailed;
        }

        const server_fd: fd_t = @intCast(socket_rc);
        // 更正，此处返回error时才执行，正常退出不执行
        errdefer _ = linux.close(server_fd);

        const one: i32 = 1;
        const opt_rc = linux.setsockopt(
            server_fd,
            linux.SOL.SOCKET,
            linux.SO.REUSEADDR,
            std.mem.asBytes(&one),
            @sizeOf(i32),
        );
        err = linux.errno(opt_rc);
        if (err != .SUCCESS) {
            logErrno("setsockopt(SO_REUSEADDR)", err);
            return error.SetSockOptFailed;
        }

        const addr = linux.sockaddr.in{
            .addr = ip_addr,
            .port = std.mem.nativeToBig(u16, port),
        };
        const bind_rc = linux.bind(
            server_fd,
            @ptrCast(&addr),
            @sizeOf(linux.sockaddr.in),
        );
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
        self.listen_port = port;

        if (bind_all) {
            std.debug.print("[Reactor] Binding to all interfaces (0.0.0.0)\n", .{});
        } else {
            std.debug.print("[Reactor] Strictly binding to IP: {s}\n", .{ip_str});
        }
    }
};

fn logErrno(comptime name: []const u8, err: linux.E) void {
    std.debug.print("[Reactor] {s} failed: {s}\n", .{ name, @tagName(err) });
}

fn parseIpv4Address(ip_str: []const u8) error{InvalidIpv4Address}!u32 {
    if (ip_str.len == 0 or std.mem.eql(u8, ip_str, "0.0.0.0")) return 0;
    const address = std.Io.net.Ip4Address.parse(ip_str, 0) catch
        return error.InvalidIpv4Address;
    return @bitCast(address.bytes);
}

test "tcp server" {}
