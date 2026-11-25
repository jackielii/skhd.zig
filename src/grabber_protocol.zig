//! Shared types and framing for the user-agent ↔ system-grabber IPC.
//!
//! Wire format: 4-byte big-endian length prefix, then a JSON object body.
//! Each message has a `type` field; payload fields depend on the type.

const std = @import("std");

/// Default socket path the grabber listens on. Override with --socket-path
/// for development runs without root.
pub const default_socket_path = "/var/run/skhd/grabber.sock";

/// Protocol version exchanged in `hello`. Bump when wire format changes
/// in a non-backwards-compatible way.
pub const protocol_version: u32 = 2;

/// Maximum size of a single framed message body (1 MiB). Guards against
/// runaway frames on a misbehaving peer.
pub const max_frame_bytes: usize = 1 * 1024 * 1024;

/// Vendor ID the grabber's virtual keyboard registers with (Apple).
/// macOS only applies its fn-key translation (fn+arrows → page
/// up/down/home/end, fn+delete → forward delete, globe shortcuts) to
/// keyboards it recognises as Apple's, so the virtual keyboard poses as
/// an Apple Aluminum USB Keyboard (A1243) — the same identity
/// Karabiner-Elements has used since 15.1.0.
pub const virtual_keyboard_vendor: u32 = 0x05AC;

/// Physical layout of the grabber's virtual keyboard, from
/// `.keyboard_type` in skhdrc. macOS derives the layout from the
/// product ID, so each type maps to the matching A1243 variant. The
/// wrong type swaps the two keys ISO adds/moves (§/± and `/~) and
/// leaves the JIS-only keys (英数, かな, ¥, _) dead.
///
/// Serialized by name ("ansi" / "iso" / "jis") in `apply_rules`.
pub const KeyboardType = enum {
    ansi,
    iso,
    jis,

    pub fn productId(self: KeyboardType) u32 {
        return switch (self) {
            .ansi => 0x024F,
            .iso => 0x0250,
            .jis => 0x0251,
        };
    }

    pub fn fromString(s: []const u8) ?KeyboardType {
        return std.meta.stringToEnum(KeyboardType, s);
    }
};

/// Transports a physical keyboard carrying the virtual keyboard's IDs
/// can report: the A1243 itself is USB, and third-party boards that
/// borrow its IDs for Mac compatibility (Keychron and others) also
/// connect over Bluetooth, which macOS reports under any of three
/// spellings. The virtual keyboard exposes no Transport property at
/// all, so requiring one of these is what tells the real device apart
/// from the virtual keyboard wearing its IDs.
pub const virtual_keyboard_real_transports = [_][:0]const u8{
    "USB",
    "Bluetooth",
    "BluetoothLowEnergy",
    "Bluetooth Low Energy",
};

/// True when (vendor, product) is an identity the virtual keyboard can
/// take. A matcher built from these IDs alone would also match the
/// virtual keyboard — seizing it feeds the grabber its own output — so
/// every such matcher must additionally require a real transport
/// (`virtual_keyboard_real_transports`).
pub fn isVirtualKeyboardId(vendor: u32, product: u32) bool {
    if (vendor != virtual_keyboard_vendor) return false;
    for (std.enums.values(KeyboardType)) |t| {
        if (product == t.productId()) return true;
    }
    return false;
}

/// One device matcher. Both fields must match to apply the rule. If
/// omitted (null), the rule applies to all keyboards.
pub const Device = struct {
    vendor: u32,
    product: u32,
};

/// HID-level colon-form remap (`.remap X [device d] : Y`). Forwarded
/// to the grabber so it can rewrite the source usage before tap-hold
/// processing — `kIOHIDOptionsTypeSeizeDevice` bypasses the IOHIDLib
/// UserKeyMapping that hidutil sets, so colon-form rules can't reach
/// seized devices through hidutil alone.
pub const Remap = struct {
    src_usage: u32,
    dst_usage: u32,
    /// Device filter; required (the agent's parser rejects global
    /// remaps).
    device: Device,
};

