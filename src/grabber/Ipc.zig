//! Server-side handling of one IPC client session.
//!
//! Reads framed JSON messages, dispatches by `type`, writes back
//! `ok`/`error`/`warn` responses. Synchronous and single-threaded:
//! serve runs on the daemon's run loop, so every socket read and write
//! is time-bounded and a stalled client cannot block HID processing.

const std = @import("std");
const posix = std.posix;

const c = @import("c.zig");
const protocol = @import("grabber_protocol");

const log = std.log.scoped(.grabber_ipc);

/// How long one IPC read or write may block before the session is
/// dropped. Long enough for a local agent to push a full rule set,
/// short enough that a stalled client cannot park the run loop.
const client_io_timeout_ms: u32 = 5000;

fn setClientTimeouts(fd: posix.fd_t) !void {
    // timeval.usec must stay below one second: macOS rejects an
    // out-of-range value with EDOM instead of normalising it.
    const tv: std.c.timeval = .{
        .sec = @intCast(client_io_timeout_ms / std.time.ms_per_s),
        .usec = @intCast((client_io_timeout_ms % std.time.ms_per_s) * std.time.us_per_ms),
    };
    for ([_]u32{ std.c.SO.RCVTIMEO, std.c.SO.SNDTIMEO }) |opt| {
        if (std.c.setsockopt(fd, std.c.SOL.SOCKET, opt, &tv, @sizeOf(std.c.timeval)) != 0) {
            log.warn("setsockopt(opt={d}) failed — refusing the session", .{opt});
            return error.SetTimeoutFailed;
        }
    }
}

/// Read one length-prefixed frame into `buf`. Same framing as
/// protocol.readFrame, but on a raw fd: std.Io maps the EAGAIN that a
/// SO_RCVTIMEO read returns to a programmer-bug panic (Debug) or
/// error.Unexpected (Release), which would defeat the timeout instead
/// of reporting it.
fn readFrame(fd: posix.fd_t, buf: []u8) !usize {
    var len_bytes: [4]u8 = undefined;
    try recvExact(fd, &len_bytes);
    const len = std.mem.readInt(u32, &len_bytes, .big);
    if (len > protocol.max_frame_bytes) return error.FrameTooLarge;
    if (len > buf.len) return error.BufferTooSmall;
    try recvExact(fd, buf[0..len]);
    return @intCast(len);
}

fn recvExact(fd: posix.fd_t, buf: []u8) !void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = c.recv(fd, buf[off..].ptr, buf.len - off, 0);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n == 0) return error.EndOfStream;
        const errno = std.c._errno().*;
        if (errno == @backingInt(std.c.E.INTR)) continue;
        if (isTimeoutErrno(errno)) return error.Timeout;
        return error.ReadFailed;
    }
}

/// Serialize `value` and send it as one frame on a raw fd.
fn sendMessage(allocator: std.mem.Allocator, fd: posix.fd_t, value: anytype) !void {
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try protocol.writeMessage(&aw.writer, allocator, value);
    try sendAll(fd, aw.written());
}

fn sendAll(fd: posix.fd_t, bytes: []const u8) !void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = c.send(fd, bytes[off..].ptr, bytes.len - off, 0);
        if (n > 0) {
            off += @intCast(n);
            continue;
        }
        if (n == 0) return error.WriteFailed;
        const errno = std.c._errno().*;
        if (errno == @backingInt(std.c.E.INTR)) continue;
        if (isTimeoutErrno(errno)) return error.Timeout;
        return error.WriteFailed;
    }
}

/// macOS reports a SO_RCVTIMEO/SNDTIMEO expiry as EAGAIN on a socket;
/// accept ETIMEDOUT too so the mapping does not depend on that detail.
fn isTimeoutErrno(errno: c_int) bool {
    return errno == @backingInt(std.c.E.AGAIN) or errno == @backingInt(std.c.E.TIMEDOUT);
}

