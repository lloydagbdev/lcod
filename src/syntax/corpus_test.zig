//! The corpus test: every language's sample file must parse, colour the groups it is made of, and leave too little plain.
//!
//! The samples live in `corpus/`, one per language of `highlight.table`, and are embedded here. The table below says what each
//! one must contain; the counts are measured, then set a little under the measurement so a broken query shows as a failure
//! rather than as a slightly different number.
const std = @import("std");
const root = @import("root.zig");

const Syntax = root.Syntax;
const Source = root.Source;
const Span = root.Span;
const Group = root.Group;
const Lang = root.Lang;
const langForPath = root.langForPath;

const testing = std.testing;

/// Steps per `work` call. A host gives a frame's worth; the test cuts the parse into small pieces (fewer steps than the
/// smallest sample needs) so the resumable path is exercised and a parse that never ends shows as more calls, not as a hang.
const steps_per_call: u32 = 16;

/// The most `work` calls a sample may take. The worst sample measured takes 3 calls at `steps_per_call`, so 1,024 is over two
/// orders of magnitude of headroom; a grammar that stops making progress fails here instead of looping forever.
const max_work_calls: usize = 1_024;

/// A group and how many spans of it the sample must have at least.
const Want = struct { group: Group, min: usize };

const Case = struct {
    /// The file name handed to `langForPath`; its last part also names the embedded sample.
    path: []const u8,
    lang: Lang,
    text: []const u8,
    wants: []const Want,
    /// The least share of the bytes that some span must cover (0..1), a little under what the sample measures.
    coverage_floor: f64,
};

