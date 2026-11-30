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
    const gpa = init.gpa;
    const root_dir = try std.Io.Dir.openDirAbsolute(io, "/home/ianic/data", .{ .iterate = true });
    defer root_dir.close(io);

    // start http server and udp listener concurrently
    const Result = union(enum) {
        http: anyerror!void,
        udp: anyerror!void,
    };
    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(io, &results);
    defer _ = select.cancel();
    try select.concurrent(.http, serveHttp, .{ io, gpa, root_dir });
    try select.concurrent(.udp, listenUdp, .{ io, root_dir });
    switch (try select.await()) {
        .http => |ret| ret catch |err| log.err("http server exit with {}", .{err}),
        .udp => |ret| ret catch |err| log.err("udp sink exit with {}", .{err}),
    }
}

fn serveHttp(io: Io, gpa: mem.Allocator, root_dir: Io.Dir) !void {
    const addr = try std.Io.net.IpAddress.parse("0.0.0.0", 4244);
    var server = try addr.listen(io, .{ .reuse_address = true });

    var handlers: Io.Group = .init;
    defer handlers.cancel(io);

    while (true) {
        const conn = try server.accept(io);
        handlers.concurrent(io, handleHttp, .{ io, gpa, conn, root_dir }) catch |err| {
            conn.close(io);
            return err;
        };
    }
}

fn handleHttp(io: Io, gpa: mem.Allocator, conn: Io.net.Stream, root_dir: Io.Dir) !void {
    handleHttpFallible(io, gpa, conn, root_dir) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => log.err("http connection {}", .{err}),
    };
}

fn handleHttpFallible(
    io: Io,
    gpa: mem.Allocator,
    conn: Io.net.Stream,
    root_dir: Io.Dir,
) !void {
    defer conn.close(io);

    var read_buffer: [1024]u8 = undefined;
    var reader = conn.reader(io, &read_buffer);
    var writer = conn.writer(io, &.{});

    var http_server = http.Server.init(&reader.interface, &writer.interface);
    var request = try http_server.receiveHead();

    const target = request.head.target;
    const query_pos = std.mem.indexOfScalar(u8, target, '?');
    const file_path = target[if (target[0] == '/') 1 else 0..if (query_pos) |qp| qp else target.len];
    const message_type: msg.Type = if (std.mem.indexOfScalar(u8, file_path, '-')) |index|
        @fromBackingInt(@intCast(try std.fmt.parseInt(u8, file_path[index + 1 ..], 16)))
    else
        .temperature_reading;

    var from_ts: u32 = 0;
    var to_ts: u32 = std.math.maxInt(u32);
    if (query_pos) |qp| {
        var pairs = std.mem.splitSequence(u8, target[qp + 1 ..], "&");
        while (pairs.next()) |pair| {
            var parts = std.mem.splitSequence(u8, pair, "=");
            const key = parts.next() orelse continue;
            if (mem.eql(u8, key, "from")) {
                from_ts = try std.fmt.parseInt(u32, parts.next() orelse return error.MissingValue, 10);
            }
            if (mem.eql(u8, key, "to")) {
                to_ts = try std.fmt.parseInt(u32, parts.next() orelse return error.MissingValue, 10);
            }
        }
    }

    const dir = try root_dir.openDir(io, file_path, .{ .iterate = true });
    defer dir.close(io);

    var wr: Io.Writer.Allocating = .init(gpa);
    defer wr.deinit();
    const w = &wr.writer;

    const Ctx = struct {
        w: *Io.Writer,
        count: usize = 0,
        fn handle(ptr: *anyopaque, rec: msg.Record) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            switch (rec) {
                .temperature_reading => |tr| {
                    if (tr.celsius() < 0 and tr.ts < 1784166457) {
                        return;
                    }
                    if (tr.isEmpty()) {
                        log.warn("empty record at position {}", .{self.count});
                        return;
                    }
                },
                else => {},
            }
            try self.w.print("{f}\n", .{rec});
            self.count += 1;
        }
    };
    var ctx: Ctx = .{ .w = w };

    try w.print("{f}\n", .{message_type});
    try msg.iterate(message_type, gpa, io, dir, from_ts, to_ts, &ctx, Ctx.handle);
    try w.flush();
    try request.respond(w.buffered(), .{});

    log.debug(
        "target: {s} count: {}",
        .{ target, ctx.count },
    );
}

fn listenUdp(io: Io, root_dir: Io.Dir) !void {
    const listen_addr = try std.Io.net.IpAddress.parse("0.0.0.0", 4242);
    const socket = try listen_addr.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer socket.close(io);
    try joinMcast(socket.handle, try std.Io.net.IpAddress.parse("224.0.0.1", 0));

    var packet_buf: [1460]u8 = undefined;
    while (true) {
        const packet = try socket.receive(io, &packet_buf);
        handleUdpPacket(io, root_dir, packet) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => log.err("udp packet handler {}", .{err}),
        };
    }
}

