const std = @import("std");
const c = @import("c.zig");
const Tokenizer = @import("Tokenizer.zig");
const Token = Tokenizer.Token;
const Hotkey = @import("Hotkey.zig");
const assert = std.debug.assert;
const Mode = @import("Mode.zig");
const Mappings = @import("Mappings.zig");
const Keycodes = @import("Keycodes.zig");
const HidKeyMap = @import("HidKeyMap.zig");
const utils = @import("utils.zig");
const grabber_protocol = @import("grabber_protocol");
const ModifierFlag = @import("Keycodes.zig").ModifierFlag;
const ParseError = @import("ParseError.zig").ParseError;

const Parser = @This();
const log = std.log.scoped(.parser);

const LoadDirective = struct {
    filename: []const u8,
    token: Token,
};

allocator: std.mem.Allocator,
io: std.Io,
tokenizer: Tokenizer = undefined,
content: []const u8 = undefined,
previous_token: ?Token = undefined,
next_token: ?Token = undefined,
keycodes: Keycodes = undefined,
load_directives: std.ArrayList(LoadDirective) = undefined,
current_file_path: ?[]const u8 = null,
error_info: ?ParseError = null,
process_groups: std.StringHashMapUnmanaged([][]const u8) = .empty,
command_defs: std.StringHashMapUnmanaged(CommandDef) = .empty,
aliases: std.StringHashMapUnmanaged(Alias) = .empty,

pub const CommandDef = struct {
    pub const Part = union(enum) {
        text: []const u8,
        placeholder: u8, // placeholder number (1-based)

        pub fn deinit(self: Part, allocator: std.mem.Allocator) void {
            switch (self) {
                .text => |text| allocator.free(text),
                .placeholder => {},
            }
        }
    };

    parts: []Part,
    max_placeholder: u8, // Highest placeholder number seen (0 if none)

    pub fn deinit(self: *CommandDef, allocator: std.mem.Allocator) void {
        for (self.parts) |part| part.deinit(allocator);
        allocator.free(self.parts);
        self.* = undefined;
    }
};

/// `.alias $name <value>` resolves to either a modifier combination
/// (used in modifier position) or a single key (used in key position).
/// Disambiguation is positional: a modifier alias appears before `-`
/// (or chained with `+`); a key alias appears after `-` or standalone.
pub const Alias = union(enum) {
    modifier: ModifierFlag,
    key: Hotkey.KeyPress, // KeyPress carries any implicit fn/nx flags from a literal
};

pub fn deinit(self: *Parser) void {
    self.keycodes.deinit();
    for (self.load_directives.items) |directive| {
        self.allocator.free(directive.filename);
    }
    self.load_directives.deinit(self.allocator);
    if (self.error_info) |*error_info| {
        error_info.deinit();
    }

    // Free process groups
    {
        var it = self.process_groups.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            for (kv.value_ptr.*) |process_name| {
                self.allocator.free(process_name);
            }
            self.allocator.free(kv.value_ptr.*);
        }
        self.process_groups.deinit(self.allocator);
    }

    // Free command definitions
    {
        var it = self.command_defs.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            kv.value_ptr.*.deinit(self.allocator);
        }
        self.command_defs.deinit(self.allocator);
    }

    // Free aliases (values are POD; only the name strings own memory)
    {
        var it = self.aliases.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
        }
        self.aliases.deinit(self.allocator);
    }

    self.* = undefined;
}

pub fn clearError(self: *Parser) void {
    if (self.error_info) |*error_info| {
        error_info.deinit();
        self.error_info = null;
    }
}

pub fn init(allocator: std.mem.Allocator, io: std.Io) !Parser {
    return Parser{
        .allocator = allocator,
        .io = io,
        .previous_token = null,
        .next_token = null,
        .keycodes = try Keycodes.init(allocator),
        .load_directives = .empty,
    };
}

pub fn parse(self: *Parser, mappings: *Mappings, content: []const u8) !void {
    try self.parseWithPath(mappings, content, null);
}