const corpus = [_]Case{
    .{
        .path = "sample.zig",
        .lang = .zig,
        .text = @embedFile("corpus/sample.zig"),
        .wants = &.{
            .{ .group = .comment, .min = 3 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 8 },
            .{ .group = .keyword, .min = 40 },
            .{ .group = .constant, .min = 10 },
            .{ .group = .function, .min = 15 },
            .{ .group = .type, .min = 30 },
            .{ .group = .property, .min = 30 },
        },
        .coverage_floor = 0.62,
    },
    .{
        .path = "sample.c",
        .lang = .c,
        .text = @embedFile("corpus/sample.c"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 5 },
            .{ .group = .number, .min = 15 },
            .{ .group = .keyword, .min = 25 },
            .{ .group = .constant, .min = 8 },
            .{ .group = .function, .min = 8 },
            .{ .group = .type, .min = 20 },
            .{ .group = .property, .min = 15 },
        },
        .coverage_floor = 0.56,
    },
    .{
        .path = "sample.json",
        .lang = .json,
        .text = @embedFile("corpus/sample.json"),
        .wants = &.{
            .{ .group = .string, .min = 40 },
            .{ .group = .number, .min = 8 },
            .{ .group = .constant, .min = 3 },
        },
        .coverage_floor = 0.57,
    },
    .{
        .path = "sample.md",
        .lang = .markdown,
        .text = @embedFile("corpus/sample.md"),
        .wants = &.{
            .{ .group = .keyword, .min = 5 },
            .{ .group = .string, .min = 1 },
            .{ .group = .constant, .min = 1 },
            .{ .group = .punctuation, .min = 10 },
        },
        .coverage_floor = 0.23,
    },
    .{
        .path = "sample.py",
        .lang = .python,
        .text = @embedFile("corpus/sample.py"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 12 },
            .{ .group = .number, .min = 10 },
            .{ .group = .keyword, .min = 25 },
            .{ .group = .function, .min = 25 },
            .{ .group = .type, .min = 12 },
            .{ .group = .property, .min = 20 },
        },
        .coverage_floor = 0.47,
    },
    .{
        .path = "sample.cs",
        .lang = .c_sharp,
        .text = @embedFile("corpus/sample.cs"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 8 },
            .{ .group = .keyword, .min = 40 },
            .{ .group = .constant, .min = 1 },
            .{ .group = .function, .min = 10 },
            .{ .group = .type, .min = 25 },
            .{ .group = .property, .min = 8 },
        },
        .coverage_floor = 0.47,
    },
    .{
        .path = "sample.sql",
        .lang = .sql,
        .text = @embedFile("corpus/sample.sql"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 20 },
            .{ .group = .number, .min = 10 },
            .{ .group = .keyword, .min = 35 },
            .{ .group = .function, .min = 3 },
            .{ .group = .type, .min = 20 },
            .{ .group = .property, .min = 15 },
        },
        .coverage_floor = 0.65,
    },
    .{
        .path = "sample.js",
        .lang = .javascript,
        .text = @embedFile("corpus/sample.js"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 8 },
            .{ .group = .number, .min = 8 },
            .{ .group = .keyword, .min = 25 },
            .{ .group = .function, .min = 15 },
            .{ .group = .type, .min = 8 },
            .{ .group = .property, .min = 20 },
        },
        .coverage_floor = 0.58,
    },
    .{
        .path = "sample.ts",
        .lang = .typescript,
        .text = @embedFile("corpus/sample.ts"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 6 },
            .{ .group = .keyword, .min = 35 },
            .{ .group = .function, .min = 12 },
            .{ .group = .type, .min = 35 },
            .{ .group = .property, .min = 40 },
        },
        .coverage_floor = 0.65,
    },
    .{
        .path = "sample.tsx",
        .lang = .tsx,
        .text = @embedFile("corpus/sample.tsx"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 12 },
            .{ .group = .number, .min = 2 },
            .{ .group = .keyword, .min = 25 },
            .{ .group = .function, .min = 8 },
            .{ .group = .type, .min = 20 },
            .{ .group = .property, .min = 30 },
        },
        .coverage_floor = 0.55,
    },
    .{
        .path = "sample.html",
        .lang = .html,
        .text = @embedFile("corpus/sample.html"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 15 },
            .{ .group = .keyword, .min = 40 },
            .{ .group = .constant, .min = 1 },
            .{ .group = .type, .min = 15 },
            .{ .group = .punctuation, .min = 50 },
        },
        .coverage_floor = 0.40,
    },
    .{
        .path = "sample.css",
        .lang = .css,
        .text = @embedFile("corpus/sample.css"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 4 },
            .{ .group = .number, .min = 20 },
            .{ .group = .keyword, .min = 12 },
            .{ .group = .function, .min = 8 },
            .{ .group = .type, .min = 15 },
            .{ .group = .property, .min = 25 },
        },
        .coverage_floor = 0.65,
    },
    .{
        .path = "sample.yaml",
        .lang = .yaml,
        .text = @embedFile("corpus/sample.yaml"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 30 },
            .{ .group = .number, .min = 4 },
            .{ .group = .constant, .min = 2 },
            .{ .group = .type, .min = 1 },
            .{ .group = .property, .min = 20 },
        },
        .coverage_floor = 0.75,
    },
    .{
        .path = "sample.toml",
        .lang = .toml,
        .text = @embedFile("corpus/sample.toml"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 10 },
            .{ .group = .constant, .min = 3 },
            .{ .group = .property, .min = 15 },
            .{ .group = .type, .min = 20 },
        },
        .coverage_floor = 0.91,
    },
    .{
        .path = "sample.sh",
        .lang = .bash,
        .text = @embedFile("corpus/sample.sh"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 15 },
            .{ .group = .number, .min = 1 },
            .{ .group = .keyword, .min = 15 },
            .{ .group = .constant, .min = 4 },
            .{ .group = .function, .min = 15 },
            .{ .group = .property, .min = 30 },
        },
        .coverage_floor = 0.54,
    },
    .{
        .path = "sample.rs",
        .lang = .rust,
        .text = @embedFile("corpus/sample.rs"),
        .wants = &.{
            .{ .group = .comment, .min = 5 },
            .{ .group = .string, .min = 8 },
            .{ .group = .keyword, .min = 35 },
            .{ .group = .constant, .min = 19 },
            .{ .group = .function, .min = 24 },
            .{ .group = .type, .min = 64 },
            .{ .group = .property, .min = 26 },
            .{ .group = .operator, .min = 7 },
            .{ .group = .punctuation, .min = 188 },
        },
        .coverage_floor = 0.60,
    },
    .{
        .path = "sample.go",
        .lang = .go,
        .text = @embedFile("corpus/sample.go"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 16 },
            .{ .group = .number, .min = 9 },
            .{ .group = .keyword, .min = 29 },
            .{ .group = .constant, .min = 3 },
            .{ .group = .function, .min = 17 },
            .{ .group = .type, .min = 19 },
            .{ .group = .property, .min = 20 },
            .{ .group = .operator, .min = 18 },
        },
        .coverage_floor = 0.53,
    },
    .{
        .path = "sample.cpp",
        .lang = .cpp,
        .text = @embedFile("corpus/sample.cpp"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 17 },
            .{ .group = .keyword, .min = 34 },
            .{ .group = .constant, .min = 2 },
            .{ .group = .function, .min = 19 },
            .{ .group = .type, .min = 29 },
            .{ .group = .property, .min = 18 },
            .{ .group = .operator, .min = 35 },
            .{ .group = .punctuation, .min = 39 },
        },
        .coverage_floor = 0.45,
    },
    .{
        .path = "Sample.java",
        .lang = .java,
        .text = @embedFile("corpus/Sample.java"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 13 },
            .{ .group = .number, .min = 7 },
            .{ .group = .keyword, .min = 48 },
            .{ .group = .constant, .min = 14 },
            .{ .group = .function, .min = 30 },
            .{ .group = .type, .min = 52 },
            .{ .group = .operator, .min = 1 },
        },
        .coverage_floor = 0.46,
    },
    .{
        .path = "sample.kt",
        .lang = .kotlin,
        .text = @embedFile("corpus/sample.kt"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 10 },
            .{ .group = .keyword, .min = 40 },
            .{ .group = .constant, .min = 5 },
            .{ .group = .function, .min = 27 },
            .{ .group = .type, .min = 46 },
            .{ .group = .property, .min = 29 },
            .{ .group = .operator, .min = 34 },
            .{ .group = .punctuation, .min = 152 },
        },
        .coverage_floor = 0.65,
    },
    .{
        .path = "dockerfile/Dockerfile",
        .lang = .dockerfile,
        .text = @embedFile("corpus/dockerfile/Dockerfile"),
        .wants = &.{
            .{ .group = .comment, .min = 6 },
            .{ .group = .string, .min = 7 },
            .{ .group = .keyword, .min = 20 },
            .{ .group = .constant, .min = 4 },
            .{ .group = .operator, .min = 1 },
            .{ .group = .punctuation, .min = 13 },
        },
        .coverage_floor = 0.45,
    },
    .{
        .path = "make/Makefile",
        .lang = .make,
        .text = @embedFile("corpus/make/Makefile"),
        .wants = &.{
            .{ .group = .comment, .min = 2 },
            .{ .group = .string, .min = 36 },
            .{ .group = .keyword, .min = 2 },
            .{ .group = .function, .min = 9 },
            .{ .group = .operator, .min = 47 },
        },
        .coverage_floor = 0.53,
    },
    .{
        .path = "sample.xml",
        .lang = .xml,
        .text = @embedFile("corpus/sample.xml"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 19 },
            .{ .group = .keyword, .min = 34 },
            .{ .group = .constant, .min = 6 },
            .{ .group = .property, .min = 20 },
            .{ .group = .operator, .min = 20 },
            .{ .group = .punctuation, .min = 107 },
        },
        .coverage_floor = 0.70,
    },
    .{
        .path = "sample.lua",
        .lang = .lua,
        .text = @embedFile("corpus/sample.lua"),
        .wants = &.{
            .{ .group = .comment, .min = 3 },
            .{ .group = .string, .min = 13 },
            .{ .group = .number, .min = 13 },
            .{ .group = .keyword, .min = 52 },
            .{ .group = .constant, .min = 29 },
            .{ .group = .function, .min = 27 },
            .{ .group = .type, .min = 9 },
            .{ .group = .property, .min = 32 },
            .{ .group = .operator, .min = 34 },
            .{ .group = .punctuation, .min = 107 },
        },
        .coverage_floor = 0.61,
    },
    .{
        .path = "sample.php",
        .lang = .php,
        .text = @embedFile("corpus/sample.php"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 23 },
            .{ .group = .number, .min = 7 },
            .{ .group = .keyword, .min = 43 },
            .{ .group = .constant, .min = 18 },
            .{ .group = .function, .min = 14 },
            .{ .group = .type, .min = 24 },
            .{ .group = .property, .min = 5 },
            .{ .group = .operator, .min = 36 },
        },
        .coverage_floor = 0.50,
    },
    .{
        .path = "sample.rb",
        .lang = .ruby,
        .text = @embedFile("corpus/sample.rb"),
        .wants = &.{
            .{ .group = .comment, .min = 3 },
            .{ .group = .string, .min = 26 },
            .{ .group = .number, .min = 9 },
            .{ .group = .keyword, .min = 28 },
            .{ .group = .constant, .min = 10 },
            .{ .group = .function, .min = 96 },
            .{ .group = .type, .min = 19 },
            .{ .group = .property, .min = 15 },
            .{ .group = .operator, .min = 14 },
            .{ .group = .punctuation, .min = 74 },
        },
        .coverage_floor = 0.72,
    },
    .{
        .path = "sample.swift",
        .lang = .swift,
        .text = @embedFile("corpus/sample.swift"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 37 },
            .{ .group = .number, .min = 10 },
            .{ .group = .keyword, .min = 35 },
            .{ .group = .constant, .min = 2 },
            .{ .group = .function, .min = 17 },
            .{ .group = .type, .min = 17 },
            .{ .group = .property, .min = 33 },
            .{ .group = .operator, .min = 20 },
            .{ .group = .punctuation, .min = 128 },
        },
        .coverage_floor = 0.54,
    },
    .{
        .path = "sample.hs",
        .lang = .haskell,
        .text = @embedFile("corpus/sample.hs"),
        .wants = &.{
            .{ .group = .comment, .min = 3 },
            .{ .group = .string, .min = 6 },
            .{ .group = .number, .min = 8 },
            .{ .group = .keyword, .min = 13 },
            .{ .group = .constant, .min = 1 },
            .{ .group = .function, .min = 62 },
            .{ .group = .type, .min = 119 },
            .{ .group = .property, .min = 4 },
            .{ .group = .operator, .min = 46 },
            .{ .group = .punctuation, .min = 48 },
        },
        .coverage_floor = 0.72,
    },
    .{
        .path = "sample.ml",
        .lang = .ocaml,
        .text = @embedFile("corpus/sample.ml"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 10 },
            .{ .group = .number, .min = 11 },
            .{ .group = .keyword, .min = 24 },
            .{ .group = .function, .min = 19 },
            .{ .group = .type, .min = 25 },
            .{ .group = .property, .min = 22 },
            .{ .group = .operator, .min = 8 },
            .{ .group = .punctuation, .min = 85 },
        },
        .coverage_floor = 0.63,
    },
    .{
        .path = "sample.mli",
        .lang = .ocaml_interface,
        .text = @embedFile("corpus/sample.mli"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .keyword, .min = 16 },
            .{ .group = .function, .min = 9 },
            .{ .group = .type, .min = 48 },
            .{ .group = .property, .min = 2 },
            .{ .group = .punctuation, .min = 29 },
        },
        .coverage_floor = 0.72,
    },
    .{
        .path = "sample.ex",
        .lang = .elixir,
        .text = @embedFile("corpus/sample.ex"),
        .wants = &.{
            .{ .group = .comment, .min = 9 },
            .{ .group = .string, .min = 34 },
            .{ .group = .number, .min = 8 },
            .{ .group = .keyword, .min = 28 },
            .{ .group = .constant, .min = 4 },
            .{ .group = .function, .min = 37 },
            .{ .group = .type, .min = 18 },
            .{ .group = .property, .min = 4 },
            .{ .group = .operator, .min = 36 },
            .{ .group = .punctuation, .min = 94 },
        },
        .coverage_floor = 0.62,
    },
    .{
        .path = "sample.proto",
        .lang = .proto,
        .text = @embedFile("corpus/sample.proto"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 4 },
            .{ .group = .number, .min = 20 },
            .{ .group = .keyword, .min = 19 },
            .{ .group = .constant, .min = 2 },
            .{ .group = .function, .min = 1 },
            .{ .group = .type, .min = 33 },
            .{ .group = .property, .min = 18 },
            .{ .group = .operator, .min = 21 },
            .{ .group = .punctuation, .min = 48 },
        },
        .coverage_floor = 0.74,
    },
    .{
        .path = "sample.nix",
        .lang = .nix,
        .text = @embedFile("corpus/sample.nix"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 11 },
            .{ .group = .number, .min = 2 },
            .{ .group = .keyword, .min = 3 },
            .{ .group = .constant, .min = 2 },
            .{ .group = .function, .min = 6 },
            .{ .group = .property, .min = 74 },
            .{ .group = .operator, .min = 1 },
            .{ .group = .punctuation, .min = 74 },
        },
        .coverage_floor = 0.75,
    },
    .{
        .path = "sample.ps1",
        .lang = .powershell,
        .text = @embedFile("corpus/sample.ps1"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 15 },
            .{ .group = .number, .min = 3 },
            .{ .group = .keyword, .min = 7 },
            .{ .group = .function, .min = 11 },
            .{ .group = .type, .min = 5 },
            .{ .group = .property, .min = 3 },
            .{ .group = .operator, .min = 1 },
        },
        .coverage_floor = 0.43,
    },
    .{
        .path = "sample.glsl",
        .lang = .glsl,
        .text = @embedFile("corpus/sample.glsl"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .number, .min = 13 },
            .{ .group = .keyword, .min = 10 },
            .{ .group = .constant, .min = 7 },
            .{ .group = .function, .min = 13 },
            .{ .group = .type, .min = 30 },
            .{ .group = .property, .min = 4 },
            .{ .group = .operator, .min = 22 },
            .{ .group = .punctuation, .min = 24 },
        },
        .coverage_floor = 0.44,
    },
    .{
        .path = "sample.scss",
        .lang = .scss,
        .text = @embedFile("corpus/sample.scss"),
        .wants = &.{
            .{ .group = .comment, .min = 1 },
            .{ .group = .string, .min = 9 },
            .{ .group = .keyword, .min = 12 },
            .{ .group = .function, .min = 11 },
            .{ .group = .property, .min = 28 },
            .{ .group = .number, .min = 13 },
            .{ .group = .type, .min = 6 },
            .{ .group = .operator, .min = 1 },
        },
        .coverage_floor = 0.62,
    },
};

