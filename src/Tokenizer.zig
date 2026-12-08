const std = @import("std");
const print = std.debug.print;
const eql = std.mem.eql;
const unicode = std.unicode;
const ascii = std.ascii;
const ModifierFlag = @import("Keycodes.zig").ModifierFlag;

// const modifier_flags_str = @import("Keycodes.zig").modifier_flags_str;
const literal_keycode_str = @import("Keycodes.zig").literal_keycode_str;
const log = std.log.scoped(.tokenizer);

const identifier_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_";
const number_chars = "0123456789";
const hex_chars = "0123456789abcdefABCDEF";

pub const TokenType = enum {
    Token_Identifier,
    Token_Activate,

    Token_Command,
    Token_Modifier,
    Token_Literal,
    Token_Key_Hex,
    Token_Key,

    Token_Decl,
    Token_Forward,
    Token_Comma,
    Token_Insert,
    Token_Plus,
    Token_Dash,
    Token_Arrow,
    Token_Capture,
    Token_Unbound,
    Token_Wildcard,
    Token_String,
    Token_Option,
    Token_Reference,
    Token_Alias,

    Token_BeginList,
    Token_EndList,
    Token_BeginTuple,
    Token_EndTuple,

    /// `{` / `}` brace block. Used by structured declarations like
    /// `.device builtin { vendor: 0x05AC, product: 0x0342 }`. While
    /// `block_depth > 0`, a bare `:` lexes as Token_Colon (a plain
    /// separator) rather than the command-grabbing `:` used at top
    /// level. This keeps the existing colon-grabs-to-newline behavior
    /// intact for hotkey rules outside of blocks.
    Token_BeginBlock,
    Token_EndBlock,
    Token_Colon,

    Token_Unknown,
};

pub const Token = struct {
    type: TokenType,
    text: []const u8,

    line: usize,
    cursor: usize,

    pub fn format(self: Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.writeAll("Token{");
        try writer.print("\n  line: {d}", .{self.line});
        try writer.print("\n  cursor: {d}", .{self.cursor});
        try writer.print("\n  type: {any}", .{self.type});
        try writer.print("\n  text: {s}", .{self.text});
        try writer.writeAll("\n}");
    }
};

buffer: []const u8,
pos: usize = 0,
line: usize = 1,
cursor: usize = 1,

// last rune size
rw: usize = 0,

/// Number of currently-open `{` blocks. Inside a block, `:` lexes as
/// Token_Colon instead of the command-grabbing top-level form.
block_depth: usize = 0,

const Tokenizer = @This();

pub fn init(buffer: []const u8) !Tokenizer {
    if (!unicode.utf8ValidateSlice(buffer)) {
        return error.@"Invalid UTF-8";
    }
    return Tokenizer{
        .buffer = buffer,
    };
}

/// Lexer-level failures. The tokenizer stops at the offending
/// position; the parser reports these as parse errors.
pub const TokenizeError = error{
    /// `:` with no command text or reference on the same line.
    EmptyCommand,
    /// `;` with no mode name on the same line.
    MissingModeName,
    /// String literal with no closing quote before end of input.
    UnterminatedString,
};