/// Parse a bare keyspec — `"cmd - q"`, `"f19"`, `"0x0C"` — into one chord.
///
/// Deliberately NOT the config grammar: no modes, no process lists, no
/// actions, no trailing anything. `skhd -k` synthesizes a keypress, so its
/// diagnostics must talk about keys. Routing it through `parse()` (by
/// wrapping the spec in a fake `<spec> : __dummy__` config line) made a
/// leading word lex as an identifier and read as a mode name, so
/// `skhd -k "hello world"` answered "Mode 'hello' not found. Did you forget
/// to declare it with '::hello'?" — an implementation detail leaking as
/// advice. It also meant `-k` silently accepted process lists.
pub fn parseKeySpec(self: *Parser, spec: []const u8) !Hotkey.KeyPress {
    self.content = spec;
    self.tokenizer = try Tokenizer.init(spec);
    self.current_file_path = null;
    _ = self.advance();

    const first = self.peek() orelse {
        // No token at all — nothing to point `fromToken` at.
        self.error_info = try ParseError.fromToken(
            self.allocator,
            .{ .type = .Token_Key, .text = spec, .line = 1, .cursor = 1 },
            "Expected a key combination (e.g. 'cmd - q')",
            null,
        );
        return error.ParseErrorOccurred;
    };
    _ = first;

    const chord = try self.parse_keypress();

    if (self.peek()) |extra| {
        const msg = try std.fmt.allocPrint(self.allocator, "Unexpected '{s}' after the key combination", .{extra.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, extra, msg, null);
        return error.ParseErrorOccurred;
    }

    return chord;
}

pub fn parseWithPath(self: *Parser, mappings: *Mappings, content: []const u8, file_path: ?[]const u8) !void {
    self.content = content;
    self.tokenizer = try Tokenizer.init(content);
    self.current_file_path = file_path;

    // Create default mode if it doesn't exist
    if (!mappings.mode_map.contains("default")) {
        const default_mode = try Mode.init(mappings.allocator, "default");
        const key = try mappings.allocator.dupe(u8, "default");
        try mappings.mode_map.put(mappings.allocator, key, default_mode);
    }

    _ = self.advance();
    while (self.peek()) |token| {
        switch (token.type) {
            .Token_Identifier, .Token_Modifier, .Token_Literal, .Token_Key_Hex, .Token_Key, .Token_Activate, .Token_Alias => {
                self.parse_hotkey(mappings) catch |err| {
                    if (self.error_info == null) {
                        self.error_info = try ParseError.fromToken(self.allocator, token, "Failed to parse hotkey", self.current_file_path);
                    }
                    return err;
                };
            },
            .Token_Decl => {
                self.parse_mode_decl(mappings) catch |err| {
                    if (self.error_info == null) {
                        self.error_info = try ParseError.fromToken(self.allocator, token, "Failed to parse mode declaration", self.current_file_path);
                    }
                    return err;
                };
            },
            .Token_Option => {
                self.parse_option(mappings) catch |err| {
                    if (self.error_info == null) {
                        self.error_info = try ParseError.fromToken(self.allocator, token, "Failed to parse option", self.current_file_path);
                    }
                    return err;
                };
            },
            else => {
                const msg = try std.fmt.allocPrint(self.allocator, "Unexpected token type: {s}, text: '{s}'", .{ @tagName(token.type), token.text });
                defer self.allocator.free(msg);
                self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                return error.ParseErrorOccurred;
            },
        }
    }
}

fn peek(self: *Parser) ?Token {
    return self.next_token;
}

fn previous(self: *Parser) Token {
    return self.previous_token orelse @panic("No previous token");
}

/// advance token stream
fn advance(self: *Parser) void {
    self.previous_token = self.next_token;
    self.next_token = self.tokenizer.get_token();
}

/// peek next token and check if it's the expected type
fn peek_check(self: *Parser, typ: Tokenizer.TokenType) bool {
    const token = self.peek() orelse return false;
    return token.type == typ;
}

/// match next token and move over it
fn match(self: *Parser, typ: Tokenizer.TokenType) bool {
    if (self.peek_check(typ)) {
        self.advance();
        return true;
    }
    return false;
}

/// Process escape sequences in a string, replacing \\ with \ and \" with "
fn processStringOwned(self: *Parser, str: []const u8) ![]const u8 {
    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(self.allocator);

    var i: usize = 0;
    while (i < str.len) {
        if (i + 1 < str.len and str[i] == '\\') {
            if (str[i + 1] == '\\' or str[i + 1] == '"') {
                // Skip the backslash and append the next character
                try result.append(self.allocator, str[i + 1]);
                i += 2;
                continue;
            }
        }
        try result.append(self.allocator, str[i]);
        i += 1;
    }

    // Always return owned slice
    return try result.toOwnedSlice(self.allocator);
}

/// Helper function to handle errors from add_process_* methods with context
fn handleProcessError(self: *Parser, err: anyerror, process_name: []const u8, operation: []const u8) !void {
    const msg = switch (err) {
        error.ProcessCommandAlreadyExists => blk: {
            if (std.mem.eql(u8, process_name, "*")) {
                break :blk try std.fmt.allocPrint(self.allocator, "Wildcard binding already has a different {s}. Each hotkey can only have one wildcard action", .{operation});
            } else {
                break :blk try std.fmt.allocPrint(self.allocator, "Process '{s}' already has a different {s} for this hotkey. Each process can only have one action per hotkey", .{ process_name, operation });
            }
        },
        error.WildcardCommandAlreadyExists => try std.fmt.allocPrint(self.allocator, "This hotkey already has a wildcard {s}. Only one wildcard action is allowed per hotkey", .{operation}),
        else => return err,
    };
    defer self.allocator.free(msg);

    const token = self.previous();
    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
    return error.ParseErrorOccurred;
}

fn parse_hotkey(self: *Parser, mappings: *Mappings) !void {
    var modes: std.ArrayListUnmanaged(*Mode) = .empty;
    defer modes.deinit(self.allocator);

    if (self.match(.Token_Identifier)) {
        try self.parse_mode(mappings, &modes);
    }

    if (modes.items.len > 0) {
        if (!self.match(.Token_Insert)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected '<' after mode identifier", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else {
        const default_mode = mappings.get_mode_or_create_default("default") catch |err| {
            const msg = try std.fmt.allocPrint(self.allocator, "Failed to get or create default mode: {s}", .{@errorName(err)});
            defer self.allocator.free(msg);
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        } orelse unreachable;
        try modes.append(self.allocator, default_mode);
    }

    // Chords are parsed before the hotkey exists: Hotkey.create enforces
    // len >= 1 structurally, so it cannot be constructed empty.
    var chords: std.ArrayListUnmanaged(Hotkey.KeyPress) = .empty;
    defer chords.deinit(self.allocator);
    try chords.append(self.allocator, try self.parse_keypress());
    while (self.match(.Token_Comma)) {
        const comma = self.previous();
        const chord = self.parse_keypress() catch |err| {
            self.clearError();
            self.error_info = try ParseError.fromToken(self.allocator, comma, "Expected complete hotkey chord after ','", self.current_file_path);
            return err;
        };
        try chords.append(self.allocator, chord);
    }

    var hotkey = try Hotkey.create(self.allocator, chords.items);
    errdefer hotkey.destroy();
    for (modes.items) |mode| {
        hotkey.add_mode(mode) catch |err| {
            const msg = try std.fmt.allocPrint(self.allocator, "Failed to add mode '{s}' to hotkey: {s}", .{ mode.name, @errorName(err) });
            defer self.allocator.free(msg);
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        };
    }

    if (self.match(.Token_Arrow)) {
        hotkey.passthrough = true;
    }

    if (self.match(.Token_Activate)) {
        const mode_name = self.previous().text;

        // Check if there's a command after the mode activation
        if (self.match(.Token_Command)) {
            const result = try self.parse_command();
            defer if (result.owns_memory) self.allocator.free(result.command);
            hotkey.add_process_activation("*", mode_name, result.command) catch |err| {
                try self.handleProcessError(err, "*", "mode activation");
            };
        } else {
            hotkey.add_process_activation("*", mode_name, null) catch |err| {
                try self.handleProcessError(err, "*", "mode activation");
            };
        }
    } else if (self.match(.Token_Forward)) {
        const keypress = try self.parse_keypress();
        hotkey.add_process_forward("*", keypress) catch |err| {
            try self.handleProcessError(err, "*", "key forward");
        };
    } else if (self.match(.Token_Command)) {
        const result = try self.parse_command();
        defer if (result.owns_memory) self.allocator.free(result.command);
        hotkey.add_process_command("*", result.command) catch |err| {
            try self.handleProcessError(err, "*", "command");
        };
    } else if (self.match(.Token_Unbound)) {
        // Simple unbound action: <keysym> ~
        hotkey.add_process_unbound("*") catch |err| {
            try self.handleProcessError(err, "*", "unbound action");
        };
    } else if (self.match(.Token_BeginList)) {
        try self.parse_proc_list(mappings, hotkey);
    }

    mappings.add_hotkey(hotkey) catch |err| {
        if (err == error.DuplicateHotkeyInMode) {
            // Format the hotkey for the error message
            var buf: [256]u8 = undefined;
            const key_str = try Keycodes.formatKeyPressBuffer(&buf, hotkey.chords[0].flags, hotkey.chords[0].key);

            // Get the mode(s) where we're trying to add this hotkey
            var mode_names: std.ArrayList(u8) = .empty;
            defer mode_names.deinit(self.allocator);

            var it = hotkey.mode_list.iterator();
            var first = true;
            while (it.next()) |entry| {
                if (!first) try mode_names.appendSlice(self.allocator, ", ");
                try mode_names.appendSlice(self.allocator, entry.key_ptr.*.name);
                first = false;
            }

            const msg = try std.fmt.allocPrint(self.allocator, "Duplicate hotkey '{s}' already exists in mode '{s}'", .{ key_str, mode_names.items });
            defer self.allocator.free(msg);

            // Use the key token for error location
            const key_token = self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, key_token, msg, self.current_file_path);

            return error.ParseErrorOccurred;
        }
        if (err == error.PassthroughPrefixNotAllowed) {
            self.error_info = try ParseError.fromToken(self.allocator, self.previous(), "a hotkey using '~' or '->' cannot also be the prefix of a longer sequence in the same application scope: the chord is consumed when the sequence starts, so there is no keypress left to pass through", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        return err;
    };
}

fn parse_mode(self: *Parser, mappings: *Mappings, modes: *std.ArrayListUnmanaged(*Mode)) !void {
    const token: Token = self.previous();
    assert(token.type == .Token_Identifier);

    const name = token.text;
    const mode = mappings.get_mode_or_create_default(name) catch |err| {
        const msg = try std.fmt.allocPrint(self.allocator, "Failed to get or create mode '{s}': {s}", .{ name, @errorName(err) });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    } orelse {
        const msg = try std.fmt.allocPrint(self.allocator, "Mode '{s}' not found. Did you forget to declare it with '::{s}'?", .{ name, name });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
    for (modes.items) |existing| {
        if (existing == mode) {
            const msg = try std.fmt.allocPrint(self.allocator, "Mode '{s}' listed twice", .{name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
    }
    try modes.append(self.allocator, mode);
    if (self.match(.Token_Comma)) {
        if (self.match(.Token_Identifier)) {
            try self.parse_mode(mappings, modes);
        } else {
            const error_token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, error_token, "Expected mode identifier after comma", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    }
}

fn parse_modifier(self: *Parser) !ModifierFlag {
    const token = self.previous();
    var flags = ModifierFlag{};

    if (token.type == .Token_Alias) {
        const alias = try self.lookup_alias(token);
        switch (alias) {
            .modifier => |alias_flags| flags = flags.merge(alias_flags),
            .key => {
                const msg = try std.fmt.allocPrint(self.allocator, "Alias '${s}' is a key alias, not a modifier. Use it after '-' (e.g., <mod> - ${s})", .{ token.text, token.text });
                defer self.allocator.free(msg);
                self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                return error.AliasTypeMismatch;
            },
        }
    } else if (ModifierFlag.get(token.text)) |modifier_flags_value| {
        flags = flags.merge(modifier_flags_value);
    } else {
        const msg = try std.fmt.allocPrint(self.allocator, "Unknown modifier '{s}'", .{token.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    }

    if (self.match(.Token_Plus)) {
        if (self.match(.Token_Modifier) or self.match(.Token_Alias)) {
            flags = flags.merge(try self.parse_modifier());
        } else {
            const error_token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, error_token, "Expected modifier or alias after '+'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    }
    return flags;
}

/// Look up an alias by token text, emitting a parse error if undefined.
fn lookup_alias(self: *Parser, token: Token) !Alias {
    return self.aliases.get(token.text) orelse {
        const msg = try std.fmt.allocPrint(self.allocator, "Undefined alias '${s}'. Define it with '.alias ${s} <value>' before use", .{ token.text, token.text });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.UndefinedAlias;
    };
}

/// Parse the right-hand side of `.alias $name <value>`. The value is
/// either a modifier list (chained with `+`) or a single key. The kind
/// is determined by the first token: a Token_Modifier (or Token_Alias
/// resolving to a modifier) starts a modifier list; a Token_Key,
/// Token_Key_Hex, or Token_Literal is a key; a Token_Alias may resolve
/// to either kind and the new alias inherits that kind.
fn parse_alias_value(self: *Parser) !Alias {
    if (self.match(.Token_Modifier)) {
        const flags = try self.parse_modifier();
        return .{ .modifier = flags };
    }
    if (self.match(.Token_Alias)) {
        const ref_token = self.previous();
        const ref = try self.lookup_alias(ref_token);
        switch (ref) {
            .key => |kp| return .{ .key = kp },
            .modifier => |alias_flags| {
                var flags = alias_flags;
                if (self.match(.Token_Plus)) {
                    if (self.match(.Token_Modifier) or self.match(.Token_Alias)) {
                        flags = flags.merge(try self.parse_modifier());
                    } else {
                        const tok = self.peek() orelse self.previous();
                        self.error_info = try ParseError.fromToken(self.allocator, tok, "Expected modifier or alias after '+'", self.current_file_path);
                        return error.ParseErrorOccurred;
                    }
                }
                return .{ .modifier = flags };
            },
        }
    }
    if (self.match(.Token_Key)) {
        return .{ .key = .{ .flags = .{}, .key = try self.parse_key() } };
    }
    if (self.match(.Token_Key_Hex)) {
        return .{ .key = .{ .flags = .{}, .key = try self.parse_key_hex() } };
    }
    if (self.match(.Token_Literal)) {
        return .{ .key = try self.parse_key_literal() };
    }
    const tok = self.peek() orelse self.previous();
    self.error_info = try ParseError.fromToken(self.allocator, tok, "Expected modifier, key, or alias after alias name (e.g., 'cmd + alt' or 'tab' or '0x32')", self.current_file_path);
    return error.ParseErrorOccurred;
}

/// After consuming a key alias in standalone position, fail loudly if the
/// next token is `-` or `+` — that would mean the user wrote it as if it
/// were a modifier alias, which is the most common confusion.
fn reject_key_alias_in_modifier_position(self: *Parser, alias_token: Token) !void {
    if (self.peek_check(.Token_Dash) or self.peek_check(.Token_Plus)) {
        const msg = try std.fmt.allocPrint(self.allocator, "Alias '${s}' is a key alias, not a modifier. Use it after '-' (e.g., <mod> - ${s})", .{ alias_token.text, alias_token.text });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, alias_token, msg, self.current_file_path);
        return error.AliasTypeMismatch;
    }
}

/// Resolve a Token_Alias used in key position. Errors if it's a modifier alias.
fn resolve_key_alias(self: *Parser, token: Token) !Hotkey.KeyPress {
    const alias = try self.lookup_alias(token);
    switch (alias) {
        .key => |kp| return kp,
        .modifier => {
            const msg = try std.fmt.allocPrint(self.allocator, "Alias '${s}' is a modifier alias, not a key. Use it before '-' (e.g., ${s} - <key>)", .{ token.text, token.text });
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.AliasTypeMismatch;
        },
    }
}

fn parse_key(self: *Parser) !u32 {
    const token = self.previous();
    const key = token.text;
    const keycode = self.keycodes.get_keycode(key) catch |err| {
        if (err == error.@"Key not found") {
            const msg = try std.fmt.allocPrint(self.allocator, "Unknown key '{s}'", .{token.text});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        return err;
    };
    return keycode;
}

fn parse_key_hex(self: *Parser) !u32 {
    const token = self.previous();
    const key = token.text;

    const code = std.fmt.parseInt(u32, key, 16) catch {
        const msg = try std.fmt.allocPrint(self.allocator, "Invalid hex keycode '0x{s}'. Expected a valid hexadecimal number (e.g., '0x24' for return key)", .{token.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
    return code;
}

const literal_keycode_str = @import("Keycodes.zig").literal_keycode_str;
const literal_keycode_value = @import("Keycodes.zig").literal_keycode_value;

fn parse_key_literal(self: *Parser) !Hotkey.KeyPress {
    const token = self.previous();
    const key = token.text;
    var flags = ModifierFlag{};
    var keycode: u32 = 0;

    for (literal_keycode_str, 0..) |literal_key, i| {
        if (std.mem.eql(u8, key, literal_key)) {
            if (i > Keycodes.KEY_HAS_IMPLICIT_FN_MOD and i < Keycodes.KEY_HAS_IMPLICIT_NX_MOD) {
                // flags |= @intFromEnum(consts.hotkey_flag.Hotkey_Flag_Fn);
                flags = flags.merge(.{ .@"fn" = true });
            } else if (i >= Keycodes.KEY_HAS_IMPLICIT_NX_MOD and i < Keycodes.KEY_FIRST_MOUSE) {
                // flags |= @intFromEnum(consts.hotkey_flag.Hotkey_Flag_NX);
                flags = flags.merge(.{ .nx = true });
            }
            // Mouse buttons (i >= KEY_FIRST_MOUSE) carry no implicit modifier.
            keycode = literal_keycode_value[i];
            break;
        }
    } else {
        const msg = try std.fmt.allocPrint(self.allocator, "Unknown literal key '{s}'", .{token.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    }

    return Hotkey.KeyPress{ .flags = flags, .key = keycode };
}

fn parse_keypress(self: *Parser) !Hotkey.KeyPress {
    var flags: ModifierFlag = .{};
    var keycode: u32 = 0;
    var found_modifier = false;
    var key_consumed = false;

    if (self.peek_check(.Token_Alias)) {
        const tok = self.peek().?;
        const alias = try self.lookup_alias(tok);
        switch (alias) {
            .modifier => {
                self.advance();
                flags = try self.parse_modifier();
                found_modifier = true;
            },
            .key => |kp| {
                self.advance();
                try self.reject_key_alias_in_modifier_position(tok);
                flags = flags.merge(kp.flags);
                keycode = kp.key;
                key_consumed = true;
            },
        }
    } else if (self.match(.Token_Modifier)) {
        flags = try self.parse_modifier();
        found_modifier = true;
    }

    if (found_modifier and !self.match(.Token_Dash)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected '-' after modifier", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    if (!key_consumed) {
        if (self.match(.Token_Key)) {
            keycode = try self.parse_key();
        } else if (self.match(.Token_Key_Hex)) {
            keycode = try self.parse_key_hex();
        } else if (self.match(.Token_Literal)) {
            const keypress = try self.parse_key_literal();
            flags = flags.merge(keypress.flags);
            keycode = keypress.key;
        } else if (self.match(.Token_Alias)) {
            const keypress = try self.resolve_key_alias(self.previous());
            flags = flags.merge(keypress.flags);
            keycode = keypress.key;
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected key, key hex, or literal", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    }

    return Hotkey.KeyPress{ .flags = flags, .key = keycode };
}

fn parse_proc_list(self: *Parser, mappings: *Mappings, hotkey: *Hotkey) !void {
    // std.debug.print("parse_proc_list: entering\n", .{});
    if (self.match(.Token_String)) {
        const name_token = self.previous();
        const process_name = try self.processStringOwned(name_token.text);
        defer self.allocator.free(process_name);
        if (self.match(.Token_Command)) {
            const result = try self.parse_command();
            defer if (result.owns_memory) self.allocator.free(result.command);
            hotkey.add_process_command(process_name, result.command) catch |err| {
                try self.handleProcessError(err, process_name, "command");
            };
        } else if (self.match(.Token_Forward)) {
            const keypress = try self.parse_keypress();
            hotkey.add_process_forward(process_name, keypress) catch |err| {
                try self.handleProcessError(err, process_name, "key forward");
            };
        } else if (self.match(.Token_Unbound)) {
            hotkey.add_process_unbound(process_name) catch |err| {
                try self.handleProcessError(err, process_name, "unbound action");
            };
        } else if (self.match(.Token_Activate)) {
            // Process-specific mode activation
            const mode_name = self.previous().text;
            if (self.match(.Token_Command)) {
                const result = try self.parse_command();
                defer if (result.owns_memory) self.allocator.free(result.command);
                hotkey.add_process_activation(process_name, mode_name, result.command) catch |err| {
                    try self.handleProcessError(err, process_name, "mode activation");
                };
            } else {
                hotkey.add_process_activation(process_name, mode_name, null) catch |err| {
                    try self.handleProcessError(err, process_name, "mode activation");
                };
            }
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected command ':', forward '|', unbound '~', or mode activation ';' after process name", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        try self.parse_proc_list(mappings, hotkey);
    } else if (self.peek_check(.Token_Reference)) {
        // Handle @group_name reference (command references aren't allowed here)
        _ = self.advance();
        const ref_token = self.previous();
        const ref_name = ref_token.text;

        // Check if it's incorrectly followed by parenthesis (command invocation syntax)
        if (self.peek_check(.Token_BeginTuple)) {
            // This is a syntax error - command invocations aren't allowed as process list entries
            const msg = try std.fmt.allocPrint(self.allocator, "Command invocation '@{s}(...)' not allowed here. Process list entries must be process names, wildcards, or process groups", .{ref_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, ref_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        if (self.process_groups.get(ref_name)) |processes| {
            // It's a process group - now parse the action (command, forward, or unbound)
            if (self.match(.Token_Command)) {
                // Apply same command to all processes in the group
                const result = try self.parse_command();
                defer if (result.owns_memory) self.allocator.free(result.command);
                for (processes) |process_name| {
                    hotkey.add_process_command(process_name, result.command) catch |err| {
                        try self.handleProcessError(err, process_name, "command");
                    };
                }
            } else if (self.match(.Token_Forward)) {
                const forward_key = try self.parse_keypress();
                for (processes) |process_name| {
                    hotkey.add_process_forward(process_name, forward_key) catch |err| {
                        try self.handleProcessError(err, process_name, "key forward");
                    };
                }
            } else if (self.match(.Token_Unbound)) {
                for (processes) |process_name| {
                    hotkey.add_process_unbound(process_name) catch |err| {
                        try self.handleProcessError(err, process_name, "unbound action");
                    };
                }
            } else if (self.match(.Token_Activate)) {
                // Process group mode activation
                const mode_name = self.previous().text;

                // Check if there's a command after the mode activation
                var activation_command: ?[]const u8 = null;
                var did_own_command = false;
                if (self.match(.Token_Command)) {
                    const result = try self.parse_command();
                    activation_command = result.command;
                    did_own_command = result.owns_memory;
                }
                defer if (did_own_command and activation_command != null) {
                    self.allocator.free(activation_command.?);
                };

                // Apply activation to all processes in the group
                for (processes) |process_name| {
                    hotkey.add_process_activation(process_name, mode_name, activation_command) catch |err| {
                        try self.handleProcessError(err, process_name, "mode activation");
                    };
                }
            } else {
                const err_token = self.peek() orelse self.previous();
                self.error_info = try ParseError.fromToken(self.allocator, err_token, "Expected command ':', forward '|', unbound '~', or mode activation ';' after process group", self.current_file_path);
                return error.ParseErrorOccurred;
            }
        } else {
            const msg = try std.fmt.allocPrint(self.allocator, "Undefined process group '@{s}'", .{ref_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, ref_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        try self.parse_proc_list(mappings, hotkey);
    } else if (self.match(.Token_Wildcard)) {
        if (self.match(.Token_Command)) {
            const result = try self.parse_command();
            defer if (result.owns_memory) self.allocator.free(result.command);
            hotkey.add_process_command("*", result.command) catch |err| {
                try self.handleProcessError(err, "*", "command");
            };
        } else if (self.match(.Token_Forward)) {
            const keypress = try self.parse_keypress();
            hotkey.add_process_forward("*", keypress) catch |err| {
                try self.handleProcessError(err, "*", "key forward");
            };
        } else if (self.match(.Token_Unbound)) {
            hotkey.add_process_unbound("*") catch |err| {
                try self.handleProcessError(err, "*", "unbound action");
            };
        } else if (self.match(.Token_Activate)) {
            // Wildcard mode activation
            const mode_name = self.previous().text;
            if (self.match(.Token_Command)) {
                const result = try self.parse_command();
                defer if (result.owns_memory) self.allocator.free(result.command);
                hotkey.add_process_activation("*", mode_name, result.command) catch |err| {
                    try self.handleProcessError(err, "*", "mode activation");
                };
            } else {
                hotkey.add_process_activation("*", mode_name, null) catch |err| {
                    try self.handleProcessError(err, "*", "mode activation");
                };
            }
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected command ':', forward '|', unbound '~', or mode activation ';' after wildcard", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        try self.parse_proc_list(mappings, hotkey);
    } else if (self.match(.Token_EndList)) {
        if (hotkey.mappings.count() == 0) {
            const token = self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Empty process list", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected process name, wildcard '*' or ']'", self.current_file_path);
        return error.ParseErrorOccurred;
    }
}

fn parse_mode_decl(self: *Parser, mappings: *Mappings) !void {
    assert(self.match(.Token_Decl));
    if (!self.match(.Token_Identifier)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected mode name after '::'", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const token = self.previous();
    const mode_name = token.text;
    var mode = try Mode.init(self.allocator, mode_name);
    errdefer mode.deinit();

    if (self.match(.Token_Capture)) {
        mode.capture = true;
    }

    if (self.match(.Token_Command)) {
        const result = try self.parse_command();
        defer if (result.owns_memory) self.allocator.free(result.command);
        try mode.set_command(result.command);
    }

    if (mappings.get_mode_or_create_default(mode_name) catch |err| {
        const msg = try std.fmt.allocPrint(self.allocator, "Failed to get or create mode '{s}': {s}", .{ mode_name, @errorName(err) });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, self.previous(), msg, self.current_file_path);
        return error.ParseErrorOccurred;
    }) |existing_mode| {
        if (std.mem.eql(u8, existing_mode.name, "default")) {
            existing_mode.initialized = false;
            existing_mode.capture = mode.capture;
            if (mode.command) |cmd| try existing_mode.set_command(cmd);
            mode.deinit(); // Clean up since we're not using this mode
        } else if (std.mem.eql(u8, existing_mode.name, mode_name)) {
            const msg = try std.fmt.allocPrint(self.allocator, "Mode '{s}' already exists", .{mode_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, self.previous(), msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else {
        mappings.put_mode(mode) catch |err| {
            const msg = try std.fmt.allocPrint(self.allocator, "Failed to create mode '{s}': {s}", .{ mode_name, @errorName(err) });
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, self.previous(), msg, self.current_file_path);
            return error.ParseErrorOccurred;
        };
    }
}

/// Parse a command token, handling both regular commands and command references
/// Returns the parsed command (caller owns memory if it's a reference)
/// Throws error if command is empty without a reference
fn parse_command(self: *Parser) !struct { command: []const u8, owns_memory: bool } {
    const cmd_token = self.previous();
    if (cmd_token.text.len == 0) {
        if (self.peek_check(.Token_Reference)) {
            // Empty command followed by reference
            const command = try self.parse_command_reference();
            return .{ .command = command, .owns_memory = true };
        } else {
            // Empty command with no reference is an error
            const err_token = self.peek() orelse cmd_token;
            self.error_info = try ParseError.fromToken(self.allocator, err_token, "Expected command text or command reference after ':'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else {
        // Regular command
        return .{ .command = cmd_token.text, .owns_memory = false };
    }
}

fn parse_command_reference(self: *Parser) ![]const u8 {
    // We expect a Token_Reference
    if (!self.match(.Token_Reference)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected command reference", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    const ref_token = self.previous();
    const command_name = ref_token.text;

    // Look up the command definition
    const cmd_def = self.command_defs.get(command_name) orelse {
        // Command not found - report error
        const msg = try std.fmt.allocPrint(self.allocator, "Command '@{s}' not found. Did you forget to define it with '.define {s} : ...'?", .{ command_name, command_name });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, ref_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };

    // Check for opening parenthesis
    if (self.match(.Token_BeginTuple)) {
        // Parse arguments
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(self.allocator);
        defer for (args.items) |arg| {
            self.allocator.free(arg);
        };

        while (true) {
            if (self.match(.Token_EndTuple)) {
                break;
            }

            if (self.match(.Token_String)) {
                const arg_token = self.previous();
                const processed_arg = try self.processStringOwned(arg_token.text);
                try args.append(self.allocator, processed_arg);

                // Check for comma or closing paren
                if (self.peek_check(.Token_EndTuple)) {
                    continue;
                } else if (!self.match(.Token_Comma)) {
                    const token = self.peek() orelse self.previous();
                    const msg = try std.fmt.allocPrint(self.allocator, "Expected ',' or ')' after argument in command '@{s}'", .{command_name});
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                }
            } else {
                const token = self.peek() orelse self.previous();
                const msg = try std.fmt.allocPrint(self.allocator, "Command arguments must be enclosed in double quotes in '@{s}'", .{command_name});
                defer self.allocator.free(msg);
                self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                return error.ParseErrorOccurred;
            }
        }

        // Validate argument count
        if (args.items.len != cmd_def.max_placeholder) {
            const msg = if (cmd_def.max_placeholder == 0)
                try std.fmt.allocPrint(self.allocator, "Command '@{s}' expects no arguments but {d} provided", .{ command_name, args.items.len })
            else if (args.items.len < cmd_def.max_placeholder)
                try std.fmt.allocPrint(self.allocator, "Command '@{s}' expects {d} arguments but only {d} provided", .{ command_name, cmd_def.max_placeholder, args.items.len })
            else
                try std.fmt.allocPrint(self.allocator, "Command '@{s}' expects {d} arguments but {d} provided", .{ command_name, cmd_def.max_placeholder, args.items.len });
            defer self.allocator.free(msg);

            self.error_info = try ParseError.fromToken(self.allocator, ref_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        // Expand the template using pre-parsed parts
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);

        for (cmd_def.parts) |part| {
            switch (part) {
                .text => |text| try result.appendSlice(self.allocator, text),
                .placeholder => |num| {
                    if (num <= args.items.len) {
                        try result.appendSlice(self.allocator, args.items[num - 1]);
                    }
                    // Note: placeholders > args.len are silently ignored
                },
            }
        }

        return try result.toOwnedSlice(self.allocator);
    } else if (cmd_def.max_placeholder > 0) {
        // Error: command expects arguments but none provided
        const msg = try std.fmt.allocPrint(self.allocator, "Command '@{s}' expects {d} arguments but none provided", .{ command_name, cmd_def.max_placeholder });
        defer self.allocator.free(msg);

        self.error_info = try ParseError.fromToken(self.allocator, ref_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    } else {
        // No arguments needed, build from parts
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(self.allocator);

        for (cmd_def.parts) |part| {
            switch (part) {
                .text => |text| try result.appendSlice(self.allocator, text),
                .placeholder => {}, // Should not have placeholders if max_placeholder is 0
            }
        }

        return try result.toOwnedSlice(self.allocator);
    }
}

fn parseCommandTemplate(self: *Parser, template: []const u8, token: Token) !CommandDef {
    var parts: std.ArrayList(CommandDef.Part) = .empty;
    errdefer {
        for (parts.items) |part| {
            part.deinit(self.allocator);
        }
        parts.deinit(self.allocator);
    }

    var max_placeholder: u8 = 0;
    var pos: usize = 0;

    while (pos < template.len) {
        // Look for placeholder start
        if (pos + 3 < template.len and template[pos] == '{' and template[pos + 1] == '{') {
            // Find the end
            var j = pos + 2;
            while (j < template.len and template[j] != '}') : (j += 1) {}

            if (j + 1 < template.len and template[j] == '}' and template[j + 1] == '}') {
                // Found a placeholder
                const num_str = template[pos + 2 .. j];
                if (num_str.len == 0) {
                    const msg = try std.fmt.allocPrint(self.allocator, "Invalid placeholder '{{{{}}}}' in command template. Placeholders must be numbers like {{{{1}}}}, {{{{2}}}}, etc.", .{});
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                }

                const num = std.fmt.parseInt(u8, num_str, 10) catch {
                    const msg = try std.fmt.allocPrint(self.allocator, "Invalid placeholder '{{{{{s}}}}}' in command template. Placeholders must be numbers like {{{{1}}}}, {{{{2}}}}, etc.", .{num_str});
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                };

                if (num == 0) {
                    const msg = try std.fmt.allocPrint(self.allocator, "Invalid placeholder '{{{{0}}}}' in command template. Placeholders must start from 1.", .{});
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                }

                try parts.append(self.allocator, .{ .placeholder = num });
                if (num > max_placeholder) {
                    max_placeholder = num;
                }
                pos = j + 2;
                continue;
            }
        }

        // Not a placeholder, find next placeholder or end
        var end = pos + 1;
        while (end < template.len) : (end += 1) {
            if (end + 1 < template.len and template[end] == '{' and template[end + 1] == '{') {
                break;
            }
        }

        // Add text part
        const text = try self.allocator.dupe(u8, template[pos..end]);
        try parts.append(self.allocator, .{ .text = text });
        pos = end;
    }

    return CommandDef{
        .parts = try parts.toOwnedSlice(self.allocator),
        .max_placeholder = max_placeholder,
    };
}

fn parse_option(self: *Parser, mappings: *Mappings) !void {
    assert(self.match(.Token_Option));
    const option = self.previous().text;

    if (std.mem.eql(u8, option, "alias")) {
        if (!self.match(.Token_Alias)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected alias name with '$' prefix after 'alias' (e.g., '.alias $hyper cmd + alt')", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        const name_token = self.previous();
        const name = name_token.text;

        if (self.aliases.contains(name)) {
            const msg = try std.fmt.allocPrint(self.allocator, "Alias '${s}' is already defined", .{name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, name_token, msg, self.current_file_path);
            return error.AliasAlreadyDefined;
        }

        const value = try self.parse_alias_value();

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);
        try self.aliases.put(self.allocator, owned_name, value);
    } else if (std.mem.eql(u8, option, "define")) {
        // Parse name after define
        if (!self.match(.Token_Identifier)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected name after 'define'", self.current_file_path);
            return error.ParseErrorOccurred;
        }

        const name = self.previous().text;

        // Check if this is a command definition or process group
        if (self.match(.Token_Command)) {
            // Command definition: define name : command
            const command_token = self.previous();
            const command_template = command_token.text;

            // Parse template into parts
            var parsed = try self.parseCommandTemplate(command_template, command_token);
            errdefer parsed.deinit(self.allocator);

            if (self.command_defs.contains(name)) {
                self.error_info = try ParseError.fromToken(self.allocator, command_token, "Command already defined", self.current_file_path);
                return error.CommandAlreadyDefined;
            }

            const owned_name = try self.allocator.dupe(u8, name);
            try self.command_defs.put(self.allocator, owned_name, parsed);
        } else if (self.match(.Token_BeginList)) {
            // Process group definition: define name ["app1", "app2"]
            var process_list: std.ArrayList([]const u8) = .empty;
            errdefer {
                for (process_list.items) |process| self.allocator.free(process);
                process_list.deinit(self.allocator);
            }

            while (self.match(.Token_String)) {
                const process_name = try self.processStringOwned(self.previous().text);
                try process_list.append(self.allocator, process_name);

                // Skip optional comma
                _ = self.match(.Token_Comma);
            }

            if (!self.match(.Token_EndList)) {
                const token = self.peek() orelse self.previous();
                self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ']' to close process list", self.current_file_path);
                return error.ParseErrorOccurred;
            }

            if (self.process_groups.contains(name)) {
                self.error_info = try ParseError.fromToken(self.allocator, self.previous(), "Process group already defined", self.current_file_path);
                return error.ProcessGroupAlreadyDefined;
            }

            const owned_name = try self.allocator.dupe(u8, name);
            const owned_processes = try process_list.toOwnedSlice(self.allocator);
            try self.process_groups.put(self.allocator, owned_name, owned_processes);
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ':' for command definition or '[' for process group after name", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else if (std.mem.eql(u8, option, "load")) {
        if (self.match(.Token_String)) {
            const filename_token = self.previous();
            const filename = try self.processStringOwned(filename_token.text);
            try self.load_directives.append(self.allocator, LoadDirective{
                .filename = filename,
                .token = filename_token,
            });
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected filename after 'load'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else if (std.mem.eql(u8, option, "blacklist")) {
        if (self.match(.Token_BeginList)) {
            while (self.match(.Token_String)) {
                const token = self.previous();
                const app_name = try self.processStringOwned(token.text);
                defer self.allocator.free(app_name);
                mappings.add_blacklist(app_name) catch |err| {
                    const msg = try std.fmt.allocPrint(self.allocator, "Failed to add '{s}' to blacklist: {s}", .{ app_name, @errorName(err) });
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                };
            }
            if (!self.match(.Token_EndList)) {
                const token = self.peek() orelse self.previous();
                self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ']' to close blacklist", self.current_file_path);
                return error.ParseErrorOccurred;
            }
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected '[' after 'blacklist'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else if (std.mem.eql(u8, option, "shell") or std.mem.eql(u8, option, "SHELL")) {
        if (self.match(.Token_String)) {
            const shell_path = try self.processStringOwned(self.previous().text);
            defer self.allocator.free(shell_path);
            mappings.set_shell(shell_path) catch |err| {
                const msg = try std.fmt.allocPrint(self.allocator, "Failed to set shell to '{s}': {s}", .{ shell_path, @errorName(err) });
                defer self.allocator.free(msg);
                self.error_info = try ParseError.fromToken(self.allocator, self.previous(), msg, self.current_file_path);
                return error.ParseErrorOccurred;
            };
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected shell path after 'shell'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else if (std.mem.eql(u8, option, "sequence_timeout")) {
        const number_token = self.peek() orelse self.previous();
        const ms = try self.parse_duration_ms();
        if (ms == 0) {
            self.error_info = try ParseError.fromToken(self.allocator, number_token, "sequence timeout must be greater than zero (0 would expire every sequence instantly)", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        // Last wins, like `.shell`.
        mappings.sequence_timeout_ms = ms;
    } else if (std.mem.eql(u8, option, "keyboard_type")) {
        const expected = "Expected keyboard type after 'keyboard_type': ansi, iso, or jis";
        if (!self.match(.Token_Identifier)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, expected, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        // Last wins, like `.shell`.
        mappings.keyboard_type = grabber_protocol.KeyboardType.fromString(self.previous().text) orelse {
            self.error_info = try ParseError.fromToken(self.allocator, self.previous(), expected, self.current_file_path);
            return error.ParseErrorOccurred;
        };
    } else if (std.mem.eql(u8, option, "device")) {
        try self.parse_device_decl(mappings);
    } else if (std.mem.eql(u8, option, "remap")) {
        try self.parse_remap_decl(mappings);
    } else if (std.mem.eql(u8, option, "path")) {
        // Two forms: single-entry `.path "/opt/homebrew/bin"` or list
        // `.path [ "/opt/homebrew/bin", "$HOME/.local/bin" ]`. Tilde and
        // $HOME are expanded at parse time so the stored entry is absolute.
        if (self.match(.Token_BeginList)) {
            while (self.match(.Token_String)) {
                try self.addPathEntry(mappings, self.previous());
            }
            if (!self.match(.Token_EndList)) {
                const token = self.peek() orelse self.previous();
                self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ']' to close path list", self.current_file_path);
                return error.ParseErrorOccurred;
            }
        } else if (self.match(.Token_String)) {
            try self.addPathEntry(mappings, self.previous());
        } else {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected path string or '[' after 'path'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
    } else {
        const msg = try std.fmt.allocPrint(self.allocator, "Unknown option '{s}'. Valid options are: alias, define, load, blacklist, shell, sequence_timeout, keyboard_type, device, remap, path", .{option});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, self.previous(), msg, self.current_file_path);
        return error.ParseErrorOccurred;
    }
}

pub fn processLoadDirectives(self: *Parser, mappings: *Mappings) !void {
    // Process each load directive
    for (self.load_directives.items) |directive| {
        const resolved_path = try self.resolveLoadPath(directive.filename);
        defer self.allocator.free(resolved_path);

        const content = std.Io.Dir.cwd().readFileAlloc(self.io, resolved_path, self.allocator, .limited(1 << 20)) catch {
            const msg = try std.fmt.allocPrint(self.allocator, "Could not open included file '{s}'", .{resolved_path});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, directive.token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        };
        defer self.allocator.free(content);

        const sentinel_path = std.Io.Dir.cwd().realPathFileAlloc(self.io, resolved_path, self.allocator) catch {
            const msg = try std.fmt.allocPrint(self.allocator, "Failed to resolve path '{s}': realpath failed", .{resolved_path});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, directive.token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        };
        const duped_path = try self.allocator.dupe(u8, sentinel_path);
        self.allocator.free(sentinel_path);
        try mappings.loaded_files.append(self.allocator, duped_path);

        // Create a new parser for the included file. We hand it the
        // parent's parser-scoped definitions by value-move so included
        // files can use aliases, commands, and process groups declared
        // in the parent. After parsing, move the maps back so the
        // parent owns any new entries the included file added.
        var included_parser = try Parser.init(self.allocator, self.io);
        included_parser.command_defs = self.command_defs;
        included_parser.process_groups = self.process_groups;
        included_parser.aliases = self.aliases;
        self.command_defs = .empty;
        self.process_groups = .empty;
        self.aliases = .empty;
        defer {
            // Move maps back to the parent before the included
            // parser's deinit so we don't double-free their entries.
            self.command_defs = included_parser.command_defs;
            self.process_groups = included_parser.process_groups;
            self.aliases = included_parser.aliases;
            included_parser.command_defs = .empty;
            included_parser.process_groups = .empty;
            included_parser.aliases = .empty;
            included_parser.deinit();
        }

        // Parse the included file. Use `duped_path` (owned by
        // mappings.loaded_files for the rest of the run) rather than
        // `resolved_path` (freed at end of this iteration) so any
        // ParseError.file_path slice points at long-lived memory.
        // Hoist parse errors to our own error_info so the top-level
        // caller (Skhd.init) logs the actual file:line:reason instead
        // of a bare "ParseErrorOccurred".
        included_parser.parseWithPath(mappings, content, duped_path) catch |err| {
            if (included_parser.error_info) |info| {
                self.error_info = info;
                included_parser.error_info = null;
            }
            return err;
        };

        // Recursively process any load directives in the included file
        included_parser.processLoadDirectives(mappings) catch |err| {
            if (included_parser.error_info) |info| {
                self.error_info = info;
                included_parser.error_info = null;
            }
            return err;
        };
    }
}

/// Expand a `.path` entry: strip surrounding quotes (already handled by
/// processStringOwned), resolve a leading `~` or `$HOME` to the user's home
/// directory, and store the absolute path in mappings.paths. We deliberately
/// don't support arbitrary `$VAR` — env at parse time can differ from env at
/// command-exec time, and the user can write absolute paths for everything
/// non-HOME.
fn addPathEntry(self: *Parser, mappings: *Mappings, token: Token) !void {
    const raw = try self.processStringOwned(token.text);
    defer self.allocator.free(raw);

    const expanded = expandHome(self.allocator, raw) catch |err| {
        const msg = try std.fmt.allocPrint(self.allocator, "Failed to expand path '{s}': {s}", .{ raw, @errorName(err) });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
    defer self.allocator.free(expanded);

    if (expanded.len == 0) {
        self.error_info = try ParseError.fromToken(self.allocator, token, "Empty path entry", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    mappings.add_path(expanded) catch |err| {
        const msg = try std.fmt.allocPrint(self.allocator, "Failed to add path '{s}': {s}", .{ expanded, @errorName(err) });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
}

fn expandHome(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    // `~` alone, or `~/...` → $HOME / $HOME + suffix.
    if (std.mem.eql(u8, raw, "~") or std.mem.startsWith(u8, raw, "~/")) {
        const home = @import("utils.zig").getenv("HOME") orelse return error.HomeNotSet;
        if (raw.len == 1) return allocator.dupe(u8, home);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, raw[1..] });
    }
    // `$HOME` or `$HOME/...` (no other $VAR forms supported).
    if (std.mem.eql(u8, raw, "$HOME") or std.mem.startsWith(u8, raw, "$HOME/")) {
        const home = @import("utils.zig").getenv("HOME") orelse return error.HomeNotSet;
        if (raw.len == 5) return allocator.dupe(u8, home);
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, raw[5..] });
    }
    return allocator.dupe(u8, raw);
}

fn resolveLoadPath(self: *Parser, filename: []const u8) ![]const u8 {
    // If the path is absolute, return it as-is
    if (std.fs.path.isAbsolute(filename)) {
        return try self.allocator.dupe(u8, filename);
    }

    // If we have a current file path, resolve relative to its directory
    if (self.current_file_path) |current_path| {
        const dir_path = std.fs.path.dirname(current_path) orelse ".";
        return try std.fs.path.join(self.allocator, &[_][]const u8{ dir_path, filename });
    }

    // Otherwise, treat as relative to current working directory
    return try self.allocator.dupe(u8, filename);
}

/// Build a comma-separated list of every HID name we accept in
/// `.remap`. Used in error messages so the user can see the full set
/// without reading source.
fn formatHidKeyNames(allocator: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (HidKeyMap.knownNames(), 0..) |n, i| {
        if (i != 0) try buf.appendSlice(allocator, ", ");
        try buf.appendSlice(allocator, n);
    }
    return buf.toOwnedSlice(allocator);
}

/// Parse `.remap <src> [device <alias>]` followed by either `:` (colon
/// form, simple HID-level remap) or `{ ... }` (block form, tap-hold).
/// Required device guard: global remaps would clobber other keyboards.
fn parse_remap_decl(self: *Parser, mappings: *Mappings) !void {
    const src_token = self.peek() orelse {
        self.error_info = try ParseError.fromToken(self.allocator, self.previous(), "Expected source key after '.remap'", self.current_file_path);
        return error.ParseErrorOccurred;
    };
    switch (src_token.type) {
        .Token_Literal, .Token_Modifier, .Token_Identifier, .Token_Key => {},
        else => {
            self.error_info = try ParseError.fromToken(self.allocator, src_token, "Expected key name (e.g., caps_lock, lctrl, escape) as remap source", self.current_file_path);
            return error.ParseErrorOccurred;
        },
    }
    self.advance();

    const src_usage = HidKeyMap.lookup(src_token.text) orelse {
        const names = try formatHidKeyNames(self.allocator);
        defer self.allocator.free(names);
        const msg = try std.fmt.allocPrint(self.allocator, "Source '{s}' has no HID-level mapping. Use HID-standard names (physical-position, layout-independent — different from skhd -o output). Available names: {s}", .{ src_token.text, names });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, src_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };

    if (!self.match(.Token_BeginList)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "'.remap' requires a [device <alias>] guard. Global remaps are not supported (would clobber other keyboards).", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    if (!self.match(.Token_Identifier)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected 'device' inside guard", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    if (!std.mem.eql(u8, self.previous().text, "device")) {
        self.error_info = try ParseError.fromToken(self.allocator, self.previous(), "Expected 'device' keyword inside guard", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    if (!self.match(.Token_Identifier)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected device alias name after 'device'", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const alias_token = self.previous();
    const alias_name = alias_token.text;
    if (!mappings.device_aliases.contains(alias_name)) {
        const msg = try std.fmt.allocPrint(self.allocator, "Unknown device alias '{s}'. Declare it with '.device {s} {{ vendor: 0x..., product: 0x... }}' first.", .{ alias_name, alias_name });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, alias_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    }
    if (!self.match(.Token_EndList)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ']' to close device guard", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    // Branch: colon form (`.remap X [device d] : Y`) vs block form
    // (`.remap X [device d] { tap: ..., hold: ..., ... }`).
    if (self.peek_check(.Token_BeginBlock)) {
        _ = self.advance();
        try self.parse_remap_block_body(mappings, src_token, src_usage, alias_name);
        return;
    }

    // Colon form (simple HID-level swap). Right-hand side is grabbed
    // by Token_Command which runs to newline.
    if (!self.match(.Token_Command)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected ':' followed by destination key, or '{' for the tap-hold block form", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const dst_token = self.previous();
    const dst_name = std.mem.trim(u8, dst_token.text, " \t");
    if (dst_name.len == 0) {
        self.error_info = try ParseError.fromToken(self.allocator, dst_token, "Empty destination — expected a key name (e.g., lctrl)", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const dst_usage = HidKeyMap.lookup(dst_name) orelse {
        const names = try formatHidKeyNames(self.allocator);
        defer self.allocator.free(names);
        const msg = try std.fmt.allocPrint(self.allocator, "Destination '{s}' has no HID-level mapping. Use HID-standard names (different from skhd -o output). Available names: {s}", .{ dst_name, names });
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, dst_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };

    mappings.add_remap(src_usage, dst_usage, alias_name) catch |err| {
        if (err == error.RemapConflict) {
            const msg = try std.fmt.allocPrint(self.allocator, "Source key '{s}' is already claimed by another .remap or .remap{{}} on device '{s}'", .{ src_token.text, alias_name });
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, src_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        return err;
    };
}

/// Parse the body of `.remap X [device d] { ... }`. The opening `{`
/// has already been consumed.
fn parse_remap_block_body(self: *Parser, mappings: *Mappings, src_token: Token, src_usage: u32, alias_name: []const u8) !void {
    var tap_usage: ?u32 = null;
    var hold_usage: ?u32 = null;
    var hold_target_text: []const u8 = "";
    var timeout_ms: u32 = 200;
    var permissive_hold: bool = true;
    var hold_on_other_key_press: bool = false;
    var retro_tap: bool = false;

    while (!self.match(.Token_EndBlock)) {
        if (!self.match(.Token_Identifier)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected field name (tap, hold, timeout, permissive_hold, hold_on_other_key_press, retro_tap) or '}'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        const field_token = self.previous();
        const field = field_token.text;

        if (!self.match(.Token_Colon)) {
            const token = self.peek() orelse self.previous();
            const msg = try std.fmt.allocPrint(self.allocator, "Expected ':' after field name '{s}'", .{field});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        if (std.mem.eql(u8, field, "tap")) {
            tap_usage = try self.parse_keysym_value();
        } else if (std.mem.eql(u8, field, "hold")) {
            // Capture the raw token text so we can emit a clear
            // "layer holds aren't wired up yet" diagnostic for things
            // like `hold : fn_layer` (a mode name, not a key).
            const peeked = self.peek() orelse self.previous();
            hold_target_text = peeked.text;
            hold_usage = HidKeyMap.lookup(peeked.text) orelse blk: {
                // Not a HID key — could be a layer name. Consume the
                // token, leave hold_usage null, validate later.
                self.advance();
                break :blk null;
            };
            if (hold_usage != null) self.advance();
        } else if (std.mem.eql(u8, field, "timeout")) {
            timeout_ms = try self.parse_duration_ms();
        } else if (std.mem.eql(u8, field, "permissive_hold")) {
            permissive_hold = try self.parse_bool_on_off();
        } else if (std.mem.eql(u8, field, "hold_on_other_key_press")) {
            hold_on_other_key_press = try self.parse_bool_on_off();
        } else if (std.mem.eql(u8, field, "retro_tap")) {
            retro_tap = try self.parse_bool_on_off();
        } else {
            const msg = try std.fmt.allocPrint(self.allocator, "Unknown field '{s}' in .remap block. Supported: tap, hold, timeout, permissive_hold, hold_on_other_key_press, retro_tap", .{field});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, field_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        _ = self.match(.Token_Comma);
    }

    if (tap_usage == null) {
        self.error_info = try ParseError.fromToken(self.allocator, src_token, "Missing required field 'tap' in .remap block", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    var hold_layer: ?[]const u8 = null;
    if (hold_usage == null) {
        // Layer-hold case: `hold : <mode_name>` instead of a HID key.
        // Look up the name in the mode_map; if it's not a known mode,
        // surface a real error.
        if (hold_target_text.len == 0 or !mappings.mode_map.contains(hold_target_text)) {
            self.error_info = try ParseError.fromToken(self.allocator, src_token, "Missing required field 'hold' in .remap block. (For a plain remap with no tap-vs-hold, use the colon form: .remap KEY [device D] : TARGET)", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        hold_layer = hold_target_text;
    }

    mappings.add_taphold(.{
        .src_usage = src_usage,
        .tap_usage = tap_usage.?,
        .hold_usage = hold_usage orelse 0,
        .hold_layer = hold_layer,
        .device_alias = alias_name,
        .timeout_ms = timeout_ms,
        .permissive_hold = permissive_hold,
        .hold_on_other_key_press = hold_on_other_key_press,
        .retro_tap = retro_tap,
    }) catch |err| {
        if (err == error.RemapConflict) {
            const msg = try std.fmt.allocPrint(self.allocator, "Source key '{s}' is already claimed by another .remap or .remap{{}} on device '{s}'", .{ src_token.text, alias_name });
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, src_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        return err;
    };
}

fn parse_keysym_value(self: *Parser) !u32 {
    const token = self.peek() orelse {
        self.error_info = try ParseError.fromToken(self.allocator, self.previous(), "Expected key name", self.current_file_path);
        return error.ParseErrorOccurred;
    };
    switch (token.type) {
        .Token_Literal, .Token_Modifier, .Token_Identifier, .Token_Key => {},
        else => {
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected key name (e.g., escape, lctrl, space)", self.current_file_path);
            return error.ParseErrorOccurred;
        },
    }
    self.advance();
    return HidKeyMap.lookup(token.text) orelse {
        const msg = try std.fmt.allocPrint(self.allocator, "Unknown key '{s}'. Supported names live in src/HidKeyMap.zig.", .{token.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
}

fn parse_duration_ms(self: *Parser) !u32 {
    if (!self.match(.Token_Key)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected number for duration (e.g., 120 or 120ms)", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const num_token = self.previous();
    const value = std.fmt.parseInt(u32, num_token.text, 10) catch {
        const msg = try std.fmt.allocPrint(self.allocator, "Invalid duration '{s}'", .{num_token.text});
        defer self.allocator.free(msg);
        self.error_info = try ParseError.fromToken(self.allocator, num_token, msg, self.current_file_path);
        return error.ParseErrorOccurred;
    };
    // Optional unit suffix: `ms` (no-op, timeouts are already ms) or `s`.
    //
    // The suffix must sit on the same line as the number. Newlines are not
    // tokens, and `resolveIdentifierType` lexes ANY single character as a
    // Token_Key — so a bare `s` starting the next line is otherwise
    // indistinguishable from a seconds suffix. Without the line check,
    //
    //     .sequence_timeout 500
    //     s : echo hi
    //
    // would parse as 500 SECONDS and orphan `: echo hi`.
    if (self.peek()) |t| {
        if (t.line == num_token.line) {
            if (t.type == .Token_Identifier and std.mem.eql(u8, t.text, "ms")) {
                _ = self.advance();
            } else if (t.type == .Token_Key and std.mem.eql(u8, t.text, "s")) {
                _ = self.advance();
                return std.math.mul(u32, value, 1000) catch {
                    const msg = try std.fmt.allocPrint(self.allocator, "Duration '{s}s' overflows the millisecond range", .{num_token.text});
                    defer self.allocator.free(msg);
                    self.error_info = try ParseError.fromToken(self.allocator, num_token, msg, self.current_file_path);
                    return error.ParseErrorOccurred;
                };
            }
        }
    }
    return value;
}

fn parse_bool_on_off(self: *Parser) !bool {
    if (!self.match(.Token_Identifier)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected 'on' or 'off'", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const t = self.previous();
    if (std.mem.eql(u8, t.text, "on") or std.mem.eql(u8, t.text, "true")) return true;
    if (std.mem.eql(u8, t.text, "off") or std.mem.eql(u8, t.text, "false")) return false;
    const msg = try std.fmt.allocPrint(self.allocator, "Expected 'on' or 'off', got '{s}'", .{t.text});
    defer self.allocator.free(msg);
    self.error_info = try ParseError.fromToken(self.allocator, t, msg, self.current_file_path);
    return error.ParseErrorOccurred;
}

/// Parse `.device <name> { vendor: 0x..., product: 0x... }`.
fn parse_device_decl(self: *Parser, mappings: *Mappings) !void {
    if (!self.match(.Token_Identifier)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected device alias name after '.device'", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    const name_token = self.previous();
    const name = name_token.text;

    if (!self.match(.Token_BeginBlock)) {
        const token = self.peek() orelse self.previous();
        self.error_info = try ParseError.fromToken(self.allocator, token, "Expected '{' after device alias name (use form: .device <name> { vendor: 0x..., product: 0x... })", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    var vendor: ?u32 = null;
    var product: ?u32 = null;

    while (!self.match(.Token_EndBlock)) {
        if (!self.match(.Token_Identifier)) {
            const token = self.peek() orelse self.previous();
            self.error_info = try ParseError.fromToken(self.allocator, token, "Expected field name (vendor / product) or '}'", self.current_file_path);
            return error.ParseErrorOccurred;
        }
        const field_token = self.previous();
        const field_name = field_token.text;

        if (!self.match(.Token_Colon)) {
            const token = self.peek() orelse self.previous();
            const msg = try std.fmt.allocPrint(self.allocator, "Expected ':' after field name '{s}'", .{field_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        if (!self.match(.Token_Key_Hex)) {
            const token = self.peek() orelse self.previous();
            const msg = try std.fmt.allocPrint(self.allocator, "Expected hex value (e.g., 0x05AC) for field '{s}'", .{field_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        const value = try self.parse_key_hex();

        if (std.mem.eql(u8, field_name, "vendor")) {
            if (vendor != null) {
                self.error_info = try ParseError.fromToken(self.allocator, field_token, "Duplicate field 'vendor'", self.current_file_path);
                return error.ParseErrorOccurred;
            }
            vendor = value;
        } else if (std.mem.eql(u8, field_name, "product")) {
            if (product != null) {
                self.error_info = try ParseError.fromToken(self.allocator, field_token, "Duplicate field 'product'", self.current_file_path);
                return error.ParseErrorOccurred;
            }
            product = value;
        } else {
            const msg = try std.fmt.allocPrint(self.allocator, "Unknown field '{s}' in .device block. Supported fields: vendor, product", .{field_name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, field_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }

        _ = self.match(.Token_Comma);
    }

    if (vendor == null) {
        self.error_info = try ParseError.fromToken(self.allocator, name_token, "Missing required field 'vendor' in .device block", self.current_file_path);
        return error.ParseErrorOccurred;
    }
    if (product == null) {
        self.error_info = try ParseError.fromToken(self.allocator, name_token, "Missing required field 'product' in .device block", self.current_file_path);
        return error.ParseErrorOccurred;
    }

    mappings.add_device_alias(name, vendor.?, product.?) catch |err| {
        if (err == error.DeviceAliasAlreadyExists) {
            const msg = try std.fmt.allocPrint(self.allocator, "Device alias '{s}' already declared", .{name});
            defer self.allocator.free(msg);
            self.error_info = try ParseError.fromToken(self.allocator, name_token, msg, self.current_file_path);
            return error.ParseErrorOccurred;
        }
        return err;
    };
}

test "init" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
}

test "Parse" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\cmd + shift - h [
        \\    "notepad.exe": echo "notepad"
        \\    "chrome.exe": echo "chrome"
        \\    "firefox.exe" | cmd + shift - h
        \\    *: ~
        \\]
    );

    // Verify the hotkey was created
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);
}

test "Parse mode decl" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings, ":: mode : command");
    // print("{s}\n", .{mappings});
}

test "Parse mode decl capture" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings, ":: mode @: command");
    // print("{s}\n", .{mappings});
}

test "double mode free" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\ ::game
        \\ ::work
        \\ game, work < ctrl + shift - h: echo
    );
    // print("{s}\n", .{mappings});
}

test "sequences live in hotkey_map as ordinary hotkeys" {
    const alloc = std.testing.allocator;
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    try parser.parse(&mappings,
        \\cmd - q, cmd - q [
        \\    "Protected App" | cmd - q
        \\]
    );
    const mode = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), mode.hotkey_map.count());

    var it = mode.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    try std.testing.expect(hk.isSequence());
    try std.testing.expectEqual(@as(usize, 2), hk.chords.len);
    try std.testing.expectEqual(@as(usize, 2), mappings.max_chords);
    // Mappings owns it, like every other hotkey.
    try std.testing.expectEqual(@as(usize, 1), mappings.hotkeys.items.len);
}

test "uniqueness rule gates prefix conflicts on process scope" {
    const alloc = std.testing.allocator;

    // Commands lex to end-of-line, so process lists carrying a `:` action
    // must put the closing ']' on its own line.

    // Disjoint scopes: decidable, so allowed.
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try parser.parse(&mappings,
            \\cmd - q [
            \\    "Terminal" : echo terminal
            \\]
            \\cmd - q, cmd - q [
            \\    "Protected App" : echo protected
            \\]
        );
    }

    // Overlapping scopes used to be `AmbiguousSequencePrefix`. Under the
    // fallback design the shorter binding is the longer one's fallback:
    // cmd-q in Terminal defers `echo now` and fires it if the second chord
    // never arrives. Legal, and no longer ambiguous.
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try parser.parse(&mappings,
            \\cmd - q [
            \\    "Terminal" : echo now
            \\]
            \\cmd - q, cmd - q [
            \\    "Terminal" : echo later
            \\]
        );
        try std.testing.expectEqual(@as(usize, 2), mappings.mode_map.get("default").?.hotkey_map.count());
    }

    // A bare hotkey is wildcard-scoped, so it overlaps every explicit scope —
    // and is therefore the fallback for the sequence, everywhere the sequence
    // applies. Also legal now.
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try parser.parse(&mappings,
            \\cmd - q : echo immediate
            \\cmd - q, cmd - q [
            \\    "Protected App" : echo protected
            \\]
        );
        try std.testing.expectEqual(@as(usize, 2), mappings.mode_map.get("default").?.hotkey_map.count());
    }

    // Identical chords + disjoint explicit scopes: HotkeyMap keys on chords
    // alone, so this must still be rejected as a duplicate even though the
    // scopes don't overlap — otherwise put() silently drops the second entry.
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        const result = parser.parse(&mappings,
            \\cmd - a [
            \\    "Terminal" : echo terminal
            \\]
            \\cmd - a [
            \\    "Firefox" : echo firefox
            \\]
        );
        try std.testing.expectError(error.ParseErrorOccurred, result);
        try std.testing.expect(std.mem.containsAtLeast(u8, parser.error_info.?.message, 1, "Duplicate hotkey"));
    }

    // Overlapping-but-not-identical chords (flags differ) + disjoint explicit
    // scopes: must still parse as two distinct entries, disambiguated at
    // runtime by PrefixLookupContext.
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try parser.parse(&mappings,
            \\alt - a [
            \\    "Terminal" : echo terminal
            \\]
            \\lalt - a [
            \\    "Firefox" : echo firefox
            \\]
        );
        const default_mode = mappings.mode_map.get("default").?;
        try std.testing.expectEqual(@as(usize, 2), default_mode.hotkey_map.count());
    }
}

test "shared incomplete prefixes are allowed" {
    const alloc = std.testing.allocator;
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
    try parser.parse(&mappings,
        \\cmd - k, cmd - c : echo comment
        \\cmd - k, cmd - u : echo uncomment
    );
    try std.testing.expectEqual(@as(usize, 2), mappings.mode_map.get("default").?.hotkey_map.count());
}

test "parse three-chord sequence and reject missing chord" {
    const alloc = std.testing.allocator;
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try parser.parse(&mappings, "cmd - k, cmd - c, alt - q : echo sequence");
        var it = mappings.mode_map.get("default").?.hotkey_map.iterator();
        try std.testing.expectEqual(@as(usize, 3), it.next().?.key_ptr.*.chords.len);
        try std.testing.expectEqual(@as(usize, 3), mappings.max_chords);
    }
    {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, "cmd - q, : echo invalid"));
        try std.testing.expect(std.mem.containsAtLeast(u8, parser.error_info.?.message, 1, "Expected complete hotkey chord"));
    }
}

test "multi-mode declaration with sequence chords" {
    const alloc = std.testing.allocator;
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
    // Mode-list commas and chord commas cannot collide: mode lists require
    // '<', and key tokens lex as Token_Key rather than Token_Identifier.
    try parser.parse(&mappings,
        \\:: alpha
        \\:: beta
        \\alpha, beta < cmd - k, cmd - c : echo both
    );
    try std.testing.expectEqual(@as(usize, 1), mappings.mode_map.get("alpha").?.hotkey_map.count());
    try std.testing.expectEqual(@as(usize, 1), mappings.mode_map.get("beta").?.hotkey_map.count());
    // One hotkey, two modes — not two hotkeys.
    try std.testing.expectEqual(@as(usize, 1), mappings.hotkeys.items.len);
}

test "every action form works on a sequence" {
    const alloc = std.testing.allocator;
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    // The spec's grammar-coverage table, in one config: process group,
    // command reference with a placeholder, unbound, mode activation,
    // per-chord hex/literal/alias forms.
    try parser.parse(&mappings,
        \\:: winmode
        \\.define native_apps ["Finder", "Terminal"]
        \\.define notify : echo {{1}}
        \\cmd - k, cmd - c [ @native_apps | end ]
        \\cmd - k, cmd - n : @notify("hi")
        \\cmd - k, cmd - u ~
        \\cmd - k, cmd - m ; winmode : echo entering
        \\cmd - 0x1B, alt - return : echo mixed
    );

    const mode = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 5), mode.hotkey_map.count());
    try std.testing.expectEqual(@as(usize, 5), mappings.hotkeys.items.len);
    for (mappings.hotkeys.items) |hk| {
        try std.testing.expect(hk.isSequence());
        try std.testing.expectEqual(@as(usize, 2), hk.chords.len);
    }
}

test "load directive" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Parse main content with .load directive
    const main_content =
        \\.load "testdata/test_included.skhdrc"
        \\cmd - m : echo 'from main file'
    ;

    try parser.parse(&mappings, main_content);
    try parser.processLoadDirectives(&mappings);

    // Check that both hotkeys were loaded
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() >= 2);
}

test "load directive with cross-file mode reference" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Parse main content with mode definition and .load directive
    const main_content =
        \\:: mymode
        \\.load "testdata/test_included_mode.skhdrc"
        \\cmd - m : echo 'from main file'
    ;

    try parser.parse(&mappings, main_content);
    try parser.processLoadDirectives(&mappings);

    // Check that mode exists and has the hotkey from included file
    try std.testing.expect(mappings.mode_map.contains("mymode"));
    const mode = mappings.mode_map.get("mymode").?;
    try std.testing.expect(mode.hotkey_map.count() > 0);
}

test "nested load directives" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Parse main content that loads nested1
    const main_content =
        \\.load "testdata/test_nested1.skhdrc"
        \\cmd - m : echo 'from main'
    ;

    try parser.parse(&mappings, main_content);
    try parser.processLoadDirectives(&mappings);

    // Check that all three hotkeys were loaded
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() >= 3);
}

test "load directive with relative paths" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Parse main content that loads the loader from testdata directory
    const main_content =
        \\.load "testdata/loader.skhdrc"
        \\cmd - m : echo 'from main'
    ;

    try parser.parseWithPath(&mappings, main_content, "test.skhdrc");
    try parser.processLoadDirectives(&mappings);

    // Check that all hotkeys were loaded (main + loader + sub)
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() >= 3);
}

test "load directive shares aliases with included files" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Include the PID, not just random_seed: `zig build test` runs this same
    // test in several test binaries concurrently and hands them all the same
    // --seed, so a seed-only path collides across processes and they race on
    // the shared /tmp file (one's deinit deletes it mid-load in another).
    const test_id = std.testing.random_seed;
    const include_path = try std.fmt.allocPrint(alloc, "/tmp/skhd_alias_include_{d}_{d}.skhdrc", .{ test_id, std.c.getpid() });
    defer alloc.free(include_path);
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, include_path) catch {};

    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = include_path, .data = "$hyper - h : echo included" });

    const main_content = try std.fmt.allocPrint(alloc,
        \\.alias $hyper cmd + alt + ctrl + shift
        \\.load "{s}"
    , .{include_path});
    defer alloc.free(main_content);

    try parser.parse(&mappings, main_content);
    try parser.processLoadDirectives(&mappings);

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), default.hotkey_map.count());
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    const expected = ModifierFlag{ .cmd = true, .alt = true, .control = true, .shift = true };
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(hk.chords[0].flags)));
}

test "config duplicate detection allows disjoint side-specific modifiers" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\lcmd - a : echo left
        \\rcmd - a : echo right
    );

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 2), default.hotkey_map.count());
}

test "shell directive" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test default shell (should be from $SHELL env or /bin/bash)
    const default_shell = mappings.shell;
    try std.testing.expect(default_shell.len > 0);

    // Parse config with .shell directive
    const content =
        \\.shell "/bin/zsh"
        \\cmd - t : echo "test"
    ;
    try parser.parse(&mappings, content);

    // Verify shell was updated
    try std.testing.expectEqualStrings("/bin/zsh", mappings.shell);
}

test "a shorter binding may be a prefix of a longer sequence" {
    const alloc = std.testing.allocator;
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    // The motivating case: a global binding shadows an app's native shortcut.
    // In Chrome one Cmd-K runs yabai after the timeout; two send Chrome its
    // own Cmd-K. Everywhere else Cmd-K fires yabai instantly, because the
    // sequence isn't applicable so no longer match exists to wait for.
    // This was `AmbiguousSequencePrefix` before the fallback design.
    try parser.parse(&mappings,
        \\lcmd - k : echo yabai-focus
        \\cmd - k, cmd - k [
        \\    "Google Chrome" | cmd - k
        \\]
    );
    try std.testing.expectEqual(@as(usize, 2), mappings.mode_map.get("default").?.hotkey_map.count());
}

test "prefix fallback rejects ~ and -> on the shorter binding" {
    const alloc = std.testing.allocator;

    // Both mean "let the key reach the app", but a prefix chord is consumed
    // the instant it arrives — 300ms later there is no event left to deliver.
    const rejected = [_][]const u8{
        \\lcmd - k ~
        \\cmd - k, cmd - k : echo seq
        ,
        \\lcmd - k -> : echo shorter
        \\cmd - k, cmd - k : echo seq
        ,
    };
    for (rejected) |src| {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, src));
        try std.testing.expect(std.mem.containsAtLeast(u8, parser.error_info.?.message, 1, "cannot"));
    }
}

test "equal-length and identical conflicts still error" {
    const alloc = std.testing.allocator;
    const rejected = [_][]const u8{
        // identical chords, both wildcard-scoped
        \\cmd - a : echo first
        \\cmd - a : echo second
        ,
        // identical chords, disjoint scopes: HotkeyMap keys on chords alone
        \\cmd - a [
        \\    "Terminal" : echo t
        \\]
        \\cmd - a [
        \\    "Firefox" : echo f
        \\]
        ,
        // equal-length sequences that overlap in scope
        \\cmd - k, cmd - c : echo one
        \\cmd - k, cmd - c : echo two
        ,
    };
    for (rejected) |src| {
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, src));
    }
}

test "parseKeySpec accepts a bare chord" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { spec: []const u8, flags: ModifierFlag, key: u32 }{
        .{ .spec = "cmd - q", .flags = .{ .cmd = true }, .key = c.kVK_ANSI_Q },
        .{ .spec = "f19", .flags = .{ .@"fn" = true }, .key = c.kVK_F19 },
        .{ .spec = "cmd + shift - a", .flags = .{ .cmd = true, .shift = true }, .key = c.kVK_ANSI_A },
        .{ .spec = "0x0C", .flags = .{}, .key = 0x0C },
    };
    for (cases) |case| {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        const chord = try parser.parseKeySpec(case.spec);
        try std.testing.expectEqual(case.key, chord.key);
        try std.testing.expectEqual(@as(u32, @bitCast(case.flags)), @as(u32, @bitCast(chord.flags)));
    }
}

test "parseKeySpec rejects config grammar and talks about keys, not modes" {
    const alloc = std.testing.allocator;

    // A keyspec is not a config line. Routing `-k` through parse() made a
    // leading word read as a mode name, so `skhd -k "hello world"` reported
    // "Mode 'hello' not found" — nonsense to someone synthesizing a keypress.
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parseKeySpec("hello world"));
        const msg = parser.error_info.?.message;
        try std.testing.expect(!std.mem.containsAtLeast(u8, msg, 1, "Mode"));
        try std.testing.expect(!std.mem.containsAtLeast(u8, msg, 1, "::"));
    }

    // Modes, process lists and actions are all config-file concepts that a
    // keyspec must not accept.
    const rejected = [_][]const u8{
        "cmd - q [ \"Finder\" : echo x ]",
        "cmd - q : echo hi",
        "cmd - q | cmd - w",
        "hello world",
        "",
        "cmd -",
        "cmd - zzz",
    };
    for (rejected) |spec| {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parseKeySpec(spec));
        try std.testing.expect(parser.error_info != null);
    }
}

test "sequence_timeout directive" {
    const alloc = std.testing.allocator;

    // Default when the directive is absent.
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try parser.parse(&mappings, "cmd - k, cmd - c : echo seq");
        try std.testing.expectEqual(@as(u32, 300), mappings.sequence_timeout_ms);
    }

    // Bare number, explicit ms, and seconds all land in milliseconds.
    const cases = [_]struct { src: []const u8, want: u32 }{
        .{ .src = ".sequence_timeout 500", .want = 500 },
        .{ .src = ".sequence_timeout 500ms", .want = 500 },
        .{ .src = ".sequence_timeout 1s", .want = 1000 },
    };
    for (cases) |case| {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try parser.parse(&mappings, case.src);
        try std.testing.expectEqual(case.want, mappings.sequence_timeout_ms);
    }

    // Last wins, like .shell.
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try parser.parse(&mappings,
            \\.sequence_timeout 400
            \\.sequence_timeout 700
        );
        try std.testing.expectEqual(@as(u32, 700), mappings.sequence_timeout_ms);
    }
}

test "sequence_timeout rejects zero and garbage" {
    const alloc = std.testing.allocator;

    // 0 would expire the prefix instantly, making every sequence unreachable
    // while permanently swallowing its first chord.
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, ".sequence_timeout 0"));
        try std.testing.expect(std.mem.containsAtLeast(u8, parser.error_info.?.message, 1, "must be greater than zero"));
    }
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, ".sequence_timeout"));
    }
}

test "keyboard_type directive" {
    const alloc = std.testing.allocator;

    // Default when the directive is absent.
    {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try parser.parse(&mappings, "cmd - k : echo k");
        try std.testing.expectEqual(grabber_protocol.KeyboardType.ansi, mappings.keyboard_type);
    }

    const cases = [_]struct { src: []const u8, want: grabber_protocol.KeyboardType }{
        .{ .src = ".keyboard_type ansi", .want = .ansi },
        .{ .src = ".keyboard_type iso", .want = .iso },
        .{ .src = ".keyboard_type jis", .want = .jis },
        // Last wins, like .shell.
        .{ .src = ".keyboard_type iso\n.keyboard_type jis", .want = .jis },
        // A following binding still parses.
        .{ .src = ".keyboard_type iso\ncmd - k : echo k", .want = .iso },
    };
    for (cases) |case| {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try parser.parse(&mappings, case.src);
        try std.testing.expectEqual(case.want, mappings.keyboard_type);
    }
}

test "keyboard_type rejects unknown and missing values" {
    const alloc = std.testing.allocator;

    for ([_][]const u8{ ".keyboard_type azerty", ".keyboard_type", ".keyboard_type \"iso\"" }) |src| {
        var parser = try Parser.init(alloc, std.testing.io);
        defer parser.deinit();
        var mappings = try Mappings.init(alloc, std.testing.io);
        defer mappings.deinit();
        try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, src));
        try std.testing.expect(std.mem.containsAtLeast(u8, parser.error_info.?.message, 1, "ansi, iso, or jis"));
    }
}

test "tap-hold timeout accepts ms and s suffixes" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // parse_duration_ms is shared with .sequence_timeout, so seconds support
    // lands here too — which is what SYNTAX.md's grammar already promised.
    try parser.parse(&mappings,
        \\.device builtin { vendor: 0x05AC, product: 0x0342 }
        \\.remap caps_lock [device builtin] {
        \\    tap     : escape
        \\    hold    : lctrl
        \\    timeout : 1s
        \\}
        \\.remap space [device builtin] {
        \\    tap     : space
        \\    hold    : lalt
        \\    timeout : 250ms
        \\}
    );
    try std.testing.expectEqual(@as(usize, 2), mappings.tapholds.items.len);
    try std.testing.expectEqual(@as(u32, 1000), mappings.tapholds.items[0].timeout_ms);
    try std.testing.expectEqual(@as(u32, 250), mappings.tapholds.items[1].timeout_ms);
}

test "duration suffix must be on the same line as the number" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // The tokenizer drops newlines and lexes any single character as a
    // Token_Key, so a bare `s` on the next line is indistinguishable from a
    // seconds suffix without comparing line numbers. Consuming it here would
    // silently mean 500 SECONDS and orphan `: echo hi`.
    try parser.parse(&mappings,
        \\.sequence_timeout 500
        \\s : echo hi
    );
    try std.testing.expectEqual(@as(u32, 500), mappings.sequence_timeout_ms);

    const mode = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), mode.hotkey_map.count());
    var it = mode.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    try std.testing.expectEqual(@as(u32, c.kVK_ANSI_S), hk.chords[0].key);
}

test "shell directive with spaces" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Parse config with .shell directive containing spaces
    const content =
        \\.shell "/usr/local/bin/fish"
        \\cmd - f : echo "fish shell"
    ;
    try parser.parse(&mappings, content);

    // Verify shell was updated
    try std.testing.expectEqualStrings("/usr/local/bin/fish", mappings.shell);
}

test "shell directive error handling" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test missing shell path
    const content = ".shell";
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));
}

test "path directive single entry" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings, ".path \"/opt/homebrew/bin\"");
    try std.testing.expectEqual(@as(usize, 1), mappings.paths.items.len);
    try std.testing.expectEqualStrings("/opt/homebrew/bin", mappings.paths.items[0]);
}

test "path directive list form" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    const content =
        \\.path [
        \\    "/opt/homebrew/bin"
        \\    "/usr/local/bin"
        \\]
    ;
    try parser.parse(&mappings, content);
    try std.testing.expectEqual(@as(usize, 2), mappings.paths.items.len);
    try std.testing.expectEqualStrings("/opt/homebrew/bin", mappings.paths.items[0]);
    try std.testing.expectEqualStrings("/usr/local/bin", mappings.paths.items[1]);
}

test "path directive expands tilde and HOME" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    const home = @import("utils.zig").getenv("HOME") orelse return error.SkipZigTest;

    try parser.parse(&mappings,
        \\.path "~/.local/bin"
        \\.path "$HOME/bin"
    );
    try std.testing.expectEqual(@as(usize, 2), mappings.paths.items.len);

    const tilde_expanded = try std.fmt.allocPrint(alloc, "{s}/.local/bin", .{home});
    defer alloc.free(tilde_expanded);
    try std.testing.expectEqualStrings(tilde_expanded, mappings.paths.items[0]);

    const home_expanded = try std.fmt.allocPrint(alloc, "{s}/bin", .{home});
    defer alloc.free(home_expanded);
    try std.testing.expectEqualStrings(home_expanded, mappings.paths.items[1]);
}

test "path directive missing argument errors" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, ".path"));
}

test "command definition without placeholders" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a simple command
    const content =
        \\.define focus_recent : yabai -m window --focus recent || yabai -m space --focus recent
        \\cmd - tab : @focus_recent
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined
    try std.testing.expect(parser.command_defs.contains("focus_recent"));

    // Verify hotkey was created with expanded command
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);

    // Verify command expanded correctly
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = 0x30 }; // tab key
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;
    const cmd = hotkey.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --focus recent || yabai -m space --focus recent", cmd.command);
}

test "command definition with single placeholder" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command with one placeholder
    const content =
        \\.define yabai_focus : yabai -m window --focus {{1}} || yabai -m display --focus {{1}}
        \\lcmd - h : @yabai_focus("west")
        \\lcmd - j : @yabai_focus("south")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined with correct max_placeholder
    try std.testing.expect(parser.command_defs.contains("yabai_focus"));
    const cmd_def = parser.command_defs.get("yabai_focus").?;
    try std.testing.expectEqual(@as(u8, 1), cmd_def.max_placeholder);

    // Verify hotkeys were created
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 2);

    // Verify hotkeys expand to correct commands
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress1 = Hotkey.KeyPress{ .flags = .{ .lcmd = true }, .key = c.kVK_ANSI_H };
    const hotkey1 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress1}, ctx).?;
    const cmd1 = hotkey1.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --focus west || yabai -m display --focus west", cmd1.command);
    const keypress2 = Hotkey.KeyPress{ .flags = .{ .lcmd = true }, .key = c.kVK_ANSI_J };
    const hotkey2 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress2}, ctx).?;
    const cmd2 = hotkey2.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --focus south || yabai -m display --focus south", cmd2.command);
}

