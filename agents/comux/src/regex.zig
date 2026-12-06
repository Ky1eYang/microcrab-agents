//! Lightweight, bounded Thompson-NFA regular expression engine for CoMux wait matching.
//! Guarantees O(len(text) * num_states) runtime with zero exponential backtracking.
const std = @import("std");

pub const MAX_PATTERN_LEN: usize = 512;
pub const MAX_STATES: usize = 256;
const NONE: u16 = std.math.maxInt(u16);

pub const CompileError = error{
    EmptyPattern,
    PatternTooLong,
    TooManyStates,
    UnmatchedParen,
    UnterminatedClass,
    InvalidEscape,
    InvalidQuantifier,
    InvalidRange,
};

const CharClass = struct {
    bits: [32]u8 = [_]u8{0} ** 32,

    fn set(self: *CharClass, b: u8) void {
        self.bits[b >> 3] |= @as(u8, 1) << @intCast(b & 7);
    }

    fn setRange(self: *CharClass, lo: u8, hi: u8) void {
        var c: u16 = lo;
        while (c <= hi) : (c += 1) {
            self.set(@intCast(c));
        }
    }

    fn invert(self: *CharClass) void {
        for (&self.bits) |*slot| {
            slot.* = ~slot.*;
        }
    }

    fn contains(self: CharClass, b: u8) bool {
        return (self.bits[b >> 3] & (@as(u8, 1) << @intCast(b & 7))) != 0;
    }

    fn unionWith(self: *CharClass, other: CharClass) void {
        for (&self.bits, other.bits) |*dst, src| {
            dst.* |= src;
        }
    }

    fn makeCaseInsensitive(self: *CharClass) void {
        var c: u8 = 'a';
        while (c <= 'z') : (c += 1) {
            const upper = c - ('a' - 'A');
            if (self.contains(c) or self.contains(upper)) {
                self.set(c);
                self.set(upper);
            }
        }
    }
};

const StateKind = enum {
    lit,
    any,
    class,
    split,
    anchor_start,
    anchor_end,
    match,
};

const State = struct {
    kind: StateKind = .match,
    ch: u8 = 0,
    class: CharClass = .{},
    out1: u16 = NONE,
    out2: u16 = NONE,
};

const Frag = struct {
    start: u16,
    end: u16, // sentinel split/placeholder or single dangling state patched via out1/out2
    dangling: [MAX_STATES]u16 = undefined,
    dangling_is_out2: [MAX_STATES]bool = undefined,
    dangling_len: usize = 0,

    fn initSingle(start: u16, state_idx: u16, is_out2: bool) Frag {
        var f = Frag{ .start = start, .end = state_idx };
        f.dangling[0] = state_idx;
        f.dangling_is_out2[0] = is_out2;
        f.dangling_len = 1;
        return f;
    }

    fn appendDangling(self: *Frag, other: Frag) CompileError!void {
        if (self.dangling_len + other.dangling_len > MAX_STATES) return CompileError.TooManyStates;
        for (0..other.dangling_len) |i| {
            self.dangling[self.dangling_len] = other.dangling[i];
            self.dangling_is_out2[self.dangling_len] = other.dangling_is_out2[i];
            self.dangling_len += 1;
        }
    }
};

