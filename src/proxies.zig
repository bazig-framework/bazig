const std = @import("std");
const IpAddress = std.Io.net.IpAddress;

pub const TrustedProxies = struct {
    pub const capacity = 32;
    const Block = struct { bytes: [16]u8, bits: u8 };

    blocks: [capacity]Block = undefined,
    len: u8 = 0,

    pub fn parse(text: []const u8) error{InvalidTrustedProxies}!TrustedProxies {
        var list: TrustedProxies = .{};
        var items = std.mem.splitScalar(u8, text, ',');
        while (items.next()) |raw| {
            const item = std.mem.trim(u8, raw, " \t");
            if (item.len == 0) continue;
            if (list.len == capacity) return error.InvalidTrustedProxies;
            const slash = std.mem.findScalar(u8, item, '/');
            const address = IpAddress.parse(item[0 .. slash orelse item.len], 0) catch return error.InvalidTrustedProxies;
            const width: u8 = if (address == .ip4) 32 else 128;
            const bits = if (slash) |i| std.fmt.parseInt(u8, item[i + 1 ..], 10) catch return error.InvalidTrustedProxies else width;
            if (bits > width) return error.InvalidTrustedProxies;
            list.blocks[list.len] = .{ .bytes = mapped(address), .bits = bits + (128 - width) };
            list.len += 1;
        }
        return list;
    }

    pub fn contains(list: *const TrustedProxies, address: IpAddress) bool {
        const bytes = mapped(address);
        for (list.blocks[0..list.len]) |block| {
            const whole = block.bits / 8;
            if (!std.mem.eql(u8, block.bytes[0..whole], bytes[0..whole])) continue;
            const rest: u3 = @intCast(block.bits % 8);
            if (rest == 0) return true;
            const mask = @as(u8, 0xff) << @intCast(8 - @as(u4, rest));
            if (block.bytes[whole] & mask == bytes[whole] & mask) return true;
        }
        return false;
    }

    /// A malformed entry before any untrusted one yields the peer.
    pub fn client(list: *const TrustedProxies, head: []const u8, peer: IpAddress) IpAddress {
        var result = peer;
        result.setPort(0);
        if (!list.contains(peer)) return result;
        var found: ?IpAddress = null;
        var headers = std.http.HeaderIterator.init(head);
        while (headers.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "x-forwarded-for")) continue;
            var entries = std.mem.splitScalar(u8, header.value, ',');
            while (entries.next()) |raw| {
                const address = entry(std.mem.trim(u8, raw, " \t")) orelse {
                    found = null;
                    continue;
                };
                if (!list.contains(address)) found = address;
            }
        }
        return found orelse result;
    }
};

fn entry(text: []const u8) ?IpAddress {
    var address = IpAddress.parse(text, 0) catch IpAddress.parseLiteral(text) catch return null;
    address.setPort(0);
    return address;
}

fn mapped(address: IpAddress) [16]u8 {
    return switch (address) {
        .ip4 => |a| @as([10]u8, @splat(0)) ++ [_]u8{ 0xff, 0xff } ++ a.bytes,
        .ip6 => |a| a.bytes,
    };
}
