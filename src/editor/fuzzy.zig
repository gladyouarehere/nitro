//! editor/fuzzy — subsequence matching with positional bonuses.
//!
//! The rule the pickers need: every query character must appear in the
//! candidate, in order, but not necessarily adjacent — so `ve.c` matches
//! `vector.cpp`. Ranking is what makes that useful rather than noisy, and it
//! comes from WHERE the characters landed: a match at a path or word boundary
//! is worth far more than one in the middle of a word, and consecutive
//! characters are worth more than scattered ones. This is the fzf scoring
//! model, implemented directly.
//!
//! Matching is case-insensitive; matching the case exactly is a small bonus,
//! never a requirement. Everything here is pure and allocation-free, so the
//! pickers can rank thousands of candidates on the frame path.
const std = @import("std");

pub const Score = i32;

/// Points for landing a query character at all.
const score_match: Score = 16;
/// Immediately after a path or word separator: the start of a "word", which
/// is what people actually type the first letters of.
const bonus_boundary: Score = 8;
/// A lowercase-to-uppercase transition (fooBar): the same idea, camelCased.
const bonus_camel: Score = 7;
/// Directly after the previous matched character.
const bonus_consecutive: Score = 8;
/// The very first character of the candidate.
const bonus_first: Score = 12;
/// Same letter AND same case.
const bonus_case: Score = 2;
/// Skipping candidate characters costs, so a tight match outranks a sprawling
/// one; the first skipped character costs more than each additional one.
const penalty_gap_start: Score = -3;
const penalty_gap_extend: Score = -1;

/// Longest candidate the matcher will score. Beyond this it still matches
/// (the subsequence test is unbounded) but scores from the prefix, which
/// keeps a pathological path from stalling a keystroke.
pub const max_scored_len: usize = 512;

fn lower(ch: u8) u8 {
    return std.ascii.toLower(ch);
}

fn isSeparator(ch: u8) bool {
    return switch (ch) {
        '/', '\\', '_', '-', '.', ' ', ':', '@' => true,
        else => false,
    };
}

/// Bonus for matching at `index`, from the character before it.
fn positionBonus(candidate: []const u8, index: usize) Score {
    if (index == 0) return bonus_first;
    const previous = candidate[index - 1];
    if (isSeparator(previous)) return bonus_boundary;
    if (std.ascii.isLower(previous) and std.ascii.isUpper(candidate[index])) return bonus_camel;
    return 0;
}

/// Fast rejection: is `query` a subsequence of `candidate`, ignoring case?
/// Runs before the scoring pass, which is what keeps a large file list cheap
/// — most candidates die here in one linear scan.
pub fn matches(query: []const u8, candidate: []const u8) bool {
    return matchesQuery(false, query, candidate);
}

fn nextQueryIndex(comptime ignore_whitespace: bool, query: []const u8, start: usize) ?usize {
    var index = start;
    if (ignore_whitespace) {
        while (index < query.len and std.ascii.isWhitespace(query[index])) : (index += 1) {}
    }
    return if (index < query.len) index else null;
}

fn matchesQuery(comptime ignore_whitespace: bool, query: []const u8, candidate: []const u8) bool {
    var q = nextQueryIndex(ignore_whitespace, query, 0) orelse return true;
    for (candidate) |ch| {
        if (lower(ch) == lower(query[q])) {
            q = nextQueryIndex(ignore_whitespace, query, q + 1) orelse return true;
        }
    }
    return false;
}

/// Extra credit when the whole query fits inside the file name. People search
/// for files by name, not by the directories above them, so `run` must put
/// `src/editor/run.zig` above `src/runtime/loader.zig` even though both match.
const bonus_basename: Score = 24;

/// Best score for `query` against `candidate`, or null when it does not match.
/// An empty query matches everything with score 0, so a freshly opened picker
/// shows its list in source order.
///
/// A path is scored twice: once whole, once against its basename with a bonus.
/// The better of the two wins, so a query that fits the file name outranks the
/// same characters spread across the directories leading to it.
pub fn score(query: []const u8, candidate: []const u8) ?Score {
    return scoreQuery(false, query, candidate);
}