pub const Regex = struct {
    states: [MAX_STATES]State = undefined,
    len: u16 = 0,
    start: u16 = 0,
    match_state: u16 = 0,
    case_insensitive: bool = false,

    pub fn compile(pattern: []const u8, case_insensitive: bool) CompileError!Regex {
        if (pattern.len == 0) return CompileError.EmptyPattern;
        if (pattern.len > MAX_PATTERN_LEN) return CompileError.PatternTooLong;

        var parser = Parser{
            .src = pattern,
            .pos = 0,
            .case_insensitive = case_insensitive,
            .re = .{ .case_insensitive = case_insensitive },
        };
        const frag = try parser.parseAlternation(0);
        if (parser.pos != pattern.len) return CompileError.UnmatchedParen;

        const match_id = try parser.emit(.{ .kind = .match });
        parser.patch(frag, match_id);
        parser.re.start = frag.start;
        parser.re.match_state = match_id;
        return parser.re;
    }

    pub fn isMatch(self: *const Regex, text: []const u8) bool {
        var curr = StateSet{};
        var next = StateSet{};

        var pos: usize = 0;
        while (true) {
            self.addState(&curr, self.start, text, pos);
            if (curr.contains(self.match_state)) return true;
            if (pos == text.len) break;

            next.clear();
            const ch = text[pos];
            var idx: u16 = 0;
            while (idx < self.len) : (idx += 1) {
                if (!curr.contains(idx)) continue;
                const st = self.states[idx];
                const matched = switch (st.kind) {
                    .lit => if (self.case_insensitive)
                        std.ascii.toLower(ch) == std.ascii.toLower(st.ch)
                    else
                        ch == st.ch,
                    .any => ch != '\n' and ch != '\r',
                    .class => st.class.contains(ch),
                    else => false,
                };
                if (matched and st.out1 != NONE) {
                    self.addState(&next, st.out1, text, pos + 1);
                }
            }
            curr = next;
            pos += 1;
        }
        return false;
    }

    fn addState(self: *const Regex, set: *StateSet, initial: u16, text: []const u8, pos: usize) void {
        if (initial == NONE) return;
        var stack: [MAX_STATES]u16 = undefined;
        var sp: usize = 0;
        stack[sp] = initial;
        sp += 1;

        while (sp > 0) {
            sp -= 1;
            const id = stack[sp];
            if (id == NONE or id >= self.len or set.contains(id)) continue;
            set.insert(id);

            const st = self.states[id];
            switch (st.kind) {
                .split => {
                    if (st.out2 != NONE and sp < MAX_STATES) {
                        stack[sp] = st.out2;
                        sp += 1;
                    }
                    if (st.out1 != NONE and sp < MAX_STATES) {
                        stack[sp] = st.out1;
                        sp += 1;
                    }
                },
                .anchor_start => {
                    if (pos == 0 or text[pos - 1] == '\n') {
                        if (st.out1 != NONE and sp < MAX_STATES) {
                            stack[sp] = st.out1;
                            sp += 1;
                        }
                    }
                },
                .anchor_end => {
                    if (pos == text.len or text[pos] == '\n' or text[pos] == '\r') {
                        if (st.out1 != NONE and sp < MAX_STATES) {
                            stack[sp] = st.out1;
                            sp += 1;
                        }
                    }
                },
                else => {},
            }
        }
    }
};

const StateSet = struct {
    words: [4]u64 = .{ 0, 0, 0, 0 },

    fn clear(self: *StateSet) void {
        self.words = .{ 0, 0, 0, 0 };
    }

    fn insert(self: *StateSet, id: u16) void {
        const w = id >> 6;
        const b: u6 = @intCast(id & 63);
        self.words[w] |= (@as(u64, 1) << b);
    }

    fn contains(self: StateSet, id: u16) bool {
        const w = id >> 6;
        const b: u6 = @intCast(id & 63);
        return (self.words[w] & (@as(u64, 1) << b)) != 0;
    }
};

