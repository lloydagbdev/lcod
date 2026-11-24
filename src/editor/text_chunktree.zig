//! A B+tree of byte chunks: the storage seam in `text.zig` implemented as a SumTree (the idea Zed's rope uses).
//!
//! Leaves own a fixed `[MAX_CHUNK]u8` buffer holding between `MIN_CHUNK` and `MAX_CHUNK` bytes (the root leaf may be
//! smaller). Every node caches `Summary` of its whole subtree: byte length, newline count and codepoint count. That
//! makes the three kinds of seeking cheap: `byteAt` chooses children by bytes, `lineStart`/`lineOf` by newlines, and
//! `column`/`offsetAt` seek to the line by newlines and then scan only that line's prefix (validating UTF-8 across
//! leaf boundaries without copying), matching the flat text's behavior on invalid bytes too.
//!
//! Edits go through `replace`. A replacement that fits in the target leaf is spliced in place; one that does not
//! removes the old range and rebuilds that leaf plus the inserted text into a small run of leaves. Removals drop whole
//! leaves, merge underfull neighbours and rebalance branches. Internal nodes are ordinary B+tree branches with
//! `MIN_CHILDREN..MAX_CHILDREN` children; the root may have fewer.
//!
//! `reserve(extra)` preallocates this many nodes (each node owns its byte buffer) into a freelist, so the following
//! edit cannot call the allocator. A same-leaf splice needs no node at all; every path that might need one calls
//! `ensureFreeNodes` before touching the tree, and after it succeeds only freelist nodes and memmoves are used.
const std = @import("std");

/// Smallest leaf that is not merged away. 256 = a quarter of the buffer: it keeps about half of the memory in useful
/// bytes after splits/merges while still making a split/rebalance rare (a split happens after ~256 typed bytes).
const MIN_CHUNK: usize = 256;

/// Largest leaf. 1024 bytes is one cache-friendly memmove and makes a leaf small enough that a line scan inside a
/// chunk is cheap. It is also the allocation granularity: a node is about this size.
const MAX_CHUNK: usize = 1024;

/// Maximum branch fanout. 16 children means a binary search would not pay for itself while a linear scan is a few
/// comparisons per level; 16^5 > 1M handles the lab's largest corpus in 5 levels.
const MAX_CHILDREN: usize = 16;

/// Minimum branch fanout (except the root). Kept at MAX_CHILDREN/2 so a split of 17 children gives 8 and 9.
const MIN_CHILDREN: usize = 8;

/// Height bound used to size the `chunks` iterator's stack and the reserve margin. With MIN_CHILDREN = 8 this covers
/// 8^16 nodes, far more than any text that fits in memory.
const MAX_HEIGHT: usize = 16;

/// A subtree summary. `cps` counts bytes that are not UTF-8 continuation bytes. For valid UTF-8 that is exactly the
/// codepoint count; for invalid bytes it is the same "lead bytes are codepoints" rule `prev`/`next` use.
const Summary = struct {
    bytes: usize = 0,
    newlines: usize = 0,
    cps: usize = 0,

    fn plus(a: Summary, b: Summary) Summary {
        return .{
            .bytes = a.bytes + b.bytes,
            .newlines = a.newlines + b.newlines,
            .cps = a.cps + b.cps,
        };
    }

    fn minus(a: Summary, b: Summary) Summary {
        return .{
            .bytes = a.bytes - b.bytes,
            .newlines = a.newlines - b.newlines,
            .cps = a.cps - b.cps,
        };
    }
};

fn summarizeBytes(bytes: []const u8) Summary {
    // `std.mem.count` is vectorized; counting non-continuation bytes is one branchless increment per byte. This runs
    // over every byte of a `setAll` and over every inserted piece, so it is worth keeping simple and fast.
    var cps: usize = 0;
    for (bytes) |c| cps += @intFromBool(c & 0xC0 != 0x80);
    return .{
        .bytes = bytes.len,
        .newlines = std.mem.count(u8, bytes, "\n"),
        .cps = cps,
    };
}

const Leaf = struct {
    data: [MAX_CHUNK]u8 = undefined,
    used: usize = 0,
};

const Branch = struct {
    /// One spare slot: inserting the (MAX_CHILDREN + 1)-th child happens before the branch is split.
    children: [MAX_CHILDREN + 1]*Node = undefined,
    count: usize = 0,
};

const Node = struct {
    parent: ?*Node = null,
    summary: Summary = .{},
    /// Only meaningful while the node is on the freelist.
    free_next: ?*Node = null,
    kind: union(enum) {
        leaf: Leaf,
        branch: Branch,
    },
};

/// Nodes are handed out from slabs: one allocator call per SLAB_NODES nodes instead of one per node. The slab list is
/// owned by the text and freed wholesale in `deinit`; the freelist only orders the nodes inside the slabs.
const SLAB_NODES: usize = 64;
const Slab = struct {
    next: ?*Slab,
    nodes: [SLAB_NODES]Node,
};

fn leafUsed(n: *const Node) usize {
    return switch (n.kind) {
        .leaf => |*l| l.used,
        else => 0,
    };
}

fn branchCount(n: *const Node) usize {
    return switch (n.kind) {
        .branch => |*b| b.count,
        else => 0,
    };
}

fn recomputeNode(n: *Node) void {
    switch (n.kind) {
        .leaf => |*l| n.summary = summarizeBytes(l.data[0..l.used]),
        .branch => |*b| {
            var s: Summary = .{};
            for (b.children[0..b.count]) |c| s = s.plus(c.summary);
            n.summary = s;
        },
    }
}

/// Recomputes `n` from its children, then every ancestor. Used after structural edits, where the cost of a 1 KiB leaf
/// rescan is invisible next to the split/merge itself.
fn refreshUp(n: *Node) void {
    var cur: ?*Node = n;
    while (cur) |c| {
        recomputeNode(c);
        cur = c.parent;
    }
}

fn bubbleAdd(start: ?*Node, delta: Summary) void {
    var cur = start;
    while (cur) |n| {
        n.summary = n.summary.plus(delta);
        cur = n.parent;
    }
}

fn bubbleSub(start: ?*Node, delta: Summary) void {
    var cur = start;
    while (cur) |n| {
        n.summary = n.summary.minus(delta);
        cur = n.parent;
    }
}

/// Applies "- remove + add" to every ancestor in one walk (the leaf itself has already been updated).
fn bubbleAdjust(start: ?*Node, remove: Summary, add: Summary) void {
    var cur = start;
    while (cur) |n| {
        n.summary = .{
            .bytes = n.summary.bytes - remove.bytes + add.bytes,
            .newlines = n.summary.newlines - remove.newlines + add.newlines,
            .cps = n.summary.cps - remove.cps + add.cps,
        };
        cur = n.parent;
    }
}

/// Number of nodes a full tree with `leaves` leaves needs if every branch has only MIN_CHILDREN children. This is an
/// upper bound for the trees built by appending and splitting at 17 -> 8/9.
fn treeNodeCount(leaves: usize) usize {
    var total = leaves;
    var n = leaves;
    var guard: usize = 0;
    while (n > 1 and guard < MAX_HEIGHT) : (guard += 1) {
        n = (n + MIN_CHILDREN - 1) / MIN_CHILDREN;
        total += n;
    }
    return total;
}

/// Node budget for an edit that may insert `extra` bytes. Leaves are filled up to MAX_CHUNK; moving a cut backward to a
/// codepoint boundary can shorten one by at most 3 bytes, so MAX_CHUNK - 4 is a safe lower bound on an interior leaf.
/// `treeNodeCount` adds their branches, and `4 * MAX_HEIGHT + 16` covers splits on the path of an existing tree that is
/// already near a split boundary.
fn nodeBudget(extra: usize) usize {
    const new_leaves = extra / (MAX_CHUNK - 4) + 2;
    return treeNodeCount(new_leaves) + 4 * MAX_HEIGHT + 16;
}

