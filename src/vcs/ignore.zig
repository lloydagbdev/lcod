//! Which paths git ignores, read from the ignore files themselves (no process is started): the patterns of a `.gitignore`, in the order git applies them, and whether a path is
//! ignored by them. It is a reading of `gitignore(5)` for one question, "would git leave this file out", and it errs towards saying yes: a file that is tracked is not looked
//! at differently, so a tracked `secrets.yml` that a pattern names is still ignored here.
//!
//! The rules in short: a pattern is a line of a `.gitignore` (blank lines and `#` lines are nothing); a leading `!` takes a path out again; a trailing `/` matches only directories;
//! a pattern with a `/` in it (not counting the trailing one) is relative to the directory of its file, and one without matches at any depth; `*` is anything but `/`, `?` one
//! character, `[a-z]` a class, `\` quotes the next character, `**` as a whole component matches any number of directories; the last pattern that matches a path decides,
//! and a path inside a directory that is ignored is ignored whatever a later `!` says (git does not look inside an ignored directory).
const std = @import("std");

/// One pattern: where its file is, and what it matches.
pub const Rule = struct {
    /// The directory of the file the pattern is from, relative to the repository's root, with `/` between components and none at the ends. Empty for the root, for
    /// `.git/info/exclude` and for the user's global ignore file.
    base: []const u8,
    /// The pattern's components. A leading and a trailing `/` are gone; each component is a glob (`**` alone is any number of directories).
    segments: []const []const u8,
    /// `!`: a path that matches is not ignored.
    negate: bool,
    /// A trailing `/`: only a directory matches.
    dir_only: bool,
    /// The pattern had a `/` in it: it is matched against the whole path below `base`; otherwise against the last component, at any depth.
    anchored: bool,
};

/// The patterns of one ignore file, owned together. `base` is the directory the file is in (see `Rule.base`).
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    rules: []const Rule,

    pub fn deinit(f: *File) void {
        f.arena.deinit();
    }
};

/// Reads the text of an ignore file. An empty file, a file of comments, and bytes that are no text at all are a `File` with no rules, not an error.
pub fn parse(gpa: std.mem.Allocator, base: []const u8, text: []const u8) std.mem.Allocator.Error!File {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const base_copy = try a.dupe(u8, base);
    var rules: std.ArrayList(Rule) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        // trailing spaces are nothing, unless a backslash quotes the last one
        while (line.len > 0 and line[line.len - 1] == ' ' and !(line.len >= 2 and line[line.len - 2] == '\\')) line = line[0 .. line.len - 1];
        if (line.len == 0 or line[0] == '#') continue;
        var negate = false;
        if (line[0] == '!') {
            negate = true;
            line = line[1..];
        }
        var dir_only = false;
        if (line.len > 0 and line[line.len - 1] == '/') {
            dir_only = true;
            line = line[0 .. line.len - 1];
        }
        const anchored = std.mem.indexOfScalar(u8, line, '/') != null;
        if (line.len > 0 and line[0] == '/') line = line[1..];
        if (line.len == 0) continue;
        var segs: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.splitScalar(u8, line, '/');
        while (parts.next()) |p| {
            if (p.len == 0) continue; // `a//b` is `a/b`
            // git's wildmatch reads a run of two or more stars that is a whole component (`***`) as `**`
            const only_stars = std.mem.indexOfNone(u8, p, "*") == null;
            try segs.append(a, if (only_stars and p.len >= 2) "**" else try a.dupe(u8, p));
        }
        if (segs.items.len == 0) continue;
        try rules.append(a, .{
            .base = base_copy,
            .segments = try segs.toOwnedSlice(a),
            .negate = negate,
            .dir_only = dir_only,
            .anchored = anchored,
        });
    }
    return .{ .arena = arena, .rules = try rules.toOwnedSlice(a) };
}

/// Whether the path `rel` (relative to the repository's root, `/` between components, no leading `/`) is ignored by `rules`, which are in the order git applies them (the
/// global file, `info/exclude`, then the `.gitignore` of the root and of each directory below it, shallowest first). `last_is_dir` says whether the path itself is a directory;
/// every component before the last is one. A path inside an ignored directory is ignored.
pub fn ignored(rules: []const Rule, rel: []const u8, last_is_dir: bool) bool {
    var end: usize = 0;
    while (end < rel.len) {
        end = std.mem.indexOfScalarPos(u8, rel, end, '/') orelse rel.len;
        const is_last = end >= rel.len;
        if (decides(rules, rel[0..end], if (is_last) last_is_dir else true)) return true;
        end += 1;
    }
    return false;
}