fn handleUdpPacket(io: Io, root_dir: Io.Dir, packet: Io.net.IncomingMessage) !void {
    var write_buf: [4096]u8 = undefined;
    var fr = std.Io.Reader.fixed(packet.data);
    var rdr = &fr;

    const header = try msg.Header.parse(rdr);
    const file = try open(io, root_dir, header);
    defer file.close(io);
    const record_len = header.message_type.size();
    const prev_ts = try secondToLast(record_len, io, file);
    var fw = file.writer(io, &write_buf);
    const w = &fw.interface;

    var appended_records: usize = 0;
    var last_ts: u32 = 0;
    if (prev_ts) |pts| {
        // Always replace last record
        try fw.seekTo(try file.length(io) - record_len);
        // If previous record is found in update packet
        var continuation_found = false;
        for (0..header.messages_count) |_| {
            const rec_bytes = try rdr.take(record_len);
            const rec_ts = mem.readInt(u32, rec_bytes[0..4], .little);
            if (continuation_found) {
                try w.writeAll(rec_bytes);
                last_ts = rec_ts;
                appended_records += 1;
            } else if (rec_ts == pts)
                continuation_found = true;
        }
    }
    if (appended_records > 0) {
        log.debug(
            "{x}-{x} {f}  {f}  update: {}/{}",
            .{
                header.device_id,
                @backingInt(header.message_type),
                Datetime.fromUnix(header.session_id),
                Datetime.fromUnix(last_ts),
                appended_records,
                header.messages_count,
            },
        );
    } else {
        // read full state
        try fw.seekTo(try file.length(io));
        var addr = packet.from;
        addr.setPort(4243);
        const conn = try addr.connect(io, .{ .mode = .stream, .protocol = .tcp });
        defer conn.close(io);
        var reader_buf: [4096]u8 = undefined;
        var soc_rdr = conn.reader(io, &reader_buf);
        rdr = &soc_rdr.interface;

        const state_header = try msg.Header.parse(rdr);
        assert(state_header.device_id == header.device_id);
        if (state_header.session_id != header.session_id) return;

        for (0..state_header.messages_count) |i| {
            const rec_bytes = try rdr.take(record_len);
            const rec_ts = mem.readInt(u32, rec_bytes[0..4], .little);
            if (i == 0) if (prev_ts) |pts| if (rec_ts > pts) {
                // If there is gap between last and new state add empty record
                for (0..record_len) |_|
                    try w.writeByte(0);
            };
            if (prev_ts == null or rec_ts > prev_ts.?) {
                try w.writeAll(rec_bytes);
                last_ts = rec_ts;
                appended_records += 1;
            }
        }
        log.debug(
            "{x}-{x} {f}  {f} state: {}/{}",
            .{
                header.device_id,
                @backingInt(header.message_type),
                Datetime.fromUnix(header.session_id),
                Datetime.fromUnix(last_ts),
                appended_records,
                state_header.messages_count,
            },
        );
    }
    try fw.flush();
}

fn open(io: Io, root_dir: Io.Dir, header: msg.Header) !Io.File {
    var buf: [15 + 10]u8 = undefined;
    const dir_name = try std.fmt.bufPrint(&buf, "{x:0>12}-{x}", .{ header.device_id, header.message_type });
    const file_name = try std.fmt.bufPrint(buf[dir_name.len..], "{:0>10}", .{header.session_id});

    const dir = try root_dir.createDirPathOpen(io, dir_name, .{});
    defer dir.close(io);

    return dir.openFile(io, file_name, .{ .mode = .read_write }) catch |err| {
        if (err == error.FileNotFound) {
            return try dir.createFile(io, file_name, .{ .truncate = false });
        }
        return err;
    };
}

// read second to last record from the file
fn secondToLast(record_len: usize, io: Io, file: Io.File) !?u32 {
    const file_len = try file.length(io);
    if (file_len < record_len * 2) return null;
    var buf: [128]u8 = undefined;
    assert(buf.len > 2 * record_len);
    _ = try file.readPositionalAll(io, &buf, file_len - (record_len * 2));
    var r = std.Io.Reader.fixed(&buf);
    const ts = try r.takeInt(u32, .little);
    return ts;
}

pub fn joinMcast(fd: std.os.linux.socket_t, addr: Io.net.IpAddress) !void {
    const ip_mreq = extern struct {
        imr_multiaddr: [4]u8, // The IPv4 multicast group address to join/leave
        imr_interface: [4]u8, // The local network interface IPv4 address to listen on
    };

    const mreq = ip_mreq{
        .imr_multiaddr = addr.ip4.bytes,
        .imr_interface = .{ 0, 0, 0, 0 },
    };
    try std.posix.setsockopt(
        fd,
        std.posix.IPPROTO.IP,
        std.posix.IP.ADD_MEMBERSHIP,
        std.mem.asBytes(&mreq),
    );
}

// .rw-r--r-- 158k ianic 10 Jul 18:01 󰡯 1783436665
// .rw-r--r--  88k ianic 10 Jul 18:01 󰡯 1783448708
// .rw-r--r-- 173k ianic 10 Jul 18:01 󰡯 1783449276

// 173394 /home/ianic/data/2213142505/1783449276
//     158286 /home/ianic/data/2213142505/1783436665
//     87858 /home/ianic/data/2213142505/1783448708

// http://your-api.com/data.csv?from=${__from}&to=${__to}
// ${__from:date:seconds}

pub const Datetime = struct {
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    min: u8,
    sec: u8,

    pub fn fromUnix(ts: u32) Datetime {
        const epoch_seconds: std.time.epoch.EpochSeconds = .{ .secs = ts };
        const epoch_day = epoch_seconds.getEpochDay();
        const day_seconds = epoch_seconds.getDaySeconds();
        const year_day = epoch_day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        return .{
            .year = year_day.year,
            .month = @backingInt(month_day.month),
            .day = month_day.day_index + 1,
            .hour = day_seconds.getHoursIntoDay(),
            .min = day_seconds.getMinutesIntoHour(),
            .sec = day_seconds.getSecondsIntoMinute(),
        };
    }

    pub fn format(
        dt: Datetime,
        writer: *std.Io.Writer,
    ) std.Io.Writer.Error!void {
        try writer.print(
            "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}",
            .{ dt.year, dt.month, dt.day, dt.hour, dt.min, dt.sec },
        );
    }
};
