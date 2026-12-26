const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const fd_t = linux.fd_t;

const connection_capacity: usize = 1024;
const buffer_length: usize = 1024 * 1024;
const max_events: usize = 1024;

const Config = struct {
    ip: []const u8 = "0.0.0.0",
    port: u16 = 22333,
};

const Event = enum {
    const Self = @This();

    read,
    write,

    inline fn mask(self: Self) i32 {
        const event = switch (self) {
            .read => linux.EPOLL.IN,
            .write => linux.EPOLL.OUT,
        };
        return event;
    }
};

const Operation = enum {
    const Self = @This();

    add,
    modify,

    inline fn mask(self: Self) i32 {
        const op = switch (self) {
            .add => linux.EPOLL.CTL_ADD,
            .modify => linux.EPOLL.CTL_MOD,
        };
        return op;
    }
};

pub const Reply = struct {
    consumed: usize = 0,
    produced: usize = 0,
};

pub const Handler = *const fn (
    input: []const u8,
    output: []u8,
) Reply;

const Connection = struct {
    // -1表示空槽位
    fd: fd_t = -1,
    rbuffer: ?[]u8 = null,
    wbuffer: ?[]u8 = null,
    rlength: usize = 0,
    wlength: usize = 0,
};

pub const Reactor = struct {
    const Self = @This();

    server_fd: fd_t = -1,
    listen_port: u16,
    epfd: fd_t,
    handler: Handler,
    allocator: Allocator,
    connections: [connection_capacity]Connection,

    pub fn init(allocator: Allocator, handler: Handler) !Self {
        const epoll_create1_rc = linux.epoll_create1(0);
        const err = linux.errno(epoll_create1_rc);
        if (err != .SUCCESS) {
            logErrno("epoll_create1", err);
            return error.EpollCreate1Failed;
        }
        return .{
            .epfd = @intCast(epoll_create1_rc),
            .allocator = allocator,
            .handler = handler,
            .connections = @splat(.{}),
        };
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

    fn initConnBuffer(self: *Self, fd: fd_t) void {
        const c = self.connections[fd];
        c.fd = fd;
    }

    fn adopt(self: *Self, fd: fd_t, allocate_buffers: bool) void {
        if (allocate_buffers)
            self.initConnBuffer(fd);
    }

    fn setEvent(self: *Self, fd: fd_t, event: Event, op: Operation) void {
        const epoll_ctl_rc = linux.epoll_ctl(self.epfd, op.mask(), fd, event.mask());
        const err = linux.errno(epoll_ctl_rc);
        if (err != .SUCCESS) {
            logErrno("listen", err);
            return error.EpollCtlFailed;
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