/// File and buffer pickers treat whitespace in the typed query as visual
/// separators. The same non-space characters produce identical scores and
/// ordering, without copying a compacted query on the input path.
pub fn scoreIgnoringQueryWhitespace(query: []const u8, candidate: []const u8) ?Score {
    return scoreQuery(true, query, candidate);
}

fn scoreQuery(comptime ignore_whitespace: bool, query: []const u8, candidate: []const u8) ?Score {
    // An empty query ranks everything equally, so the picker shows its list
    // in source order rather than sorted by path length.
    if (nextQueryIndex(ignore_whitespace, query, 0) == null) return 0;
    // The length penalty is charged once, on the FULL path, whichever branch
    // wins — otherwise two files with the same name would tie no matter how
    // deeply one of them is buried.
    const penalty = @divTrunc(@as(Score, @intCast(@min(candidate.len, 255))), 8);
    // A bare file name IS its own basename, and must collect the same bonus,
    // or `vec.c` would lose to `a/b/c/d/vec.c`.
    const basename = if (std.mem.lastIndexOfScalar(u8, candidate, '/')) |cut|
        candidate[cut + 1 ..]
    else
        candidate;
    const whole = scoreRun(ignore_whitespace, query, candidate);
    const in_name = if (scoreRun(ignore_whitespace, query, basename)) |name| name + bonus_basename else null;
    const best = if (whole) |w|
        (if (in_name) |n| @max(w, n) else w)
    else
        (in_name orelse return null);
    return best - penalty;
}

fn scoreRun(comptime ignore_whitespace: bool, query: []const u8, candidate: []const u8) ?Score {
    if (!matchesQuery(ignore_whitespace, query, candidate)) return null;

    const text = candidate[0..@min(candidate.len, max_scored_len)];
    // Dynamic programming over (query character, candidate position), keeping
    // only the previous row: `best[j]` is the best score for the query prefix
    // ending with a match at candidate position j.
    var previous: [max_scored_len]Score = undefined;
    var current: [max_scored_len]Score = undefined;
    const unreachable_score: Score = std.math.minInt(Score) / 4;

    var qi = nextQueryIndex(ignore_whitespace, query, 0) orelse return 0;
    var ordinal: usize = 0;
    while (true) {
        const qc = lower(query[qi]);
        var best_so_far: Score = unreachable_score;
        var gap: Score = 0;
        for (text, 0..) |ch, j| {
            // Best score of the previous query character ending strictly
            // before j, with the gap penalty for skipping to here.
            if (j > 0) {
                const prior = if (ordinal == 0) @as(Score, 0) else previous[j - 1];
                if (prior > unreachable_score) {
                    const carried = prior + gap;
                    if (carried > best_so_far) best_so_far = carried;
                }
                gap = if (gap == 0) penalty_gap_start else @max(gap + penalty_gap_extend, -16);
            } else if (ordinal != 0) {
                // A later query character cannot match at position 0.
                current[j] = unreachable_score;
                continue;
            }

            if (lower(ch) != qc) {
                current[j] = unreachable_score;
                continue;
            }
            var cell: Score = if (ordinal == 0 and j == 0) 0 else best_so_far;
            if (ordinal == 0 and j > 0 and cell < 0) cell = 0; // the first character may start anywhere
            if (cell <= unreachable_score) {
                current[j] = unreachable_score;
                continue;
            }
            cell += score_match + positionBonus(text, j);
            if (ch == query[qi]) cell += bonus_case;
            // Consecutive: the previous query character matched at j-1.
            if (ordinal > 0 and j > 0 and previous[j - 1] > unreachable_score) {
                const linked = previous[j - 1] + score_match + bonus_consecutive +
                    positionBonus(text, j) + (if (ch == query[qi]) bonus_case else 0);
                if (linked > cell) cell = linked;
            }
            current[j] = cell;
            gap = 0; // a match resets the gap run
        }
        @memcpy(previous[0..text.len], current[0..text.len]);
        ordinal += 1;
        qi = nextQueryIndex(ignore_whitespace, query, qi + 1) orelse break;
    }

    var best: Score = unreachable_score;
    for (previous[0..text.len]) |value| best = @max(best, value);
    if (best <= unreachable_score) return null;
    return best;
}

const testing = std.testing;