/// The two pieces a rebuilt leaf is made from: prefix of the old leaf, inserted text, suffix of the old leaf.
const Combined = struct {
    a: []const u8,
    b: []const u8,
    c: []const u8,

    fn byteAt(self: Combined, p: usize) u8 {
        if (p < self.a.len) return self.a[p];
        var q = p - self.a.len;
        if (q < self.b.len) return self.b[q];
        q -= self.b.len;
        return self.c[q];
    }

    fn copy(self: Combined, start: usize, dest: []u8) void {
        var p = start;
        var d: usize = 0;
        const segs = [_][]const u8{ self.a, self.b, self.c };
        for (segs) |seg| {
            if (d >= dest.len) break;
            if (p >= seg.len) {
                p -= seg.len;
                continue;
            }
            const take = @min(seg.len - p, dest.len - d);
            @memcpy(dest[d..][0..take], seg[p..][0..take]);
            d += take;
            p += take;
            if (p == seg.len) p = 0;
        }
    }
};

/// A fixed-stack walk over leaves. The path from the root to the current leaf is kept in `stack`/`idx`; moving to the
/// next leaf pops until an ancestor has a next child and descends leftmost from it.
const ChunkIter = struct {
    stack: [MAX_HEIGHT]*const Node = undefined,
    idx: [MAX_HEIGHT]u8 = undefined,
    depth: usize = 0,
    leaf_base: usize = 0,
    pos: usize = 0,
    end: usize = 0,

    fn init(root: ?*const Node, start: usize, end: usize) ChunkIter {
        var self: ChunkIter = .{ .pos = start, .end = end };
        const r = root orelse return self;
        var node: *const Node = r;
        var base: usize = 0;
        var rem = start;
        var depth: usize = 0;
        while (true) {
            switch (node.kind) {
                .leaf => {
                    self.stack[depth] = node;
                    self.depth = depth + 1;
                    self.leaf_base = base;
                    return self;
                },
                .branch => |*br| {
                    var i: usize = 0;
                    while (i + 1 < br.count) : (i += 1) {
                        const c = br.children[i];
                        if (rem < c.summary.bytes) break;
                        rem -= c.summary.bytes;
                        base += c.summary.bytes;
                    }
                    if (depth >= MAX_HEIGHT) {
                        // Cannot happen for a tree this code builds; degrade to "no chunks" rather than panic.
                        self.depth = 0;
                        return self;
                    }
                    self.stack[depth] = node;
                    self.idx[depth] = @intCast(i);
                    depth += 1;
                    node = br.children[i];
                },
            }
        }
    }

    fn advance(self: *ChunkIter) bool {
        while (self.depth > 1) {
            self.depth -= 1;
            const parent = self.stack[self.depth - 1];
            const br = switch (parent.kind) {
                .branch => |*b| b,
                else => return false,
            };
            const i = self.idx[self.depth - 1];
            if (i + 1 >= br.count) continue;
            self.idx[self.depth - 1] = i + 1;
            var child = br.children[i + 1];
            while (true) {
                switch (child.kind) {
                    .branch => |*cb| {
                        if (self.depth >= MAX_HEIGHT) return false;
                        self.stack[self.depth] = child;
                        self.idx[self.depth] = 0;
                        self.depth += 1;
                        child = cb.children[0];
                    },
                    .leaf => {
                        if (self.depth >= MAX_HEIGHT) return false;
                        self.stack[self.depth] = child;
                        self.depth += 1;
                        self.leaf_base = self.pos;
                        return true;
                    },
                }
            }
        }
        return false;
    }

    pub fn next(self: *ChunkIter) ?[]const u8 {
        if (self.pos >= self.end or self.depth == 0) return null;
        while (true) {
            const node = self.stack[self.depth - 1];
            const l = switch (node.kind) {
                .leaf => |*x| x,
                else => return null,
            };
            const off = self.pos - self.leaf_base;
            if (off < l.used) {
                const take = @min(l.used - off, self.end - self.pos);
                if (take == 0) return null;
                const part = l.data[off..][0..take];
                self.pos += take;
                return part;
            }
            if (!self.advance()) return null;
        }
    }
};

/// Counts codepoints in a line prefix exactly like `std.unicode.utf8CountCodepoints`, but fed piece by piece so that a
/// sequence cut by a leaf boundary is not mistaken for two invalid pieces. The bytes of a multi-byte sequence are
/// collected in `seq` (at most four) and validated with the same `std.unicode` decoder the flat text uses; if the
/// prefix ends in the middle of a sequence it is truncated, exactly like `utf8CountCodepoints`'s `TruncatedInput`.
const PrefixCounter = struct {
    count: usize = 0,
    seq: [4]u8 = undefined,
    have: usize = 0,
    need: usize = 0,
    valid: bool = true,

    fn feed(self: *PrefixCounter, bytes: []const u8) void {
        if (!self.valid) return;
        for (bytes) |c| {
            if (self.have == 0) {
                const n: usize = std.unicode.utf8ByteSequenceLength(c) catch {
                    self.valid = false;
                    return;
                };
                if (n == 1) {
                    self.count += 1;
                    continue;
                }
                self.seq[0] = c;
                self.have = 1;
                self.need = n;
            } else {
                self.seq[self.have] = c;
                self.have += 1;
                if (self.have == self.need) {
                    _ = std.unicode.utf8Decode(self.seq[0..self.have]) catch {
                        self.valid = false;
                        return;
                    };
                    self.count += 1;
                    self.have = 0;
                    self.need = 0;
                }
            }
        }
    }

    /// The codepoint count, or the byte count when the prefix is invalid or was cut mid-sequence.
    fn result(self: *const PrefixCounter, bytes: usize) usize {
        if (self.valid and self.have == 0) return self.count;
        return bytes;
    }
};

const Loc = struct { leaf: *Node, off: usize };