test "command definition with multiple placeholders" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command with multiple placeholders
    const content =
        \\.define window_action : yabai -m window --{{1}} {{2}} || yabai -m display --{{1}} {{2}}
        \\cmd + shift - h : @window_action("swap", "west")
        \\cmd + shift - j : @window_action("swap", "south")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined with correct max_placeholder
    try std.testing.expect(parser.command_defs.contains("window_action"));
    const cmd_def = parser.command_defs.get("window_action").?;
    try std.testing.expectEqual(@as(u8, 2), cmd_def.max_placeholder);

    // Verify hotkeys were created
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 2);

    // Verify commands expanded correctly
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress1 = Hotkey.KeyPress{ .flags = .{ .cmd = true, .shift = true }, .key = c.kVK_ANSI_H };
    const hotkey1 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress1}, ctx).?;
    const cmd1 = hotkey1.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --swap west || yabai -m display --swap west", cmd1.command);

    const keypress2 = Hotkey.KeyPress{ .flags = .{ .cmd = true, .shift = true }, .key = c.kVK_ANSI_J };
    const hotkey2 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress2}, ctx).?;
    const cmd2 = hotkey2.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --swap south || yabai -m display --swap south", cmd2.command);
}

test "command definition with repeated placeholders" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command where same placeholder appears multiple times
    const content =
        \\.define notify : osascript -e 'display notification "{{1}}" with title "{{1}}"'
        \\cmd - n : @notify("Test Message")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined
    try std.testing.expect(parser.command_defs.contains("notify"));

    // Verify hotkey was created
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);

    // Verify placeholder replaced correctly in both locations
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = c.kVK_ANSI_N };
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;
    const cmd = hotkey.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "osascript -e 'display notification \"Test Message\" with title \"Test Message\"'", cmd.command);
}