/// What the last pattern that matches exactly this path says (ignored, or not by a `!`), false when none matches.
fn decides(rules: []const Rule, path: []const u8, is_dir: bool) bool {
    var i = rules.len;
    while (i > 0) {
        i -= 1;
        if (matches(rules[i], path, is_dir)) return !rules[i].negate;
    }
    return false;
}

fn matches(rule: Rule, path: []const u8, is_dir: bool) bool {
    if (rule.dir_only and !is_dir) return false;
    // the part of the path below the directory of the rule's file; a rule does not reach outside it
    var below = path;
    if (rule.base.len > 0) {
        if (!std.mem.startsWith(u8, path, rule.base) or path.len <= rule.base.len or path[rule.base.len] != '/') return false;
        below = path[rule.base.len + 1 ..];
    }
    if (!rule.anchored) {
        // one component, at any depth: the last one of the path (the directories above it are looked at on their own)
        const last = if (std.mem.lastIndexOfScalar(u8, below, '/')) |at| below[at + 1 ..] else below;
        return glob(rule.segments[0], last);
    }
    return matchSegments(rule.segments, below);
}

/// Components of `path` against the pattern's components: `**` alone takes any number of whole components (one or more when it is the last).
fn matchSegments(segs: []const []const u8, path: []const u8) bool {
    if (segs.len == 0) return path.len == 0;
    if (std.mem.eql(u8, segs[0], "**")) {
        if (segs.len == 1) return path.len > 0; // `a/**` is everything inside `a`, not `a`
        var rest = path;
        while (true) {
            if (matchSegments(segs[1..], rest)) return true;
            const at = std.mem.indexOfScalar(u8, rest, '/') orelse return false;
            rest = rest[at + 1 ..];
        }
    }
    if (path.len == 0) return false;
    const at = std.mem.indexOfScalar(u8, path, '/');
    const head = if (at) |i| path[0..i] else path;
    if (!glob(segs[0], head)) return false;
    return matchSegments(segs[1..], if (at) |i| path[i + 1 ..] else "");
}

