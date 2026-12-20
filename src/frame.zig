//! Frames: how messages are cut out of a byte stream such as TCP.
//!
//! A frame is a u32 little-endian payload length followed by the payload. The reader
//! refuses a length over its limit before allocating anything, so a peer can't make
//! it allocate more than `max_len` bytes per frame.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

pub const header_len = 4;

pub const ReadError = error{
    /// the stream ended in the middle of a frame
    EndOfStream,
    ReadFailed,
    /// the frame's length is over the limit
    FrameTooLong,
    OutOfMemory,
};

/// Writes one frame. Doesn't flush.
pub fn write(w: *Writer, payload: []const u8) Writer.Error!void {
    const len = std.math.cast(u32, payload.len) orelse return error.WriteFailed;
    try w.writeInt(u32, len, .little);
    try w.writeAll(payload);
}

/// Reads one frame into a new slice owned by `gpa`, or returns null if the stream
/// ended cleanly between frames.
pub fn read(r: *Reader, gpa: Allocator, max_len: u32) ReadError!?[]u8 {
    // the stream may end before a frame, but not inside one
    _ = r.peekByte() catch |err| switch (err) {
        error.EndOfStream => return null,
        error.ReadFailed => return error.ReadFailed,
    };
    const len = try r.takeInt(u32, .little);
    if (len > max_len) return error.FrameTooLong;
    const payload = try gpa.alloc(u8, len);
    errdefer gpa.free(payload);
    try r.readSliceAll(payload);
    return payload;
}

// ---- tests ----

const testing = std.testing;

/// A reader that returns at most `step` bytes per read, like a socket might.
const Trickle = struct {
    data: []const u8,
    pos: usize = 0,
    step: usize,
    interface: Reader,

    fn init(data: []const u8, step: usize, buffer: []u8) Trickle {
        return .{
            .data = data,
            .step = step,
            .interface = .{
                .vtable = &.{ .stream = stream },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Trickle = @alignCast(@fieldParentPtr("interface", r));
        if (self.pos == self.data.len) return error.EndOfStream;
        const n = limit.minInt(@min(self.step, self.data.len - self.pos));
        const written = try w.write(self.data[self.pos..][0..n]);
        self.pos += written;
        return written;
    }
};

test "frames split across many small reads" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, "hello");
    try write(&out.writer, "");
    try write(&out.writer, "a longer frame than the reader's buffer");

    var buffer: [8]u8 = undefined;
    var trickle: Trickle = .init(out.written(), 3, &buffer);
    const r = &trickle.interface;

    const a = (try read(r, testing.allocator, 1024)).?;
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("hello", a);

    const b = (try read(r, testing.allocator, 1024)).?;
    defer testing.allocator.free(b);
    try testing.expectEqual(0, b.len);

    const c = (try read(r, testing.allocator, 1024)).?;
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("a longer frame than the reader's buffer", c);

    try testing.expectEqual(null, try read(r, testing.allocator, 1024));
}

test "a frame over the limit" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, "0123456789");
    var r: Reader = .fixed(out.written());
    try testing.expectError(error.FrameTooLong, read(&r, testing.allocator, 9));
}

test "a stream that ends inside a frame" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(&out.writer, "0123456789");
    for (1..out.written().len) |len| {
        var r: Reader = .fixed(out.written()[0..len]);
        try testing.expectError(error.EndOfStream, read(&r, testing.allocator, 100));
    }
}
