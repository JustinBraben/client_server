//! One side of a connection's delivery over datagrams: no sockets here, only what
//! goes into each payload packet and what comes out of the ones received, so it can
//! be tested against simulated loss with a fake clock.
//!
//! - Every payload packet has a sequence number, and acks the packets received from
//!   the other side: the newest one, and the 32 before it as bits.
//! - A reliable message is cut into fragments that each fit a packet. A fragment is
//!   sent again if no packet it went in is acked within the retransmit timeout. The
//!   receiver puts fragments back together and hands messages over in order.
//! - A sequenced message is dropped if a newer one of the same key came first.
//! - Sending is paced to `send_rate`, so a burst of big messages (chunks of a world)
//!   goes out over time instead of flooding the link.
//!
//! Times are nanoseconds on any clock that only goes forward.

const std = @import("std");
const Allocator = std.mem.Allocator;
const packet = @import("packet.zig");
const Delivery = packet.Delivery;

/// Bytes of a fragment; the last of a message may be shorter.
pub const fragment_len = packet.max_entry_data;
/// Reliable messages in flight at once, by id.
pub const message_window = 1024;
const sent_ring = 256;
/// Reliable fragments one packet records for its ack.
const max_refs = 32;
/// IP and UDP headers, counted against the send rate.
const overhead = 28;
const never: i64 = std.math.minInt(i64);

pub const Options = struct {
    /// largest reliable message either side accepts
    max_message_len: u32 = 1024 * 1024,
    /// bytes per second this side sends at most
    send_rate: u32 = 1024 * 1024,
    /// reliable bytes queued and not yet acked; past this, `queue` fails
    max_pending_bytes: usize = 32 * 1024 * 1024,
    /// bytes held for messages still being put back together
    max_assembling_bytes: usize = 8 * 1024 * 1024,
};

pub const Stats = struct {
    /// smoothed round trip, from packet acks
    rtt_ms: f32 = 0,
    /// how much it varies
    jitter_ms: f32 = 0,
    /// share of packets sent recently that weren't acked, 0 to 1
    loss: f32 = 0,
    /// over the last second
    sent_bytes_per_s: u32 = 0,
    received_bytes_per_s: u32 = 0,
    /// reliable bytes queued or in flight, not yet acked
    pending_bytes: usize = 0,
};

pub const Error = error{
    /// the other side sent something no correct peer sends
    Malformed,
    /// a reliable message over `max_message_len`
    MessageTooLong,
} || Allocator.Error;

/// Whether `a` comes after `b`, with wraparound.
pub fn newer(a: u16, b: u16) bool {
    return a != b and a -% b < 0x8000;
}