test "command definition error: wrong argument count" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command expecting 2 arguments but provide only 1
    const content =
        \\.define window_action : yabai -m window --{{1}} {{2}}
        \\cmd - h : @window_action("swap")
    ;
    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "expects 2 arguments but only 1 provided"));
}

test "command definition error: missing arguments" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command expecting arguments but provide none
    const content =
        \\.define yabai_focus : yabai -m window --focus {{1}}
        \\cmd - h : @yabai_focus
    ;
    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "expects 1 arguments but none provided"));
}

test "command definition error: too many arguments" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command expecting 1 argument but provide 2
    const content =
        \\.define yabai_focus : yabai -m window --focus {{1}}
        \\cmd - h : @yabai_focus("west", "extra")
    ;

    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "expects 1 arguments but 2 provided"));
}

test "command definition error: undefined command" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Try to use undefined command
    const content =
        \\cmd - h : @undefined_command("arg")
    ;

    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "Command '@undefined_command' not found"));
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, ".define undefined_command"));
}

test "command definition error: unquoted arguments" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define a command and try to use with unquoted arguments
    const content =
        \\.define toggle : open -a "{{1}}"
        \\cmd - h : @toggle(Firefox)
    ;

    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "must be enclosed in double quotes"));
}

test "command definition with escape sequences" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define command and use with escaped quotes
    const content =
        \\.define notify : osascript -e 'display notification "{{2}}" with title "{{1}}"'
        \\cmd - n : @notify("Test", "Message with \"quotes\"")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined and hotkey created
    try std.testing.expect(parser.command_defs.contains("notify"));
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);

    // Verify escape sequences are processed correctly
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = c.kVK_ANSI_N };
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;
    const cmd = hotkey.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "osascript -e 'display notification \"Message with \"quotes\"\" with title \"Test\"'", cmd.command);
}

