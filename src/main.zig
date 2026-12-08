const std = @import("std");
const builtin = @import("builtin");
const track_alloc = @import("build_options").track_alloc;

const c = @import("c.zig");
const DeviceCheck = @import("DeviceCheck.zig");
const grabber_cli = @import("grabber_cli.zig");
const grabber_protocol = @import("grabber_protocol");
const service = @import("service.zig");
const Skhd = @import("skhd.zig");
const synthesize = @import("synthesize.zig");
const TrackingAllocator = @import("TrackingAllocator.zig");
const utils = @import("utils.zig");

const version = std.mem.trimEnd(u8, @embedFile("VERSION"), "\n\r\t ");
const log = std.log.scoped(.main);

/// Build-mode-aware log level: full debug locally, info in safe
/// release builds (so production daemons keep their session-start
/// marker, watchdog notices, etc.), warn-only in fast/small release
/// builds where the noise floor matters and we don't want info
/// chatter in user terminals. Mirrors the policy used by skhd-grabber.
pub const std_options: std.Options = .{
    .log_level = switch (builtin.mode) {
        .debug => .debug,
        .safe => .info,
        .fast, .small => .warn,
    },
};

pub fn main(init: std.process.Init) !void {
    // Zig 0.16 wires the gpa, arena, and io for us through `init`.
    // The debug allocator (with leak checking) is set up by start.zig in
    // Debug/ReleaseSafe builds; ReleaseFast/Small uses smp_allocator.
    const base_gpa = init.gpa;
    const io = init.io;
    const arena = init.arena.allocator();

    // Set up tracking allocator if enabled at compile time
    var tracker: if (track_alloc) TrackingAllocator else void = undefined;
    const gpa = if (comptime track_alloc) blk: {
        tracker = try TrackingAllocator.init(base_gpa, io);

        std.debug.print("=== Allocation Logging Enabled ===\n", .{});
        std.debug.print("All allocations and deallocations will be logged.\n\n", .{});

        break :blk tracker.allocator();
    } else base_gpa;

    // SMAppService agents can start without the usual login environment.
    // Populate the identity variables that config discovery, daemon logging,
    // and PID-file naming rely on from the current user's passwd record.
    ensureUserEnvironment();

    defer if (comptime track_alloc) {
        std.debug.print("\n=== Final Allocation Report ===\n", .{});
        var stderr_buf: [4096]u8 = undefined;
        var stderr_w = std.Io.File.stderr().writer(io, &stderr_buf);
        tracker.printReport(io, &stderr_w.interface) catch {};
        stderr_w.interface.flush() catch {};
        tracker.deinit();
    };

    // Parse command line arguments. Args are owned by the process arena;
    // no separate free needed.
    const args = try init.minimal.args.toSlice(arena);

    var config_file: ?[]const u8 = null;
    var verbose = false;
    var observe_mode = false;
    var no_hotload = false;
    var profile = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-c") or std.mem.eql(u8, args[i], "--config")) {
            if (i + 1 < args.len) {
                i += 1;
                config_file = args[i];
            } else {
                std.debug.print("Error: --config requires a file path\n", .{});
                return;
            }
        } else if (std.mem.eql(u8, args[i], "-V") or std.mem.eql(u8, args[i], "--verbose")) {
            verbose = true;
        } else if (std.mem.eql(u8, args[i], "-o") or std.mem.eql(u8, args[i], "--observe")) {
            observe_mode = true;
        } else if (std.mem.eql(u8, args[i], "-v") or std.mem.eql(u8, args[i], "--version")) {
            std.debug.print("skhd.zig v{s}\n", .{version});
            return;
        } else if (std.mem.eql(u8, args[i], "-k") or std.mem.eql(u8, args[i], "--key")) {
            if (i + 1 < args.len) {
                i += 1;
                // synthesizeKey has already printed the diagnostic; exit
                // non-zero without a Zig backtrace, which is noise to a user
                // who simply mistyped a keyspec.
                synthesize.synthesizeKey(gpa, io, args[i]) catch |err| {
                    if (err == error.InvalidKeySpec) std.process.exit(1);
                    return err;
                };
                return;
            } else {
                std.debug.print("Error: --key requires a key string\n", .{});
                return;
            }
        } else if (std.mem.eql(u8, args[i], "-t") or std.mem.eql(u8, args[i], "--text")) {
            if (i + 1 < args.len) {
                i += 1;
                try synthesize.synthesizeText(gpa, io, args[i]);
                return;
            } else {
                std.debug.print("Error: --text requires a text string\n", .{});
                return;
            }
        } else if (std.mem.eql(u8, args[i], "--list-devices")) {
            try DeviceCheck.printKeyboardList(gpa);
            return;
        } else if (std.mem.eql(u8, args[i], "--help")) {
            printHelp();
            return;
        } else if (std.mem.eql(u8, args[i], "--install-service")) {
            try service.installService(gpa, io);
            try maybeInstallGrabber(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "--uninstall-service")) {
            try service.uninstallService(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "--start-service")) {
            // Idempotent "make sure skhd is set up and running" entry point.
            // Mirrors --install-service: register the agent with BTM, then
            // smart-prompt for the system grabber if the user's config
            // needs it. Safe to re-run anytime; this is the single command
            // we point users at when something seems off.
            try service.installService(gpa, io);
            try maybeInstallGrabber(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "--stop-service")) {
            try service.stopService(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "--restart-service")) {
            try service.restartService(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], service.check_im_flag)) {
            // Internal: spawned by --status with TCC responsibility
            // disclaimed, so this checks skhd's own grant.
            std.process.exit(service.exitCodeForInputMonitoring(service.checkInputMonitoringAccess()));
        } else if (std.mem.eql(u8, args[i], "--status")) {
            try service.checkServiceStatus(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "-r") or std.mem.eql(u8, args[i], "--reload")) {
            try service.reloadConfig(gpa, io);
            return;
        } else if (std.mem.eql(u8, args[i], "-h") or std.mem.eql(u8, args[i], "--no-hotload")) {
            no_hotload = true;
        } else if (std.mem.eql(u8, args[i], "-P") or std.mem.eql(u8, args[i], "--profile")) {
            profile = true;
        } else if (std.mem.eql(u8, args[i], "--install-grabber")) {
            grabber_cli.installGrabber(gpa, io) catch |err| exitWithError("--install-grabber", err);
            return;
        } else if (std.mem.eql(u8, args[i], "--install-dext")) {
            grabber_cli.installDext(gpa, io) catch |err| exitWithError("--install-dext", err);
            return;
        } else if (std.mem.eql(u8, args[i], "--uninstall-grabber")) {
            grabber_cli.uninstallGrabber(gpa, io) catch |err| exitWithError("--uninstall-grabber", err);
            return;
        } else if (std.mem.eql(u8, args[i], "--grabber-status")) {
            const path = consumeOptionalPath(args, &i) orelse grabber_protocol.default_socket_path;
            grabber_cli.grabberStatus(gpa, io, path) catch |err| exitWithError("--grabber-status", err);
            return;
        } else if (std.mem.eql(u8, args[i], "--grabber-test-rule")) {
            const path = consumeOptionalPath(args, &i) orelse grabber_protocol.default_socket_path;
            grabber_cli.grabberTestRule(gpa, io, path) catch |err| exitWithError("--grabber-test-rule", err);
            return;
        } else {
            // A typo must not silently daemonize: `skhd --typo` used to fall
            // through and start (or replace) the hotkey daemon with default
            // settings, which looks like the daemon ignoring its flags.
            std.debug.print("Error: unrecognized argument '{s}'\n\n", .{args[i]});
            printHelp();
            std.process.exit(1);
        }
    }

    if (observe_mode) {
        const echo = @import("echo.zig").echo;
        try echo(io);
        return;
    }

    // Resolve config file path
    const resolved_config_file = if (config_file) |cf|
        try gpa.dupe(u8, cf)
    else
        try utils.getConfigFile(gpa, io, "skhdrc");
    defer gpa.free(resolved_config_file);

    // Check if another instance is already running
    if (!verbose) { // Only check in service mode
        if (try service.readPidFile(gpa, io)) |pid| {
            if (service.isProcessRunning(pid)) {
                std.debug.print("skhd is already running (PID {d})\n", .{pid});
                return;
            } else {
                // Clean up stale PID file
                service.removePidFile(gpa, io);
            }
        }
    }

    // Write PID file. Only the daemon owns it: a foreground `-V` run used to
    // overwrite the running agent's PID file, so `--reload` then signaled the
    // foreground process (which ignores nothing but isn't the daemon).
    if (!verbose) {
        try service.writePidFile(gpa, io);
    }
    defer if (!verbose) service.removePidFile(gpa, io);

    // Capture stderr to ~/Library/Logs/skhd.log when launched as a daemon
    // (SMAppService wires stderr to /dev/null). Skipped for `-V` so verbose
    // runs always print to the invoking terminal/pipe, even if launchd
    // somehow set XPC_SERVICE_NAME.
    if (!verbose) {
        redirectDaemonStderr(gpa);
    }
    logSessionStart(io);
    inheritUserPath(gpa, io);

    // Initialize and run skhd
    var skhd = try Skhd.init(gpa, io, resolved_config_file, verbose, profile);
    defer skhd.deinit();

    applyConfigPaths(gpa, skhd.mappings.paths.items);

    if (verbose) {
        log.info("Using config file: {s}", .{resolved_config_file});
        if (no_hotload) {
            log.info("Hot reload disabled", .{});
        } else {
            log.info("Hot reload enabled", .{});
        }
        if (profile) {
            log.info("Profiling enabled", .{});
        }
    }

    // Pass the hotload flag to run
    skhd.run(!no_hotload) catch {};
}