pub const Endpoint = struct {
    gpa: Allocator,
    options: Options,

    // ---- sending
    next_seq: u16 = 0,
    sent: [sent_ring]Sent = @splat(.{}),
    next_id: u16 = 0,
    /// reliable messages by id: `out.items[out_head + i]` has id `out_base + i`
    out: std.ArrayList(*OutMsg) = .empty,
    out_head: usize = 0,
    out_base: u16 = 0,
    /// unreliable and sequenced messages for the next flush; data owned
    loose: std.ArrayList(Loose) = .empty,
    seq_out: [256]u16 = @splat(0),
    pending_bytes: usize = 0,
    tokens: f64,
    last_refill: ?i64 = null,

    // ---- acks of what we sent
    highest_ack: ?u16 = null,
    loss_cursor: u16 = 0,
    srtt_ns: ?f64 = null,
    jitter_ns: f64 = 0,
    loss: f32 = 0,

    // ---- receiving
    got_any: bool = false,
    /// the newest packet received; before any, the one before the first sent, which
    /// acks nothing
    remote_seq: u16 = 0xffff,
    recv_bits: u32 = 0,
    /// seq | 1 << 16 for the packet last received in each slot, to drop duplicates
    recv_hist: [sent_ring]u32 = @splat(0),
    /// packets with messages received since we last sent one, which acked them
    unacked: u16 = 0,
    recv_next_id: u16 = 0,
    assembling: [message_window]?*InMsg = @splat(null),
    assembling_bytes: usize = 0,
    seq_in: [256]u16 = @splat(0),
    seq_in_have: std.StaticBitSet(256) = .empty,

    // ---- rates
    window_start: ?i64 = null,
    window_sent: u64 = 0,
    window_received: u64 = 0,
    sent_rate: u32 = 0,
    received_rate: u32 = 0,

    const Sent = struct {
        seq: u16 = 0,
        valid: bool = false,
        acked: bool = false,
        time: i64 = 0,
        n_refs: u8 = 0,
        refs: [max_refs]Ref = undefined,
    };

    const Ref = struct { id: u16, frag: u16 };

    const OutMsg = struct {
        data: []u8,
        frag_count: u16,
        acked_count: u16 = 0,
        acked: std.DynamicBitSetUnmanaged,
        sent_at: []i64,

        fn done(m: *const OutMsg) bool {
            return m.acked_count == m.frag_count;
        }

        fn fragment(m: *const OutMsg, i: u16) []const u8 {
            const start = @as(usize, i) * fragment_len;
            return m.data[start..@min(m.data.len, start + fragment_len)];
        }
    };

    const Loose = struct {
        delivery: Delivery,
        key: u8,
        seq: u16,
        data: []u8,
    };

    const InMsg = struct {
        id: u16,
        frag_count: u16,
        got: std.DynamicBitSetUnmanaged,
        got_count: u16 = 0,
        data: []u8,
        len: ?usize = null,

        fn done(m: *const InMsg) bool {
            return m.got_count == m.frag_count;
        }
    };

    pub fn init(gpa: Allocator, options: Options) Endpoint {
        return .{
            .gpa = gpa,
            .options = options,
            .tokens = burst(options),
        };
    }

    pub fn deinit(self: *Endpoint) void {
        for (self.out.items[self.out_head..]) |m| self.freeOut(m);
        self.out.deinit(self.gpa);
        for (self.loose.items) |l| self.gpa.free(l.data);
        self.loose.deinit(self.gpa);
        for (&self.assembling) |*slot| if (slot.*) |m| self.freeIn(m);
        self.* = undefined;
    }

    fn burst(options: Options) f64 {
        return @max(@as(f64, @floatFromInt(options.send_rate)) / 10, 2 * packet.max_packet);
    }

    // ------------------------------------------------------------------ sending

    /// Queues a message for the next `flush`; the endpoint takes `data`, which must
    /// come from its allocator. An unreliable or sequenced one must fit one packet.
    pub fn queue(self: *Endpoint, delivery: Delivery, key: u8, data: []u8) error{
        MessageTooLong,
        TooMuchPending,
        OutOfMemory,
    }!void {
        errdefer self.gpa.free(data);
        switch (delivery) {
            .unreliable, .sequenced => {
                if (data.len > maxLooseLen(delivery)) return error.MessageTooLong;
                const seq = self.seq_out[key];
                if (delivery == .sequenced) self.seq_out[key] +%= 1;
                try self.loose.append(self.gpa, .{
                    .delivery = delivery,
                    .key = key,
                    .seq = seq,
                    .data = data,
                });
            },
            .reliable => {
                if (data.len > self.options.max_message_len) return error.MessageTooLong;
                if (self.pending_bytes + data.len > self.options.max_pending_bytes)
                    return error.TooMuchPending;
                const count = @max(1, std.math.divCeil(usize, data.len, fragment_len) catch unreachable);
                if (count > std.math.maxInt(u16)) return error.MessageTooLong;
                const m = try self.gpa.create(OutMsg);
                errdefer self.gpa.destroy(m);
                var acked: std.DynamicBitSetUnmanaged = try .initEmpty(self.gpa, count);
                errdefer acked.deinit(self.gpa);
                const sent_at = try self.gpa.alloc(i64, count);
                errdefer self.gpa.free(sent_at);
                @memset(sent_at, never);
                m.* = .{
                    .data = data,
                    .frag_count = @intCast(count),
                    .acked = acked,
                    .sent_at = sent_at,
                };
                if (self.out_head == self.out.items.len) {
                    self.out_head = 0;
                    self.out.clearRetainingCapacity();
                    self.out_base = self.next_id;
                }
                try self.out.append(self.gpa, m);
                self.next_id +%= 1;
                self.pending_bytes += data.len;
            },
        }
    }

    /// Longest unreliable or sequenced message.
    pub fn maxLooseLen(delivery: Delivery) usize {
        return packet.max_packet - packet.payload_header_len - packet.Entry.headerLen(delivery);
    }

    /// The retransmit timeout.
    pub fn rto(self: *const Endpoint) i64 {
        const srtt = self.srtt_ns orelse return 100 * std.time.ns_per_ms;
        const t = srtt * 1.25 + 2 * self.jitter_ns;
        return @intFromFloat(std.math.clamp(t, 30 * std.time.ns_per_ms, 1000 * std.time.ns_per_ms));
    }

    /// Whether enough has been received unacked that an ack should go out now,
    /// before the next flush.
    pub fn ackDue(self: *const Endpoint) bool {
        return self.unacked >= 16;
    }

    /// Writes out what is due: the loose messages queued, then reliable fragments
    /// never sent or not acked in time, as the send rate allows; and an empty packet
    /// to carry acks if nothing else does. `sink.datagram(bytes)` sends each.
    pub fn flush(self: *Endpoint, now: i64, magic: [4]u8, session: u64, sink: anytype) void {
        self.refill(now);
        var b: packet.Builder = .{};
        var refs: [max_refs]Ref = undefined;
        var n_refs: u8 = 0;

        for (self.loose.items) |l| {
            const e: packet.Entry = .{
                .delivery = l.delivery,
                .key = l.key,
                .seq = l.seq,
                .data = l.data,
            };
            if (!b.fits(e)) self.emit(now, magic, session, &b, refs[0..n_refs], &n_refs, sink);
            b.add(e);
            self.tokens -= @floatFromInt(e.size());
            self.gpa.free(l.data);
        }
        self.loose.clearRetainingCapacity();

        const timeout = self.rto();
        const live = self.out.items[self.out_head..];
        send: for (live[0..@min(live.len, message_window)], 0..) |m, i| {
            if (m.done()) continue;
            const id = self.out_base +% @as(u16, @intCast(i));
            for (0..m.frag_count) |fi| {
                const f: u16 = @intCast(fi);
                if (m.acked.isSet(f)) continue;
                if (m.sent_at[f] != never and now - m.sent_at[f] < timeout) continue;
                if (self.tokens <= 0) break :send;
                const e: packet.Entry = .{
                    .delivery = .reliable,
                    .id = id,
                    .frag_index = f,
                    .frag_count = m.frag_count,
                    .data = m.fragment(f),
                };
                if (!b.fits(e) or n_refs == max_refs)
                    self.emit(now, magic, session, &b, refs[0..n_refs], &n_refs, sink);
                b.add(e);
                refs[n_refs] = .{ .id = id, .frag = f };
                n_refs += 1;
                m.sent_at[f] = now;
                self.tokens -= @floatFromInt(e.size());
            }
        }

        if (!b.isEmpty() or self.unacked > 0)
            self.emit(now, magic, session, &b, refs[0..n_refs], &n_refs, sink);
    }

    fn refill(self: *Endpoint, now: i64) void {
        if (self.last_refill) |last| {
            const dt: f64 = @floatFromInt(@max(0, now - last));
            const rate: f64 = @floatFromInt(self.options.send_rate);
            self.tokens = @min(burst(self.options), self.tokens + rate * dt / std.time.ns_per_s);
        }
        self.last_refill = now;
    }

    fn emit(
        self: *Endpoint,
        now: i64,
        magic: [4]u8,
        session: u64,
        b: *packet.Builder,
        refs: []const Ref,
        n_refs: *u8,
        sink: anytype,
    ) void {
        const seq = self.next_seq;
        self.next_seq +%= 1;
        const rec = &self.sent[seq % sent_ring];
        rec.* = .{
            .seq = seq,
            .valid = true,
            .time = now,
            .n_refs = @intCast(refs.len),
        };
        @memcpy(rec.refs[0..refs.len], refs);
        const bytes = b.finish(magic, session, seq, self.remote_seq, self.recv_bits);
        self.tokens -= overhead + packet.payload_header_len;
        self.countBytes(now, bytes.len, 0);
        sink.datagram(bytes);
        b.reset();
        n_refs.* = 0;
        self.unacked = 0;
    }

    // ---------------------------------------------------------------- receiving

    /// Takes a payload packet from the other side. Each message it completes goes to
    /// `sink.message(delivery, data)`, data valid only for that call; reliable ones
    /// in order. Errors mean the other side is broken or hostile.
    pub fn receive(self: *Endpoint, now: i64, p: packet.Payload, sink: anytype) !void {
        const hist = &self.recv_hist[p.seq % sent_ring];
        if (hist.* == (@as(u32, p.seq) | 1 << 16)) return; // a duplicate
        if (self.got_any and !newer(p.seq, self.remote_seq) and self.remote_seq -% p.seq >= sent_ring)
            return; // too old to tell from a duplicate

        self.countBytes(now, 0, p.entries.len + packet.payload_header_len);
        self.takeAcks(now, p.ack, p.ack_bits);

        // a packet whose fragments can't all be kept isn't acked, so they come again
        var keep = true;
        var it: packet.Entries = .{ .bytes = p.entries };
        while (it.next() catch return error.Malformed) |e| switch (e.delivery) {
            .unreliable => try sink.message(.unreliable, e.data),
            .sequenced => {
                if (self.seq_in_have.isSet(e.key) and !newer(e.seq, self.seq_in[e.key])) continue;
                self.seq_in_have.set(e.key);
                self.seq_in[e.key] = e.seq;
                try sink.message(.sequenced, e.data);
            },
            .reliable => if (!try self.takeFragment(e, sink)) {
                keep = false;
            },
        };
        if (!keep) return;

        hist.* = @as(u32, p.seq) | 1 << 16;
        if (!self.got_any) {
            self.got_any = true;
            self.remote_seq = p.seq;
            self.recv_bits = 0;
        } else if (newer(p.seq, self.remote_seq)) {
            const shift: u16 = p.seq -% self.remote_seq;
            const bits: u64 = if (shift > 32) 0 else (@as(u64, self.recv_bits) << @intCast(shift)) |
                (@as(u64, 1) << @intCast(shift - 1));
            self.recv_bits = @truncate(bits);
            self.remote_seq = p.seq;
        } else {
            const back: u16 = self.remote_seq -% p.seq;
            if (back <= 32) self.recv_bits |= @as(u32, 1) << @intCast(back - 1);
        }
        if (p.entries.len > 0) self.unacked +|= 1;
    }

    /// Whether the fragment was kept (or wasn't needed).
    fn takeFragment(self: *Endpoint, e: packet.Entry, sink: anytype) !bool {
        const ahead = e.id -% self.recv_next_id;
        if (ahead >= 0x8000) return true; // delivered already
        if (ahead >= message_window) return false;

        if (e.frag_index + 1 < e.frag_count and e.data.len != fragment_len) return error.Malformed;
        if (e.data.len > fragment_len) return error.Malformed;
        const most = @as(usize, e.frag_count - 1) * fragment_len + e.data.len;
        if (e.frag_index + 1 == e.frag_count and most > self.options.max_message_len)
            return error.MessageTooLong;
        if (@as(usize, e.frag_count - 1) * fragment_len >= self.options.max_message_len and e.frag_count > 1)
            return error.MessageTooLong;

        const slot = &self.assembling[e.id % message_window];
        if (slot.* == null) {
            if (e.frag_count == 1 and ahead == 0) {
                // the common case: the next message, whole
                try sink.message(.reliable, e.data);
                self.recv_next_id +%= 1;
                try self.deliverReady(sink);
                return true;
            }
            const size = @as(usize, e.frag_count) * fragment_len;
            if (ahead != 0 and self.assembling_bytes + size > self.options.max_assembling_bytes)
                return false;
            const m = try self.gpa.create(InMsg);
            errdefer self.gpa.destroy(m);
            var got: std.DynamicBitSetUnmanaged = try .initEmpty(self.gpa, e.frag_count);
            errdefer got.deinit(self.gpa);
            m.* = .{
                .id = e.id,
                .frag_count = e.frag_count,
                .got = got,
                .data = try self.gpa.alloc(u8, size),
            };
            self.assembling_bytes += size;
            slot.* = m;
        }
        const m = slot.*.?;
        if (m.id != e.id or m.frag_count != e.frag_count) return error.Malformed;
        if (m.got.isSet(e.frag_index)) return true;
        m.got.set(e.frag_index);
        m.got_count += 1;
        @memcpy(m.data[@as(usize, e.frag_index) * fragment_len ..][0..e.data.len], e.data);
        if (e.frag_index + 1 == e.frag_count) m.len = most;
        if (ahead == 0) try self.deliverReady(sink);
        return true;
    }

    fn deliverReady(self: *Endpoint, sink: anytype) !void {
        while (true) {
            const slot = &self.assembling[self.recv_next_id % message_window];
            const m = slot.* orelse return;
            if (m.id != self.recv_next_id or !m.done()) return;
            slot.* = null;
            defer self.freeIn(m);
            self.recv_next_id +%= 1;
            try sink.message(.reliable, m.data[0..m.len.?]);
        }
    }

    fn takeAcks(self: *Endpoint, now: i64, ack: u16, bits: u32) void {
        // an ack of something not sent yet is a confused or lying peer: ignore it
        if (self.next_seq == 0 and self.sent[0].valid == false) return;
        if (!newer(self.next_seq, ack)) return;

        for (0..33) |i| {
            if (i > 0 and bits & (@as(u32, 1) << @intCast(i - 1)) == 0) continue;
            const seq = ack -% @as(u16, @intCast(i));
            const rec = &self.sent[seq % sent_ring];
            if (!rec.valid or rec.seq != seq or rec.acked) continue;
            rec.acked = true;
            self.sampleRtt(@floatFromInt(now - rec.time));
            for (rec.refs[0..rec.n_refs]) |ref| self.ackFragment(ref);
        }
        self.popAcked();

        if (self.highest_ack == null or newer(ack, self.highest_ack.?)) {
            self.highest_ack = ack;
            // packets that fell out of the ack window unacked count as lost
            const edge = ack -% 32;
            if (self.next_seq -% self.loss_cursor > sent_ring) self.loss_cursor = self.next_seq -% sent_ring;
            while (newer(edge, self.loss_cursor)) : (self.loss_cursor +%= 1) {
                const rec = &self.sent[self.loss_cursor % sent_ring];
                if (!rec.valid or rec.seq != self.loss_cursor) continue;
                const lost: f32 = if (rec.acked) 0 else 1;
                self.loss += (lost - self.loss) * 0.02;
            }
        }
    }

    fn sampleRtt(self: *Endpoint, sample: f64) void {
        if (self.srtt_ns) |*srtt| {
            self.jitter_ns += (@abs(sample - srtt.*) - self.jitter_ns) / 4;
            srtt.* += (sample - srtt.*) / 8;
        } else {
            self.srtt_ns = sample;
            self.jitter_ns = sample / 2;
        }
    }

    fn ackFragment(self: *Endpoint, ref: Ref) void {
        const i = ref.id -% self.out_base;
        const live = self.out.items[self.out_head..];
        if (i >= live.len) return;
        const m = live[i];
        if (ref.frag >= m.frag_count or m.acked.isSet(ref.frag)) return;
        m.acked.set(ref.frag);
        m.acked_count += 1;
        if (m.done()) self.pending_bytes -= m.data.len;
    }

    fn popAcked(self: *Endpoint) void {
        while (self.out_head < self.out.items.len and self.out.items[self.out_head].done()) {
            self.freeOut(self.out.items[self.out_head]);
            self.out_head += 1;
            self.out_base +%= 1;
        }
        if (self.out_head == self.out.items.len) {
            self.out.clearRetainingCapacity();
            self.out_head = 0;
        } else if (self.out_head >= 256 and self.out_head * 2 >= self.out.items.len) {
            const rest = self.out.items[self.out_head..];
            std.mem.copyForwards(*OutMsg, self.out.items[0..rest.len], rest);
            self.out.shrinkRetainingCapacity(rest.len);
            self.out_head = 0;
        }
    }

    fn freeOut(self: *Endpoint, m: *OutMsg) void {
        self.gpa.free(m.data);
        m.acked.deinit(self.gpa);
        self.gpa.free(m.sent_at);
        self.gpa.destroy(m);
    }

    fn freeIn(self: *Endpoint, m: *InMsg) void {
        self.assembling_bytes -= m.data.len;
        self.gpa.free(m.data);
        m.got.deinit(self.gpa);
        self.gpa.destroy(m);
    }

    // -------------------------------------------------------------------- stats

    fn countBytes(self: *Endpoint, now: i64, sent: usize, received: usize) void {
        const start = self.window_start orelse now;
        if (now - start >= std.time.ns_per_s) {
            const secs = @as(f64, @floatFromInt(now - start)) / std.time.ns_per_s;
            self.sent_rate = @intFromFloat(@as(f64, @floatFromInt(self.window_sent)) / secs);
            self.received_rate = @intFromFloat(@as(f64, @floatFromInt(self.window_received)) / secs);
            self.window_start = now;
            self.window_sent = 0;
            self.window_received = 0;
        } else if (self.window_start == null) {
            self.window_start = now;
        }
        self.window_sent += if (sent > 0) sent + overhead else 0;
        self.window_received += if (received > 0) received + overhead else 0;
    }

    pub fn stats(self: *const Endpoint) Stats {
        return .{
            .rtt_ms = @floatCast((self.srtt_ns orelse 0) / std.time.ns_per_ms),
            .jitter_ms = @floatCast(self.jitter_ns / std.time.ns_per_ms),
            .loss = self.loss,
            .sent_bytes_per_s = self.sent_rate,
            .received_bytes_per_s = self.received_rate,
            .pending_bytes = self.pending_bytes,
        };
    }

    /// The smoothed round trip, once a packet has been acked.
    pub fn roundTrip(self: *const Endpoint) ?i64 {
        return if (self.srtt_ns) |s| @intFromFloat(s) else null;
    }
};