pub fn get_token(self: *Tokenizer) TokenizeError!?Token {
    self.skipWhitespace();

    var token = Token{
        .line = self.line,
        .cursor = self.cursor,
        .type = .Token_Unknown,
        .text = undefined,
    };

    const r = self.peekRune() orelse return null;
    self.moveOver(r);
    token.text = r;
    switch (r[0]) {
        '+' => token.type = .Token_Plus,
        ',' => token.type = .Token_Comma,
        '<' => token.type = .Token_Insert,
        '@' => {
            // Check if this is followed by an identifier
            const next = self.peekRune();
            if (next != null and ascii.isAlphabetic(next.?[0])) {
                // It's a reference like @command_name or @group_name
                token.type = .Token_Reference;
                // Don't include the @ in the token text
                token.text = self.acceptIdentifier();
            } else {
                // It's just @ (used for capture in mode declarations)
                token.type = .Token_Capture;
            }
        },
        '$' => {
            const next = self.peekRune();
            if (next != null and ascii.isAlphabetic(next.?[0])) {
                token.type = .Token_Alias;
                token.text = self.acceptIdentifier();
            } else {
                token.type = .Token_Unknown;
            }
        },
        '~' => token.type = .Token_Unbound,
        '*' => token.type = .Token_Wildcard,
        '[' => token.type = .Token_BeginList,
        ']' => token.type = .Token_EndList,
        '(' => token.type = .Token_BeginTuple,
        ')' => token.type = .Token_EndTuple,
        '{' => {
            self.block_depth += 1;
            token.type = .Token_BeginBlock;
        },
        '}' => {
            if (self.block_depth > 0) self.block_depth -= 1;
            token.type = .Token_EndBlock;
        },
        '.' => {
            token.type = .Token_Option;
            // Don't include the . in the token text
            token.text = self.acceptIdentifier();
        },
        '"' => {
            token.type = .Token_String;
            token.text = try self.acceptString();
        },
        '#' => {
            _ = self.acceptUntil('\n');
            token = (try self.get_token()) orelse return null;
        },
        '-' => {
            if (self.accept(">") != null) {
                token.type = .Token_Arrow;
                token.text = "->";
            } else {
                token.type = .Token_Dash;
            }
        },
        ';' => {
            // The mode name must be on the same line: skipping the
            // newline here stole the next rule's first token as the
            // mode name.
            _ = self.acceptRun(" \t");
            token.type = .Token_Activate;
            token.line = self.line;
            token.cursor = self.cursor;
            token.text = self.acceptIdentifier();
            if (token.text.len == 0) return error.MissingModeName;
        },
        ':' => {
            if (self.accept(":") != null) {
                token.type = .Token_Decl;
                token.text = "::";
            } else if (self.block_depth > 0) {
                // Inside a `{ ... }` block, `:` is a plain separator.
                // Consume only the colon; the next call to get_token()
                // will return whatever follows on its own.
                token.type = .Token_Colon;
                token.text = ":";
            } else {
                // The command must start on the same line. Skipping
                // newlines here swallowed the next config line as the
                // command of a rule that had none.
                _ = self.acceptRun(" \t\r");
                token.line = self.line;
                token.cursor = self.cursor;
                token.type = .Token_Command;

                // in case of a command, it can be either empty (followed by reference) or a raw command
                const next = self.peekRune() orelse return error.EmptyCommand;
                if (next[0] == '\n') return error.EmptyCommand;
                if (next[0] != '@') {
                    token.text = self.acceptCommand();
                } else {
                    token.text = "";
                }
            }
        },
        '|' => {
            self.skipWhitespace();
            token.line = self.line;
            token.cursor = self.cursor;
            token.type = .Token_Forward;
        },
        else => {
            // Pre-existing latent bug: peekRune was unconditionally
            // required even by branches that don't read `next`. That
            // returned null for any digit or letter at end-of-input.
            // Now `next` is only consulted by the hex-prefix check.
            const next_opt = self.peekRune();
            const has_hex_x = next_opt != null and next_opt.?[0] == 'x';
            if (r[0] == '0' and has_hex_x) {
                self.moveOver(next_opt.?);
                token.text = self.acceptRun(hex_chars);
                token.type = .Token_Key_Hex;
            } else if (ascii.isDigit(r[0])) {
                // Multi-digit numbers: a sequence of digits lexes as a
                // single Token_Key. Existing single-digit keycodes
                // (e.g., `cmd - 1`) are unaffected because skhd config
                // never writes multi-digit unsuffixed numbers in key
                // position — hex is `0x..`, key combos are one digit.
                // Multi-digit support unblocks duration values like
                // `timeout: 120` inside `{ ... }` blocks.
                const start = self.pos - r.len;
                _ = self.acceptRun(number_chars);
                const end = self.pos;
                token.text = self.buffer[start..end];
                token.type = .Token_Key;
            } else if (ascii.isAlphanumeric(r[0])) {
                const start = self.pos - 1; // rewind
                _ = self.acceptIdentifier();
                const end = self.pos;
                token.text = self.buffer[start..end];
                token.type = resolveIdentifierType(token);
            } else {
                token.type = .Token_Unknown;
            }
        },
    }
    return token;
}
//
// pub fn peek_token(self: *Self) Token {}

