//! Wire formats used by the Hub's tree endpoint.
const std = @import("std");
const mem = std.mem;
const Str = []const u8;

// YYYY-MM-DDTHH:MM:SS[.fraction]Z. Missing or unusable times fall back to a content check.
pub fn timestamp(text: Str) ?std.Io.Timestamp {
    const utc = mem.cutSuffix(u8, text, "Z") orelse return null;
    if (utc.len < 19 or utc[10] != 'T') return null;
    const days = epochDays(utc[0..10]) orelse return null;
    const seconds = daySeconds(utc[11..19]) orelse return null;
    const nanos = fraction(utc[19..]) orelse return null;
    const unix_seconds: i96 = days * std.time.s_per_day + seconds;
    return .fromNanoseconds(unix_seconds * std.time.ns_per_s + nanos);
}

fn epochDays(date: *const [10]u8) ?i64 {
    const epoch = std.time.epoch;
    if (date[4] != '-' or date[7] != '-') return null;
    const year: u16 = @intCast(digits(date[0..4]) orelse return null);
    const month = digits(date[5..7]) orelse return null;
    const day = digits(date[8..10]) orelse return null;
    if (year == 0 or month < 1 or month > 12) return null;
    const last_day = epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)));
    if (day == 0 or day > last_day) return null;
    const month_start = [_]u16{ 0, 31, 59, 90, 120, 151, 181, 212, 243, 273, 304, 334 };
    const leap = @intFromBool(month > 2 and epoch.isLeapYear(year));
    const offset = month_start[month - 1] + leap + day - 1;
    return daysBeforeYear(year) - daysBeforeYear(1970) + offset;
}

fn daysBeforeYear(year: i64) i64 {
    const y = year - 1;
    return y * 365 + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400);
}

fn daySeconds(clock: *const [8]u8) ?u32 {
    if (clock[2] != ':' or clock[5] != ':') return null;
    const hour = digits(clock[0..2]) orelse return null;
    const minute = digits(clock[3..5]) orelse return null;
    const second = digits(clock[6..8]) orelse return null;
    if (hour > 23 or minute > 59 or second > 59) return null;
    return hour * std.time.s_per_hour + minute * std.time.s_per_min + second;
}

fn fraction(tail: Str) ?u32 {
    if (tail.len == 0) return 0;
    const part = mem.cutPrefix(u8, tail, ".") orelse return null;
    if (part.len == 0 or part.len > 9) return null;
    var nanos = digits(part) orelse return null;
    for (part.len..9) |_| nanos *= 10;
    return nanos;
}

// Every field is at most nine decimal digits.
fn digits(text: Str) ?u32 {
    var value: u32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

const ws = " \t";

pub fn nextLink(header: Str) !?Str {
    const invalid = error.InvalidNextPage;
    var rest = mem.trim(u8, header, ws);
    while (rest.len != 0) {
        const target = mem.cutPrefix(u8, rest, "<") orelse return invalid;
        const uri, rest = mem.cutScalar(u8, target, '>') orelse return invalid;
        rest = mem.trimStart(u8, rest, ws);
        var seen_rel = false;
        while (mem.cutPrefix(u8, rest, ";")) |tail| {
            const end = try paramEnd(tail);
            rest = tail[end..];
            const key, const value = mem.cutScalar(u8, tail[0..end], '=') orelse continue;
            if (seen_rel or !std.ascii.eqlIgnoreCase(mem.trim(u8, key, ws), "rel")) continue;
            seen_rel = true;
            if (hasNext(mem.trim(u8, value, ws))) return uri;
        }
        if (rest.len == 0) break;
        const more = mem.cutPrefix(u8, rest, ",") orelse return invalid;
        rest = mem.trimStart(u8, more, ws);
    }
    return null;
}

fn hasNext(value: Str) bool {
    const quoted = value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"';
    if (!quoted) return std.ascii.eqlIgnoreCase(value, "next");
    var names = mem.tokenizeScalar(u8, value[1 .. value.len - 1], ' ');
    while (names.next()) |name| if (std.ascii.eqlIgnoreCase(name, "next")) return true;
    return false;
}

// A quoted parameter can contain both separators and escaped quotes.
fn paramEnd(s: Str) !usize {
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => quoted = !quoted,
        '\\' => if (quoted) {
            i += 1;
        },
        ';', ',' => if (!quoted) return i,
        else => {},
    };
    if (quoted) return error.InvalidNextPage;
    return s.len;
}