/// This grabber's build version, returned in the hello-ok reply so
/// `skhd --status` can show the running grabber's version over IPC.
const grabber_version = std.mem.trimEnd(u8, @embedFile("VERSION"), "\n\r\t ");

/// Owned (deep-copied) rules and remaps from one apply_rules
/// message. Caller takes ownership and is responsible for freeing
/// each Rule's hold_layer slice plus the rules and remaps slices
/// themselves (see `freeApplied` below).
pub const AppliedRules = struct {
    uid: u32,
    rules: []protocol.Rule,
    remaps: []protocol.Remap,
    /// Mirror of macOS's "Use F1, F2 … as standard function keys" pref
    /// (NSGlobalDomain `com.apple.keyboard.fnState`), read by the
    /// per-user agent and forwarded so the grabber can flip its F-row
    /// translation policy without doing a privileged prefs read itself.
    /// false = bare F-row → media keys (the OS default).
    fkeys_as_standard: bool = false,

    pub fn free(self: AppliedRules, allocator: std.mem.Allocator) void {
        for (self.rules) |r| {
            if (r.hold_layer) |l| allocator.free(l);
        }
        allocator.free(self.rules);
        allocator.free(self.remaps);
    }
};

/// Result of one client session.
pub const ServeResult = union(enum) {
    /// Client disconnected (sent bye, or closed) without leaving rules
    /// active. Caller should drop the connection.
    closed,
    /// Client sent apply_rules with at least one rule. Caller takes
    /// ownership of the parsed rules + remaps and the live socket;
    /// keeping the socket open lets the grabber detect agent death
    /// via EOS and tear down that subscription's rules.
    rules_applied: AppliedRules,
};

/// Single typed envelope for everything the agent can send. All
/// payload fields are optional so the same parse handles hello /
/// apply_rules / bye in one pass — `type` selects which fields the
/// handler consults. Slices borrow from the parse arena and must be
/// deep-copied if they need to outlive the parse.
const Inbound = struct {
    type: []const u8,
    uid: ?u32 = null,
    version: ?u32 = null,
    rules: ?[]const protocol.Rule = null,
    remaps: ?[]const protocol.Remap = null,
    /// See AppliedRules.fkeys_as_standard. Optional so older agents
    /// (without the field) still parse — they get the OS default.
    fkeys_as_standard: ?bool = null,
};

pub fn serve(allocator: std.mem.Allocator, stream: std.Io.net.Stream) !ServeResult {
    const fd = stream.socket.handle;

    // The trusted identity is the kernel's, not the hello payload's. The
    // listening socket is mode 0666 so several local users can connect,
    // and anyone who can connect can put any number in hello.uid. Ask the
    // kernel who is actually on the other end before trusting a message;
    // a lookup failure closes the session (fail closed).
    const peer_uid = peerUid(fd) catch |err| {
        log.warn("peer uid lookup failed: {s} — closing session", .{@errorName(err)});
        return err;
    };

    // This runs inline on the daemon's run loop, so a connected client
    // that goes silent mid-frame (or never reads its reply) must not be
    // able to block HID processing. Bound both directions.
    try setClientTimeouts(fd);

    // Per-session state: the protocol expects hello first; record the
    // client uid for subsequent messages and reject anything else
    // before hello.
    var client_uid: ?u32 = null;

    // Match protocol.max_frame_bytes so the server accepts every frame
    // the shared protocol declares valid.
    var buf: [protocol.max_frame_bytes]u8 = undefined;

    while (true) {
        const n = readFrame(fd, &buf) catch |err| switch (err) {
            error.EndOfStream => return .closed, // peer closed; end of session
            error.Timeout => {
                log.warn("client read timed out — closing session", .{});
                return .closed;
            },
            else => return err,
        };

        var parsed = std.json.parseFromSlice(Inbound, allocator, buf[0..n], .{
            .ignore_unknown_fields = true,
        }) catch |err| {
            try sendError(allocator, fd, "bad_json", @errorName(err));
            return err;
        };
        defer parsed.deinit();

        const msg = parsed.value;
        const kind = msg.type;

        if (std.mem.eql(u8, kind, "hello")) {
            client_uid = try handleHello(allocator, fd, msg, peer_uid);
        } else if (std.mem.eql(u8, kind, "apply_rules")) {
            if (client_uid == null) {
                try sendError(allocator, fd, "no_hello", "send hello before apply_rules");
                return error.ProtocolViolation;
            }
            const applied = try handleApplyRules(allocator, fd, msg, client_uid.?);
            if (applied) |a| {
                // Hand the parsed rules back to the daemon along with
                // ownership of the connection. The daemon turns this
                // into a Subscription it can later GC when the socket
                // goes EOS.
                return .{ .rules_applied = a };
            }
            // Empty apply_rules clears the rule set. Continue
            // handling further messages on the same connection.
        } else if (std.mem.eql(u8, kind, "bye")) {
            try sendOk(allocator, fd);
            return .closed;
        } else {
            try sendError(allocator, fd, "unknown_type", kind);
            return error.UnknownMessageType;
        }
    }
}

