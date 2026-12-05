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

const pins = struct {
    const sensor: gpio.Num() = .@"10";
    const led: gpio.Num() = .@"21";
    const relay: gpio.Num() = .@"7";
};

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

    fn toggle(self: *Self) !void {
        self.level ^= 1;
        try gpio.Level.set(self.pin, self.level);
    }
} = undefined;
const sensor: TempSensor = .init(pins.sensor);
var readings: Readings = undefined;
var relay: Relay = .{ .config = .default };
var inbox: queue.Handle = undefined;

const Event = union(enum) {
    temp: msg.Temperature,
    state: lwip.Socket,
    config: lwip.Socket,
    restart: void,
};

export fn app_main() callconv(.c) void {
    main() catch |err| {
        log.err("main failed {s}", .{@errorName(err)});
        @panic(@errorName(err));
    };
}

fn main() !void {
    try idf.nvs.flashInitOrErase();
    try wifi.initNvs();
    readNvsConfig() catch {
        log.info("default/config not found writing my", .{});
        try writeNvsConfig();
    };

    device_id = deviceID();
    broadcast = try .init("224.0.0.1", 4242);
    led = try .init(pins.led);
    try gpio.Direction.set(pins.relay, .output);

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
    { // start tasks
        inbox = try queue.create(16, @sizeOf(Event));
        try healthCheck();
        _ = try task.create(masterC, "master", 4 * 1024, null, 2);
        _ = try task.create(readTempC, "read temp", 4 * 1024, null, 19); // priority 19 above lwip (18 by default, tcp thread)
        _ = try task.create(acceptC, "socket accept", 6 * 1024, null, 2);
    }
    // mark current app as valid
    try idf.err.espCheckError(sys.esp_ota_mark_app_valid_cancel_rollback());
    logActivePartition();
}

fn readTempC(_: ?*anyopaque) callconv(.c) void {
    var sh: SensorHealth = .{};
    while (true) {
        readTemp() catch |err| {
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

// wait for first successful reading
fn healthCheck() !void {
    for (0..10) |_| {
        readTemp() catch continue;
        return;
    }
    return error.HealthCheckFailed;
}

fn readTemp() !void {
    try sensor.convert();
    task.delayMs(1000);
    const val, _ = try sensor.read();
    try sendToInbox(&.{ .temp = .init(timestamp(), val) });
}

fn masterC(_: ?*anyopaque) callconv(.c) void {
    while (true) {
        master() catch |err| {
            log.err("master task failed {s}", .{@errorName(err)});
            task.delayMs(100);
            continue;
        };
        return;
    }
}

fn master() !void {
    while (true) {
        var event: Event = undefined;
        if (queue.receive(inbox, &event, rtos.msToTicks(1000))) {
            switch (event) {
                .temp => |temp| try handleReading(temp),
                .config => |conn| try updateConfig(conn),
                .state => |conn| try sendState(conn),
                .restart => {
                    sys.esp_restart();
                    return;
                },
            }
        }
    }
}

fn handleReading(temp: msg.Temperature) !void {
    if (session_id == 0) {
        session_id = temp.ts;
    }
    if (readings.last()) |last| {
        if (@abs(last.current.celsius() - temp.reading.celsius()) > 10) return;
    }
    const target, const heating, _ = relay.set(temp.ts, temp.reading.val);
    try gpio.Level.set(pins.relay, heating);
    readings.append(msg.Thermostat{
        .ts = temp.ts,
        .current = temp.reading,
        .target = target,
        .heating = heating,
    });
    try sendUpdate();
    try led.toggle();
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

fn acceptC(_: ?*anyopaque) callconv(.c) void {
    while (true) accept() catch |err| {
        log.err("accept task failed {s}", .{@errorName(err)});
        task.delayMs(1000);
    };
}

fn accept() !void {
    const state_socket = try tcpBind(4243);
    const config_socket = try tcpBind(4245);
    const ota_socket = try tcpBind(4246);
    defer state_socket.close() catch {};
    defer config_socket.close() catch {};
    defer ota_socket.close() catch {};

    var poll_fds: [3]sys.struct_pollfd = .{
        .{ .fd = state_socket.fd, .events = sys.POLLIN },
        .{ .fd = config_socket.fd, .events = sys.POLLIN },
        .{ .fd = ota_socket.fd, .events = sys.POLLIN },
    };
    while (true) {
        const ret = sys.lwip_poll(&poll_fds, poll_fds.len, -1);
        if (ret < 0) {
            if (sys.__errno()) |errno| if (errno == sys.EINTR) continue;
            return error.PollFailed;
        }
        for (poll_fds) |p| {
            if (p.revents & @as(c_short, sys.POLLIN) > 0) {
                if (p.fd == state_socket.fd) {
                    const conn = try state_socket.accept(null, null);
                    errdefer conn.close() catch {};
                    try sendToInbox(&.{ .state = conn });
                } else if (p.fd == config_socket.fd) {
                    const conn = try config_socket.accept(null, null);
                    errdefer conn.close() catch {};
                    try sendToInbox(&.{ .config = conn });
                } else if (p.fd == ota_socket.fd) {
                    const conn = try ota_socket.accept(null, null);
                    try handleOta(conn);
                    try sendToInbox(&.{ .restart = {} });
                }
            } else if (p.revents & @as(c_short, sys.POLLERR | sys.POLLHUP | sys.POLLNVAL) > 0)
                return error.PollSocketError;
        }
    }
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

fn sendToInbox(event: *const Event) !void {
    if (!queue.send(inbox, event, 0)) return error.QueueFull;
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
    if (sys.esp_ota_set_boot_partition(partition) != sys.ESP_OK) {
        return error.SetBootPartitionFailed;
    }
    log.info("ota firmware size: {} loaded into partition: {s} of size: {}", .{
        total,
        std.mem.span(@as([*c]const u8, &partition.*.label)),
        partition.*.size,
    });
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

    // read 4 bytes of the new config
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
            try writeNvsConfig();
        }
    }
}

pub const panic = idf.esp_panic.panic;
pub const std_options: std.Options = .{
    .log_level = switch (sys.CONFIG_LOG_DEFAULT_LEVEL) {
        0, 1 => .err,
        2 => .warn,
        3 => .info,
        else => .debug,
    },
    .logFn = @import("log.zig").logFn,
};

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

fn logActivePartition() void {
    // log current active partition
    const partition = sys.esp_ota_get_running_partition();
    log.info(
        "Running partition: {s}, address: {x}, size: {d}",
        .{ std.mem.span(@as([*c]const u8, &partition.*.label)), partition.*.address, partition.*.size },
    );
}

fn readNvsConfig() !void {
    const ns = try idf.nvs.open("defaults", .read_only);
    const config: msg.ThermostatConfig = @bitCast(try idf.nvs.getU32(ns, "config"));
    if (config.valid())
        relay.config = config;
}

fn writeNvsConfig() !void {
    const ns = try idf.nvs.open("defaults", .read_write);
    try idf.nvs.setU32(ns, "config", @bitCast(relay.config));
}