// ---------------------------------------------------------------------- tests

const testing = std.testing;
const Sim = @import("sim.zig").Sim;
const Conditions = @import("sim.zig").Conditions;
const test_magic = "TEST".*;
const ms = std.time.ns_per_ms;

/// Two endpoints joined by a simulated link each way, on a fake clock.
const Pair = struct {
    gpa: Allocator,
    ends: [2]Endpoint,
    links: [2]Sim(void),
    got: [2]std.ArrayList(Got) = .{ .empty, .empty },
    now: i64 = 0,

    const Got = struct { delivery: Delivery, data: []u8 };

    fn init(gpa: Allocator, conditions: Conditions, options: Options) Pair {
        var c2 = conditions;
        c2.seed +%= 1;
        return .{
            .gpa = gpa,
            .ends = .{ .init(gpa, options), .init(gpa, options) },
            .links = .{ .init(gpa, conditions), .init(gpa, c2) },
        };
    }

    fn deinit(self: *Pair) void {
        for (&self.ends) |*e| e.deinit();
        for (&self.links) |*l| l.deinit();
        for (&self.got) |*g| {
            for (g.items) |x| self.gpa.free(x.data);
            g.deinit(self.gpa);
        }
    }

    const Out = struct {
        pair: *Pair,
        side: usize,
        fn datagram(o: Out, bytes: []const u8) void {
            o.pair.links[o.side].push(o.pair.now, {}, bytes) catch @panic("oom");
        }
    };

    const In = struct {
        pair: *Pair,
        side: usize,
        fn message(i: In, delivery: Delivery, data: []const u8) !void {
            try i.pair.got[i.side].append(i.pair.gpa, .{
                .delivery = delivery,
                .data = try i.pair.gpa.dupe(u8, data),
            });
        }
    };

    fn send(self: *Pair, side: usize, delivery: Delivery, key: u8, data: []const u8) !void {
        try self.ends[side].queue(delivery, key, try self.gpa.dupe(u8, data));
    }

    /// Advances the clock by `dt` and has both sides flush and receive.
    fn step(self: *Pair, dt: i64) !void {
        self.now += dt;
        for (0..2) |side| {
            const link = &self.links[side];
            while (link.next(self.now)) |h| {
                defer self.gpa.free(h.data);
                const p = packet.parse(test_magic, h.data) orelse return error.BadPacket;
                try self.ends[1 - side].receive(self.now, p.payload, In{ .pair = self, .side = 1 - side });
            }
        }
        for (0..2) |side| self.ends[side].flush(self.now, test_magic, 1, Out{ .pair = self, .side = side });
    }

    fn settle(self: *Pair, max_steps: usize) !void {
        for (0..max_steps) |_| {
            try self.step(10 * ms);
            if (self.ends[0].pending_bytes == 0 and self.ends[1].pending_bytes == 0 and
                self.links[0].held.items.len == 0 and self.links[1].held.items.len == 0) return;
        }
        return error.NeverSettled;
    }
};