test "command definition with comma-separated arguments" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test with optional commas between arguments
    const content =
        \\.define resize_win : yabai -m window --resize {{1}}:{{2}}:{{3}}
        \\cmd + ctrl + shift - k : @resize_win("top", "0", "-10")
        \\cmd + ctrl + shift - j : @resize_win("bottom","0","10")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined and hotkeys created
    try std.testing.expect(parser.command_defs.contains("resize_win"));
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 2);

    // Verify commands expanded correctly
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress1 = Hotkey.KeyPress{ .flags = .{ .cmd = true, .control = true, .shift = true }, .key = c.kVK_ANSI_K };
    const hotkey1 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress1}, ctx).?;
    const cmd1 = hotkey1.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --resize top:0:-10", cmd1.command);

    const keypress2 = Hotkey.KeyPress{ .flags = .{ .cmd = true, .control = true, .shift = true }, .key = c.kVK_ANSI_J };
    const hotkey2 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress2}, ctx).?;
    const cmd2 = hotkey2.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --resize bottom:0:10", cmd2.command);
}

test "command definition with whitespace handling" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test whitespace in arguments and around parentheses
    const content =
        \\.define toggle_app : yabai -m window --toggle {{1}} || open -a "{{1}}"
        \\ralt - m : @toggle_app(  "YT Music"  )
        \\ralt - n : @toggle_app("Notes")
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined and hotkeys created
    try std.testing.expect(parser.command_defs.contains("toggle_app"));
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 2);

    // Verify whitespace is trimmed from arguments
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress1 = Hotkey.KeyPress{ .flags = .{ .ralt = true }, .key = c.kVK_ANSI_M };
    const hotkey1 = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress1}, ctx).?;
    const cmd1 = hotkey1.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "yabai -m window --toggle YT Music || open -a \"YT Music\"", cmd1.command);
}