/// A `Source` over one slice. `syntax.Slice` is test-only in another file, and the test uses only the public API.
const Slice = struct {
    bytes: []const u8,

    fn source(self: *const Slice) Source {
        return .{ .ctx = self, .chunkFn = chunkAt };
    }

    fn chunkAt(ctx: *const anyopaque, at: usize) []const u8 {
        const s: *const Slice = @ptrCast(@alignCast(ctx));
        if (at >= s.bytes.len) return &.{};
        return s.bytes[at..];
    }
};

const group_count = @typeInfo(Group).@"enum".field_names.len;

fn lessSpan(_: void, a: Span, b: Span) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end > b.end;
}

/// The bytes some span covers: the union of the ranges, not the sum (spans nest and overlap).
fn coveredBytes(gpa: std.mem.Allocator, spans: []const Span, len: usize) !usize {
    if (spans.len == 0) return 0;
    const sorted = try gpa.dupe(Span, spans);
    defer gpa.free(sorted);
    std.mem.sort(Span, sorted, {}, lessSpan);
    var total: usize = 0;
    var start = sorted[0].start;
    var end = sorted[0].end;
    for (sorted[1..]) |s| {
        if (s.start > end) {
            total += end - start;
            start = s.start;
            end = s.end;
        } else if (s.end > end) {
            end = s.end;
        }
    }
    total += end - start;
    return @min(total, len);
}