test "seq comparison wraps" {
    try testing.expect(newer(1, 0));
    try testing.expect(newer(0, 65535));
    try testing.expect(!newer(65535, 0));
    try testing.expect(!newer(5, 5));
}

test "reliable messages arrive once and in order through loss, duplication and reordering" {
    var pair: Pair = .init(testing.allocator, .{
        .loss = 0.2,
        .latency_ms = 30,
        .jitter_ms = 20,
        .duplicate = 0.1,
        .reorder = 0.1,
        .seed = 7,
    }, .{});
    defer pair.deinit();
    var buf: [16]u8 = undefined;
    for (0..2000) |i| {
        try pair.send(0, .reliable, 0, try std.fmt.bufPrint(&buf, "{d}", .{i}));
        if (i % 50 == 0) try pair.step(10 * ms);
    }
    try pair.settle(2000);
    try testing.expectEqual(2000, pair.got[1].items.len);
    for (pair.got[1].items, 0..) |g, i| {
        try testing.expectEqual(Delivery.reliable, g.delivery);
        try testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{i}), g.data);
    }
}

test "a sequenced stream never goes backwards" {
    var pair: Pair = .init(testing.allocator, .{
        .loss = 0.2,
        .latency_ms = 20,
        .jitter_ms = 40,
        .duplicate = 0.2,
        .reorder = 0.3,
        .seed = 3,
    }, .{});
    defer pair.deinit();
    for (0..1000) |i| {
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(i), .little);
        try pair.send(0, .sequenced, 4, &b);
        try pair.step(5 * ms);
    }
    try pair.settle(100);
    var last: ?u16 = null;
    for (pair.got[1].items) |g| {
        const v = std.mem.readInt(u16, g.data[0..2], .little);
        if (last) |l| try testing.expect(v > l);
        last = v;
    }
    // with 40 ms of jitter on a message every 5 ms, many arrive behind a newer one
    // and are dropped; a good share still makes it
    try testing.expect(pair.got[1].items.len > 200);
}

