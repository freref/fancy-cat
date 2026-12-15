//! A std.Io.Writer that wraps every APC written through it (`ESC _ ... ESC \`,
//! the frame of kitty graphics commands) in tmux passthrough, once per tmux
//! layer, and passes all other bytes through unchanged. Kitty graphics
//! commands written for a plain terminal (such as vaxis's terminal query)
//! then reach kitty through any number of tmux layers.
//! Every layer needs `set -g allow-passthrough on`.

const Passthrough = @This();
const std = @import("std");
const Writer = std.Io.Writer;

pub const max_depth = 4;

const esc = 0x1b;

/// Destination; set by the owner before each use (see `Graphics.writer`).
out: *Writer = undefined,
/// Unbuffered, so `out` sees bytes in write order.
interface: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain, .flush = flush } },
depth: u8,
state: enum { text, text_esc, apc, apc_esc } = .text,
// `ESC _` and `ESC \` as they must be written for `depth` layers.
start_buf: [128]u8 = undefined,
start_len: u8 = 0,
end_buf: [128]u8 = undefined,
end_len: u8 = 0,

/// Each layer adds `ESC P tmux; ... ESC \` around the previous layer's bytes
/// and doubles the ESCs inside it.
pub fn init(depth: u8) Passthrough {
    std.debug.assert(depth >= 1 and depth <= max_depth);
    var self: Passthrough = .{ .depth = depth };
    var start: []const u8 = "\x1b_";
    var end: []const u8 = "\x1b\\";
    for (0..depth) |_| {
        var tmp: [128]u8 = undefined;
        var n = append(&tmp, 0, "\x1bPtmux;", false);
        n = append(&tmp, n, start, true);
        @memcpy(self.start_buf[0..n], tmp[0..n]);
        self.start_len = @intCast(n);
        start = self.start_buf[0..n];

        n = append(&tmp, 0, end, true);
        n = append(&tmp, n, "\x1b\\", false);
        @memcpy(self.end_buf[0..n], tmp[0..n]);
        self.end_len = @intCast(n);
        end = self.end_buf[0..n];
    }
    return self;
}

fn append(buf: *[128]u8, start: usize, bytes: []const u8, double_esc: bool) usize {
    var n = start;
    for (bytes) |b| {
        buf[n] = b;
        n += 1;
        if (double_esc and b == esc) {
            buf[n] = b;
            n += 1;
        }
    }
    return n;
}

fn feed(self: *Passthrough, bytes: []const u8) Writer.Error!void {
    var rest = bytes;
    while (rest.len > 0) switch (self.state) {
        .text, .apc => {
            const i = std.mem.indexOfScalar(u8, rest, esc) orelse rest.len;
            try self.out.writeAll(rest[0..i]);
            if (i == rest.len) return;
            self.state = if (self.state == .text) .text_esc else .apc_esc;
            rest = rest[i + 1 ..];
        },
        .text_esc => if (rest[0] == '_') {
            try self.out.writeAll(self.start_buf[0..self.start_len]);
            self.state = .apc;
            rest = rest[1..];
        } else {
            try self.out.writeByte(esc); // not an APC; rest[0] is handled as text
            self.state = .text;
        },
        .apc_esc => if (rest[0] == '\\') {
            try self.out.writeAll(self.end_buf[0..self.end_len]);
            self.state = .text;
            rest = rest[1..];
        } else {
            // A stray ESC inside the APC: escape it for every layer.
            for (0..@as(usize, 1) << @intCast(self.depth)) |_| try self.out.writeByte(esc);
            self.state = .apc;
        },
    };
}

fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
    const self: *Passthrough = @alignCast(@fieldParentPtr("interface", w));
    var n: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        try self.feed(bytes);
        n += bytes.len;
    }
    const pattern = data[data.len - 1];
    for (0..splat) |_| try self.feed(pattern);
    return n + pattern.len * splat;
}

fn flush(w: *Writer) Writer.Error!void {
    const self: *Passthrough = @alignCast(@fieldParentPtr("interface", w));
    try self.out.flush();
}

fn expectWrapped(depth: u8, writes: []const []const u8, expected: []const u8) !void {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var pt = Passthrough.init(depth);
    pt.out = &out.writer;
    for (writes) |bytes| try pt.interface.writeAll(bytes);
    try pt.interface.flush();
    try std.testing.expectEqualStrings(expected, out.written());
}

test "wraps APCs once per layer and leaves other bytes alone" {
    try expectWrapped(1, &.{"a\x1b[1mb\x1b_Gi=1;AA\x1b\\c"}, "a\x1b[1mb\x1bPtmux;\x1b\x1b_Gi=1;AA\x1b\x1b\\\x1b\\c");
    try expectWrapped(
        2,
        &.{"\x1b_Ga=q\x1b\\"},
        "\x1bPtmux;\x1b\x1bPtmux;\x1b\x1b\x1b\x1b_Ga=q\x1b\x1b\x1b\x1b\\\x1b\x1b\\\x1b\\",
    );
}

test "APCs split across writes" {
    try expectWrapped(1, &.{ "x\x1b", "_Gm=1;", "AB\x1b", "\\", "\x1b", "[0m" }, "x\x1bPtmux;\x1b\x1b_Gm=1;AB\x1b\x1b\\\x1b\\\x1b[0m");
}

test "formatted writes" {
    var out: Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var pt = Passthrough.init(1);
    pt.out = &out.writer;
    try pt.interface.print("\x1b_Gi={d},c={d}\x1b\\", .{ 42, 7 });
    try std.testing.expectEqualStrings("\x1bPtmux;\x1b\x1b_Gi=42,c=7\x1b\x1b\\\x1b\\", out.written());
}
