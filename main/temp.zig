const std = @import("std");
const idf = @import("idf");
const sys = idf.sys;
const lwip = idf.lwip;
const rtos = idf.rtos;
const gpio = idf.gpio;
const task = rtos.Task;
const queue = rtos.Queue;
const log = std.log.scoped(.main);
const msg = @import("msg");

var wifi: @import("WiFi.zig") = .{};
const TempSensor = @import("temp_sensor.zig").TempSensor;
const SensorHealth = @import("temp_sensor.zig").SensorHealth;
const Relay = @import("temp_sensor.zig").Relay;
const Readings = msg.RingBuffer(msg.Thermostat);
const message_type = msg.Type.thermostat_reading;

const temp_sensor_pin: gpio.Num() = .@"10";
const led_pin: gpio.Num() = .@"21";
const relay_pin: gpio.Num() = .@"9";

var device_id: u48 = 0;
var session_id: u32 = 0;
var broadcast: struct {
    const Self = @This();

    addr: lwip.SockAddrIn,
    socket: lwip.Socket,

    fn init(ip: [*c]const u8, port: u16) !Self {
        const socket = try lwip.Socket.create(idf.sys.AF_INET, idf.sys.SOCK_DGRAM, 0);
        const addr: lwip.SockAddrIn = .{
            .sin_family = sys.AF_INET,
            .sin_port = lwip.htons(port),
            .sin_addr = .{ .s_addr = idf.sys.ipaddr_addr(ip) },
        };
        return .{
            .socket = socket,
            .addr = addr,
        };
    }

    fn send(self: @This(), buf: []const u8) !void {
        _ = try self.socket.sendTo(buf, 0, @ptrCast(&self.addr), @sizeOf(lwip.SockAddrIn));
    }
} = undefined;
var led: struct {
    const Self = @This();

    pin: gpio.GpioNum,
    level: u1 = 0,

    fn init(pin: gpio.GpioNum) !Self {
        try gpio.Direction.set(pin, .output);
        try gpio.Level.set(pin, 0);
        return .{
            .pin = pin,
        };
    }

    fn toggle(self: *Self) void {
        self.level ^= 1;
        gpio.Level.set(self.pin, self.level) catch |err| {
            log.err("led toggle {s}", .{@errorName(err)});
        };
    }
} = undefined;
var readings: Readings = undefined;
var relay: Relay = .{ .config = .default };
var inbox: queue.Handle = undefined;

const Event = union(enum) {
    temperature: msg.TemperatureSensor,
    state: lwip.Socket,
    config: lwip.Socket,
    restart: void,
};

export fn app_main() callconv(.c) void {
    main() catch |err| {
        log.err("main failed {s}", .{@errorName(err)});
    };
}

fn main() !void {
    try idf.nvs.flashInitOrErase();
    try wifi.initNvs();

    device_id = deviceID();
    broadcast = try .init("224.0.0.1", 4242);
    led = try .init(led_pin);
    try gpio.Direction.set(relay_pin, .output);

    { // allocate readings in the largest heap free block
        var heap = idf.heap.HeapCapsAllocator.init(.{ .@"32bit" = true });
        const gpa = heap.allocator();
        const count: usize = @min(
            (heap.largestFreeBlock() - 32) / @sizeOf(msg.Thermostat),
            std.math.maxInt(u16),
        );
        log.debug("allocating {} readings, {} bytes, {} largestFreeBlock", .{
            count,
            count * @sizeOf(msg.Thermostat),
            heap.largestFreeBlock(),
        });
        const readings_buf = try gpa.alloc(msg.Thermostat, count);
        readings = .init(readings_buf);
    }

    inbox = try queue.create(16, @sizeOf(Event));
    _ = try task.create(masterC, "master", 4 * 1024, null, 2);
    // priority 19 above lwip
    _ = try task.create(readTempWorker, "read temp", 4 * 1024, null, 19);
    _ = try task.create(acceptWorker, "socket accept", 6 * 1024, null, 2);

    //try startHttpServer();
    try idf.err.espCheckError(sys.esp_ota_mark_app_valid_cancel_rollback());

    // log current active partition
    const partition = sys.esp_ota_get_running_partition();
    log.info(
        "Running partition: {s}, address: {x}, size: {x}",
        .{ std.mem.span(@as([*c]const u8, &partition.*.label)), partition.*.address, partition.*.size },
    );
}