fn peekRune(self: *Tokenizer) ?[]const u8 {
    if (self.pos >= self.buffer.len) {
        return null;
    }
    const l: usize = unicode.utf8ByteSequenceLength(self.buffer[self.pos]) catch unreachable;
    return self.buffer[self.pos .. self.pos + l];
}

fn moveOver(self: *Tokenizer, r: []const u8) void {
    if (r[0] == '\n') {
        self.line += 1;
        self.cursor = 0;
    }
    self.cursor += r.len;
    self.pos += r.len;
}

/// Accept consumes the next rune if it's in the valid set.
/// valid only accepts ASCII characters.
fn accept(self: *Tokenizer, validSet: []const u8) ?[]const u8 {
    const r = self.peekRune() orelse return null;
    for (validSet) |valid| {
        if (valid == r[0]) {
            self.moveOver(r);
            return r;
        }
    }
    return null;
}

fn acceptRun(self: *Tokenizer, cs: []const u8) []const u8 {
    const start = self.pos;
    while (self.accept(cs)) |_| {}
    const end = self.pos;
    return self.buffer[start..end];
}

fn acceptUntil(self: *Tokenizer, cs: u8) []const u8 {
    const start = self.pos;
    while (self.peekRune()) |r| {
        if (r[0] == cs) {
            break;
        }
        self.moveOver(r);
    }
    return self.buffer[start..self.pos];
}

fn acceptIdentifier(self: *Tokenizer) []const u8 {
    const start = self.pos;
    _ = self.acceptRun(identifier_chars);
    _ = self.acceptRun(identifier_chars ++ number_chars);
    const end = self.pos;
    return self.buffer[start..end];
}

fn acceptCommand(self: *Tokenizer) []const u8 {
    const start = self.pos;
    while (self.peekRune()) |r| {
        self.moveOver(r);
        if (r[0] == '\\') {
            // Line continuation; accept CRLF as well as LF.
            _ = self.accept("\r");
            _ = self.accept("\n");
        }
        if (self.accept("\n") != null) {
            break;
        }
    }
    return std.mem.trimEnd(u8, self.buffer[start..self.pos], "\r\n");
}

fn acceptString(self: *Tokenizer) TokenizeError![]const u8 {
    const start = self.pos;

    while (self.peekRune()) |r| {
        if (r[0] == '"') {
            // Check if this quote is escaped by counting preceding backslashes
            var backslash_count: usize = 0;
            var check_pos = self.pos;

            // Count consecutive backslashes before the quote
            while (check_pos > start and self.buffer[check_pos - 1] == '\\') {
                backslash_count += 1;
                check_pos -= 1;
            }

            // If odd number of backslashes, the quote is escaped, continue
            if (backslash_count % 2 == 1) {
                self.moveOver(r);
                continue;
            }

            // Even number (or zero) backslashes, this is the closing quote
            const end = self.pos;
            self.moveOver(r); // Skip closing quote
            return self.buffer[start..end];
        }

        self.moveOver(r);
    }

    // If we reach here, string wasn't closed properly
    return error.UnterminatedString;
}

fn skipWhitespace(self: *Tokenizer) void {
    _ = self.acceptRun(" \t\r\n");
}

fn resolveIdentifierType(token: Token) TokenType {
    if (token.text.len == 1) {
        return .Token_Key;
    }

    if (ModifierFlag.get(token.text) != null) {
        return .Token_Modifier;
    }

    for (literal_keycode_str) |keycode| {
        if (eql(u8, keycode, token.text)) {
            return .Token_Literal;
        }
    }

    return .Token_Identifier;
}

const assert = std.debug.assert;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "nextRune" {
    const content =
        \\hello
        \\world
        \\
    ;
    var tokenizer = try init(content);
    const alloc = std.testing.allocator;
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(alloc);
    while (tokenizer.peekRune()) |rune| {
        try got.appendSlice(alloc, rune);
        tokenizer.pos += rune.len;
    }
    try std.testing.expectEqualStrings(got.items, content);
}