fn handleHello(allocator: std.mem.Allocator, fd: posix.fd_t, msg: Inbound, peer_uid: u32) !u32 {
    const uid = msg.uid orelse {
        try sendError(allocator, fd, "bad_hello", "missing 'uid'");
        return error.BadHello;
    };
    if (!uidMatches(peer_uid, uid)) {
        // A claimed uid that disagrees with the kernel's is an attempt to
        // act as another user against a root daemon. Refuse before any
        // state (including the session uid) is set from the message.
        try sendError(allocator, fd, "uid_mismatch", "hello uid does not match the connecting user");
        return error.UidMismatch;
    }
    const version = msg.version orelse {
        try sendError(allocator, fd, "bad_hello", "missing 'version'");
        return error.BadHello;
    };
    if (version != protocol.protocol_version) {
        try sendError(allocator, fd, "version_mismatch", "agent and grabber differ on protocol version");
        return error.VersionMismatch;
    }
    log.info("hello from uid={d} version={d}", .{ uid, version });
    // Reply ok with our build version so the status path can read the
    // running grabber's version (extra field; older agents ignore it).
    try sendMessage(allocator, fd, .{ .type = "ok", .grabber_version = grabber_version });
    // Return the kernel-verified uid, not the (now equal) claimed one.
    return peer_uid;
}

/// Validate the apply_rules payload, deep-copy rules+remaps so they
/// outlive the parse arena, and return them as an `AppliedRules`. On
/// an empty payload (no rules, no remaps) returns null — the caller
/// keeps the connection open and waits for the next message.
fn handleApplyRules(
    allocator: std.mem.Allocator,
    fd: posix.fd_t,
    msg: Inbound,
    uid: u32,
) !?AppliedRules {
    const rules = msg.rules orelse {
        try sendError(allocator, fd, "bad_apply", "missing 'rules'");
        return error.BadApply;
    };
    const remaps = msg.remaps orelse &[_]protocol.Remap{};

    const fkeys_as_standard = msg.fkeys_as_standard orelse false;

    log.info("apply_rules uid={d} rules={d} remaps={d} fkeys_as_standard={}", .{ uid, rules.len, remaps.len, fkeys_as_standard });
    for (rules, 0..) |r, i| {
        log.info(
            "  rule[{d}]: src=0x{X:0>2} tap=0x{X:0>2} hold=0x{X:0>2} timeout={d}ms perm={} hokp={} retro={}",
            .{ i, r.src_usage, r.tap_usage, r.hold_usage, r.timeout_ms, r.permissive_hold, r.hold_on_other_key_press, r.retro_tap },
        );
        if (r.device) |d| {
            log.info("    device: vendor=0x{X:0>4} product=0x{X:0>4}", .{ d.vendor, d.product });
        }
    }
    for (remaps, 0..) |r, i| {
        log.info(
            "  remap[{d}]: src=0x{X:0>2} → dst=0x{X:0>2} on vendor=0x{X:0>4} product=0x{X:0>4}",
            .{ i, r.src_usage, r.dst_usage, r.device.vendor, r.device.product },
        );
    }

    try sendOk(allocator, fd);

    if (rules.len == 0 and remaps.len == 0) return null;

    // Deep-copy out of the JSON arena so the result outlives this
    // function. Caller frees via AppliedRules.free.
    const owned_rules = try allocator.alloc(protocol.Rule, rules.len);
    errdefer allocator.free(owned_rules);
    var i: usize = 0;
    errdefer while (i > 0) : (i -= 1) {
        if (owned_rules[i - 1].hold_layer) |l| allocator.free(l);
    };
    for (rules) |r| {
        var copy = r;
        if (r.hold_layer) |l| copy.hold_layer = try allocator.dupe(u8, l);
        owned_rules[i] = copy;
        i += 1;
    }

    const owned_remaps = try allocator.alloc(protocol.Remap, remaps.len);
    errdefer allocator.free(owned_remaps);
    @memcpy(owned_remaps, remaps);

    return .{
        .uid = uid,
        .rules = owned_rules,
        .remaps = owned_remaps,
        .fkeys_as_standard = fkeys_as_standard,
    };
}