/// A single tap-hold remap rule. Wire-stable: don't reorder/rename
/// without bumping protocol_version.
///
/// Hold action is one of:
/// - `hold_usage > 0`: emit that HID usage on hold (modifier-style),
/// - `hold_layer != null`: switch the agent into that mode while held.
///
/// Exactly one must be set; both forms are mutually exclusive. This
/// matches `.remap … { hold: <hid-key> | <mode_name> }` in the config.
pub const Rule = struct {
    /// HID usage of the source key on usage page 0x07 (e.g. 0x39 for
    /// caps_lock).
    src_usage: u32,
    /// HID usage emitted on tap.
    tap_usage: u32,
    /// HID usage emitted on hold. Zero when `hold_layer` is set.
    hold_usage: u32 = 0,
    /// Mode name to push on hold; null when `hold_usage` is set.
    /// Owned by the wire payload's arena (parsed-from-JSON lifetime).
    hold_layer: ?[]const u8 = null,
    /// Optional device filter; null means "all keyboards".
    device: ?Device = null,
    /// Tap-hold timeout in milliseconds.
    timeout_ms: u32 = 200,
    /// QMK permissive_hold semantics.
    permissive_hold: bool = false,
    /// QMK hold_on_other_key_press semantics.
    hold_on_other_key_press: bool = false,
    /// QMK retro_tap semantics.
    retro_tap: bool = false,
};

/// Read one length-prefixed frame into `buf`. Returns the body length on
/// success. Errors if peer closed cleanly (EndOfStream) or sent a frame
/// larger than the caller-supplied buffer / `max_frame_bytes`.
pub fn readFrame(reader: *std.Io.Reader, buf: []u8) !usize {
    var len_bytes: [4]u8 = undefined;
    try reader.readSliceAll(&len_bytes);
    const len = std.mem.readInt(u32, &len_bytes, .big);
    if (len > max_frame_bytes) return error.FrameTooLarge;
    if (len > buf.len) return error.BufferTooSmall;
    try reader.readSliceAll(buf[0..len]);
    return @intCast(len);
}

/// Write one length-prefixed frame.
pub fn writeFrame(writer: *std.Io.Writer, body: []const u8) !void {
    if (body.len > max_frame_bytes) return error.FrameTooLarge;
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(body.len), .big);
    try writer.writeAll(&len_bytes);
    try writer.writeAll(body);
}

/// Serialize an arbitrary value to JSON and send it as one framed
/// message. Caller passes an anonymous struct literal that includes a
/// `type` field — the value is serialized verbatim so callers control
/// the wire shape.
pub fn writeMessage(writer: *std.Io.Writer, allocator: std.mem.Allocator, value: anytype) !void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try std.json.Stringify.value(value, .{}, &aw.writer);
    try writeFrame(writer, aw.written());
}

test "KeyboardType: product IDs and names" {
    try std.testing.expectEqual(@as(u32, 0x024F), KeyboardType.ansi.productId());
    try std.testing.expectEqual(@as(u32, 0x0250), KeyboardType.iso.productId());
    try std.testing.expectEqual(@as(u32, 0x0251), KeyboardType.jis.productId());
    try std.testing.expectEqual(@as(?KeyboardType, .iso), KeyboardType.fromString("iso"));
    try std.testing.expectEqual(@as(?KeyboardType, null), KeyboardType.fromString("ISO"));
    try std.testing.expectEqual(@as(?KeyboardType, null), KeyboardType.fromString("qwerty"));
}

test "isVirtualKeyboardId: only the three A1243 variants" {
    try std.testing.expect(isVirtualKeyboardId(0x05AC, 0x024F));
    try std.testing.expect(isVirtualKeyboardId(0x05AC, 0x0250));
    try std.testing.expect(isVirtualKeyboardId(0x05AC, 0x0251));
    // Other Apple keyboards (built-in, Magic Keyboard) are unaffected.
    try std.testing.expect(!isVirtualKeyboardId(0x05AC, 0x0342));
    try std.testing.expect(!isVirtualKeyboardId(0x05AC, 0x0321));
    // Same product number under another vendor is someone else's device.
    try std.testing.expect(!isVirtualKeyboardId(0x046D, 0x024F));
    try std.testing.expect(!isVirtualKeyboardId(0, 0));
}

test "frame round-trip" {
    var pipe_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&pipe_buf);
    try writeFrame(&w, "hello world");

    var r = std.Io.Reader.fixed(w.buffered());
    var read_buf: [256]u8 = undefined;
    const n = try readFrame(&r, &read_buf);
    try std.testing.expectEqualStrings("hello world", read_buf[0..n]);
}

test "writeMessage produces parseable JSON" {
    var pipe_buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&pipe_buf);

    try writeMessage(&w, std.testing.allocator, .{
        .@"type" = "hello",
        .uid = @as(u32, 501),
        .version = protocol_version,
    });

    var r = std.Io.Reader.fixed(w.buffered());
    var read_buf: [256]u8 = undefined;
    const n = try readFrame(&r, &read_buf);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, read_buf[0..n], .{});
    defer parsed.deinit();

    const obj = parsed.value.object;
    try std.testing.expectEqualStrings("hello", obj.get("type").?.string);
    try std.testing.expectEqual(@as(i64, 501), obj.get("uid").?.integer);
}