fn readTempWorker(_: ?*anyopaque) callconv(.c) void {
    const ts: TempSensor = .init(temp_sensor_pin);
    var sh: SensorHealth = .{};
    while (true) {
        readTemp(ts) catch |err| {
            sh.fail();
            if (!sh.healthy()) {
                log.err(
                    "temp sensor measurements: {d}, successes: {d}, failures: {d}, recents: {b} error: {s}",
                    .{ sh.measurements, sh.successes, sh.failures, sh.recent, @errorName(err) },
                );
            }
            if (err != error.CrcFail)
                task.delayMs(1000);
            continue;
        };
        sh.success();
        if (sh.measurements % 32 == 0) {
            log.info("temp sensor measurements: {d}, successes: {d}, failures: {d}, recents: {b}", .{
                sh.measurements, sh.successes, sh.failures, sh.recent,
            });
        }
    }
}

fn readTemp(ts: TempSensor) !void {
    try ts.convert();
    task.delayMs(1000);
    const reading, _ = try ts.read();
    const event: Event = .{
        .temperature = msg.TemperatureSensor{ .reading = reading },
    };
    if (!queue.send(inbox, &event, 0)) return error.QueueSend;
}

fn masterC(_: ?*anyopaque) callconv(.c) void {
    master() catch |err| {
        log.err("master task {}", .{err});
    };
}

fn master() !void {
    while (true) {
        var event: Event = undefined;
        if (queue.receive(inbox, &event, rtos.msToTicks(1000))) {
            switch (event) {
                .temperature => |current| {
                    handleTemperatureReading(current) catch |err| {
                        log.err("handling tmperature reading failed {s}", .{@errorName(err)});
                    };
                },
                .state => |conn| {
                    sendState(conn) catch |err| {
                        log.err("send state failed {s}", .{@errorName(err)});
                    };
                },
                .config => |conn| {
                    updateConfig(conn) catch |err| {
                        log.err("config update failed {s}", .{@errorName(err)});
                    };
                },
                .restart => {
                    log.warn("restart requested", .{});
                    sys.esp_restart();
                    return;
                },
            }
        }
    }
}

fn handleTemperatureReading(current: msg.TemperatureSensor) !void {
    const ts: u32 = timestamp();
    if (session_id == 0) {
        session_id = ts;
    }
    if (readings.last()) |last| {
        if (@abs(last.current.celsius() - current.celsius()) > 10) return;
    }
    const target, const heating, _ = relay.set(ts, current.reading);
    try gpio.Level.set(relay_pin, heating);
    const reading = msg.Thermostat{
        .ts = ts,
        .current = current,
        .target = target,
        .heating = heating,
    };
    readings.append(reading);
    try sendUpdate();
    led.toggle();
}

fn sendState(conn: lwip.Socket) !void {
    var buf: [1460]u8 = undefined;
    defer conn.close() catch {};

    var w = std.Io.Writer.fixed(&buf);
    const header: msg.Header = .{
        .device_id = device_id,
        .message_type = message_type,
        .session_id = session_id,
        .flags = .{ .state = true },
        .messages_count = @intCast(readings.count()),
    };
    try header.encode(&w);

    var iter = readings.iterator();
    while (iter.next()) |r| {
        if (w.unusedCapacityLen() < message_type.size()) {
            while (w.end > 0) {
                const n = try conn.send(w.buffered(), 0);
                _ = w.consume(n);
            }
        }
        try r.encode(&w);
    }
    while (w.end > 0) {
        const n = try conn.send(w.buffered(), 0);
        _ = w.consume(n);
    }
}

fn sendUpdate() !void {
    var buf: [msg.Header.bytes + msg.Thermostat.bytes * 16]u8 = undefined;
    // number of readings which fit into buf
    const count: u16 = @min(
        (buf.len - msg.Header.bytes) / message_type.size(),
        readings.count(),
        std.math.maxInt(u16),
    );
    const header: msg.Header = .{
        .device_id = device_id,
        .message_type = message_type,
        .session_id = session_id,
        .messages_count = count,
    };
    var w = std.Io.Writer.fixed(&buf);
    try header.encode(&w);

    var iter = readings.iterator();
    var skip: usize = readings.count() - count;
    while (iter.next()) |r| {
        if (skip > 0) {
            skip -= 1;
            continue;
        }
        try r.encode(&w);
    }

    try broadcast.send(w.buffered());
}

