//! The words for a file's size and time of change, as the file browser shows them. Pure.
const std = @import("std");

/// `812 B`, `1.2 K`, `3.4 M`, `5.0 G`, `1.5 T`.
pub fn formatSize(a: std.mem.Allocator, size: u64) ![]const u8 {
    if (size < 1024) return std.fmt.allocPrint(a, "{d} B", .{size});
    const units = "KMGTPE";
    var value: f64 = @as(f64, @floatFromInt(size)) / 1024;
    var unit: usize = 0;
    while (value >= 1024 and unit + 1 < units.len) : (unit += 1) value /= 1024;
    return std.fmt.allocPrint(a, "{d:.1} {c}", .{ value, units[unit] });
}

/// `2026-11-27 16:48` in `zone`, or in UTC without one; "" for a time before 1970.
pub fn formatTime(a: std.mem.Allocator, utc: i64, zone: ?*const std.tz.Tz) ![]const u8 {
    const local = std.math.add(i64, utc, offsetAt(zone, utc)) catch return "";
    if (local < 0 or local > last_shown) return "";
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @intCast(local) };
    const year = seconds.getEpochDay().calculateYearDay();
    const month = year.calculateMonthDay();
    const day = seconds.getDaySeconds();
    return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        year.year, month.month.numeric(), month.day_index + 1, day.getHoursIntoDay(), day.getMinutesIntoHour(),
    });
}

/// The end of the year 9999: a file system can say any number, and the date arithmetic is not for all of them.
const last_shown: i64 = 253_402_300_799;

/// The seconds `zone` is ahead of UTC at `utc`.
fn offsetAt(zone: ?*const std.tz.Tz, utc: i64) i32 {
    const tz = zone orelse return 0;
    var i = tz.transitions.len;
    while (i > 0) {
        i -= 1;
        if (tz.transitions[i].ts <= utc) return tz.transitions[i].timetype.offset;
    }
    return if (tz.timetypes.len > 0) tz.timetypes[0].offset else 0;
}

/// The system's time zone, or null (times are then shown in UTC) when it cannot be read, as on Windows.
pub fn localZone(gpa: std.mem.Allocator, io: std.Io) ?std.tz.Tz {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, "/etc/localtime", gpa, .limited(zone_file_max)) catch return null;
    defer gpa.free(bytes);
    var reader: std.Io.Reader = .fixed(bytes);
    return std.tz.Tz.parse(gpa, &reader) catch null;
}

/// A zone file is a few kilobytes.
const zone_file_max = 1 << 20;

test "sizes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { u64, []const u8 }{
        .{ 0, "0 B" },         .{ 1023, "1023 B" },         .{ 1024, "1.0 K" },    .{ 1536, "1.5 K" },
        .{ 1 << 20, "1.0 M" }, .{ 5 * (1 << 30), "5.0 G" }, .{ 1 << 40, "1.0 T" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try formatSize(a, c[0]));
    try std.testing.expect((try formatSize(a, std.math.maxInt(u64))).len > 0);
}

test "times without a zone are UTC; before 1970 is nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("1970-01-01 00:00", try formatTime(a, 0, null));
    try std.testing.expectEqualStrings("2026-11-27 16:48", try formatTime(a, 1795798080, null));
    try std.testing.expectEqualStrings("", try formatTime(a, -1, null));
    try std.testing.expectEqualStrings("", try formatTime(a, std.math.maxInt(i64), null));
}
