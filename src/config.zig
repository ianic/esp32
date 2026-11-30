const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const http = std.http;
const log = std.log.scoped(.main);
const assert = std.debug.assert;
const testing = std.testing;
const msg = @import("message.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;

    const addr = try std.Io.net.IpAddress.parse("192.168.207.183", 4245);
    const conn = try addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
    defer conn.close(io);

    var buf: [4]u8 = undefined;
    var rdr = conn.reader(io, &buf);
    const r = &rdr.interface;
    const current_config: msg.ThermostatConfig = @bitCast(try r.takeInt(u32, .little));
    log.info("received config: {}, valid: {}", .{ current_config, current_config.valid() });

    const config: msg.ThermostatConfig = .{
        .day = 21 * 2,
        .night = 20 * 2,
        .day_from = 6 * 2,
        .day_to = 23 * 2,
    };
    var wrt = conn.writer(io, &buf);
    const w = &wrt.interface;
    try w.writeInt(u32, @bitCast(config), .little);
    try w.flush();
}