test "command definition complex placeholders" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test non-sequential placeholders and highest placeholder detection
    const content =
        \\.define complex : echo {{3}} {{1}} {{3}} {{2}}
        \\cmd - c : @complex("first", "second", "third")
    ;
    try parser.parse(&mappings, content);

    // Verify max_placeholder is correctly detected as 3
    const cmd_def = parser.command_defs.get("complex").?;
    try std.testing.expectEqual(@as(u8, 3), cmd_def.max_placeholder);

    // Verify placeholders expanded in correct order
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = c.kVK_ANSI_C };
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;
    const cmd = hotkey.find_command_for_process("").?;
    try std.testing.expectEqualSlices(u8, "echo third first third second", cmd.command);
}

test "process group in hotkey with command expansion" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test command expansion within process lists
    const content =
        \\.define toggle : open -a "{{1}}"
        \\cmd - a [
        \\    "firefox" : @toggle("Firefox")
        \\    "chrome" : @toggle("Google Chrome")
        \\]
    ;
    try parser.parse(&mappings, content);

    // Verify command was defined and hotkey created
    try std.testing.expect(parser.command_defs.contains("toggle"));
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);

    // Verify commands expanded for different processes
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = c.kVK_ANSI_A };
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;

    const firefox_cmd = hotkey.find_command_for_process("firefox").?;
    try std.testing.expectEqualSlices(u8, "open -a \"Firefox\"", firefox_cmd.command);

    const chrome_cmd = hotkey.find_command_for_process("chrome").?;
    try std.testing.expectEqualSlices(u8, "open -a \"Google Chrome\"", chrome_cmd.command);
}