const Parser = struct {
    src: []const u8,
    pos: usize,
    case_insensitive: bool,
    re: Regex,

    fn emit(self: *Parser, state: State) CompileError!u16 {
        if (self.re.len >= MAX_STATES) return CompileError.TooManyStates;
        const id = self.re.len;
        self.re.states[id] = state;
        self.re.len += 1;
        return id;
    }

    fn patch(self: *Parser, frag: Frag, target: u16) void {
        for (0..frag.dangling_len) |i| {
            const idx = frag.dangling[i];
            if (frag.dangling_is_out2[i]) {
                self.re.states[idx].out2 = target;
            } else {
                self.re.states[idx].out1 = target;
            }
        }
    }

    fn emitEmpty(self: *Parser) CompileError!Frag {
        const id = try self.emit(.{ .kind = .split, .out1 = NONE, .out2 = NONE });
        return Frag.initSingle(id, id, false);
    }

    fn parseAlternation(self: *Parser, depth: u8) CompileError!Frag {
        if (depth > 32) return CompileError.TooManyStates;
        var left = try self.parseConcat(depth);
        while (self.pos < self.src.len and self.src[self.pos] == '|') {
            self.pos += 1;
            const right = try self.parseConcat(depth);
            const split_id = try self.emit(.{
                .kind = .split,
                .out1 = left.start,
                .out2 = right.start,
            });
            var combined = Frag{ .start = split_id, .end = right.end };
            try combined.appendDangling(left);
            try combined.appendDangling(right);
            left = combined;
        }
        return left;
    }

    fn parseConcat(self: *Parser, depth: u8) CompileError!Frag {
        var result: ?Frag = null;
        while (self.pos < self.src.len) {
            const ch = self.src[self.pos];
            if (ch == ')' or ch == '|') break;
            const next = try self.parseQuantified(depth);
            if (result) |*acc| {
                self.patch(acc.*, next.start);
                acc.end = next.end;
                acc.dangling_len = next.dangling_len;
                for (0..next.dangling_len) |i| {
                    acc.dangling[i] = next.dangling[i];
                    acc.dangling_is_out2[i] = next.dangling_is_out2[i];
                }
            } else {
                result = next;
            }
        }
        return result orelse try self.emitEmpty();
    }

    fn parseQuantified(self: *Parser, depth: u8) CompileError!Frag {
        var atom = try self.parseAtom(depth);
        if (self.pos < self.src.len) {
            const q = self.src[self.pos];
            if (q == '*' or q == '+' or q == '?') {
                self.pos += 1;
                // Optional non-greedy modifier (`*?`, `+?`, `??`) — identical for boolean match.
                if (self.pos < self.src.len and self.src[self.pos] == '?') {
                    self.pos += 1;
                }
                if (self.pos < self.src.len and (self.src[self.pos] == '*' or self.src[self.pos] == '+')) {
                    return CompileError.InvalidQuantifier;
                }
                switch (q) {
                    '*' => {
                        const split_id = try self.emit(.{
                            .kind = .split,
                            .out1 = atom.start,
                            .out2 = NONE,
                        });
                        self.patch(atom, split_id);
                        atom = Frag.initSingle(split_id, split_id, true);
                    },
                    '+' => {
                        const split_id = try self.emit(.{
                            .kind = .split,
                            .out1 = atom.start,
                            .out2 = NONE,
                        });
                        self.patch(atom, split_id);
                        atom = Frag.initSingle(atom.start, split_id, true);
                    },
                    '?' => {
                        const split_id = try self.emit(.{
                            .kind = .split,
                            .out1 = atom.start,
                            .out2 = NONE,
                        });
                        var out = Frag.initSingle(split_id, split_id, true);
                        try out.appendDangling(atom);
                        atom = out;
                    },
                    else => unreachable,
                }
            }
        }
        return atom;
    }

    fn parseAtom(self: *Parser, depth: u8) CompileError!Frag {
        const ch = self.src[self.pos];
        switch (ch) {
            '*', '+', '?' => return CompileError.InvalidQuantifier,
            '(' => {
                self.pos += 1;
                if (self.pos + 1 < self.src.len and self.src[self.pos] == '?' and self.src[self.pos + 1] == ':') {
                    self.pos += 2;
                }
                const inner = try self.parseAlternation(depth + 1);
                if (self.pos >= self.src.len or self.src[self.pos] != ')') {
                    return CompileError.UnmatchedParen;
                }
                self.pos += 1;
                return inner;
            },
            '[' => return try self.parseClass(),
            '.' => {
                self.pos += 1;
                const id = try self.emit(.{ .kind = .any });
                return Frag.initSingle(id, id, false);
            },
            '^' => {
                self.pos += 1;
                const id = try self.emit(.{ .kind = .anchor_start });
                return Frag.initSingle(id, id, false);
            },
            '$' => {
                self.pos += 1;
                const id = try self.emit(.{ .kind = .anchor_end });
                return Frag.initSingle(id, id, false);
            },
            '\\' => return try self.parseEscape(),
            else => {
                self.pos += 1;
                const id = try self.emit(.{ .kind = .lit, .ch = ch });
                return Frag.initSingle(id, id, false);
            },
        }
    }

    fn parseEscape(self: *Parser) CompileError!Frag {
        self.pos += 1;
        if (self.pos >= self.src.len) return CompileError.InvalidEscape;
        const esc = self.src[self.pos];
        self.pos += 1;
        if (shorthandClass(esc)) |cls| {
            const id = try self.emit(.{ .kind = .class, .class = cls });
            return Frag.initSingle(id, id, false);
        }
        const lit: u8 = switch (esc) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            else => esc,
        };
        const id = try self.emit(.{ .kind = .lit, .ch = lit });
        return Frag.initSingle(id, id, false);
    }

    fn parseClass(self: *Parser) CompileError!Frag {
        self.pos += 1; // consume '['
        var negated = false;
        if (self.pos < self.src.len and self.src[self.pos] == '^') {
            negated = true;
            self.pos += 1;
        }
        var cls = CharClass{};
        var first = true;
        while (self.pos < self.src.len) {
            if (self.src[self.pos] == ']' and !first) {
                self.pos += 1;
                if (self.case_insensitive) cls.makeCaseInsensitive();
                if (negated) cls.invert();
                const id = try self.emit(.{ .kind = .class, .class = cls });
                return Frag.initSingle(id, id, false);
            }
            first = false;
            if (self.src[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos >= self.src.len) return CompileError.InvalidEscape;
                const esc = self.src[self.pos];
                self.pos += 1;
                if (shorthandClass(esc)) |sc| {
                    cls.unionWith(sc);
                    continue;
                }
                const c = escapeLit(esc);
                try self.maybeAddRange(&cls, c);
            } else {
                const c = self.src[self.pos];
                self.pos += 1;
                try self.maybeAddRange(&cls, c);
            }
        }
        return CompileError.UnterminatedClass;
    }

    fn maybeAddRange(self: *Parser, cls: *CharClass, lo: u8) CompileError!void {
        if (self.pos + 1 < self.src.len and self.src[self.pos] == '-' and self.src[self.pos + 1] != ']') {
            self.pos += 1; // consume '-'
            var hi: u8 = undefined;
            if (self.src[self.pos] == '\\') {
                self.pos += 1;
                if (self.pos >= self.src.len) return CompileError.InvalidEscape;
                hi = escapeLit(self.src[self.pos]);
                self.pos += 1;
            } else {
                hi = self.src[self.pos];
                self.pos += 1;
            }
            if (hi < lo) return CompileError.InvalidRange;
            cls.setRange(lo, hi);
        } else {
            cls.set(lo);
        }
    }
};

fn escapeLit(esc: u8) u8 {
    return switch (esc) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => esc,
    };
}

fn shorthandClass(esc: u8) ?CharClass {
    var cls = CharClass{};
    switch (esc) {
        'd' => cls.setRange('0', '9'),
        'D' => {
            cls.setRange('0', '9');
            cls.invert();
        },
        'w' => {
            cls.setRange('0', '9');
            cls.setRange('A', 'Z');
            cls.setRange('a', 'z');
            cls.set('_');
        },
        'W' => {
            cls.setRange('0', '9');
            cls.setRange('A', 'Z');
            cls.setRange('a', 'z');
            cls.set('_');
            cls.invert();
        },
        's' => {
            cls.set(' ');
            cls.set('\t');
            cls.set('\n');
            cls.set('\r');
            cls.set(0x0b);
            cls.set(0x0c);
        },
        'S' => {
            cls.set(' ');
            cls.set('\t');
            cls.set('\n');
            cls.set('\r');
            cls.set(0x0b);
            cls.set(0x0c);
            cls.invert();
        },
        else => return null,
    }
    return cls;
}