test "Hub UTC timestamps" {
    const expectEqual = std.testing.expectEqual;
    try expectEqual(0, timestamp("1970-01-01T00:00:00Z").?.nanoseconds);
    try expectEqual(-1, timestamp("1969-12-31T23:59:59.999999999Z").?.nanoseconds);
    try expectEqual(1700000000123, timestamp("2023-11-14T22:13:20.123Z").?.toMilliseconds());
    try expectEqual(951782400500, timestamp("2000-02-29T00:00:00.5Z").?.toMilliseconds());
    try expectEqual(1, timestamp("1970-01-01T00:00:00.000000001Z").?.nanoseconds);
    try expectEqual(-62135596800, timestamp("0001-01-01T00:00:00Z").?.toSeconds());
    try expectEqual(253402300799, timestamp("9999-12-31T23:59:59Z").?.toSeconds());
    const invalid = [_]Str{
        "",
        "0000-01-01T00:00:00Z",
        "1900-02-29T00:00:00Z",
        "2025-02-29T00:00:00Z",
        "2000-00-01T00:00:00Z",
        "2000-13-01T00:00:00Z",
        "2000-01-00T00:00:00Z",
        "2000-04-31T00:00:00Z",
        "2000-01-01T24:00:00Z",
        "2000-01-01T00:60:00Z",
        "2000-01-01T00:00:60Z",
        "2000-01-01T00:00:00",
        "2000-01-01 00:00:00Z",
        "2000-01-01T00:00:0xZ",
        "2000-01-01T00:00:00.xZ",
        "2000-01-01T00:00:00.Z",
        "2000-01-01T00:00:00.1234567890Z",
        "2000-01-01T00:00:00+00:00",
    };
    for (invalid) |text| try std.testing.expect(timestamp(text) == null);
}

test "fractional seconds preserve up to nine digits" {
    const nanos = [_]u32{
        100000000, 120000000, 123000000, 123400000, 123450000,
        123456000, 123456700, 123456780, 123456789,
    };
    for (nanos, 1..) |expected, len| {
        try std.testing.expectEqual(expected, fraction(".123456789"[0 .. len + 1]).?);
    }
}

test "pagination links" {
    const expect = std.testing.expect;
    const expectEqual = std.testing.expectEqualStrings;
    const expectError = std.testing.expectError;
    try expect(try nextLink(" \t") == null);
    try expect(try nextLink("</a>; rel=nextish") == null);
    try expect(try nextLink("</a>; otherrel=next") == null);
    try expect(try nextLink("</a>; title=\"x;rel=next;y\"; rel=prev") == null);
    try expect(try nextLink("</a>; rel=prev; rel=next") == null);
    try expectEqual("/a", (try nextLink("</a>; title=\"one,two\"; rel=next")).?);
    try expectEqual("/a", (try nextLink("</a>; title=\"a\\\",b\"; REL = \"prev Next\"")).?);
    try expectEqual("/a,b", (try nextLink("</b>; rel=prev, </a,b>; rel=\"next\"")).?);
    try expectEqual("/z", (try nextLink("</a> \t, </z>; rel=next")).?);
    try expectError(error.InvalidNextPage, nextLink("/a>; rel=next"));
    try expectError(error.InvalidNextPage, nextLink("</a; rel=next"));
    try expectError(error.InvalidNextPage, nextLink("</a>; title=\"unfinished; rel=next"));
}