pub fn deviceID() u48 {
    var mac: [6]u8 = undefined;
    _ = sys.esp_efuse_mac_get_default(&mac);
    return std.mem.readInt(u48, &mac, .big);
}

fn timestamp() u32 {
    // Get current system time (seconds and microseconds since epoch)
    var sec: u32 = 0;
    var us: u32 = 0;
    idf.lwip.SNTP.getSystemTime(&sec, &us);
    return sec;
}

fn acceptWorker(_: ?*anyopaque) callconv(.c) void {
    accept() catch |err| {
        log.err("accept task failed {s}", .{@errorName(err)});
    };
}

fn tcpBind(port: u16) !lwip.Socket {
    var addr: lwip.SockAddrIn = .{
        .sin_family = sys.AF_INET,
        .sin_port = lwip.htons(port),
        .sin_addr = .{ .s_addr = idf.sys.ipaddr_addr("0.0.0.0") },
    };
    const socket = try lwip.Socket.create(sys.AF_INET, sys.SOCK_STREAM, 0);
    try socket.bind(@ptrCast(&addr), @sizeOf(lwip.SockAddrIn));
    try socket.listen(1);
    return socket;
}

fn accept() !void {
    const state_socket = try tcpBind(4243);
    const config_socket = try tcpBind(4245);
    const ota_socket = try tcpBind(4246);

    var poll_fds: [3]sys.struct_pollfd = .{
        .{ .fd = state_socket.fd, .events = sys.POLLIN },
        .{ .fd = config_socket.fd, .events = sys.POLLIN },
        .{ .fd = ota_socket.fd, .events = sys.POLLIN },
    };

    while (true) {
        const ret = sys.lwip_poll(&poll_fds, poll_fds.len, -1);
        if (ret < 0) {
            const errno = sys.__errno();
            if (errno == sys.EINTR) continue;
            log.err("lwip_poll returned errno: {}", .{errno.*});
            break;
        }
        for (poll_fds) |p| {
            if (p.revents & @as(c_short, sys.POLLIN) > 0) {
                if (p.fd == state_socket.fd) {
                    const conn = try state_socket.accept(null, null);
                    const event: Event = .{ .state = conn };
                    if (!queue.send(inbox, &event, 0)) {
                        log.err("state socket master inbox send failed", .{});
                        try conn.close();
                    }
                } else if (p.fd == config_socket.fd) {
                    const conn = try config_socket.accept(null, null);
                    const event: Event = .{ .config = conn };
                    if (!queue.send(inbox, &event, 0)) {
                        log.err("config socket master inbox send failed", .{});
                        try conn.close();
                    }
                } else if (p.fd == ota_socket.fd) {
                    const conn = try ota_socket.accept(null, null);
                    handleOta(conn) catch |err| {
                        log.err("ota {}", .{err});
                    };
                    const event: Event = .{ .restart = {} };
                    if (!queue.send(inbox, &event, 0)) {
                        log.err("master inbox send failed", .{});
                    }
                }
            } else if (p.revents & @as(c_short, sys.POLLERR | sys.POLLHUP | sys.POLLNVAL) > 0) {
                log.err("poll socket error fd: {}, revents: {b}", .{ p.fd, p.revents });
            }
        }
    }
}

fn handleOta(conn: lwip.Socket) !void {
    defer conn.close() catch {};

    const partition = sys.esp_ota_get_next_update_partition(null) orelse
        return error.NoOtaPartition;
    var ota_handle: sys.esp_ota_handle_t = undefined;
    if (sys.esp_ota_begin(partition, sys.OTA_SIZE_UNKNOWN, &ota_handle) != sys.ESP_OK) {
        return error.OtaBeginFailed;
    }
    errdefer _ = sys.esp_ota_abort(ota_handle);
    log.info(
        "ota partition: {s} size: {d} ",
        .{ std.mem.span(@as([*c]const u8, &partition.*.label)), partition.*.size },
    );

    var total: usize = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        var fill: usize = 0;
        var chunk: usize = 0;
        while (fill < buf.len) {
            chunk = try conn.read(buf[fill..]);
            if (chunk == 0) break;
            fill += chunk;
            total += chunk;
        }
        if (total > partition.*.size) {
            return error.OtaPartitionOverflow;
        }
        if (sys.esp_ota_write(ota_handle, &buf, fill) != sys.ESP_OK) {
            return error.OtaWriteFailed;
        }
        if (chunk == 0) break;
    }

    if (sys.esp_ota_end(ota_handle) != sys.ESP_OK) {
        return error.OtaValidationFailed;
    }
    log.info("ota firmware size: {}", .{total});
    if (sys.esp_ota_set_boot_partition(partition) != sys.ESP_OK) {
        return error.SetBootPartitionFailed;
    }
}