test "acceptRun" {
    const content =
        \\   hello
        \\world
        \\
    ;
    var tokenizer = try init(content);
    _ = tokenizer.acceptRun(" \t");
    try expectEqual(4, tokenizer.cursor);
    try expectEqual(1, tokenizer.line);
    _ = tokenizer.acceptRun("abcdefghijklmnopqrstuvwxyz");
    try expectEqual(9, tokenizer.cursor);
    try expectEqual(1, tokenizer.line);
    _ = tokenizer.acceptRun("\n");
    try expectEqual(1, tokenizer.cursor);
    try expectEqual(2, tokenizer.line);
}

test "acceptUntil" {
    const content =
        \\hello \
        \\world
        \\
    ;
    var tokenizer = try init(content);
    const got = tokenizer.acceptUntil('\n');
    try expectEqual("hello..|".len, tokenizer.cursor);
    try expectEqual(1, tokenizer.line);
    try expectEqualStrings("hello \\", got);
}

test "tokenize" {
    const test_content = "cmd - a : echo test";

    var tokenizer = try init(test_content);

    // Just verify we can tokenize a simple hotkey
    const token1 = try tokenizer.get_token();
    try std.testing.expect(token1 != null);
    try std.testing.expectEqual(TokenType.Token_Modifier, token1.?.type);
    try std.testing.expectEqualStrings("cmd", token1.?.text);

    const token2 = try tokenizer.get_token();
    try std.testing.expect(token2 != null);
    try std.testing.expectEqual(TokenType.Token_Dash, token2.?.type);

    const token3 = try tokenizer.get_token();
    try std.testing.expect(token3 != null);
    try std.testing.expectEqual(TokenType.Token_Key, token3.?.type);
    try std.testing.expectEqualStrings("a", token3.?.text);
}

test "format token" {
    const token = Token{
        .line = 1,
        .cursor = 1,
        .type = .Token_Identifier,
        .text = "hello",
    };
    // Just verify the token was created correctly
    try std.testing.expectEqual(@as(usize, 1), token.line);
    try std.testing.expectEqual(@as(usize, 1), token.cursor);
    try std.testing.expectEqual(TokenType.Token_Identifier, token.type);
    try std.testing.expectEqualStrings("hello", token.text);
}

test "tokenize brace block with colon separators" {
    const input =
        \\.device builtin { vendor: 0x05AC, product: 0x0342 }
    ;
    var tokenizer = try init(input);

    const expected = [_]struct { type: TokenType, text: []const u8 }{
        .{ .type = .Token_Option, .text = "device" },
        .{ .type = .Token_Identifier, .text = "builtin" },
        .{ .type = .Token_BeginBlock, .text = "{" },
        .{ .type = .Token_Identifier, .text = "vendor" },
        .{ .type = .Token_Colon, .text = ":" },
        .{ .type = .Token_Key_Hex, .text = "05AC" },
        .{ .type = .Token_Comma, .text = "," },
        .{ .type = .Token_Identifier, .text = "product" },
        .{ .type = .Token_Colon, .text = ":" },
        .{ .type = .Token_Key_Hex, .text = "0342" },
        .{ .type = .Token_EndBlock, .text = "}" },
    };
    for (expected) |e| {
        const tok = try tokenizer.get_token();
        try std.testing.expect(tok != null);
        try std.testing.expectEqual(e.type, tok.?.type);
        try std.testing.expectEqualStrings(e.text, tok.?.text);
    }
    try std.testing.expect(try tokenizer.get_token() == null);
}

test "multi-digit number lexes as one Token_Key" {
    var tokenizer = try init("120 ms");
    const t1 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Key, t1.type);
    try std.testing.expectEqualStrings("120", t1.text);
    const t2 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Identifier, t2.type);
    try std.testing.expectEqualStrings("ms", t2.text);
}

test "single-digit hotkey key still works" {
    // Regression: `cmd - 1` should still produce a single Token_Key("1").
    var tokenizer = try init("cmd - 1");
    _ = (try tokenizer.get_token()).?; // cmd
    _ = (try tokenizer.get_token()).?; // -
    const t = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Key, t.type);
    try std.testing.expectEqualStrings("1", t.text);
}

