//! How page images reach the terminal. Outside tmux, vaxis places them
//! directly. Inside tmux (including nested tmux, and a shell reached by ssh
//! from a tmux pane), every kitty graphics command goes through tmux
//! passthrough and the page is drawn as Unicode placeholder cells: tmux
//! swallows kitty commands it is not asked to pass on, and knows nothing of
//! directly placed images.

const std = @import("std");
const vaxis = @import("vaxis");
const Passthrough = @import("Passthrough.zig");
const Placeholders = @import("Placeholders.zig");

const log = std.log.scoped(.graphics);

// Cell size assumed when the terminal (or tmux) reports no pixel size.
const fallback_cell_width = 10;
const fallback_cell_height = 20;

const chunk_size = 4096;

const Placement = struct { id: u32, cols: u16, rows: u16 };

// Largest image id that fits the 24-bit colour of a placeholder cell.
const max_id = 0xFFFFFF;

pub const Graphics = union(enum) {
    direct,
    tmux: struct {
        passthrough: Passthrough,
        /// kitty answered the graphics query (see `takeKittyCapability`).
        capable: bool = false,
        placed: ?Placement = null,
        /// Image ids belong to the kitty window, which all tmux panes share.
        /// Each process starts at a random id, so two fancy-cats in different
        /// panes do not replace each other's pages.
        next_id: u32,
    },

    pub fn init(allocator: std.mem.Allocator) Graphics {
        return switch (detectDepth(allocator)) {
            0 => .direct,
            else => |depth| .{ .tmux = .{
                .passthrough = .init(depth),
                .next_id = std.crypto.random.intRangeAtMost(u32, 1, max_id),
            } },
        };
    }

    /// Where kitty graphics commands go: `out` itself, or `out` through tmux
    /// passthrough (for example vaxis's terminal query).
    pub fn writer(self: *Graphics, out: *std.Io.Writer) *std.Io.Writer {
        switch (self.*) {
            .direct => return out,
            .tmux => |*t| {
                t.passthrough.out = out;
                return &t.passthrough.interface;
            },
        }
    }

    /// Wait for kitty's reply to the graphics query, inside tmux. tmux
    /// answers vaxis's closing device-attributes query itself, so the reply
    /// can come after `queryTerminal` returns; and with `allow-passthrough on`
    /// (not `all`) tmux drops passthrough while it redraws the pane, as it
    /// does right after the switch to the alternate screen. So ask again
    /// every 100 ms, for up to a second. vaxis's loop records the reply.
    pub fn awaitCapability(self: *Graphics, vx: *vaxis.Vaxis, out: *std.Io.Writer) !void {
        if (self.* == .direct) return;
        var tries: u8 = 0;
        while (!vx.caps.kitty_graphics and tries < 10) : (tries += 1) {
            if (tries > 0) {
                const w = self.writer(out);
                try w.writeAll(vaxis.ctlseqs.kitty_graphics_query);
                try w.flush();
            }
            std.Thread.sleep(100 * std.time.ns_per_ms);
        }
        self.takeKittyCapability(vx);
        if (!self.tmux.capable) {
            log.err("no kitty graphics reply through tmux; is `allow-passthrough` on (or all) in every tmux layer?", .{});
        }
    }

    /// Inside tmux, keep vaxis from thinking it can draw images itself: it
    /// would clear them with an unwrapped command on every render, which tmux
    /// turns into the pane title. Call before each render.
    pub fn takeKittyCapability(self: *Graphics, vx: *vaxis.Vaxis) void {
        switch (self.*) {
            .direct => {},
            .tmux => |*t| if (vx.caps.kitty_graphics) {
                t.capable = true;
                vx.caps.kitty_graphics = false;
            },
        }
    }

    /// Send a base64-encoded RGB image without showing it.
    pub fn transmit(self: *Graphics, vx: *vaxis.Vaxis, out: *std.Io.Writer, b64: []const u8, width: u16, height: u16) !vaxis.Image {
        const t = switch (self.*) {
            .direct => return vx.transmitPreEncodedImage(out, b64, width, height, .rgb),
            .tmux => |*t| t,
        };
        if (!t.capable) return error.NoGraphicsCapability;
        const id = t.next_id;
        t.next_id = followingId(id);
        // Like vaxis, but with q=2: replies would hand vaxis the capability back.
        const w = self.writer(out);
        var n: usize = @min(chunk_size, b64.len);
        try w.print("\x1b_Ga=t,f=24,s={d},v={d},i={d},q=2,m={d};{s}\x1b\\", .{ width, height, id, @intFromBool(n < b64.len), b64[0..n] });
        while (n < b64.len) : (n += chunk_size) {
            const end = @min(n + chunk_size, b64.len);
            try w.print("\x1b_Gm={d};{s}\x1b\\", .{ @intFromBool(end < b64.len), b64[n..end] });
        }
        try w.flush();
        return .{ .id = id, .width = width, .height = height };
    }

    /// Focus reports let `Context` resend the page when the pane is shown
    /// again: tmux drops passthrough while a pane is not visible.
    pub fn setFocusReporting(self: *const Graphics, out: *std.Io.Writer, on: bool) !void {
        if (self.* == .direct) return;
        try out.writeAll(if (on) "\x1b[?1004h" else "\x1b[?1004l");
    }

    pub fn cellPixels(self: *const Graphics, win: vaxis.Window) !struct { u16, u16 } {
        if (self.* == .tmux and (win.screen.width_pix == 0 or win.screen.height_pix == 0)) {
            return .{ fallback_cell_width, fallback_cell_height };
        }
        return .{
            try std.math.divCeil(u16, win.screen.width_pix, win.screen.width),
            try std.math.divCeil(u16, win.screen.height_pix, win.screen.height),
        };
    }

    /// Cells `img` covers at its natural size.
    pub fn cellSize(self: *const Graphics, win: vaxis.Window, img: vaxis.Image) !vaxis.Image.CellSize {
        if (self.* == .direct) return img.cellSize(win);
        const pix_per_col, const pix_per_row = try self.cellPixels(win);
        const cols = std.math.divCeil(u16, img.width, pix_per_col) catch 0;
        const rows = std.math.divCeil(u16, img.height, pix_per_row) catch 0;
        return .{
            .cols = @min(cols, win.width, Placeholders.max_cells),
            .rows = @min(rows, win.height, Placeholders.max_cells),
        };
    }

    /// Draw `img` filling `win` (sized by `cellSize`). `arena` must outlive
    /// the next render.
    pub fn draw(self: *Graphics, out: *std.Io.Writer, win: vaxis.Window, arena: std.mem.Allocator, img: vaxis.Image) !void {
        switch (self.*) {
            .direct => try img.draw(win, .{ .scale = .contain }),
            .tmux => |*t| {
                if (win.width == 0 or win.height == 0) return;
                const placement: Placement = .{ .id = img.id, .cols = win.width, .rows = win.height };
                if (t.placed == null or !std.meta.eql(t.placed.?, placement)) {
                    try Placeholders.placeVirtual(self.writer(out), img.id, win.width, win.height);
                    t.placed = placement;
                }
                try Placeholders.draw(win, arena, img.id);
            },
        }
    }
};