fn updateConfig(conn: lwip.Socket) !void {
    defer conn.close() catch {};
    // write current config
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, @bitCast(relay.config), .little);
    var n: usize = 0;
    while (n < 4) {
        n += try conn.write(buf[n..]);
    }

    // read new
    n = 0;
    while (n < 4) {
        const m = try conn.read(buf[n..]);
        if (m == 0) break;
        n += m;
    }
    if (n == 4) {
        const config_update: msg.ThermostatConfig = @bitCast(buf);
        if (config_update.valid()) {
            relay.config = config_update;
        }
    }
}

pub const panic = idf.esp_panic.panic;
pub const std_options: std.Options = .{
    .log_level = switch (@import("builtin").mode) {
        .debug => .debug,
        else => .info,
    },
    .logFn = @import("log.zig").logFn,
};

fn startHttpServer() !void {
    var http_config = sys.zig_httpd_default_config();
    const server = try idf.http.Server.start(&http_config);

    const root_uri = sys.httpd_uri_t{
        .uri = "/",
        .method = sys.HTTP_GET,
        .handler = &handleRoot,
        .user_ctx = null,
    };
    try idf.http.Server.registerUri(server, &root_uri);

    const api_uri = sys.httpd_uri_t{
        .uri = "/update",
        .method = sys.HTTP_GET,
        .handler = &handleUpdateC,
        .user_ctx = null,
    };
    try idf.http.Server.registerUri(server, &api_uri);

    // log.info("HTTP server started on port 80", .{});
}

const index_html =
    \\<!DOCTYPE html><html><body>
    \\<h1>Hello from Zig on ESP32!</h1>
    \\<p>This page is served by the Zig HTTP server wrapper.</p>
    \\</body></html>
;

export fn handleRoot(req: [*c]sys.httpd_req_t) callconv(.c) sys.esp_err_t {
    idf.http.Server.Response.sendStr(req, index_html) catch |err| {
        log.err("sendStr: {s}", .{@errorName(err)});
        return sys.ESP_FAIL;
    };
    return sys.ESP_OK;
}

export fn handleUpdateC(req: [*c]sys.httpd_req_t) callconv(.c) sys.esp_err_t {
    handleUpdate(req) catch |err| {
        log.err("handleUpdate: {s}", .{@errorName(err)});
        return sys.ESP_FAIL;
    };
    return sys.ESP_OK;
}

fn handleUpdate(req: [*c]sys.httpd_req_t) !void {
    const len = idf.http.Server.Request.getUrlQueryLen(req);
    if (len > 0) {
        var buf: [128]u8 = undefined;
        try idf.http.Server.Request.getUrlQueryStr(req, @ptrCast(&buf), len + 1); // zero terminated
        const query_str = buf[0..len]; // zig string
        if (getKey(query_str, "url")) |val| {
            @memmove(buf[0..val.len], val);
            buf[val.len] = 0;
            const url = buf[0..val.len]; // Zig string, buf is zero terminated

            log.info("ota update starting with url: '{s}'", .{url});
            try otaUpdate(@ptrCast(url.ptr));
            log.info("ota update ok", .{});
            try idf.http.Server.Response.sendStr(req, @ptrCast(&buf));

            const event: Event = .{ .restart = {} };
            if (!queue.send(inbox, &event, 0)) {
                log.err("master inbox send failed", .{});
            }
        }
    }
}

fn getKey(query_str: []const u8, key: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, query_str, '&');
    while (iter.next()) |pair| {
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq_pos| {
            if (std.mem.eql(u8, pair[0..eq_pos], key)) {
                return pair[eq_pos + 1 ..];
            }
        }
    }
    return null;
}

fn otaUpdate(url: [*c]const u8) !void {
    const http_config: sys.esp_http_client_config_t = .{
        .url = url,
    };
    const ota_config: sys.esp_https_ota_config_t = .{
        .http_config = &http_config,
    };
    try idf.err.espCheckError(sys.esp_https_ota(@ptrCast(&ota_config)));
}

test {
    try std.testing.expect(true);
}