fn ensureUserEnvironment() void {
    const need_home = utils.getenv("HOME") == null;
    const need_user = utils.getenv("USER") == null;
    if (!need_home and !need_user) return;

    const pw = c.getpwuid(c.getuid()) orelse return;
    if (need_home) {
        if (pw.*.pw_dir) |home| _ = c.setenv("HOME", home, 0);
    }
    if (need_user) {
        if (pw.*.pw_name) |user| _ = c.setenv("USER", user, 0);
    }
}

/// Print the error name and exit non-zero. Used by grabber CLI commands
/// so the user sees *what* failed instead of a silent exit-1 — the bare
/// `catch std.process.exit(1)` form leaves users staring at a half-finished
/// install with no diagnostic, which is exactly how the v0.1.0
/// install-grabber bootstrap-race bug went undetected.
fn exitWithError(flag: []const u8, err: anyerror) noreturn {
    std.debug.print("{s} failed: {s}\n", .{ flag, @errorName(err) });
    std.process.exit(1);
}

/// Consume the next CLI arg as an optional value if it doesn't look
/// like a new flag. Returns null and leaves the index alone otherwise.
/// Used by --grabber-status / --grabber-test-rule which take an
/// optional `<socket-path>` after the flag.
fn consumeOptionalPath(args: []const [:0]const u8, i: *usize) ?[]const u8 {
    if (i.* + 1 >= args.len) return null;
    const next = args[i.* + 1];
    if (next.len > 0 and next[0] == '-') return null;
    i.* += 1;
    return next;
}