test "colon outside block still grabs command" {
    // Sanity: outside `{}`, the existing colon-grabs-to-newline behavior
    // is preserved. `cmd - h : echo hi` continues to lex as in v0.
    const input = "cmd - h : echo hi";
    var tokenizer = try init(input);

    const t1 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Modifier, t1.type);
    const t2 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Dash, t2.type);
    const t3 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Key, t3.type);
    const t4 = (try tokenizer.get_token()).?;
    try std.testing.expectEqual(TokenType.Token_Command, t4.type);
    try std.testing.expectEqualStrings("echo hi", t4.text);
}

test "tokenize option" {
    const test_content = ".shell \"/bin/zsh\"";
    var tokenizer = try init(test_content);

    // First token should be .shell
    const token1 = try tokenizer.get_token();
    try std.testing.expect(token1 != null);
    try std.testing.expectEqual(TokenType.Token_Option, token1.?.type);
    try std.testing.expectEqualStrings("shell", token1.?.text);

    // Second token should be the string
    const token2 = try tokenizer.get_token();
    try std.testing.expect(token2 != null);
    try std.testing.expectEqual(TokenType.Token_String, token2.?.type);
    try std.testing.expectEqualStrings("/bin/zsh", token2.?.text);
}

test "tokenize command invocations" {
    // Test tokenizing command invocations with the new approach
    const test_cases = .{
        .{
            .input = "@toggle(\"Firefox\")",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Reference, .text = "toggle" },
                .{ .type = .Token_BeginTuple, .text = "(" },
                .{ .type = .Token_String, .text = "Firefox" },
                .{ .type = .Token_EndTuple, .text = ")" },
            },
        },
        .{
            .input = "@yabai_focus(\"west\")",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Reference, .text = "yabai_focus" },
                .{ .type = .Token_BeginTuple, .text = "(" },
                .{ .type = .Token_String, .text = "west" },
                .{ .type = .Token_EndTuple, .text = ")" },
            },
        },
        .{
            .input = "@complex(\"arg1\", \"arg2\")",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Reference, .text = "complex" },
                .{ .type = .Token_BeginTuple, .text = "(" },
                .{ .type = .Token_String, .text = "arg1" },
                .{ .type = .Token_Comma, .text = "," },
                .{ .type = .Token_String, .text = "arg2" },
                .{ .type = .Token_EndTuple, .text = ")" },
            },
        },
    };

    inline for (test_cases) |test_case| {
        var tokenizer = try init(test_case.input);

        inline for (test_case.expected) |expected| {
            const token = try tokenizer.get_token();
            try std.testing.expect(token != null);
            try std.testing.expectEqual(expected.type, token.?.type);
            try std.testing.expectEqualStrings(expected.text, token.?.text);
        }

        // Ensure no more tokens
        const final_token = try tokenizer.get_token();
        try std.testing.expect(final_token == null);
    }
}

test "tokenize command with colon and reference" {
    // Test tokenizing : @command_name(args)
    const test_cases = .{
        .{
            .input = ": @toggle(\"Firefox\")",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Command, .text = "" },
                .{ .type = .Token_Reference, .text = "toggle" },
                .{ .type = .Token_BeginTuple, .text = "(" },
                .{ .type = .Token_String, .text = "Firefox" },
                .{ .type = .Token_EndTuple, .text = ")" },
            },
        },
        .{
            .input = ": echo hello",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Command, .text = "echo hello" },
            },
        },
        .{
            .input = "cmd - h : @yabai_focus(\"west\")",
            .expected = &[_]struct { type: TokenType, text: []const u8 }{
                .{ .type = .Token_Modifier, .text = "cmd" },
                .{ .type = .Token_Dash, .text = "-" },
                .{ .type = .Token_Key, .text = "h" },
                .{ .type = .Token_Command, .text = "" },
                .{ .type = .Token_Reference, .text = "yabai_focus" },
                .{ .type = .Token_BeginTuple, .text = "(" },
                .{ .type = .Token_String, .text = "west" },
                .{ .type = .Token_EndTuple, .text = ")" },
            },
        },
    };

    inline for (test_cases) |test_case| {
        var tokenizer = try init(test_case.input);

        inline for (test_case.expected) |expected| {
            const token = try tokenizer.get_token();
            try std.testing.expect(token != null);
            try std.testing.expectEqual(expected.type, token.?.type);
            try std.testing.expectEqualStrings(expected.text, token.?.text);
        }

        // Ensure no more tokens
        const final_token = try tokenizer.get_token();
        try std.testing.expect(final_token == null);
    }
}