test "a 1 MiB message is cut up and put back together" {
    var pair: Pair = .init(testing.allocator, .{
        .loss = 0.2,
        .latency_ms = 20,
        .jitter_ms = 10,
        .duplicate = 0.05,
        .reorder = 0.05,
        .seed = 11,
    }, .{});
    defer pair.deinit();
    const big = try testing.allocator.alloc(u8, 1024 * 1024);
    defer testing.allocator.free(big);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 11));
    try pair.send(0, .reliable, 0, "before");
    try pair.send(0, .reliable, 0, big);
    try pair.send(0, .reliable, 0, "after");
    try pair.settle(5000);
    try testing.expectEqual(3, pair.got[1].items.len);
    try testing.expectEqualStrings("before", pair.got[1].items[0].data);
    try testing.expectEqualSlices(u8, big, pair.got[1].items[1].data);
    try testing.expectEqualStrings("after", pair.got[1].items[2].data);
    try testing.expectEqual(0, pair.ends[1].assembling_bytes);
}

test "sequence numbers and message ids wrap" {
    var pair: Pair = .init(testing.allocator, .{ .loss = 0.05, .seed = 5 }, .{});
    defer pair.deinit();
    var received: usize = 0;
    for (0..70_000) |i| {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @intCast(i), .little);
        try pair.send(0, .reliable, 0, &b);
        try pair.send(1, .unreliable, 0, "ack me");
        try pair.step(1 * ms);
        for (pair.got[1].items) |g| {
            try testing.expectEqual(received, std.mem.readInt(u32, g.data[0..4], .little));
            received += 1;
            testing.allocator.free(g.data);
        }
        pair.got[1].clearRetainingCapacity();
        for (pair.got[0].items) |g| testing.allocator.free(g.data);
        pair.got[0].clearRetainingCapacity();
    }
    try pair.settle(1000);
    for (pair.got[1].items) |g| {
        try testing.expectEqual(received, std.mem.readInt(u32, g.data[0..4], .little));
        received += 1;
    }
    try testing.expectEqual(70_000, received);
    try testing.expect(pair.ends[0].next_seq != 0);
}