/// True iff this process was spawned by launchd as an XPC service /
/// LaunchAgent. The XPC framework sets `XPC_SERVICE_NAME` to the placeholder
/// "0" for normal user-shell processes (so it's almost always *set* — the
/// classic null-check is too loose); launchd overrides it with the real
/// service label (e.g. `com.jackielii.skhd`) only for actual services.
pub fn isLaunchdManaged() bool {
    const name = @import("utils.zig").getenv("XPC_SERVICE_NAME") orelse return false;
    return !std.mem.eql(u8, name, "0");
}

/// Redirect stderr to ~/Library/Logs/skhd.log when running under
/// SMAppService — the LaunchAgent.plist doesn't set StandardErrorPath, so
/// the daemon's stderr is /dev/null and every log.err / log.info is
/// silently dropped. Foreground runs (terminal or `zig build` subprocess)
/// keep stderr untouched so logs reach the user's terminal. `-V` always
/// forces no-redirect — verbose mode is for humans watching the output
/// live, never for log-file capture.
///
/// Detection signal: `XPC_SERVICE_NAME` is injected by launchd into every
/// service it spawns. It's absent for direct CLI invocations and for
/// processes started through `zig build`'s subprocess pipe — so it's a
/// stricter "am I really a daemon" test than isatty(2), which gets fooled
/// by the build system's stderr pipe.
fn redirectDaemonStderr(allocator: std.mem.Allocator) void {
    if (!isLaunchdManaged()) return;

    const home = @import("utils.zig").getenv("HOME") orelse return;
    const path = std.fmt.allocPrintSentinel(allocator, "{s}/Library/Logs/skhd.log", .{home}, 0) catch return;
    defer allocator.free(path);

    const fd = c.open(path.ptr, c.O_WRONLY | c.O_CREAT | c.O_APPEND, @as(c_int, 0o644));
    if (fd < 0) return;
    defer _ = c.close(fd);

    _ = c.dup2(fd, 2);
}

