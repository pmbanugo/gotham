const std = @import("std");
const gotham = @import("root.zig");

const log = std.log.scoped(.gotham_main);

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    log.info("Creating app...", .{});

    var app = gotham.App.init(allocator, .{}) catch |err| {
        log.err("Failed to create app: {}", .{err});
        return;
    };
    defer app.deinit();

    log.info("Setting up handler...", .{});

    _ = app.all(testHandler).listen(null, 3000, onListen) catch |err| {
        log.err("Failed to listen: {}", .{err});
        return;
    };

    log.info("Running event loop...", .{});
    app.run() catch |err| {
        log.err("Event loop failed: {}", .{err});
    };
}

fn testHandler(res: *gotham.http_response.HttpResponse(false), req: *gotham.HttpRequest) void {
    log.debug("Handler called! Method: {s}, Path: {s}", .{ req.method, req.path });

    log.debug("Writing status...", .{});
    _ = res.writeStatus("200 OK");

    log.debug("Writing headers...", .{});
    _ = res.writeHeader("Content-Type", "text/plain");

    log.debug("Ending response...", .{});
    res.end("Hello World", false);

    log.debug("Handler complete", .{});
}

fn onListen(listen_socket: ?*@import("c_import.zig").c.us_listen_socket_t) void {
    if (listen_socket) |_| {
        log.info("✅ Server listening on http://localhost:3000", .{});
    } else {
        log.err("❌ Failed to listen on port 3000", .{});
        std.process.exit(1);
    }
}