fn sendOk(allocator: std.mem.Allocator, fd: posix.fd_t) !void {
    try sendMessage(allocator, fd, .{ .type = "ok" });
}

fn sendError(allocator: std.mem.Allocator, fd: posix.fd_t, code: []const u8, message: []const u8) !void {
    log.warn("error: code={s} message={s}", .{ code, message });
    try sendMessage(allocator, fd, .{
        .type = "error",
        .code = code,
        .message = message,
    });
}

/// Effective uid of the process on the other end of a connected Unix
/// socket, as reported by the kernel (getpeereid(2)).
fn peerUid(fd: posix.fd_t) !u32 {
    var euid: std.c.uid_t = 0;
    var egid: std.c.gid_t = 0;
    if (c.getpeereid(fd, &euid, &egid) != 0) return error.PeerUidUnavailable;
    return @intCast(euid);
}

/// A hello may only name the user the kernel says opened the socket.
fn uidMatches(peer_uid: u32, claimed_uid: u32) bool {
    return peer_uid == claimed_uid;
}

test "peer uid comes from the kernel and must match hello" {
    var fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    const uid = try peerUid(fds[1]);
    try std.testing.expectEqual(@as(u32, @intCast(std.c.getuid())), uid);
    try std.testing.expect(uidMatches(uid, uid));
    try std.testing.expect(!uidMatches(uid, uid + 1));
    // Not a connected socket: fail closed rather than guessing a uid.
    try std.testing.expectError(error.PeerUidUnavailable, peerUid(-1));
}
test "frames round-trip over a socket with timeouts set" {
    var fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);
    try setClientTimeouts(fds[0]);
    try setClientTimeouts(fds[1]);

    try sendMessage(std.testing.allocator, fds[0], .{ .type = "ok" });

    var buf: [protocol.max_frame_bytes]u8 = undefined;
    const n = try readFrame(fds[1], &buf);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, buf[0..n], .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("ok", parsed.value.object.get("type").?.string);
}

test "a silent peer times out instead of blocking" {
    var fds: [2]posix.fd_t = undefined;
    try std.testing.expectEqual(0, std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &fds));
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    // Short timeout: the peer sends nothing, so the read must report
    // Timeout rather than block forever.
    const tv: std.c.timeval = .{ .sec = 0, .usec = 20 * std.time.us_per_ms };
    try std.testing.expectEqual(0, std.c.setsockopt(fds[1], std.c.SOL.SOCKET, std.c.SO.RCVTIMEO, &tv, @sizeOf(std.c.timeval)));

    var buf: [16]u8 = undefined;
    try std.testing.expectError(error.Timeout, readFrame(fds[1], &buf));
}