/// Mark the start of a new session in the log so it's easy to find where the
/// current run begins after a respawn. Single line, ISO-8601 UTC timestamp,
/// version, and PID.
fn logSessionStart(io: std.Io) void {
    const ts_ns = std.Io.Clock.Timestamp.now(io, .real).raw.nanoseconds;
    const ts_secs: i64 = @intCast(@divTrunc(ts_ns, std.time.ns_per_s));
    if (ts_secs < 0) return;

    const epoch_secs = std.time.epoch.EpochSeconds{ .secs = @intCast(ts_secs) };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();

    log.info("=== skhd {s} started at {d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z (PID {d}) ===", .{
        version,
        @as(u32, year_day.year),
        @backingInt(month_day.month),
        @as(u32, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        @as(i32, @intCast(std.c.getpid())),
    });
}

/// Resolve the user's login shell. Prefers `SHELL` env (the shell the user is
/// actively using — terminal apps may override pw_shell), then falls back to
/// `getpwuid(getuid()).pw_shell` from Open Directory. The pw_shell fallback is
/// what fixes #36: under SMAppService, SHELL can be unset, so the previous
/// implementation silently bailed out. pw_shell is the same source `login(1)`
/// uses and is reliable under launchd.
fn detectLoginShell(allocator: std.mem.Allocator) ?[:0]const u8 {
    if (@import("utils.zig").getenv("SHELL")) |shell| {
        if (shell.len > 0) return allocator.dupeSentinel(u8, shell, 0) catch null;
    }
    if (c.getpwuid(c.getuid())) |pw| {
        if (pw.*.pw_shell) |shell_ptr| {
            const slice = std.mem.sliceTo(shell_ptr, 0);
            if (slice.len > 0) return allocator.dupeSentinel(u8, slice, 0) catch null;
        }
    }
    return null;
}

/// Capture PATH using a shell-specific invocation. `-i` is dropped on every
/// shell because interactive init under launchd's no-tty environment is the
/// main source of failures: zsh's `compinit` writes warnings to stdout, fish
/// prompts that probe terminal capabilities can hang, and rc files commonly
/// assume `read`/colorized output works. PATH belongs in profile/login files
/// anyway, which `-l` (or fish's always-sourced `config.fish`) covers.
///
/// Returns the trimmed colon-joined PATH on success, null on any failure
/// (with the failure logged at warn level so it survives in the daemon log).
fn capturePath(allocator: std.mem.Allocator, io: std.Io, shell_path: []const u8) ?[]u8 {
    const shell_name = std.fs.path.basename(shell_path);

    // fish stores PATH as a list and `printenv PATH` prints it
    // space-separated. `string join : $PATH` gives the colon-joined form
    // every other tool expects. fish always sources `config.fish` and
    // `conf.d/*.fish`, so no `-l` flag is needed.
    const argv: []const []const u8 = if (std.mem.eql(u8, shell_name, "fish"))
        &.{ shell_path, "-c", "string join : $PATH" }
    else
        &.{ shell_path, "-lc", "printenv PATH" };

    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(64 * 1024),
    }) catch |err| {
        log.warn("PATH capture: run {s} failed: {s}", .{ shell_path, @errorName(err) });
        return null;
    };
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);

    if (result.term != .exited or result.term.exited != 0) {
        log.warn("PATH capture: {s} exited abnormally: {any}", .{ shell_path, result.term });
        return null;
    }

    const trimmed = std.mem.trim(u8, result.stdout, " \r\n\t");
    if (trimmed.len == 0) {
        log.warn("PATH capture: {s} returned empty PATH", .{shell_path});
        return null;
    }

    return allocator.dupe(u8, trimmed) catch null;
}

/// Augment PATH from the user's login shell so commands launched by hotkeys
/// resolve the same as they do in a terminal. launchd starts services with a
/// minimal `PATH=/usr/bin:/bin:/usr/sbin:/sbin` that excludes Homebrew
/// (`/opt/homebrew/bin`, `/usr/local/bin`), `~/.local/bin`, and similar — so
/// commands like `yabai` or `jq` referenced bare in skhdrc fail to exec.
/// This is the same problem (and same fix) GUI editors like VS Code solve.
fn inheritUserPath(allocator: std.mem.Allocator, io: std.Io) void {
    const shell = detectLoginShell(allocator) orelse {
        log.warn("PATH inheritance: no login shell (SHELL unset and getpwuid failed)", .{});
        return;
    };
    defer allocator.free(shell);

    const captured = capturePath(allocator, io, shell) orelse return;
    defer allocator.free(captured);

    const path_z = allocator.dupeSentinel(u8, captured, 0) catch return;
    defer allocator.free(path_z);

    if (c.setenv("PATH", path_z.ptr, 1) != 0) {
        log.warn("PATH inheritance: setenv failed", .{});
        return;
    }
    log.info("PATH inherited from {s}: {s}", .{ shell, captured });
}

