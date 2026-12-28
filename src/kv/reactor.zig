const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const fd_t = linux.fd_t;

const connection_capacity = 1024;
const buffer_length = 1024 * 1024;
const events_size = 1024;
const epoll_wait_time_ms = 1;

const Config = struct {
    ip: []const u8 = "0.0.0.0",
    port: u16 = 22333,
};

const Reply = struct {
    consumed: usize,
    produced: usize,
};

const Handler = *const fn (input: []const u8, output: []u8) Reply;

const Connection = struct {
    fd: fd_t = -1,
    rbuffer: []u8 = &.{},
    wbuffer: []u8 = &.{},
    rlength: usize = 0,
    wlength: usize = 0,
};

pub const Reactor = struct {
    const Self = @This();

    epfd: fd_t = -1,
    server_fd: fd_t = -1,
    allocator: Allocator,
    handler: Handler,
    connections: [connection_capacity]Connection,
    keep_running: std.atomic.Value(bool) = .init(true),
    ip: []const u8,
    port: u16,
    master_fd: fd_t = -1,
    epoll_events: [events_size]linux.epoll_event = undefined,

    // 初始化epoll
    pub fn init(allocator: Allocator, handler: Handler, config: *const Config, master_fd: fd_t) error{EpollCreate1Failed}!Self {
        // 必须成功，否则无法继续进行
        const epfd = try epoll_create1(0);
        return .{
            .epfd = epfd,
            .allocator = allocator,
            .handler = handler,
            .connections = @splat(.{}),
            .ip = config.ip,
            .port = config.port,
            .master_fd = master_fd,
        };
    }

    // 失败时释放所有资源
    pub fn deinit(self: *Self) void {
        std.debug.print("\n[Teardown] Cleaning up Epoll and Network Buffers...\n", .{});
        if (self.epfd >= 0) {
            close(self.epfd);
            self.epfd = -1;
        }
        if (self.server_fd >= 0) {
            close(self.server_fd);
            self.server_fd = -1;
        }
        self.closeAll();
    }

    // 关闭全部连接
    fn closeAll(self: *Self) void {
        for (0..connection_capacity) |i| {
            const c = &self.connections[i];
            if (c.fd == -1) continue;
            // 关闭fd，deinitBuffer会删除fd，内核会自动移除epoll注册项
            close(c.fd);
            self.deinitBuffer(c);
        }
    }

    // 创建服务器监听socket
    fn initListener(self: *Self, ip: []const u8, port: u16) !void {
        const server_fd = try socket(linux.AF.INET, linux.SOCK.STREAM, 0);
        errdefer close(server_fd);
        // 设为非阻塞失败也返回错误
        try setNonblocking(server_fd);
        const opt: i32 = 1;
        try setsockopt(server_fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&opt));
        const addr = linux.sockaddr.in{
            .addr = try parseIpv4Address(ip),
            .port = std.mem.nativeToBig(u16, port),
        };
        bind(server_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)) catch return error.BindFailed;
        try listen(server_fd, 128);
        try self.register(server_fd);
        self.server_fd = server_fd;
        std.debug.print("[Reactor] Binding to IP: {s}\n", .{self.ip});
    }

    // 添加单个连接，添加epoll注册项
    fn addConnection(self: *Self, fd: fd_t) !void {
        if (fd < 0 or fd >= connection_capacity)
            return error.InvalidFileDescriptor;
        const c = &self.connections[@intCast(fd)];
        try self.initBuffer(c);
        errdefer self.deinitBuffer(c);
        try self.register(fd);
        c.fd = fd;
    }

    // 移除单个连接，删除epoll注册项
    fn removeConnection(self: *Self, fd: fd_t) void {
        const c = &self.connections[@intCast(fd)];
        self.unregister(fd) catch {};
        close(fd);
        self.deinitBuffer(c);
    }

    // 调用前已经零初始化，需手动填充fd
    fn initBuffer(self: *Self, c: *Connection) !void {
        c.rbuffer = try self.allocator.alloc(u8, buffer_length);
        errdefer {
            self.allocator.free(c.rbuffer);
            c.rbuffer = &.{};
        }
        c.wbuffer = try self.allocator.alloc(u8, buffer_length);
    }

    // 确保c.fd有效时调用
    fn deinitBuffer(self: *Self, c: *Connection) void {
        self.allocator.free(c.rbuffer);
        self.allocator.free(c.wbuffer);
        c.* = .{};
    }

    // 只完成注册可读事件
    fn register(self: *Self, fd: fd_t) !void {
        var ev = linux.epoll_event{
            .data = .{ .fd = fd },
            .events = linux.EPOLL.IN,
        };
        try epoll_ctl(self.epfd, linux.EPOLL.CTL_ADD, fd, &ev);
    }

    // 读->写，写->读
    fn modify(self: *Self, fd: fd_t, event: u32) !void {
        var ev = linux.epoll_event{
            .data = .{ .fd = fd },
            .events = event,
        };
        try epoll_ctl(self.epfd, linux.EPOLL.CTL_MOD, fd, &ev);
    }

    // 删除epoll注册项
    fn unregister(self: *Self, fd: fd_t) !void {
        try epoll_ctl(self.epfd, linux.EPOLL.CTL_DEL, fd, null);
    }

    pub fn run(self: *Self) !void {
        defer {
            self.deinit();
        }
        // 失败则返回
        try self.initListener(self.ip, self.port);
        if (self.master_fd >= 0) {
            // 也被视为严重错误
            try self.addConnection(self.master_fd);
            std.debug.print("[System] Slave is now listening to Master updates (FD: {d})\n", .{self.master_fd});
        }
        std.debug.print("Reactor (Epoll) Server Started on Port: {d} (Dynamic Buffer: 1MB)\n", .{self.port});
        while (self.keep_running.load(.acquire)) {
            try self.poll();
        }
    }

    fn poll(self: *Self) !void {
        const nready = try epoll_wait(self.epfd, self.epoll_events[0..], epoll_wait_time_ms);
        for (0..nready) |i| {
            const fd = self.epoll_events[i].data.fd;
            const event = self.epoll_events[i].events;
            if (fd == self.server_fd) {
                if ((event & (linux.EPOLL.ERR | linux.EPOLL.HUP)) != 0)
                    return error.ListenerFailed;
                self.handleAccept() catch |err| {
                    std.debug.print("[Accept] {s}\n", .{@errorName(err)});
                };
                continue;
            }
            if ((event & linux.EPOLL.ERR) != 0) {
                self.removeConnection(fd);
                continue;
            }
            if ((event & linux.EPOLL.HUP) != 0 and (event & linux.EPOLL.IN) == 0) {
                self.removeConnection(fd);
                continue;
            }
            if ((event & linux.EPOLL.IN) != 0) {
                self.handleRead(fd) catch self.removeConnection(fd);
            } else if ((event & linux.EPOLL.OUT) != 0) {
                self.handleWrite(fd) catch self.removeConnection(fd);
            }
        }
    }

    // 处理新的连接
    fn handleAccept(self: *Self) !void {
        const client_fd: fd_t = accept(
            self.server_fd,
            null,
            null,
        ) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        errdefer close(client_fd);
        if (client_fd >= connection_capacity) {
            return error.TooManyConnections;
        }
        try setNonblocking(client_fd);
        const opt: i32 = 1;
        try setsockopt(client_fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, std.mem.asBytes(&opt));
        try self.addConnection(client_fd);
    }

    fn handleRead(self: *Self, fd: fd_t) !void {
        const c = &self.connections[@intCast(fd)];
        if (c.rlength >= buffer_length) return error.BufferFull;
        const n = recv(fd, c.rbuffer[c.rlength..], 0) catch |err| switch (err) {
            error.WouldBlock => return,
            else => return err,
        };
        if (n == 0) return error.ConnectionClosed;
        c.rlength += n;

        // 交由handler处理，移动数据，更新两个长度
        const reply = self.handler(c.rbuffer[0..c.rlength], c.wbuffer);
        std.debug.assert(reply.consumed <= c.rlength);
        std.debug.assert(reply.produced <= c.wbuffer.len);
        if (reply.consumed > 0) {
            const new_rlen = c.rlength - reply.consumed;
            @memmove(c.rbuffer[0..new_rlen], c.rbuffer[reply.consumed..c.rlength]);
            c.rlength = new_rlen;
        }
        c.wlength = reply.produced;

        if (c.wlength > 0) {
            try flushWriteBuffer(c);
            if (c.wlength > 0) {
                try self.modify(fd, linux.EPOLL.OUT);
            }
        }
    }

    // 因为是半双工协议所以单次只能读或者写
    fn handleWrite(self: *Self, fd: fd_t) !void {
        const c = &self.connections[@intCast(fd)];
        try flushWriteBuffer(c);
        if (c.wlength == 0) {
            try self.modify(fd, linux.EPOLL.IN);
        }
    }
};