/// Fails when two spans of one group overlap partially: allowed are disjoint ranges (or ranges that touch) and nesting.
/// Sorted by start, a span is fine when every earlier span either ends before it starts or contains it; only the farthest
/// earlier end matters for that test, so one pass per group does.
fn checkNoPartialOverlap(gpa: std.mem.Allocator, spans: []const Span) !void {
    var lists: [group_count]std.ArrayList(Span) = @splat(.empty);
    defer for (&lists) |*l| l.deinit(gpa);
    for (spans) |s| try lists[@backingInt(s.group)].append(gpa, s);
    for (&lists) |*l| {
        if (l.items.len < 2) continue;
        std.mem.sort(Span, l.items, {}, lessSpan);
        var max_end: usize = 0;
        var i: usize = 0;
        while (i < l.items.len) {
            const batch_start = l.items[i].start;
            var j = i;
            while (j < l.items.len and l.items[j].start == batch_start) : (j += 1) {
                if (max_end > batch_start and max_end < l.items[j].end) return error.PartialOverlap;
            }
            for (l.items[i..j]) |s| max_end = @max(max_end, s.end);
            i = j;
        }
    }
}

fn printCounts(path: []const u8, counts: []const usize) void {
    std.debug.print("{s}:", .{path});
    for (std.enums.values(Group), 0..) |g, i| {
        if (counts[i] > 0) std.debug.print(" {s}={d}", .{ @tagName(g), counts[i] });
    }
    std.debug.print("\n", .{});
}