test "tokenize string with escape sequences" {
    const tests = .{
        // Simple strings without escapes
        .{
            .input =
            \\"hello world"
            ,
            .expected =
            \\hello world
            ,
        },
        // Escaped quotes - now we just return the raw string
        .{
            .input =
            \\"with \"quotes\""
            ,
            .expected =
            \\with \"quotes\"
            ,
        },
        .{
            .input =
            \\"hello \\\"world\\\""
            ,
            .expected =
            \\hello \\\"world\\\"
            ,
        },
        // Backslashes - returned as-is
        .{
            .input =
            \\"back\\slash"
            ,
            .expected =
            \\back\\slash
            ,
        },
        .{
            .input =
            \\"path\\\\to\\\\file"
            ,
            .expected =
            \\path\\\\to\\\\file
            ,
        },
        // Mixed escapes - all preserved
        .{
            .input =
            \\"mixed\\\\path with \\\"quotes\\\""
            ,
            .expected =
            \\mixed\\\\path with \\\"quotes\\\"
            ,
        },
        // Other sequences - preserved as-is
        .{
            .input =
            \\"hello \\ world"
            ,
            .expected =
            \\hello \\ world
            ,
        },
        .{
            .input =
            \\"new\\nline"
            ,
            .expected =
            \\new\\nline
            ,
        },
        .{
            .input =
            \\"tab\\there"
            ,
            .expected =
            \\tab\\there
            ,
        },
    };

    inline for (tests) |test_case| {
        var tokenizer = try init(test_case.input);

        const token = try tokenizer.get_token();
        try std.testing.expect(token != null);
        try std.testing.expectEqual(TokenType.Token_String, token.?.type);
        try std.testing.expectEqualStrings(test_case.expected, token.?.text);
    }
}

test "colon with no command on the same line is an error" {
    // The next line must not be swallowed as the command.
    var tokenizer = try init("cmd - a :\ncmd - b : echo hi");
    _ = try tokenizer.get_token(); // cmd
    _ = try tokenizer.get_token(); // -
    _ = try tokenizer.get_token(); // a
    try std.testing.expectError(error.EmptyCommand, tokenizer.get_token());

    // Same at end of input.
    var eof_tokenizer = try init("cmd - a :");
    _ = try eof_tokenizer.get_token(); // cmd
    _ = try eof_tokenizer.get_token(); // -
    _ = try eof_tokenizer.get_token(); // a
    try std.testing.expectError(error.EmptyCommand, eof_tokenizer.get_token());
}

test "semicolon with no mode name on the same line is an error" {
    var tokenizer = try init("cmd - a ;\ncmd - b : echo hi");
    _ = try tokenizer.get_token(); // cmd
    _ = try tokenizer.get_token(); // -
    _ = try tokenizer.get_token(); // a
    try std.testing.expectError(error.MissingModeName, tokenizer.get_token());
}

test "unterminated string is an error" {
    var tokenizer = try init("\"unclosed");
    try std.testing.expectError(error.UnterminatedString, tokenizer.get_token());
}

test "CRLF config does not leak CR into commands" {
    var tokenizer = try init("cmd - h : echo hi\r\ncmd - j : echo bye\r\n");

    const expected = [_]struct { type: TokenType, text: []const u8 }{
        .{ .type = .Token_Modifier, .text = "cmd" },
        .{ .type = .Token_Dash, .text = "-" },
        .{ .type = .Token_Key, .text = "h" },
        .{ .type = .Token_Command, .text = "echo hi" },
        .{ .type = .Token_Modifier, .text = "cmd" },
        .{ .type = .Token_Dash, .text = "-" },
        .{ .type = .Token_Key, .text = "j" },
        .{ .type = .Token_Command, .text = "echo bye" },
    };
    for (expected) |e| {
        const tok = (try tokenizer.get_token()).?;
        try std.testing.expectEqual(e.type, tok.type);
        try std.testing.expectEqualStrings(e.text, tok.text);
    }
    try std.testing.expect(try tokenizer.get_token() == null);
}