// 返回文件描述符
fn epoll_create1(flags: u32) !fd_t {
    const rc = linux.epoll_create1(flags);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.EpollCreate1Failed,
    };
}

fn epoll_ctl(epoll_fd: i32, op: u32, fd: i32, ev: ?*linux.epoll_event) !void {
    const rc = linux.epoll_ctl(epoll_fd, op, fd, ev);
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => error.Unexpected,
    };
}

fn setNonblocking(fd: fd_t) !void {
    const flags = try fcntl(fd, linux.F.GETFL, 0);
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = try fcntl(fd, linux.F.SETFL, flags | nonblock);
}

fn fcntl(fd: i32, cmd: i32, arg: usize) !usize {
    const rc = linux.fcntl(fd, cmd, arg);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.Unexpected,
    };
}

fn epoll_wait(epoll_fd: i32, events: []linux.epoll_event, timeout: i32) !usize {
    const rc = linux.epoll_wait(epoll_fd, events.ptr, @intCast(events.len), timeout);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .INTR => 0,
        else => error.Unexpected,
    };
}

fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

fn send(fd: i32, buf: []const u8, flags: u32) !usize {
    const rc = linux.sendto(fd, buf.ptr, buf.len, flags, null, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .AGAIN => error.WouldBlock,
        .INTR => error.WouldBlock,
        else => error.Unexpected,
    };
}