test "subsequence matching is case-insensitive and order-preserving" {
    try testing.expect(matches("ve.c", "vector.cpp"));
    try testing.expect(matches("VEC", "vector.cpp"));
    try testing.expect(matches("", "anything"));
    try testing.expect(matches("vtr", "vector.cpp"));
    // Order matters: the characters must appear in the query's order.
    try testing.expect(!matches("cv", "vector.cpp"));
    try testing.expect(!matches("vecx", "vector.cpp"));
}

test "query whitespace can be ignored without changing fuzzy scores" {
    const candidates = [_][]const u8{
        "src/hello-world.c",
        "src/hello world.c",
        "src/hello_world.c",
        "src/helicopter/world.c",
        "src/other.c",
    };
    for (candidates) |candidate| {
        const compact = score("helworldc", candidate);
        try testing.expectEqual(compact, scoreIgnoringQueryWhitespace("hel world c", candidate));
        try testing.expectEqual(compact, scoreIgnoringQueryWhitespace("  hel\t world  c ", candidate));
    }
    try testing.expectEqual(@as(?Score, 0), scoreIgnoringQueryWhitespace(" \t\n", "anything"));
    try testing.expectEqual(@as(?Score, null), score("hel world c", "hello-world.c"));
}

test "the example from the request: ve.c finds vector.cpp" {
    const s = score("ve.c", "vector.cpp");
    try testing.expect(s != null);
    try testing.expect(s.? > 0);
}

test "boundary and consecutive matches outrank scattered ones" {
    // Same characters, better placement.
    const tight = score("run", "run.zig").?;
    const scattered = score("run", "rasterize/uniform/network.zig").?;
    try testing.expect(tight > scattered);

    // A path-boundary match beats one buried mid-word.
    const boundary = score("st", "src/state.zig").?;
    const buried = score("st", "abstraction/lost.zig").?;
    try testing.expect(boundary > buried);

    // camelCase counts as a boundary too.
    try testing.expect(score("fb", "fooBar").? > score("fb", "foolbar").?);
}

test "shorter candidates win ties, and exact case is a tie-break" {
    try testing.expect(score("vec", "vec.c").? > score("vec", "a/b/c/d/vec.c").?);
    try testing.expect(score("Vec", "Vector.zig").? > score("Vec", "vector.zig").?);
}

test "non-matches are null and an empty query keeps source order" {
    try testing.expectEqual(@as(?Score, null), score("zzz", "vector.cpp"));
    try testing.expectEqual(@as(?Score, 0), score("", "vector.cpp"));
    try testing.expectEqual(@as(?Score, null), score("a", ""));
}

test "scoring survives adversarial input without overflowing" {
    var long: [2048]u8 = undefined;
    @memset(&long, 'a');
    const s = score("aaa", &long);
    try testing.expect(s != null);
    // A query longer than the candidate cannot match.
    try testing.expectEqual(@as(?Score, null), score("aaaa", "aa"));
    // Every separator in a row: bonuses must not run away.
    try testing.expect(score("ab", "a////////b") != null);
}

test "a name match outranks the same characters spread across directories" {
    // Both match; only one is what the person meant.
    try testing.expect(
        score("run", "src/editor/run.zig").? > score("run", "src/runtime/loader.zig").?,
    );
    try testing.expect(
        score("picker", "src/editor/picker.zig").? > score("picker", "p/i/c/k/e/r/main.zig").?,
    );
    // A directory-only match still matches — it is just ranked below.
    try testing.expect(score("editor", "src/editor/run.zig") != null);
}

test "ranking a realistic file list puts the obvious answer first" {
    const paths = [_][]const u8{
        "src/editor/run.zig",
        "src/gpu/vulkan.zig",
        "src/ui/batcher.zig",
        "src/editor/graph.zig",
        "vendor/tree-sitter/lib/src/lib.c",
        "src/text/shape.zig",
    };
    var best: []const u8 = "";
    var best_score: Score = std.math.minInt(Score);
    for (paths) |path| {
        if (score("vulkan", path)) |s| {
            if (s > best_score) {
                best_score = s;
                best = path;
            }
        }
    }
    try testing.expectEqualStrings("src/gpu/vulkan.zig", best);
}