test "error on command invocation in process list" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Try to use command invocation as process list entry - should fail
    const content =
        \\.define toggle : open -a "{{1}}"
        \\cmd - a [
        \\    @toggle("Firefox") : echo "This should fail"
        \\]
    ;

    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "Command invocation"));
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "not allowed here"));
}

test "error on undefined process group in process list" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Try to use undefined process group - should fail
    const content =
        \\.define toggle : open -a "{{1}}"
        \\cmd - a [
        \\    @toggle : echo "This should fail"
        \\]
    ;

    // Should fail with ParseError
    try std.testing.expectError(error.ParseErrorOccurred, parser.parse(&mappings, content));

    // Verify error message
    const error_info = parser.error_info.?;
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "Undefined process group"));
    try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, "@toggle"));
}

test "valid process group in process list" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Define process group and use it correctly
    const content =
        \\.define browsers ["Firefox", "Chrome", "Safari"]
        \\cmd - b [
        \\    @browsers : echo "Browser hotkey"
        \\    * : echo "Default"
        \\]
    ;

    try parser.parse(&mappings, content);

    // Should parse successfully
    try std.testing.expect(mappings.mode_map.get("default").?.hotkey_map.count() == 1);

    // Verify commands are set for all browsers
    const ctx = Hotkey.PrefixLookupContext{ .process_name = null };
    const keypress = Hotkey.KeyPress{ .flags = .{ .cmd = true }, .key = c.kVK_ANSI_B };
    const hotkey = mappings.mode_map.get("default").?.hotkey_map.getKeyAdapted(&[_]Hotkey.KeyPress{keypress}, ctx).?;

    const firefox_cmd = hotkey.find_command_for_process("Firefox").?;
    try std.testing.expectEqualSlices(u8, "echo \"Browser hotkey\"", firefox_cmd.command);

    const chrome_cmd = hotkey.find_command_for_process("Chrome").?;
    try std.testing.expectEqualSlices(u8, "echo \"Browser hotkey\"", chrome_cmd.command);

    const safari_cmd = hotkey.find_command_for_process("Safari").?;
    try std.testing.expectEqualSlices(u8, "echo \"Browser hotkey\"", safari_cmd.command);

    const default_cmd = hotkey.find_command_for_process("other_app").?;
    try std.testing.expectEqualSlices(u8, "echo \"Default\"", default_cmd.command);
}

