//! Where datagrams come from and go to: a UDP socket, or a hub that passes them
//! between a server and clients in the same process (single-player), so both run
//! the same packet code.
//!
//! Received datagrams land in an `Inbox` that the owner drains in its `poll`. Sending
//! happens on the owner's thread, straight from `flush`. The only task is the UDP
//! socket's receiver; it holds no function pointers the owner keeps, so a hot reload
//! only has to stop it first and start it again after (`suspendTasks`/`resumeTasks`).

const std = @import("std");
const Io = std.Io;
const net = std.Io.net;
const Allocator = std.mem.Allocator;
const packet = @import("packet.zig");
const Sim = @import("sim.zig").Sim;
const Conditions = @import("sim.zig").Conditions;

const log = std.log.scoped(.client_server);

pub const Address = union(enum) {
    ip: net.IpAddress,
    /// an endpoint on the process's loopback hub
    loopback: u32,

    pub fn eql(a: Address, b: Address) bool {
        return std.meta.eql(a.key(), b.key());
    }

    pub fn key(a: Address) Key {
        var k: Key = .{ .kind = 0, .port = 0, .bytes = @splat(0) };
        switch (a) {
            .ip => |ip| switch (ip) {
                .ip4 => |v4| {
                    k.kind = 4;
                    k.port = v4.port;
                    @memcpy(k.bytes[0..4], &v4.bytes);
                },
                .ip6 => |v6| {
                    k.kind = 6;
                    k.port = v6.port;
                    k.bytes = v6.bytes;
                },
            },
            .loopback => |id| {
                k.kind = 1;
                std.mem.writeInt(u32, k.bytes[0..4], id, .little);
            },
        }
        return k;
    }

    pub fn format(a: Address, w: *Io.Writer) Io.Writer.Error!void {
        switch (a) {
            .ip => |ip| try w.print("{f}", .{ip}),
            .loopback => |id| try w.print("loopback:{d}", .{id}),
        }
    }
};

/// An address as plain bytes, to hash and compare.
pub const Key = struct {
    kind: u8,
    port: u16,
    bytes: [16]u8,
};

pub const Datagram = struct {
    from: Address,
    /// owned by the inbox's allocator
    data: []u8,
};

/// Datagrams received and not yet polled, from any thread.
pub const Inbox = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    items: std.ArrayList(Datagram) = .empty,
    /// past this many, more are dropped (and counted)
    limit: usize,
    dropped: u64 = 0,

    pub fn init(gpa: Allocator, limit: usize) Inbox {
        return .{ .gpa = gpa, .limit = limit };
    }

    pub fn deinit(self: *Inbox) void {
        for (self.items.items) |d| self.gpa.free(d.data);
        self.items.deinit(self.gpa);
    }

    pub fn push(self: *Inbox, io: Io, from: Address, bytes: []const u8) void {
        if (bytes.len == 0 or bytes.len > packet.max_packet) return;
        const copy = self.gpa.dupe(u8, bytes) catch return;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.items.items.len >= self.limit) {
            self.dropped += 1;
            self.gpa.free(copy);
            return;
        }
        self.items.append(self.gpa, .{ .from = from, .data = copy }) catch {
            self.dropped += 1;
            self.gpa.free(copy);
        };
    }

    /// Moves everything received into `out`, which must be empty; the caller frees
    /// each datagram's data with the inbox's allocator.
    pub fn drain(self: *Inbox, io: Io, out: *std.ArrayList(Datagram)) void {
        std.debug.assert(out.items.len == 0);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        std.mem.swap(std.ArrayList(Datagram), &self.items, out);
    }
};

/// Passes datagrams between inboxes in one process. Each user holds a reference.
pub const Hub = struct {
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    refs: usize = 1,
    next_id: u32 = 1,
    inboxes: std.AutoHashMapUnmanaged(u32, *Inbox) = .empty,

    pub fn create(gpa: Allocator) Allocator.Error!*Hub {
        const hub = try gpa.create(Hub);
        hub.* = .{ .gpa = gpa };
        return hub;
    }

    pub fn ref(self: *Hub, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.refs += 1;
    }

    pub fn unref(self: *Hub, io: Io) void {
        self.mutex.lockUncancelable(io);
        self.refs -= 1;
        const last = self.refs == 0;
        self.mutex.unlock(io);
        if (last) {
            self.inboxes.deinit(self.gpa);
            self.gpa.destroy(self);
        }
    }

    /// Gives the inbox an address on the hub.
    pub fn register(self: *Hub, io: Io, inbox: *Inbox) Allocator.Error!u32 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const id = self.next_id;
        try self.inboxes.put(self.gpa, id, inbox);
        self.next_id += 1;
        return id;
    }

    pub fn unregister(self: *Hub, io: Io, id: u32) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.inboxes.remove(id);
    }

    pub fn send(self: *Hub, io: Io, from: u32, to: u32, bytes: []const u8) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const inbox = self.inboxes.get(to) orelse return;
        inbox.push(io, .{ .loopback = from }, bytes);
    }
};