fn followingId(id: u32) u32 {
    return if (id >= max_id) 1 else id + 1;
}

/// Number of tmux layers between fancy-cat and kitty; 0 when not in tmux.
/// KITTY_TMUX_DEPTH overrides detection (0 disables the tmux path).
fn detectDepth(allocator: std.mem.Allocator) u8 {
    if (std.posix.getenv("KITTY_TMUX_DEPTH")) |v| {
        const depth = std.fmt.parseInt(u8, v, 10) catch return 0;
        return @min(depth, Passthrough.max_depth);
    }
    if (std.posix.getenv("TMUX") == null) return depthFrom(false, std.posix.getenv("TERM"), null);
    const client = clientTermname(allocator);
    defer if (client) |c| allocator.free(c);
    return depthFrom(true, null, client);
}

/// Inside tmux: one layer, plus one when the tmux client's terminal is itself
/// a multiplexer. Outside tmux: one layer when $TERM names a multiplexer, which
/// happens after ssh from a local tmux pane (ssh carries the local $TERM over).
fn depthFrom(in_tmux: bool, term: ?[]const u8, client_termname: ?[]const u8) u8 {
    if (in_tmux) return if (isMultiplexer(client_termname)) 2 else 1;
    return if (isMultiplexer(term)) 1 else 0;
}

// tmux-256color, or screen-256color where tmux falls back for hosts without that terminfo.
fn isMultiplexer(term: ?[]const u8) bool {
    const t = term orelse return false;
    return std.mem.startsWith(u8, t, "tmux") or std.mem.startsWith(u8, t, "screen");
}

fn clientTermname(allocator: std.mem.Allocator) ?[]u8 {
    var argv = [_][]const u8{ "tmux", "display-message", "-p", "#{client_termname}" };
    const result = std.process.Child.run(.{ .allocator = allocator, .argv = &argv }) catch return null;
    allocator.free(result.stderr);
    return result.stdout;
}

test "tmux depth from TMUX, TERM and the client terminal" {
    try std.testing.expectEqual(@as(u8, 0), depthFrom(false, "xterm-kitty", null));
    try std.testing.expectEqual(@as(u8, 0), depthFrom(false, null, null));
    try std.testing.expectEqual(@as(u8, 1), depthFrom(false, "tmux-256color", null));
    try std.testing.expectEqual(@as(u8, 1), depthFrom(false, "screen-256color", null));
    try std.testing.expectEqual(@as(u8, 1), depthFrom(true, "tmux-256color", "xterm-kitty\n"));
    try std.testing.expectEqual(@as(u8, 2), depthFrom(true, "tmux-256color", "tmux-256color\n"));
    try std.testing.expectEqual(@as(u8, 1), depthFrom(true, null, null));
}

test "image ids stay within the placeholder colour and skip 0" {
    try std.testing.expectEqual(@as(u32, 2), followingId(1));
    try std.testing.expectEqual(@as(u32, 1), followingId(max_id));
}

test {
    _ = Passthrough;
    _ = Placeholders;
}