/// A glob against one component: `*` any run of characters, `?` one, `[...]` a class (ranges, `!` or `^` to negate), `\` quotes the next character. Never crosses a `/`
/// (a component has none).
pub fn glob(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    var star_p: ?usize = null; // where the last `*` is, and how much of the text it has taken
    var star_t: usize = 0;
    while (t < text.len) {
        if (p < pattern.len) {
            switch (pattern[p]) {
                '*' => {
                    star_p = p;
                    star_t = t;
                    p += 1;
                    continue;
                },
                '?' => {
                    p += 1;
                    t += 1;
                    continue;
                },
                '[' => if (classMatch(pattern, p, text[t])) |next| {
                    p = next;
                    t += 1;
                    continue;
                },
                '\\' => if (p + 1 < pattern.len) {
                    if (pattern[p + 1] == text[t]) {
                        p += 2;
                        t += 1;
                        continue;
                    }
                },
                else => |c| if (c == text[t]) {
                    p += 1;
                    t += 1;
                    continue;
                },
            }
        }
        // no match here: let the last `*` take one more character, or fail
        const sp = star_p orelse return false;
        star_t += 1;
        t = star_t;
        p = sp + 1;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

/// `[...]` at `pattern[open]` against `c`: where the pattern goes on after it when `c` is in the class, null when it is not (or the class is not closed).
fn classMatch(pattern: []const u8, open: usize, c: u8) ?usize {
    var i = open + 1;
    var negate = false;
    if (i < pattern.len and (pattern[i] == '!' or pattern[i] == '^')) {
        negate = true;
        i += 1;
    }
    var found = false;
    var first = true;
    while (i < pattern.len) : (first = false) {
        if (pattern[i] == ']' and !first) return if (found != negate) i + 1 else null;
        var lo = pattern[i];
        if (lo == '\\' and i + 1 < pattern.len) {
            i += 1;
            lo = pattern[i];
        }
        if (i + 2 < pattern.len and pattern[i + 1] == '-' and pattern[i + 2] != ']') {
            const hi = pattern[i + 2];
            if (lo <= c and c <= hi) found = true;
            i += 3;
        } else {
            if (lo == c) found = true;
            i += 1;
        }
    }
    return null; // no closing bracket: the `[` matches nothing
}

// ---- tests ----

const testing = std.testing;

/// The rules of one file at `base`, and whether `rel` (a file, or a directory when it ends in `/`) is ignored by them.
fn check(base: []const u8, text: []const u8, rel: []const u8) !bool {
    var f = try parse(testing.allocator, base, text);
    defer f.deinit();
    const dir = std.mem.endsWith(u8, rel, "/");
    return ignored(f.rules, std.mem.trimEnd(u8, rel, "/"), dir);
}

test "a name without a slash matches at any depth, and a glob stays inside a component" {
    try testing.expect(try check("", "*.log\n", "a.log"));
    try testing.expect(try check("", "*.log\n", "dir/sub/a.log"));
    try testing.expect(!try check("", "*.log\n", "a.logs"));
    try testing.expect(!try check("", "*.log\n", "log"));
    try testing.expect(try check("", "secrets.yml\n", "config/secrets.yml"));
    try testing.expect(try check("", "?.txt\n", "a.txt"));
    try testing.expect(!try check("", "?.txt\n", "ab.txt"));
    try testing.expect(try check("", "[ab].txt\n", "b.txt"));
    try testing.expect(!try check("", "[ab].txt\n", "c.txt"));
    try testing.expect(try check("", "[!ab].txt\n", "c.txt"));
    try testing.expect(try check("", "[a-c]x\n", "bx"));
    try testing.expect(!try check("", "[a-c]x\n", "dx"));
    try testing.expect(try check("", "a*b*c\n", "aXXbYYc"));
    try testing.expect(!try check("", "a*b*c\n", "aXXbYY"));
    try testing.expect(try check("", "*\n", "anything"));
}

test "a pattern with a slash is relative to the directory of its file" {
    try testing.expect(try check("", "/build\n", "build"));
    try testing.expect(try check("", "/build\n", "build/out/x.o")); // inside a directory that is ignored
    try testing.expect(!try check("", "/build\n", "src/build"));
    try testing.expect(try check("", "doc/*.html\n", "doc/a.html"));
    try testing.expect(!try check("", "doc/*.html\n", "doc/sub/a.html")); // a `*` does not cross a slash
    try testing.expect(!try check("", "doc/*.html\n", "x/doc/a.html"));
    // the file of a subdirectory reaches only inside it
    try testing.expect(try check("sub", "*.tmp\n", "sub/a.tmp"));
    try testing.expect(try check("sub", "*.tmp\n", "sub/deep/a.tmp"));
    try testing.expect(!try check("sub", "*.tmp\n", "a.tmp"));
    try testing.expect(!try check("sub", "*.tmp\n", "other/a.tmp"));
    try testing.expect(!try check("sub", "*.tmp\n", "subx/a.tmp")); // `sub` is not a prefix of `subx`
    try testing.expect(try check("sub", "/only\n", "sub/only"));
    try testing.expect(!try check("sub", "/only\n", "sub/deeper/only"));
}

test "a trailing slash matches only directories" {
    try testing.expect(try check("", "build/\n", "build/x.o")); // a file inside the directory
    try testing.expect(try check("", "build/\n", "build/")); // the directory
    try testing.expect(!try check("", "build/\n", "build")); // a file called build
    try testing.expect(try check("", "node_modules/\n", "a/b/node_modules/pkg/index.js"));
}

test "** matches any number of directories" {
    try testing.expect(try check("", "a/**/b\n", "a/b"));
    try testing.expect(try check("", "a/**/b\n", "a/x/b"));
    try testing.expect(try check("", "a/**/b\n", "a/x/y/b"));
    try testing.expect(!try check("", "a/**/b\n", "a/x/c"));
    try testing.expect(try check("", "**/foo\n", "foo"));
    try testing.expect(try check("", "**/foo\n", "x/y/foo"));
    try testing.expect(try check("", "abc/**\n", "abc/x"));
    try testing.expect(try check("", "abc/**\n", "abc/x/y"));
    try testing.expect(!try check("", "abc/**\n", "abc")); // everything inside, not the directory
    try testing.expect(!try check("", "abc/**\n", "abcd/x"));
}

test "a component of three stars is **, as in git" {
    try testing.expect(try check("", "***/a\n", "a"));
    try testing.expect(try check("", "***/a\n", "x/y/a"));
    try testing.expect(!try check("", "***/a\n", "x/b"));
    try testing.expect(try check("", "a/***/b\n", "a/b"));
    // not a whole component: two stars are like one (`a**` is `a*`, which is `a` and anything after it), as git does
    try testing.expect(try check("", "a**/b\n", "a/b"));
    try testing.expect(try check("", "a**/b\n", "ax/b"));
    try testing.expect(!try check("", "a**/b\n", "a/x/b"));
}

test "the last pattern that matches decides, and a ! takes a path out again" {
    try testing.expect(!try check("", "*.log\n!keep.log\n", "keep.log"));
    try testing.expect(try check("", "*.log\n!keep.log\n", "other.log"));
    try testing.expect(try check("", "!keep.log\n*.log\n", "keep.log")); // the later one wins
    // a file cannot come back from inside an ignored directory
    try testing.expect(try check("", "build/\n!build/keep.txt\n", "build/keep.txt"));
    // but it can when only its own pattern ignored it
    try testing.expect(!try check("", "build/*\n!build/keep.txt\n", "build/keep.txt"));
}

test "comments, blank lines, escapes, trailing spaces and CRLF" {
    try testing.expect(!try check("", "# a comment\n\n   \n", "# a comment"));
    try testing.expect(try check("", "\\#hash\n", "#hash"));
    try testing.expect(try check("", "\\!bang\n", "!bang"));
    try testing.expect(try check("", "name   \n", "name")); // trailing spaces are nothing
    try testing.expect(try check("", "crlf\r\n", "crlf"));
    try testing.expect(try check("", "a\\*b\n", "a*b")); // a quoted star is a star
    try testing.expect(!try check("", "a\\*b\n", "aXb"));
    try testing.expect(!try check("", "", "anything"));
    try testing.expect(!try check("", "\xff\xfe\x00\x01\n", "anything"));
    try testing.expect(!try check("", "/\n//\n!\n", "anything")); // patterns with nothing in them
}

test "several files in the order git applies them: a deeper one overrides a shallower one" {
    var root = try parse(testing.allocator, "", "*.cfg\n");
    defer root.deinit();
    var deep = try parse(testing.allocator, "app", "!keep.cfg\n");
    defer deep.deinit();
    var all: std.ArrayList(Rule) = .empty;
    defer all.deinit(testing.allocator);
    try all.appendSlice(testing.allocator, root.rules);
    try all.appendSlice(testing.allocator, deep.rules);
    try testing.expect(ignored(all.items, "x.cfg", false));
    try testing.expect(ignored(all.items, "app/x.cfg", false));
    try testing.expect(!ignored(all.items, "app/keep.cfg", false));
    try testing.expect(ignored(all.items, "keep.cfg", false)); // the deeper file does not reach up
}

test "any bytes in: patterns and paths never panic" {
    var prng = std.Random.DefaultPrng.init(0x19a0);
    const rand = prng.random();
    const bits = [_][]const u8{ "*", "**", "/", "!", "\\", "[", "]", "-", "a", "b", "?", "#", " ", "\n", ".", "^" };
    for (0..3000) |_| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(testing.allocator);
        var path: std.ArrayList(u8) = .empty;
        defer path.deinit(testing.allocator);
        for (0..rand.uintLessThan(usize, 12)) |_| try text.appendSlice(testing.allocator, bits[rand.uintLessThan(usize, bits.len)]);
        for (0..rand.uintLessThan(usize, 8)) |_| try path.appendSlice(testing.allocator, bits[rand.uintLessThan(usize, bits.len)]);
        var f = try parse(testing.allocator, "", text.items);
        defer f.deinit();
        _ = ignored(f.rules, path.items, rand.boolean());
    }
}