/// Prepend `.path` directive entries to PATH. Called after inheritUserPath so
/// the layering is:
///   `<.path entries, in declaration order> : <inherited PATH>`
/// Explicit user entries take precedence over what shell inheritance found,
/// which matters for tool-version-managers (mise/asdf shims) where the user
/// wants the shim dir resolved before any system tool of the same name.
fn applyConfigPaths(allocator: std.mem.Allocator, entries: []const []const u8) void {
    if (entries.len == 0) return;

    const current = @import("utils.zig").getenv("PATH") orelse "";

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    for (entries) |entry| {
        buf.appendSlice(allocator, entry) catch return;
        buf.append(allocator, ':') catch return;
    }
    buf.appendSlice(allocator, current) catch return;
    buf.append(allocator, 0) catch return;

    if (c.setenv("PATH", @ptrCast(buf.items.ptr), 1) != 0) {
        log.warn("PATH apply: setenv failed", .{});
        return;
    }
    // info, not warn: routine startup diagnostic (mirrors the inherited-PATH
    // info line above), not an error — keep it out of the release log.
    log.info("PATH after .path directives: {s}", .{buf.items[0 .. buf.items.len - 1]});
}

/// Resolve config file path following XDG spec
/// Tries in order:
/// 1. $XDG_CONFIG_HOME/skhd/<filename>
/// 2. $HOME/.config/skhd/<filename>
/// 3. $HOME/.<filename>
/// Run after a successful `--install-service`. Checks whether the
/// user's config has any caps_lock-class `.remap` block-form rules
/// targeting a currently-connected device — those need the system
/// grabber. If so and the grabber isn't already installed, prints
/// the situation and offers to install it now via sudo. The user
/// always has the choice to decline and run `sudo skhd
/// --install-grabber` themselves.
///
/// Skips silently on Mac Studio / external-keyboard-only setups
/// where no caps-class rule's target device is connected — the
/// agent's runtime path (DeviceCheck in forwardTapholdsToGrabber)
/// also handles this, so installing the grabber there would just be
/// dead weight.
fn maybeInstallGrabber(allocator: std.mem.Allocator, io: std.Io) !void {
    if (grabber_cli.isGrabberInstalled(io)) {
        std.debug.print("\nskhd-grabber is already installed.\n", .{});
        // A plist written by an older version bakes a versioned Cellar path
        // that `brew cleanup` deletes. Re-render when it no longer matches
        // the current binary instead of trusting that the file exists.
        grabber_cli.refreshInstalledGrabberPlist(allocator, io) catch |err| {
            std.debug.print("(could not check the skhd-grabber plist: {s})\n", .{@errorName(err)});
        };
        return;
    }

    // Parse the user's config to find caps-class rules.
    const need = grabber_cli.analyzeGrabberNeed(allocator, io) catch |err| {
        std.debug.print("\n(could not analyze config for grabber rules: {s} — skipping grabber check)\n", .{@errorName(err)});
        return;
    };
    const device_alias = switch (need) {
        .no_rules => {
            std.debug.print("\nNo caps_lock-class rules in config — skhd-grabber not needed.\n", .{});
            return;
        },
        .no_device => {
            std.debug.print("\nConfig has caps_lock-class rules, but none of the targeted devices are connected — skhd-grabber not needed on this machine.\n", .{});
            return;
        },
        .needed => |alias| alias,
    };
    defer allocator.free(device_alias);

    std.debug.print(
        \\
        \\Config has caps_lock-class rules for connected device '{s}'.
        \\skhd-grabber is required to handle them — it runs as a system
        \\daemon (root) and seizes the keyboard for tap-hold processing.
        \\
        \\Install it now? (you'll be prompted for your sudo password) [Y/n]
    , .{device_alias});

    const answer = readLine(allocator, io) catch {
        std.debug.print("\n(could not read answer; run `sudo skhd --install-grabber` to install manually)\n", .{});
        return;
    };
    defer allocator.free(answer);
    const trimmed = std.mem.trim(u8, answer, " \t\r");
    if (trimmed.len > 0 and (trimmed[0] == 'n' or trimmed[0] == 'N')) {
        std.debug.print(
            \\Skipping. To install later:
            \\  sudo skhd --install-grabber
            \\
        , .{});
        return;
    }

    grabber_cli.installGrabberViaSudo(allocator, io) catch |err| {
        std.debug.print(
            \\
            \\Grabber install via sudo failed ({s}). Try running it directly:
            \\  sudo skhd --install-grabber
            \\
        , .{@errorName(err)});
        return;
    };
    std.debug.print("\nskhd-grabber installed.\n", .{});

    // Trigger the Input Monitoring approval dialog now, while the user is
    // at an interactive terminal and expects system prompts. Granting IM
    // to skhd.app covers the grabber via bundle-shared TCC (both binaries
    // are signed with `-i com.jackielii.skhd` and the grabber runs from
    // inside the bundle). IOHIDRequestAccess blocks until the user
    // clicks Allow/Deny — fine here, broken if called at agent startup.
    std.debug.print(
        \\
        \\Requesting Input Monitoring permission (a System Settings dialog
        \\will appear; approving it covers both skhd and skhd-grabber)...
        \\
    , .{});
    const im_granted = service.promptForInputMonitoring();
    if (im_granted) {
        std.debug.print("Input Monitoring granted.\n", .{});
    } else {
        std.debug.print(
            \\Input Monitoring not granted yet. If you missed the dialog or
            \\denied by accident, open System Settings → Privacy & Security
            \\→ Input Monitoring and toggle skhd on, then run:
            \\  sudo launchctl kickstart -k system/com.jackielii.skhd.grabber
            \\
        , .{});
    }
}

/// Read one line from stdin (up to newline). Returns owned slice
/// including any trailing carriage return; caller is responsible for
/// trimming.
fn readLine(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var stdin_buf: [128]u8 = undefined;
    var stdin = std.Io.File.stdin().reader(io, &stdin_buf);
    const line = stdin.interface.takeDelimiterExclusive('\n') catch |err| switch (err) {
        error.StreamTooLong => stdin.interface.buffered(),
        error.EndOfStream => return allocator.dupe(u8, ""),
        else => return err,
    };
    return allocator.dupe(u8, line);
}

fn printHelp() void {
    std.debug.print(
        \\skhd - Simple Hotkey Daemon for macOS
        \\
        \\Usage: skhd [options]
        \\
        \\Options:
        \\  -c, --config <file>    Specify config file (default: skhdrc)
        \\  -V, --verbose          Enable verbose output (interactive mode)
        \\  -P, --profile          Enable profiling/tracing mode
        \\  -o, --observe          Observe mode - print key events
        \\  -h, --no-hotload       Disable system for hotloading config file
        \\  -k, --key <keyspec>    Synthesize a keypress
        \\  -t, --text <text>      Synthesize text input
        \\  -r, --reload           Reload config on running instance
        \\  -v, --version          Print version
        \\      --list-devices     List connected HID keyboards as paste-ready
        \\                         .device blocks for skhdrc
        \\      --help             Show this help message
        \\
        \\Service Management:
        \\      --install-service   Register the bundled LaunchAgent with macOS
        \\                          via SMAppService (BTM-tracked, auto-starts
        \\                          at login). Smart-prompts to install
        \\                          skhd-grabber via sudo if your config needs
        \\                          it. Same as --start-service.
        \\      --start-service     One-shot "make sure skhd is set up and
        \\                          running" — register the agent and prompt
        \\                          to install the grabber if your config
        \\                          needs it. Idempotent; safe to re-run.
        \\      --uninstall-service Unregister and remove
        \\      --stop-service      Stop the service (transient — relaunches
        \\                          on next login)
        \\      --restart-service   Restart the service
        \\      --status            Check service status
        \\
        \\System Grabber (caps_lock-class tap-hold, opt-in):
        \\      --install-grabber       Install skhd-grabber LaunchDaemon (sudo)
        \\      --uninstall-grabber     Remove skhd-grabber LaunchDaemon (sudo)
        \\      --grabber-status [path] Ping the grabber's IPC socket
        \\      --grabber-test-rule [path]
        \\                              Send a sample tap-hold rule to the grabber
        \\                              for IPC plumbing verification
        \\
    , .{});
}