test "the corpus checks reject spans that are out of range or partially overlap" {
    const gpa = testing.allocator;
    // The union counts a byte once even when spans nest or overlap.
    try testing.expectEqual(@as(usize, 8), try coveredBytes(gpa, &.{
        .{ .start = 0, .end = 5, .group = .string },
        .{ .start = 3, .end = 8, .group = .string },
    }, 10));
    // Nested and disjoint spans of one group are allowed.
    try checkNoPartialOverlap(gpa, &.{
        .{ .start = 0, .end = 10, .group = .comment },
        .{ .start = 2, .end = 4, .group = .comment },
        .{ .start = 12, .end = 14, .group = .comment },
    });
    // A span that starts inside another and ends past it is a partial overlap.
    try testing.expectError(error.PartialOverlap, checkNoPartialOverlap(gpa, &.{
        .{ .start = 0, .end = 6, .group = .string },
        .{ .start = 4, .end = 9, .group = .string },
    }));
}

test "every language colours its corpus sample" {
    const gpa = testing.allocator;
    try testing.expectEqual(@typeInfo(Lang).@"enum".field_names.len, corpus.len);
    for (corpus) |case| {
        try testing.expectEqual(case.lang, langForPath(case.path).?);

        const slice: Slice = .{ .bytes = case.text };
        var sx = try Syntax.init(gpa, case.lang);
        defer sx.deinit();
        sx.sync(&.{}, true);

        var calls: usize = 1;
        while (sx.work(slice.source(), steps_per_call)) {
            calls += 1;
            if (calls > max_work_calls) {
                std.debug.print("{s}: still parsing after {d} work calls\n", .{ case.path, calls });
                return error.ParseDidNotFinish;
            }
        }

        var spans: std.ArrayList(Span) = .empty;
        defer spans.deinit(gpa);
        try sx.highlights(slice.source(), 0, case.text.len, &spans);

        var counts: [group_count]usize = @splat(0);
        for (spans.items) |s| {
            if (s.start >= s.end or s.end > case.text.len) {
                std.debug.print("{s}: bad span {d}..{d} of {d} bytes\n", .{ case.path, s.start, s.end, case.text.len });
                return error.SpanOutOfRange;
            }
            counts[@backingInt(s.group)] += 1;
        }

        for (case.wants) |want| {
            const got = counts[@backingInt(want.group)];
            if (got < want.min) {
                std.debug.print("{s}: {s} spans: {d}, want at least {d}\n", .{ case.path, @tagName(want.group), got, want.min });
                printCounts(case.path, &counts);
                return error.TooFewSpans;
            }
        }

        checkNoPartialOverlap(gpa, spans.items) catch |err| {
            std.debug.print("{s}: spans of one group overlap partially\n", .{case.path});
            return err;
        };

        const covered = try coveredBytes(gpa, spans.items, case.text.len);
        const share = @as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(case.text.len));
        if (share < case.coverage_floor) {
            std.debug.print("{s}: covered {d:.3} of {d} bytes, floor {d:.3}\n", .{ case.path, share, case.text.len, case.coverage_floor });
            printCounts(case.path, &counts);
            return error.TooLittleCovered;
        }
    }
}