fn recv(fd: i32, buf: []u8, flags: u32) !usize {
    const rc = linux.recvfrom(fd, buf.ptr, buf.len, flags, null, null);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .AGAIN => error.WouldBlock,
        .INTR => error.WouldBlock,
        else => error.Unexpected,
    };
}

fn socket(domain: u32, socket_type: u32, protocol: u32) !fd_t {
    const rc = linux.socket(domain, socket_type, protocol);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        else => error.Unexpected,
    };
}

fn setsockopt(fd: i32, level: i32, optname: u32, opt: []const u8) !void {
    const rc = linux.setsockopt(fd, level, optname, opt.ptr, @intCast(opt.len));
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => error.Unexpected,
    };
}

fn bind(fd: i32, addr: *const linux.sockaddr, len: u32) !void {
    const rc = linux.bind(fd, addr, len);
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => error.Unexpected,
    };
}

fn listen(fd: i32, backlog: u32) !void {
    const rc = linux.listen(fd, backlog);
    return switch (linux.errno(rc)) {
        .SUCCESS => {},
        else => error.Unexpected,
    };
}

fn accept(fd: i32, addr: ?*linux.sockaddr, len: ?*u32) !fd_t {
    const rc = linux.accept(fd, addr, len);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .AGAIN => error.WouldBlock,
        .INTR => error.WouldBlock,
        else => error.Unexpected,
    };
}

fn parseIpv4Address(ip: []const u8) !u32 {
    const ipv4 = std.Io.net.Ip4Address.parse(ip, 0) catch
        return error.InvalidIpv4Address;
    return @bitCast(ipv4.bytes);
}

fn flushWriteBuffer(c: *Connection) !void {
    if (c.wlength == 0) return;
    const n = send(c.fd, c.wbuffer[0..c.wlength], linux.MSG.NOSIGNAL) catch |err| switch (err) {
        error.WouldBlock => return,
        else => return err,
    };
    const remain = c.wlength - n;
    @memmove(c.wbuffer[0..remain], c.wbuffer[n..c.wlength]);
    c.wlength = remain;
}

test "reactor" {
    const gpa = std.testing.allocator;
    const config = Config{};
    var reactor = try Reactor.init(gpa, testHandler, &config, -1);
    reactor.keep_running.store(false, .release);
    try reactor.run();
}

fn testHandler(input: []const u8, output: []u8) Reply {
    _ = input;
    _ = output;
    return .{
        .consumed = 0,
        .produced = 0,
    };
}