/// A UDP socket and the task that receives on it.
pub const Udp = struct {
    gpa: Allocator,
    io: Io,
    socket: net.Socket,
    inbox: *Inbox,
    stop: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(void) = null,

    /// Binds to `address` (port 0 picks a free one) and starts receiving into `inbox`.
    pub fn open(gpa: Allocator, io: Io, address: net.IpAddress, inbox: *Inbox) !*Udp {
        const self = try gpa.create(Udp);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .socket = try address.bind(io, .{ .mode = .dgram, .protocol = .udp }),
            .inbox = inbox,
        };
        errdefer self.socket.close(io);
        try self.resumeTasks();
        return self;
    }

    pub fn close(self: *Udp) void {
        self.suspendTasks();
        self.socket.close(self.io);
        self.gpa.destroy(self);
    }

    /// The address bound to, with the port picked.
    pub fn localAddress(self: *const Udp) net.IpAddress {
        return self.socket.address;
    }

    /// Stops the receiver: it returns once its blocked receive is woken by a datagram
    /// to ourselves, or else cancelled. A datagram caught in between is lost, as any
    /// datagram may be.
    pub fn suspendTasks(self: *Udp) void {
        var task = self.task orelse return;
        self.task = null;
        self.stop.store(true, .release);
        var wake = self.socket.address;
        switch (wake) {
            .ip4 => |*a| if (std.mem.eql(u8, &a.bytes, &.{ 0, 0, 0, 0 })) {
                a.bytes = .{ 127, 0, 0, 1 };
            },
            .ip6 => |*a| if (std.mem.allEqual(u8, &a.bytes, 0)) {
                a.bytes = net.Ip6Address.loopback(0).bytes;
            },
        }
        self.socket.send(self.io, &wake, "") catch {};
        task.cancel(self.io);
    }

    /// Starts the receiver again (after a hot reload, on the new build's code).
    pub fn resumeTasks(self: *Udp) !void {
        if (self.task != null) return;
        self.stop.store(false, .release);
        self.task = try self.io.concurrent(receiveLoop, .{self});
    }

    pub fn send(self: *Udp, dest: net.IpAddress, bytes: []const u8) void {
        self.socket.send(self.io, &dest, bytes) catch |err| switch (err) {
            error.Canceled => {},
            else => log.debug("send to {f} failed: {t}", .{ dest, err }),
        };
    }

    fn receiveLoop(self: *Udp) void {
        var buffer: [packet.max_packet + 1]u8 = undefined;
        while (!self.stop.load(.acquire)) {
            const message = self.socket.receive(self.io, &buffer) catch |err| switch (err) {
                error.Canceled => return,
                // Windows reports an earlier send to a closed port here; and a
                // datagram too big for the buffer is no datagram of ours
                else => continue,
            };
            if (self.stop.load(.acquire)) return;
            self.inbox.push(self.io, .{ .ip = message.from }, message.data);
        }
    }
};

/// Sends datagrams by address, through the simulator if one is set up.
pub const Outlet = struct {
    gpa: Allocator,
    udp: ?*Udp = null,
    hub: ?*Hub = null,
    /// our address on the hub
    hub_id: u32 = 0,
    sim: ?Sim(Address) = null,

    pub fn init(gpa: Allocator, conditions: Conditions) Outlet {
        return .{
            .gpa = gpa,
            .sim = if (conditions.active()) .init(gpa, conditions) else null,
        };
    }

    pub fn deinit(self: *Outlet) void {
        if (self.sim) |*s| s.deinit();
    }

    pub fn send(self: *Outlet, io: Io, now: i64, dest: Address, bytes: []const u8) void {
        if (self.sim) |*s| {
            s.push(now, dest, bytes) catch {};
            return;
        }
        self.sendNow(io, dest, bytes);
    }

    /// Sends what the simulator holds that is due by `now`.
    pub fn pump(self: *Outlet, io: Io, now: i64) void {
        if (self.sim) |*s| while (s.next(now)) |held| {
            defer self.gpa.free(held.data);
            self.sendNow(io, held.dest, held.data);
        };
    }

    fn sendNow(self: *Outlet, io: Io, dest: Address, bytes: []const u8) void {
        switch (dest) {
            .ip => |ip| if (self.udp) |udp| udp.send(ip, bytes),
            .loopback => |id| if (self.hub) |hub| hub.send(io, self.hub_id, id, bytes),
        }
    }
};