test "round trip time converges on the link's" {
    var pair: Pair = .init(testing.allocator, .{ .latency_ms = 40, .seed = 1 }, .{});
    defer pair.deinit();
    for (0..300) |_| {
        try pair.send(0, .unreliable, 0, "ping");
        try pair.send(1, .unreliable, 0, "pong");
        try pair.step(10 * ms);
    }
    const rtt = pair.ends[0].stats().rtt_ms;
    // 80 ms there and back, plus up to a step waiting for the next flush
    try testing.expect(rtt >= 75 and rtt <= 100);
    try testing.expect(pair.ends[0].stats().loss < 0.01);
}

test "loss is estimated" {
    var pair: Pair = .init(testing.allocator, .{ .loss = 0.3, .latency_ms = 10, .seed = 2 }, .{});
    defer pair.deinit();
    for (0..3000) |_| {
        try pair.send(0, .unreliable, 0, "x");
        try pair.send(1, .unreliable, 0, "y");
        try pair.step(10 * ms);
    }
    const loss = pair.ends[0].stats().loss;
    try testing.expect(loss > 0.2 and loss < 0.4);
}

test "sending is paced to the send rate" {
    var pair: Pair = .init(testing.allocator, .none, .{ .send_rate = 100 * 1024 });
    defer pair.deinit();
    const big = try testing.allocator.alloc(u8, 500 * 1024);
    defer testing.allocator.free(big);
    @memset(big, 9);
    try pair.send(0, .reliable, 0, big);
    // half a second at 100 KiB/s moves about 50 KiB plus a burst, nowhere near 500
    for (0..50) |_| try pair.step(10 * ms);
    try testing.expectEqual(0, pair.got[1].items.len);
    try testing.expect(pair.ends[0].pending_bytes == big.len);
    try pair.settle(1000);
    try testing.expectEqual(1, pair.got[1].items.len);
}