pub const ChunkTreeText = struct {
    gpa: std.mem.Allocator,
    root: ?*Node = null,
    free_nodes: ?*Node = null,
    free_count: usize = 0,
    slabs: ?*Slab = null,
    /// Joins a line that spans leaves for `line`; lent out until the next call, exactly like the gap buffer's scratch.
    scratch: std.ArrayList(u8) = .empty,

    pub const Chunks = ChunkIter;

    // ---- lifetime and node pool ----

    pub fn deinit(b: *ChunkTreeText) void {
        var slab = b.slabs;
        while (slab) |s| {
            const nxt = s.next;
            b.gpa.destroy(s);
            slab = nxt;
        }
        b.slabs = null;
        b.root = null;
        b.free_nodes = null;
        b.free_count = 0;
        b.scratch.deinit(b.gpa);
    }

    fn recycleSubtree(b: *ChunkTreeText, n: *Node) void {
        switch (n.kind) {
            .branch => |*br| for (br.children[0..br.count]) |c| recycleSubtree(b, c),
            .leaf => {},
        }
        b.recycleNode(n);
    }

    fn recycleNode(b: *ChunkTreeText, n: *Node) void {
        n.parent = null;
        n.free_next = b.free_nodes;
        b.free_nodes = n;
        b.free_count += 1;
    }

    fn growSlab(b: *ChunkTreeText) !void {
        const slab = try b.gpa.create(Slab);
        slab.next = b.slabs;
        b.slabs = slab;
        for (&slab.nodes) |*n| {
            n.free_next = b.free_nodes;
            b.free_nodes = n;
            b.free_count += 1;
        }
    }

    /// Caller has already guaranteed `free_count > 0`.
    fn takeNode(b: *ChunkTreeText) *Node {
        const n = b.free_nodes orelse unreachable;
        b.free_nodes = n.free_next;
        b.free_count -= 1;
        n.parent = null;
        n.free_next = null;
        n.summary = .{};
        n.kind = .{ .leaf = .{} };
        return n;
    }

    /// Makes sure the freelist holds at least `need` nodes. Allocation may fail, but then nothing in the tree has
    /// been touched; the slabs allocated so far are owned by the text and freed by `deinit`.
    fn ensureFreeNodes(b: *ChunkTreeText, need: usize) !void {
        while (b.free_count < need) try b.growSlab();
    }

    fn clearTree(b: *ChunkTreeText) void {
        if (b.root) |r| {
            b.recycleSubtree(r);
            b.root = null;
        }
    }

    // ---- seeking ----

    fn locate(b: *const ChunkTreeText, at: usize) ?Loc {
        var node = b.root orelse return null;
        var rem = at;
        while (true) {
            switch (node.kind) {
                .leaf => return .{ .leaf = node, .off = rem },
                .branch => |*br| {
                    var i: usize = 0;
                    while (i + 1 < br.count) : (i += 1) {
                        const c = br.children[i];
                        if (rem < c.summary.bytes) break;
                        rem -= c.summary.bytes;
                    }
                    node = br.children[i];
                },
            }
        }
    }

    fn prefixSummary(b: *const ChunkTreeText, at_in: usize) Summary {
        const total = b.len();
        const at = @min(at_in, total);
        if (at == 0) return .{};
        const root = b.root orelse return .{};
        if (at >= total) return root.summary;
        var node = root;
        var rem = at;
        var out: Summary = .{};
        while (true) {
            switch (node.kind) {
                .leaf => |*l| {
                    out = out.plus(summarizeBytes(l.data[0..rem]));
                    return out;
                },
                .branch => |*br| {
                    var i: usize = 0;
                    while (i < br.count) : (i += 1) {
                        const c = br.children[i];
                        if (rem < c.summary.bytes) {
                            node = c;
                            break;
                        }
                        out = out.plus(c.summary);
                        rem -= c.summary.bytes;
                    }
                    if (i == br.count) return out;
                },
            }
        }
    }

    // ---- structural edits ----

    /// Inserts `node` immediately after `prev` in the tree, splitting branches as needed. The caller has ensured that
    /// enough free nodes exist; this function never returns an error.
    fn insertNodeAfter(b: *ChunkTreeText, after: *Node, node: *Node) void {
        const p = after.parent;
        if (p == null) {
            // `prev` was the root: make a new root branch that holds both.
            const r = b.takeNode();
            r.kind = .{ .branch = .{} };
            const rb = switch (r.kind) {
                .branch => |*x| x,
                else => unreachable,
            };
            rb.children[0] = after;
            rb.children[1] = node;
            rb.count = 2;
            after.parent = r;
            node.parent = r;
            b.root = r;
            recomputeNode(r);
            return;
        }
        const pp = p.?;
        const pb = switch (pp.kind) {
            .branch => |*x| x,
            else => unreachable,
        };
        var idx: usize = 0;
        while (idx < pb.count and pb.children[idx] != after) : (idx += 1) {}
        std.debug.assert(idx < pb.count);
        var j = pb.count;
        while (j > idx + 1) : (j -= 1) pb.children[j] = pb.children[j - 1];
        pb.children[idx + 1] = node;
        pb.count += 1;
        node.parent = pp;
        if (pb.count > MAX_CHILDREN) {
            b.splitBranch(pp);
        } else {
            refreshUp(pp);
        }
    }

    /// Splits a branch with MAX_CHILDREN + 1 children at 8/9 (or generally half) and puts the new branch after it.
    fn splitBranch(b: *ChunkTreeText, p: *Node) void {
        const pb = switch (p.kind) {
            .branch => |*x| x,
            else => unreachable,
        };
        const mid = pb.count / 2;
        const q = b.takeNode();
        q.kind = .{ .branch = .{} };
        const qb = switch (q.kind) {
            .branch => |*x| x,
            else => unreachable,
        };
        const moved = pb.count - mid;
        var i: usize = 0;
        while (i < moved) : (i += 1) {
            qb.children[i] = pb.children[mid + i];
            qb.children[i].parent = q;
        }
        qb.count = moved;
        pb.count = mid;
        recomputeNode(p);
        recomputeNode(q);
        b.insertNodeAfter(p, q);
    }

    fn removeChildNoRecompute(b: *ChunkTreeText, p: *Node, idx: usize) void {
        const pb = switch (p.kind) {
            .branch => |*x| x,
            else => unreachable,
        };
        const child = pb.children[idx];
        var j = idx;
        while (j + 1 < pb.count) : (j += 1) pb.children[j] = pb.children[j + 1];
        pb.count -= 1;
        b.recycleNode(child);
    }

    /// Runs after a child has been removed from `p`: fixes summaries, then the parent's occupancy / the root.
    fn afterChildRemoved(b: *ChunkTreeText, p: *Node) void {
        recomputeNode(p);
        if (p.parent == null) {
            b.normalizeRoot();
        } else if (branchCount(p) < MIN_CHILDREN) {
            b.fixBranch(p);
        } else {
            var cur = p.parent;
            while (cur) |n| {
                recomputeNode(n);
                cur = n.parent;
            }
        }
    }

    fn normalizeRoot(b: *ChunkTreeText) void {
        while (b.root) |r| {
            switch (r.kind) {
                .branch => |*br| {
                    if (br.count == 1) {
                        const child = br.children[0];
                        child.parent = null;
                        b.root = child;
                        b.recycleNode(r);
                        continue;
                    }
                    if (br.count == 0) {
                        b.root = null;
                        b.recycleNode(r);
                    }
                    return;
                },
                .leaf => return,
            }
        }
    }

    /// Merges or redistributes a non-root branch with fewer than MIN_CHILDREN children.
    fn fixBranch(b: *ChunkTreeText, p: *Node) void {
        const gp = p.parent orelse {
            b.normalizeRoot();
            return;
        };
        const gb = switch (gp.kind) {
            .branch => |*x| x,
            else => return,
        };
        var idx: usize = 0;
        while (idx < gb.count and gb.children[idx] != p) : (idx += 1) {}
        std.debug.assert(idx < gb.count);
        const use_next = idx + 1 < gb.count;
        const sib: *Node = if (use_next)
            gb.children[idx + 1]
        else if (idx > 0)
            gb.children[idx - 1]
        else {
            b.normalizeRoot();
            return;
        };

        var tmp: [2 * MAX_CHILDREN]*Node = undefined;
        var n: usize = 0;
        if (use_next) {
            switch (p.kind) {
                .branch => |*x| for (x.children[0..x.count]) |c| {
                    tmp[n] = c;
                    n += 1;
                },
                else => unreachable,
            }
            switch (sib.kind) {
                .branch => |*x| for (x.children[0..x.count]) |c| {
                    tmp[n] = c;
                    n += 1;
                },
                else => unreachable,
            }
        } else {
            switch (sib.kind) {
                .branch => |*x| for (x.children[0..x.count]) |c| {
                    tmp[n] = c;
                    n += 1;
                },
                else => unreachable,
            }
            switch (p.kind) {
                .branch => |*x| for (x.children[0..x.count]) |c| {
                    tmp[n] = c;
                    n += 1;
                },
                else => unreachable,
            }
        }
        std.debug.assert(n <= 2 * MAX_CHILDREN);

        if (n <= MAX_CHILDREN) {
            // Merge into one branch (the first of the pair) and drop the other.
            if (use_next) {
                setBranchChildren(p, tmp[0..n]);
                b.removeChildNoRecompute(gp, idx + 1);
            } else {
                setBranchChildren(sib, tmp[0..n]);
                b.removeChildNoRecompute(gp, idx);
            }
            b.afterChildRemoved(gp);
            return;
        }

        const mid = n / 2;
        if (use_next) {
            setBranchChildren(p, tmp[0..mid]);
            setBranchChildren(sib, tmp[mid..n]);
        } else {
            setBranchChildren(sib, tmp[0..mid]);
            setBranchChildren(p, tmp[mid..n]);
        }
        refreshUp(gp);
    }

    fn setBranchChildren(n: *Node, children: []const *Node) void {
        const br = switch (n.kind) {
            .branch => |*x| x,
            else => unreachable,
        };
        std.debug.assert(children.len >= 1 and children.len <= MAX_CHILDREN);
        br.count = children.len;
        for (children, 0..) |c, i| {
            br.children[i] = c;
            c.parent = n;
        }
        recomputeNode(n);
    }

    /// Merges or redistributes an underfull non-root leaf with a neighbour.
    fn fixLeaf(b: *ChunkTreeText, leaf: *Node) void {
        const p = leaf.parent orelse return; // the root leaf may be any size
        if (leafUsed(leaf) >= MIN_CHUNK) return;
        const pb = switch (p.kind) {
            .branch => |*x| x,
            else => return,
        };
        var idx: usize = 0;
        while (idx < pb.count and pb.children[idx] != leaf) : (idx += 1) {}
        std.debug.assert(idx < pb.count);
        const use_next = idx + 1 < pb.count;
        const sib: *Node = if (use_next)
            pb.children[idx + 1]
        else if (idx > 0)
            pb.children[idx - 1]
        else {
            b.normalizeRoot();
            return;
        };

        const used = leafUsed(leaf);
        const sib_used = leafUsed(sib);
        const total = used + sib_used;
        if (total <= MAX_CHUNK) {
            // Merge the pair into one leaf.
            if (use_next) {
                const l = switch (leaf.kind) {
                    .leaf => |*x| x,
                    else => unreachable,
                };
                const s = switch (sib.kind) {
                    .leaf => |*x| x,
                    else => unreachable,
                };
                @memcpy(l.data[l.used..][0..s.used], s.data[0..s.used]);
                l.used = total;
                leaf.summary = summarizeBytes(l.data[0..l.used]);
                b.removeChildNoRecompute(p, idx + 1);
            } else {
                const l = switch (leaf.kind) {
                    .leaf => |*x| x,
                    else => unreachable,
                };
                const s = switch (sib.kind) {
                    .leaf => |*x| x,
                    else => unreachable,
                };
                @memcpy(s.data[s.used..][0..l.used], l.data[0..l.used]);
                s.used = total;
                sib.summary = summarizeBytes(s.data[0..s.used]);
                b.removeChildNoRecompute(p, idx);
            }
            b.afterChildRemoved(p);
            return;
        }

        // Combined is larger than one leaf: move bytes so both are balanced.
        var tmp: [2 * MAX_CHUNK]u8 = undefined;
        if (use_next) {
            const l = switch (leaf.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            const s = switch (sib.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            @memcpy(tmp[0..l.used], l.data[0..l.used]);
            @memcpy(tmp[l.used..][0..s.used], s.data[0..s.used]);
        } else {
            const l = switch (leaf.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            const s = switch (sib.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            @memcpy(tmp[0..s.used], s.data[0..s.used]);
            @memcpy(tmp[s.used..][0..l.used], l.data[0..l.used]);
        }
        var mid = total / 2;
        while (mid > 1 and tmp[mid] & 0xC0 == 0x80) mid -= 1;
        if (use_next) {
            const l = switch (leaf.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            const s = switch (sib.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            @memcpy(l.data[0..mid], tmp[0..mid]);
            @memcpy(s.data[0..][0 .. total - mid], tmp[mid..total]);
            l.used = mid;
            s.used = total - mid;
            leaf.summary = summarizeBytes(l.data[0..l.used]);
            sib.summary = summarizeBytes(s.data[0..s.used]);
        } else {
            const l = switch (leaf.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            const s = switch (sib.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            @memcpy(s.data[0..mid], tmp[0..mid]);
            @memcpy(l.data[0..][0 .. total - mid], tmp[mid..total]);
            s.used = mid;
            l.used = total - mid;
            sib.summary = summarizeBytes(s.data[0..s.used]);
            leaf.summary = summarizeBytes(l.data[0..l.used]);
        }
        refreshUp(p);
    }

    // ---- insertion ----

    /// Replaces `[off, off+removed)` inside one leaf with `text`, where the result fits in MAX_CHUNK.
    fn spliceLeaf(leaf: *Node, off: usize, removed: usize, text: []const u8, new_used: usize) void {
        const l = switch (leaf.kind) {
            .leaf => |*x| x,
            else => unreachable,
        };
        const rem = summarizeBytes(l.data[off..][0..removed]);
        const add = summarizeBytes(text);
        const tail = l.used - off - removed;
        if (tail > 0) {
            const src = off + removed;
            const dst = off + text.len;
            if (dst > src) {
                std.mem.copyBackwards(u8, l.data[dst..][0..tail], l.data[src..][0..tail]);
            } else if (dst < src) {
                std.mem.copyForwards(u8, l.data[dst..][0..tail], l.data[src..][0..tail]);
            }
        }
        @memcpy(l.data[off..][0..text.len], text);
        l.used = new_used;
        leaf.summary = leaf.summary.minus(rem).plus(add);
        bubbleAdjust(leaf.parent, rem, add);
    }

    fn insertAt(b: *ChunkTreeText, at: usize, text: []const u8) !void {
        if (text.len == 0) return;
        if (b.root == null) {
            try b.buildFrom(text);
            return;
        }
        const loc = b.locate(at) orelse unreachable;
        const leaf = loc.leaf;
        const l = switch (leaf.kind) {
            .leaf => |*x| x,
            else => unreachable,
        };
        if (l.used + text.len <= MAX_CHUNK) {
            const off = loc.off;
            const tail = l.used - off;
            if (tail > 0) {
                std.mem.copyBackwards(u8, l.data[off + text.len ..][0..tail], l.data[off..][0..tail]);
            }
            @memcpy(l.data[off..][0..text.len], text);
            l.used += text.len;
            const add = summarizeBytes(text);
            leaf.summary = leaf.summary.plus(add);
            bubbleAdd(leaf.parent, add);
            return;
        }
        b.rebuildLeaf(leaf, loc.off, text);
    }

    /// Replaces `leaf` with a run of balanced leaves holding `old[0..off] ++ text ++ old[off..]`.
    /// Called only after the caller ensured enough free nodes; no failure is possible below.
    fn rebuildLeaf(b: *ChunkTreeText, leaf: *Node, off: usize, text: []const u8) void {
        const l = switch (leaf.kind) {
            .leaf => |*x| x,
            else => unreachable,
        };
        const used = l.used;
        const total = used + text.len;
        std.debug.assert(total > MAX_CHUNK);

        var old: [MAX_CHUNK]u8 = undefined;
        @memcpy(old[0..used], l.data[0..used]);
        const comb: Combined = .{
            .a = old[0..off],
            .b = text,
            .c = old[off..used],
        };

        var pos: usize = 0;
        var last: *Node = leaf;
        var first_piece = true;
        while (pos < total) {
            var cut = @min(total, pos + MAX_CHUNK);
            while (cut > pos and cut < total and comb.byteAt(cut) & 0xC0 == 0x80) cut -= 1;
            if (cut == pos) cut = @min(total, pos + MAX_CHUNK);
            const piece_len = cut - pos;

            const node: *Node = if (first_piece) leaf else b.takeNode();
            const nl = switch (node.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            comb.copy(pos, nl.data[0..piece_len]);
            nl.used = piece_len;
            node.summary = summarizeBytes(nl.data[0..piece_len]);
            if (!first_piece) b.insertNodeAfter(last, node);
            last = node;
            first_piece = false;
            pos = cut;
        }

        // Filling to MAX_CHUNK can leave the last leaf small; merging/redistributing costs no new nodes.
        b.fixLeaf(last);
        refreshUp(leaf);
    }

    // ---- removal ----

    fn removeRange(b: *ChunkTreeText, start_in: usize, end_in: usize) void {
        const total = b.len();
        const start = @min(start_in, total);
        const end = @min(end_in, total);
        if (start >= end) return;
        var remaining = end - start;
        while (remaining > 0) {
            const loc = b.locate(start) orelse return;
            const leaf = loc.leaf;
            const l = switch (leaf.kind) {
                .leaf => |*x| x,
                else => return,
            };
            const used = l.used;
            if (loc.off >= used) return; // no bytes at this offset; invariants say this cannot happen
            const take = @min(used - loc.off, remaining);
            const rm = summarizeBytes(l.data[loc.off..][0..take]);
            const tail = used - loc.off - take;
            if (tail > 0) {
                std.mem.copyForwards(u8, l.data[loc.off..][0..tail], l.data[loc.off + take ..][0..tail]);
            }
            l.used = used - take;
            leaf.summary = leaf.summary.minus(rm);
            bubbleSub(leaf.parent, rm);
            remaining -= take;
            b.fixLeaf(leaf);
        }
    }

    // ---- building ----

    /// Builds the tree for `contents` from an empty tree. Leaves and branches are made bottom-up and grouped evenly,
    /// so this is linear in the number of nodes and never walks a root-to-leaf path. All nodes come from the freelist,
    /// which was sized with an upper bound first; after that no allocation (and so no failure) can happen.
    fn buildFrom(b: *ChunkTreeText, contents: []const u8) !void {
        std.debug.assert(b.root == null);
        if (contents.len == 0) return;
        const leaf_bound = contents.len / (MAX_CHUNK - 4) + 2;
        try b.ensureFreeNodes(treeNodeCount(leaf_bound) + 4 * MAX_HEIGHT + 16);

        // Leaves, linked through the unused `free_next` field as the current level's list.
        var level_head: ?*Node = null;
        var level_tail: ?*Node = null;
        var level_count: usize = 0;
        var pos: usize = 0;
        while (pos < contents.len) {
            var cut = @min(contents.len, pos + MAX_CHUNK);
            while (cut > pos and cut < contents.len and contents[cut] & 0xC0 == 0x80) cut -= 1;
            if (cut == pos) cut = @min(contents.len, pos + MAX_CHUNK);
            const n = b.takeNode();
            const l = switch (n.kind) {
                .leaf => |*x| x,
                else => unreachable,
            };
            @memcpy(l.data[0 .. cut - pos], contents[pos..cut]);
            l.used = cut - pos;
            n.summary = summarizeBytes(l.data[0..l.used]);
            n.free_next = null;
            if (level_tail) |t| t.free_next = n else level_head = n;
            level_tail = n;
            level_count += 1;
            pos = cut;
        }

        // Group each level evenly into branches (so a non-root branch never gets fewer than MIN_CHILDREN children).
        while (level_count > 1) {
            const groups = (level_count + MAX_CHILDREN - 1) / MAX_CHILDREN;
            var new_head: ?*Node = null;
            var new_tail: ?*Node = null;
            var new_count: usize = 0;
            var child = level_head;
            var g: usize = 0;
            while (g < groups) : (g += 1) {
                const start_idx = (level_count * g) / groups;
                const end_idx = (level_count * (g + 1)) / groups;
                const size = end_idx - start_idx;
                const br = b.takeNode();
                br.kind = .{ .branch = .{} };
                const bb = switch (br.kind) {
                    .branch => |*x| x,
                    else => unreachable,
                };
                bb.count = size;
                var i: usize = 0;
                while (i < size) : (i += 1) {
                    const c = child orelse unreachable;
                    child = c.free_next;
                    bb.children[i] = c;
                    c.parent = br;
                }
                recomputeNode(br);
                br.free_next = null;
                if (new_tail) |t| t.free_next = br else new_head = br;
                new_tail = br;
                new_count += 1;
            }
            level_head = new_head;
            level_tail = new_tail;
            level_count = new_count;
        }
        b.root = level_head;
        if (b.root) |r| r.free_next = null;
    }

    // ---- the contract ----

    pub fn setAll(b: *ChunkTreeText, contents: []const u8) !void {
        b.clearTree();
        try b.buildFrom(contents);
    }

    pub fn insert(b: *ChunkTreeText, at: usize, text: []const u8) !void {
        try b.replace(at, at, text);
    }

    pub fn remove(b: *ChunkTreeText, start: usize, end: usize) void {
        b.removeRange(start, end);
    }

    pub fn replace(b: *ChunkTreeText, start_in: usize, end_in: usize, text: []const u8) !void {
        const total = b.len();
        var start = @min(start_in, total);
        var end = @min(end_in, total);
        if (start > end) {
            const t = start;
            start = end;
            end = t;
        }
        const removed = end - start;
        if (removed == 0 and text.len == 0) return;

        // Fast path: the whole replacement fits in the leaf that holds `start`. This is what typing, backspace and
        // replace-all do, and it needs no allocation and only one tree descent.
        if (b.root != null) {
            if (b.locate(start)) |ls| {
                const used = leafUsed(ls.leaf);
                if (ls.off + removed <= used) {
                    const new_used = used - removed + text.len;
                    if (new_used <= MAX_CHUNK) {
                        spliceLeaf(ls.leaf, ls.off, removed, text, new_used);
                        if (new_used < MIN_CHUNK) b.fixLeaf(ls.leaf);
                        return;
                    }
                }
            }
        }

        // Reserve before any mutation, so a failed allocation leaves the text exactly as it was.
        if (text.len > 0) try b.ensureFreeNodes(nodeBudget(text.len));
        if (removed > 0) b.removeRange(start, end);
        try b.insertAt(start, text);
    }

    pub fn reserve(b: *ChunkTreeText, extra: usize) !void {
        try b.ensureFreeNodes(nodeBudget(extra));
    }

    pub fn len(b: *const ChunkTreeText) usize {
        return if (b.root) |r| r.summary.bytes else 0;
    }

    pub fn byteAt(b: *const ChunkTreeText, at: usize) u8 {
        const loc = b.locate(at) orelse return 0;
        const l = switch (loc.leaf.kind) {
            .leaf => |*x| x,
            else => return 0,
        };
        return if (loc.off < l.used) l.data[loc.off] else 0;
    }

    pub fn chunks(b: *const ChunkTreeText, start: usize, end: usize) ChunkIter {
        const total = b.len();
        const s = @min(start, total);
        const e = @min(end, total);
        if (e <= s) return ChunkIter.init(null, s, s);
        return ChunkIter.init(b.root, s, e);
    }

    pub fn copyRange(b: *const ChunkTreeText, gpa: std.mem.Allocator, start: usize, end: usize) ![]u8 {
        const total = b.len();
        const s = @min(start, total);
        const e = @min(end, total);
        if (e <= s) return gpa.alloc(u8, 0);
        const out = try gpa.alloc(u8, e - s);
        var it = b.chunks(s, e);
        var at: usize = 0;
        while (it.next()) |part| {
            @memcpy(out[at..][0..part.len], part);
            at += part.len;
        }
        return out;
    }

    pub fn toOwned(b: *const ChunkTreeText, gpa: std.mem.Allocator) ![]u8 {
        return b.copyRange(gpa, 0, b.len());
    }

    pub fn prev(b: *const ChunkTreeText, at: usize) usize {
        var i = @min(at, b.len());
        while (i > 0) {
            i -= 1;
            if (b.byteAt(i) & 0xC0 != 0x80) break;
        }
        return i;
    }

    pub fn next(b: *const ChunkTreeText, at: usize) usize {
        var i = @min(at, b.len());
        if (i >= b.len()) return i;
        i += 1;
        while (i < b.len() and b.byteAt(i) & 0xC0 == 0x80) i += 1;
        return i;
    }

    pub fn lineCount(b: *const ChunkTreeText) usize {
        const nl = if (b.root) |r| r.summary.newlines else 0;
        return nl + 1;
    }

    pub fn lineStart(b: *const ChunkTreeText, n: usize) usize {
        if (n == 0) return 0;
        const root = b.root orelse return 0;
        if (n > root.summary.newlines) return b.len();
        var node = root;
        var rem = n;
        var base: usize = 0;
        while (true) {
            switch (node.kind) {
                .leaf => |*l| {
                    var k: usize = 0;
                    for (l.data[0..l.used], 0..) |c, i| {
                        if (c != '\n') continue;
                        k += 1;
                        if (k == rem) return base + i + 1;
                    }
                    return b.len();
                },
                .branch => |*br| {
                    var i: usize = 0;
                    while (i < br.count) : (i += 1) {
                        const c = br.children[i];
                        if (rem <= c.summary.newlines) {
                            node = c;
                            break;
                        }
                        rem -= c.summary.newlines;
                        base += c.summary.bytes;
                    }
                    if (i == br.count) return b.len();
                },
            }
        }
    }

    /// Offset of the next newline at or after `start`, or the end. Uses the newline summaries, so this is O(log n)
    /// rather than a scan across every chunk of a long line.
    fn lineEnd(b: *const ChunkTreeText, start: usize) usize {
        const total = b.len();
        if (start >= total) return total;
        const rank = b.lineOf(start) + 1;
        const newlines = if (b.root) |r| r.summary.newlines else 0;
        if (rank > newlines) return total;
        return b.lineStart(rank) - 1;
    }

    pub fn line(b: *const ChunkTreeText, n: usize) []const u8 {
        const total = b.len();
        const start = b.lineStart(n);
        if (start >= total) return "";
        var it = b.chunks(start, total);
        const first = it.next() orelse return "";
        // Fast path: most lines live in one leaf, so this is one descent and no copy.
        if (std.mem.indexOfScalar(u8, first, '\n')) |i| return first[0..i];
        if (it.next() == null) return first; // the last line, already contiguous
        // The line spans leaves; join into the scratch with its exact size (no geometric growth for a huge line).
        const end = b.lineEnd(start);
        const scratch: *std.ArrayList(u8) = @constCast(&b.scratch);
        scratch.clearRetainingCapacity();
        scratch.ensureTotalCapacityPrecise(b.gpa, end - start) catch return first;
        var all = b.chunks(start, end);
        while (all.next()) |part| scratch.appendSliceAssumeCapacity(part);
        return scratch.items;
    }

    pub fn lineOf(b: *const ChunkTreeText, at: usize) usize {
        return b.prefixSummary(at).newlines;
    }

    /// Codepoints in the line prefix `[lineStart(lineOf(at)), at)`, or the prefix's byte count when the prefix is not
    /// valid UTF-8, exactly as the flat `Text.column` does. The prefix is scanned once (no copy) and `PrefixCounter`
    /// carries a sequence cut by a leaf boundary over to the next piece.
    pub fn column(b: *const ChunkTreeText, at: usize) usize {
        const clamped = @min(at, b.len());
        const n = b.lineOf(clamped);
        const start = b.lineStart(n);
        if (clamped <= start) return 0;
        var counter: PrefixCounter = .{};
        var it = b.chunks(start, clamped);
        while (it.next()) |part| counter.feed(part);
        return counter.result(clamped - start);
    }

    /// Offset `col` codepoints into line `n`, or the end of that line when it is shorter. This mirrors the flat
    /// `Text.offsetAt`: each step consumes one byte and then skips the continuation bytes that follow it, so the
    /// result is the `col`-th non-continuation byte strictly after the line start (or the newline / end). In
    /// particular `col == 0` is the line start even when the line begins with continuation bytes.
    pub fn offsetAt(b: *const ChunkTreeText, n: usize, col: usize) usize {
        const total = b.len();
        const start = b.lineStart(n);
        if (start >= total) return total;
        if (col == 0) return start;
        var seen: usize = 0;
        var base = start;
        var it = b.chunks(start, total);
        while (it.next()) |part| {
            for (part, 0..) |c, j| {
                const p = base + j;
                if (p == start) {
                    // The first step starts at the line start, whatever its byte; but an empty line stops here.
                    if (c == '\n') return start;
                    continue;
                }
                if (c == '\n') return p;
                if (c & 0xC0 == 0x80) continue;
                seen += 1;
                if (seen == col) return p;
            }
            base += part.len;
        }
        return total;
    }

    // ---- tests of the internals below ----
};

// ===================================================================================================================
// Unit tests for the structure itself. The conformance suites in `suite.zig` are the external specification; these
// check the invariants the suites cannot see.
// ===================================================================================================================

fn checkNodeInvariants(n: *const Node, is_root: bool, depth: usize, leaves: *usize, first_leaf: *bool) !void {
    try std.testing.expect(depth < MAX_HEIGHT);
    switch (n.kind) {
        .leaf => |*l| {
            try std.testing.expect(l.used <= MAX_CHUNK);
            if (!is_root) try std.testing.expect(l.used >= MIN_CHUNK);
            if (l.used > 0) {
                if (!first_leaf.*) try std.testing.expect(l.data[0] & 0xC0 != 0x80);
                first_leaf.* = false;
            }
            try std.testing.expectEqual(summarizeBytes(l.data[0..l.used]), n.summary);
            leaves.* += 1;
        },
        .branch => |*br| {
            try std.testing.expect(br.count >= 1 and br.count <= MAX_CHILDREN);
            if (!is_root) try std.testing.expect(br.count >= MIN_CHILDREN);
            var s: Summary = .{};
            for (br.children[0..br.count]) |c| {
                try std.testing.expect(c.parent == n);
                s = s.plus(c.summary);
                try checkNodeInvariants(c, false, depth + 1, leaves, first_leaf);
            }
            try std.testing.expectEqual(s, n.summary);
        },
    }
}

fn checkInvariants(b: *const ChunkTreeText) !void {
    var free: usize = 0;
    var cur = b.free_nodes;
    while (cur) |n| {
        free += 1;
        cur = n.free_next;
    }
    try std.testing.expectEqual(free, b.free_count);
    if (b.root) |r| {
        var leaves: usize = 0;
        var first = true;
        try checkNodeInvariants(r, true, 0, &leaves, &first);
        try std.testing.expectEqual(b.len(), r.summary.bytes);
    }
}

fn modelLineCount(m: []const u8) usize {
    return std.mem.count(u8, m, "\n") + 1;
}

/// Compares `column` at every offset and `offsetAt` for every line/column against the flat `Text`, which is the
/// specification. Offsets inside a sequence are included on purpose: the flat text answers those too.
fn expectPositionMatchesFlat(t: *ChunkTreeText, flat: anytype) !void {
    try std.testing.expectEqual(flat.len(), t.len());
    var at: usize = 0;
    while (at <= flat.len()) : (at += 1) {
        try std.testing.expectEqual(flat.column(at), t.column(at));
    }
    var n: usize = 0;
    while (n <= flat.lineCount() + 1) : (n += 1) {
        const start = flat.lineStart(n);
        const max = flat.len() - start;
        var col: usize = 0;
        while (col <= max + 2) : (col += 1) {
            try std.testing.expectEqual(flat.offsetAt(n, col), t.offsetAt(n, col));
        }
    }
}

fn modelLineStart(m: []const u8, n: usize) usize {
    var at: usize = 0;
    var k: usize = 0;
    while (k < n) : (k += 1) at = (std.mem.indexOfScalarPos(u8, m, at, '\n') orelse return m.len) + 1;
    return at;
}

fn expectSame(b: *const ChunkTreeText, model: []const u8) !void {
    try std.testing.expectEqual(model.len, b.len());
    try @import("text.zig").expectEqual(b, model);
    try std.testing.expectEqual(modelLineCount(model), b.lineCount());
    for (0..modelLineCount(model)) |n| {
        try std.testing.expectEqual(modelLineStart(model, n), b.lineStart(n));
        const s = modelLineStart(model, n);
        const e = std.mem.indexOfScalarPos(u8, model, s, '\n') orelse model.len;
        try std.testing.expectEqualStrings(model[s..e], b.line(n));
    }
    try checkInvariants(b);
}

test "empty text answers every query" {
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    try std.testing.expectEqual(@as(usize, 0), t.len());
    try std.testing.expectEqual(@as(usize, 1), t.lineCount());
    try std.testing.expectEqual(@as(usize, 0), t.lineStart(0));
    try std.testing.expectEqual(@as(usize, 0), t.lineStart(7));
    try std.testing.expectEqualStrings("", t.line(0));
    try std.testing.expectEqualStrings("", t.line(3));
    try std.testing.expectEqual(@as(usize, 0), t.lineOf(0));
    try std.testing.expectEqual(@as(usize, 0), t.column(0));
    try std.testing.expectEqual(@as(usize, 0), t.offsetAt(0, 0));
    try std.testing.expectEqual(@as(usize, 0), t.offsetAt(0, 5));
    try std.testing.expectEqual(@as(usize, 0), t.prev(0));
    try std.testing.expectEqual(@as(usize, 0), t.next(0));
    var it = t.chunks(0, 0);
    try std.testing.expectEqual(@as(?[]const u8, null), it.next());
    try checkInvariants(&t);
    try t.setAll("");
    try checkInvariants(&t);
}

test "very long single line" {
    const n = 200_000;
    const buf = try std.testing.allocator.alloc(u8, n);
    defer std.testing.allocator.free(buf);
    for (buf, 0..) |*c, i| c.* = if (i % 997 == 0) 'é' else 'a';
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    try t.setAll(buf);
    try checkInvariants(&t);
    try std.testing.expectEqual(@as(usize, 1), t.lineCount());
    try std.testing.expectEqual(@as(usize, 0), t.lineOf(n / 2));
    try std.testing.expectEqualStrings(buf, t.line(0));
    const mid = 100_001;
    try t.insert(mid, "XYZ");
    try checkInvariants(&t);
    try std.testing.expectEqual(n + 3, t.len());
    try std.testing.expectEqual(@as(usize, 100_001), t.column(mid));
    try std.testing.expectEqual(mid, t.offsetAt(0, 100_001));
    try std.testing.expectEqual(n + 3, t.offsetAt(0, n + 100));
}

test "regression: column and offsetAt match the flat text on hostile bytes" {
    const text_mod = @import("text.zig");
    var flat: text_mod.Text = .{ .gpa = std.testing.allocator };
    defer flat.deinit();
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();

    // A line that starts with continuation bytes: `column` counts bytes while the prefix is invalid, and
    // `offsetAt(.., 0)` is the line start (not after the leading continuation run).
    const lead = "\x80\x80abc\nnext\n";
    try t.setAll(lead);
    try flat.setAll(lead);
    try expectPositionMatchesFlat(&t, &flat);
    try std.testing.expectEqual(@as(usize, 0), t.column(0));
    try std.testing.expectEqual(@as(usize, 3), t.column(3)); // "\x80\x80a": invalid prefix -> 3 bytes
    try std.testing.expectEqual(@as(usize, 0), t.offsetAt(0, 0));
    try std.testing.expectEqual(@as(usize, 2), t.offsetAt(0, 1)); // one step: byte 0 plus the continuation at 1

    // A truncated sequence at the end of a line is an invalid prefix, so the column is the byte count.
    const truncated = "ok \xe6\x97\nnext\n";
    try t.setAll(truncated);
    try flat.setAll(truncated);
    try expectPositionMatchesFlat(&t, &flat);
    try std.testing.expectEqual(@as(usize, 5), t.column(5)); // "ok \xe6\x97"
    try std.testing.expectEqual(@as(usize, 3), t.offsetAt(0, 3));
    try std.testing.expectEqual(@as(usize, 5), t.offsetAt(0, 4)); // the continuation byte is skipped

    // A valid prefix followed by an invalid byte AFTER `at`: the column still counts the prefix's codepoints.
    const after = "é\xffz\n";
    try t.setAll(after);
    try flat.setAll(after);
    try expectPositionMatchesFlat(&t, &flat);
    try std.testing.expectEqual(@as(usize, 1), t.column(2)); // "é" is valid; 0xFF is past `at`
    try std.testing.expectEqual(@as(usize, 3), t.column(3)); // "é\xff" is invalid -> 3 bytes
    try std.testing.expectEqual(@as(usize, 4), t.column(4)); // "é\xffz" is invalid -> 4 bytes

    // An invalid byte BEFORE `at` makes the whole prefix invalid: byte count, not the valid tail's count.
    const before = "\xffé\n";
    try t.setAll(before);
    try flat.setAll(before);
    try expectPositionMatchesFlat(&t, &flat);
    try std.testing.expectEqual(@as(usize, 3), t.column(3)); // "\xff\xc3\xa9"

    // Other hostile shapes: truncated 2- and 4-byte sequences at line ends, CRLF, continuation-only lines.
    const more = [_][]const u8{
        "a\xc3\nb\xf0\x9f\x98\n",
        "same\r\nline\n",
        "\n\x80\x80\n\n",
        "ok é 日本 😀 ok\n\xc0\xaf overlong\n\xed\xa0\x80 surrogate\n",
    };
    for (more) |s| {
        try t.setAll(s);
        try flat.setAll(s);
        try expectPositionMatchesFlat(&t, &flat);
    }
}

test "regression: prefix counter carries a sequence cut by a piece boundary" {
    var cut: PrefixCounter = .{};
    cut.feed("ab\xc3");
    cut.feed("\xa9cd");
    try std.testing.expect(cut.valid);
    try std.testing.expectEqual(@as(usize, 5), cut.result(6)); // a b é c d

    var truncated: PrefixCounter = .{};
    truncated.feed("ab\xc3");
    try std.testing.expectEqual(@as(usize, 3), truncated.result(3)); // cut mid-sequence: byte count

    var bad: PrefixCounter = .{};
    bad.feed("a\xc3");
    bad.feed("x");
    try std.testing.expectEqual(@as(usize, 3), bad.result(3)); // wrong continuation byte: byte count

    var four: PrefixCounter = .{};
    four.feed("\xf0\x9f");
    four.feed("\x98\x80z");
    try std.testing.expect(four.valid);
    try std.testing.expectEqual(@as(usize, 2), four.result(5)); // 😀 then z
}

test "regression: columns over a line spanning many leaves" {
    const text_mod = @import("text.zig");
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(std.testing.allocator);
    for (0..1000) |i| {
        if (i % 37 == 0) {
            try model.appendSlice(std.testing.allocator, "é日");
        } else {
            try model.append(std.testing.allocator, 'a');
        }
    }
    try model.append(std.testing.allocator, '\n');
    try model.appendSlice(std.testing.allocator, "tail\n");

    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    var flat: text_mod.Text = .{ .gpa = std.testing.allocator };
    defer flat.deinit();
    try t.setAll(model.items);
    try flat.setAll(model.items);
    try expectPositionMatchesFlat(&t, &flat);

    // Long invalid line: the build's cut fallback can leave leaves starting with continuation bytes, so the
    // invalid-prefix path also runs across pieces.
    var junk: std.ArrayList(u8) = .empty;
    defer junk.deinit(std.testing.allocator);
    try junk.appendNTimes(std.testing.allocator, 0x80, 2_500);
    try junk.append(std.testing.allocator, '\n');
    try t.setAll(junk.items);
    try flat.setAll(junk.items);
    try expectPositionMatchesFlat(&t, &flat);
}

test "regression: column carries a sequence across a real leaf boundary" {
    const text_mod = @import("text.zig");
    // Two full 1024-byte leaves. Editing the last byte of the first and the first byte of the second puts
    // 0xC3 | 0xA9 ("é") exactly on the leaf boundary: the pieces alone are invalid, together they are valid.
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    var flat: text_mod.Text = .{ .gpa = std.testing.allocator };
    defer flat.deinit();
    const base = try std.testing.allocator.alloc(u8, 2048);
    defer std.testing.allocator.free(base);
    @memset(base, 'a');
    try t.setAll(base);
    try flat.setAll(base);

    try t.replace(1023, 1024, "\xc3");
    try flat.replace(1023, 1024, "\xc3");
    try t.replace(1024, 1024, "\xa9");
    try flat.replace(1024, 1024, "\xa9");
    try std.testing.expectEqual(@as(usize, 2049), t.len());

    try expectPositionMatchesFlat(&t, &flat);
    try std.testing.expectEqual(@as(usize, 1024), t.column(1025)); // 1023 'a' + the joined "é"
    // Read across the shared boundary so a future cut change is caught by more than column.
    try std.testing.expectEqualStrings("aé", t.line(0)[1022..1025]);
}

test "many tiny lines" {
    const lines = 8_000;
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(std.testing.allocator);
    for (0..lines) |i| try model.appendSlice(std.testing.allocator, if (i % 2 == 0) "a\n" else "bé\n");
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    try t.setAll(model.items);
    try expectSame(&t, model.items);
    try std.testing.expectEqual(lines + 1, t.lineCount());
    try std.testing.expectEqualStrings("a", t.line(0));
    try std.testing.expectEqualStrings("bé", t.line(1));
    try std.testing.expectEqualStrings("", t.line(lines));
    const at_line = 4_001;
    const at = t.lineStart(at_line);
    try std.testing.expectEqual(at_line, t.lineOf(at));
    try std.testing.expectEqual(@as(usize, 0), t.column(at));
    try std.testing.expectEqual(at + 1, t.offsetAt(at_line, 1));
}

test "edits at both ends, invariants after each" {
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(std.testing.allocator);
    try t.setAll("");
    const pieces = [_][]const u8{ "x", "é", "\n", "end", "" };
    for (0..600) |i| {
        const piece = pieces[i % pieces.len];
        if (i % 3 == 0) {
            try t.insert(0, piece);
            try model.insertSlice(std.testing.allocator, 0, piece);
        } else if (model.items.len > 40 and i % 5 == 0) {
            const cut = @min(model.items.len, 13);
            t.remove(0, cut);
            model.replaceRangeAssumeCapacity(0, cut, &.{});
        } else {
            try t.insert(t.len(), piece);
            try model.appendSlice(std.testing.allocator, piece);
        }
        if (i % 17 == 0) try expectSame(&t, model.items);
    }
    try expectSame(&t, model.items);
    while (t.len() > 0) {
        const cut = @min(t.len(), 211);
        t.remove(t.len() - cut, t.len());
        model.replaceRangeAssumeCapacity(model.items.len - cut, cut, &.{});
        if (t.len() < 1000) try expectSame(&t, model.items);
    }
    try expectSame(&t, model.items);
    try checkInvariants(&t);
}

test "random replacements keep structure and text" {
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0xc0ffee);
    const r = prng.random();
    try t.setAll("seed");
    try model.appendSlice(std.testing.allocator, "seed");
    const pieces = [_][]const u8{ "", "a", "é", "\n", "日本語", "one\ntwo\n", "😀", "line\n", "0123456789" };
    for (0..800) |i| {
        var start = r.uintAtMost(usize, model.items.len);
        while (start > 0 and start < model.items.len and (model.items[start] & 0xC0) == 0x80) start -= 1;
        var end = @min(model.items.len, start + r.uintAtMost(usize, 40));
        while (end < model.items.len and (model.items[end] & 0xC0) == 0x80) end += 1;
        const piece = pieces[r.uintLessThan(usize, pieces.len)];
        if (piece.len > end - start) try t.reserve(piece.len - (end - start));
        try t.replace(start, end, piece);
        try model.replaceRange(std.testing.allocator, start, end - start, piece);
        if (i % 40 == 0) try expectSame(&t, model.items);
    }
    try expectSame(&t, model.items);
}

test "large edits keep structure and text" {
    var t: ChunkTreeText = .{ .gpa = std.testing.allocator };
    defer t.deinit();
    var model: std.ArrayList(u8) = .empty;
    defer model.deinit(std.testing.allocator);
    var prng = std.Random.DefaultPrng.init(0x1ab1e);
    const r = prng.random();
    var piece: std.ArrayList(u8) = .empty;
    defer piece.deinit(std.testing.allocator);

    try model.appendSlice(std.testing.allocator, "start\n");
    try t.setAll(model.items);
    for (0..150) |i| {
        var start = r.uintAtMost(usize, model.items.len);
        while (start > 0 and start < model.items.len and (model.items[start] & 0xC0) == 0x80) start -= 1;
        var end = @min(model.items.len, start + r.uintAtMost(usize, if (i % 11 == 0) 1200 else 8));
        while (end < model.items.len and (model.items[end] & 0xC0) == 0x80) end += 1;
        piece.clearRetainingCapacity();
        const want = if (r.uintLessThan(u8, 4) == 0) 0 else r.uintAtMost(usize, 1500);
        while (piece.items.len < want) {
            switch (r.uintLessThan(u8, 10)) {
                0 => try piece.append(std.testing.allocator, '\n'),
                1 => try piece.appendSlice(std.testing.allocator, "日本語"),
                2 => try piece.appendSlice(std.testing.allocator, "é\n"),
                3 => try piece.appendSlice(std.testing.allocator, "    "),
                4 => try piece.appendSlice(std.testing.allocator, "😀"),
                else => try piece.append(std.testing.allocator, 'a' + r.uintLessThan(u8, 26)),
            }
        }
        if (piece.items.len > end - start) try t.reserve(piece.items.len - (end - start));
        try t.replace(start, end, piece.items);
        try model.replaceRange(std.testing.allocator, start, end - start, piece.items);
        try checkInvariants(&t);
        if (i % 25 == 0) try expectSame(&t, model.items);
    }
    try expectSame(&t, model.items);
}

/// An allocator that can be switched off, to check `reserve` really makes the next edit allocation-free.
const Gate = struct {
    child: std.mem.Allocator,
    allow: bool = true,

    fn allocator(g: *Gate) std.mem.Allocator {
        return .{ .ptr = g, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const g: *Gate = @ptrCast(@alignCast(ctx));
        if (!g.allow) return null;
        return g.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const g: *Gate = @ptrCast(@alignCast(ctx));
        if (!g.allow) return false;
        return g.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const g: *Gate = @ptrCast(@alignCast(ctx));
        if (!g.allow) return null;
        return g.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const g: *Gate = @ptrCast(@alignCast(ctx));
        g.child.rawFree(m, a, ra);
    }
};

test "reserve makes the next edit unable to fail" {
    var gate: Gate = .{ .child = std.testing.allocator };
    var t: ChunkTreeText = .{ .gpa = gate.allocator() };
    defer t.deinit();
    const base = try std.testing.allocator.alloc(u8, 900);
    defer std.testing.allocator.free(base);
    for (base, 0..) |*c, i| c.* = @intCast('a' + (i % 26));
    try t.setAll(base);

    // One leaf, nearly full: inserting 300 bytes forces a rebuild into two leaves.
    var medium: [300]u8 = @splat('z');
    try t.reserve(medium.len);
    gate.allow = false;
    try t.replace(450, 450, &medium);
    gate.allow = true;
    try checkInvariants(&t);
    try std.testing.expectEqual(@as(usize, 1200), t.len());

    // A larger insert that needs several new leaves and branch nodes.
    var large: [5_000]u8 = @splat('Q');
    try t.reserve(large.len);
    gate.allow = false;
    try t.replace(1_000, 1_000, &large);
    gate.allow = true;
    try checkInvariants(&t);
    try std.testing.expectEqual(@as(usize, 6200), t.len());

    // Building a whole tree from empty (the `buildFrom` path) must also be covered by reserve.
    try t.setAll("");
    try t.reserve(large.len);
    gate.allow = false;
    try t.insert(0, &large);
    gate.allow = true;
    try checkInvariants(&t);
    try std.testing.expectEqual(large.len, t.len());
}