test "invalid placeholder in command definition" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // Test various invalid placeholders
    const test_cases = .{
        .{ .content = ".define bad : echo {{a}}", .expected_error = "Invalid placeholder '{{a}}'" },
        .{ .content = ".define bad : echo {{}}", .expected_error = "Invalid placeholder '{{}}'" },
        .{ .content = ".define bad : echo {{0}}", .expected_error = "Invalid placeholder '{{0}}'" },
        .{ .content = ".define bad : echo {{1a}}", .expected_error = "Invalid placeholder '{{1a}}'" },
        .{ .content = ".define bad : echo {{-1}}", .expected_error = "Invalid placeholder '{{-1}}'" },
    };

    inline for (test_cases) |test_case| {
        parser.clearError();

        // Should fail with ParseError
        const result = parser.parse(&mappings, test_case.content);
        try std.testing.expectError(error.ParseErrorOccurred, result);

        // Verify error message contains expected text
        const error_info = parser.error_info.?;
        try std.testing.expect(std.mem.containsAtLeast(u8, error_info.message, 1, test_case.expected_error));
    }
}

test "duplicate command definition returns error" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // First add a command definition
    const content1 = ".define test_cmd : echo first";
    try parser.parse(&mappings, content1);

    // Verify it was added
    try std.testing.expect(parser.command_defs.contains("test_cmd"));

    // Now try to add a duplicate
    const content2 = ".define test_cmd : echo second";
    const result = parser.parse(&mappings, content2);
    try std.testing.expectError(error.CommandAlreadyDefined, result);

    // Verify the original is still there
    try std.testing.expect(parser.command_defs.contains("test_cmd"));
}

test "duplicate process group definition returns error" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    // First add a process group
    const content1 = ".define browsers [\"firefox\", \"chrome\"]";
    try parser.parse(&mappings, content1);

    // Verify it was added
    try std.testing.expect(parser.process_groups.contains("browsers"));

    // Now try to add a duplicate
    const content2 = ".define browsers [\"safari\", \"edge\"]";
    const result = parser.parse(&mappings, content2);
    try std.testing.expectError(error.ProcessGroupAlreadyDefined, result);

    // Verify the original is still there
    try std.testing.expect(parser.process_groups.contains("browsers"));
}

test "modifier alias - basic definition and use" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $hyper cmd + alt + ctrl + shift
        \\$hyper - h : echo hyper-h
    );

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), default.hotkey_map.count());

    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    const expected = ModifierFlag{ .cmd = true, .alt = true, .control = true, .shift = true };
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(hk.chords[0].flags)));
}

test "modifier alias - combined with extra modifiers" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $super cmd + alt
        \\$super + shift - h : echo super-shift-h
    );

    const default = mappings.mode_map.get("default").?;
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    const expected = ModifierFlag{ .cmd = true, .alt = true, .shift = true };
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(hk.chords[0].flags)));
}

test "modifier alias - nested alias" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $super cmd + alt
        \\.alias $mega $super + shift + ctrl
        \\$mega - h : echo mega-h
    );

    const default = mappings.mode_map.get("default").?;
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    const expected = ModifierFlag{ .cmd = true, .alt = true, .shift = true, .control = true };
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(hk.chords[0].flags)));
}

test "modifier alias - undefined alias errors" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    const result = parser.parse(&mappings, "$hyper - h : echo nope");
    try std.testing.expectError(error.UndefinedAlias, result);
    try std.testing.expect(parser.error_info != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.error_info.?.message, "Undefined alias") != null);
}

test "modifier alias - redefinition errors" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    const result = parser.parse(&mappings,
        \\.alias $hyper cmd + alt
        \\.alias $hyper cmd + shift
    );
    try std.testing.expectError(error.AliasAlreadyDefined, result);
}

test "modifier alias - works in forward target" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $super cmd + alt
        \\ctrl - 1 | $super - h
    );

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), default.hotkey_map.count());
}

test "key alias - hex code in key position" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $grave 0x32
        \\ctrl - $grave : echo grave
    );

    const default = mappings.mode_map.get("default").?;
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    try std.testing.expectEqual(@as(u32, 0x32), hk.chords[0].key);
    const expected = ModifierFlag{ .control = true };
    try std.testing.expectEqual(@as(u32, @bitCast(expected)), @as(u32, @bitCast(hk.chords[0].flags)));
}

test "key alias - literal carries implicit flags (e.g., delete -> fn)" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $del delete
        \\cmd - $del : echo del
    );

    const default = mappings.mode_map.get("default").?;
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    // delete is a fn-implicit literal; flags should include both cmd and fn
    try std.testing.expect(hk.chords[0].flags.cmd);
    try std.testing.expect(hk.chords[0].flags.@"fn");
}

test "key alias - standalone without modifiers" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $tab tab
        \\$tab : echo tab
    );

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 1), default.hotkey_map.count());
}

test "alias - key alias used in modifier position errors" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings, ".alias $grave 0x32");

    const result = parser.parse(&mappings, "$grave - h : echo wrong");
    try std.testing.expectError(error.AliasTypeMismatch, result);
    try std.testing.expect(parser.error_info != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.error_info.?.message, "key alias") != null);
}

test "alias - modifier alias used in key position errors" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings, ".alias $hyper cmd + alt");

    const result = parser.parse(&mappings, "ctrl - $hyper : echo wrong");
    try std.testing.expectError(error.AliasTypeMismatch, result);
    try std.testing.expect(parser.error_info != null);
    try std.testing.expect(std.mem.indexOf(u8, parser.error_info.?.message, "modifier alias") != null);
}

test "alias - key alias inherits kind from referenced alias" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();

    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\.alias $grave 0x32
        \\.alias $tilde $grave
        \\ctrl - $tilde : echo tilde
    );

    const default = mappings.mode_map.get("default").?;
    var it = default.hotkey_map.iterator();
    const hk = it.next().?.key_ptr.*;
    try std.testing.expectEqual(@as(u32, 0x32), hk.chords[0].key);
}

test "mouse button - parses as a literal with synthetic keycode" {
    const alloc = std.testing.allocator;
    var parser = try Parser.init(alloc, std.testing.io);
    defer parser.deinit();
    var mappings = try Mappings.init(alloc, std.testing.io);
    defer mappings.deinit();

    try parser.parse(&mappings,
        \\cmd - mouse1 : echo m1
        \\mouse3 -> : echo m3
    );

    const default = mappings.mode_map.get("default").?;
    try std.testing.expectEqual(@as(usize, 2), default.hotkey_map.count());

    var saw_m1 = false;
    var saw_m3 = false;
    var it = default.hotkey_map.iterator();
    while (it.next()) |entry| {
        const hk = entry.key_ptr.*;
        if (hk.chords[0].key == Keycodes.mouseButtonCode(1)) {
            saw_m1 = true;
            try std.testing.expect(hk.chords[0].flags.cmd);
            // Mouse buttons must NOT pick up the implicit nx flag.
            try std.testing.expect(!hk.chords[0].flags.nx);
            try std.testing.expect(!hk.chords[0].flags.@"fn");
        } else if (hk.chords[0].key == Keycodes.mouseButtonCode(3)) {
            saw_m3 = true;
            try std.testing.expect(hk.passthrough);
            try std.testing.expect(!hk.chords[0].flags.nx);
        }
    }
    try std.testing.expect(saw_m1);
    try std.testing.expect(saw_m3);
}