test "an endpoint that has received nothing acks nothing" {
    // the first packet either way is lost; the other side's first packet must not
    // read as acking it
    var pair: Pair = .init(testing.allocator, .none, .{});
    defer pair.deinit();
    try pair.send(0, .reliable, 0, "first");
    pair.ends[0].flush(0, test_magic, 1, struct {
        fn datagram(_: @This(), _: []const u8) void {}
    }{});
    try pair.send(1, .unreliable, 0, "hello");
    try pair.settle(100);
    try testing.expectEqual(1, pair.got[1].items.len);
    try testing.expectEqualStrings("first", pair.got[1].items[0].data);
}

test "oversized and malformed input is refused" {
    var e: Endpoint = .init(testing.allocator, .{ .max_message_len = 4000 });
    defer e.deinit();
    try testing.expectError(error.MessageTooLong, e.queue(.reliable, 0, try testing.allocator.alloc(u8, 4001)));
    try testing.expectError(error.MessageTooLong, e.queue(.unreliable, 0, try testing.allocator.alloc(u8, 1200)));

    const Null = struct {
        fn message(_: @This(), _: Delivery, _: []const u8) !void {}
    };
    // a message claiming more fragments than max_message_len allows
    var b: packet.Builder = .{};
    const frag: [fragment_len]u8 = @splat(0);
    b.add(.{ .delivery = .reliable, .id = 0, .frag_index = 0, .frag_count = 100, .data = &frag });
    const p = packet.parse(test_magic, b.finish(test_magic, 1, 0, 0, 0)).?.payload;
    try testing.expectError(error.MessageTooLong, e.receive(0, p, Null{}));
    // a middle fragment that is short
    b.reset();
    b.add(.{ .delivery = .reliable, .id = 0, .frag_index = 0, .frag_count = 2, .data = "short" });
    const p2 = packet.parse(test_magic, b.finish(test_magic, 1, 1, 0, 0)).?.payload;
    try testing.expectError(error.Malformed, e.receive(0, p2, Null{}));
}
