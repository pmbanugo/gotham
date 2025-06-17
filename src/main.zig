//! Gotham HTTP Server Example
//! This example demonstrates a simple HTTP server using the Gotham framework.

const std = @import("std");
/// This imports the separate module containing `root.zig`. Take a look in `build.zig` for details.
const lib = @import("gotham_lib");
const usockets = @import("c_import.zig").c;
const usockets_callbacks = @import("socket_event_handlers.zig");
const loop_context = @import("loop_context.zig");
const SSL = @import("constants.zig").SSL;
const http_core = @import("http_core.zig");

const log = std.log.scoped(.gotham);
const onHttpSocketOpen = usockets_callbacks.onHttpSocketOpen;
const onHttpSocketData = usockets_callbacks.onHttpSocketData;
const onHttpSocketWritable = usockets_callbacks.onHttpSocketWritable;
const onHttpSocketClose = usockets_callbacks.onHttpSocketClose;
const onHttpSocketTimeout = usockets_callbacks.onHttpSocketTimeout;
const onHttpSocketEnd = usockets_callbacks.onHttpSocketEnd;
const onWakeup = usockets_callbacks.onWakeup;
const onPre = usockets_callbacks.onPre;
const onPost = usockets_callbacks.onPost;

const HttpSocket = http_core.HttpSocket;
const HttpContext = usockets_callbacks.HttpContext;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Create the event loop with LoopData for corking
    const loop = usockets.us_create_loop(null, onWakeup, onPre, onPost, @sizeOf(loop_context.LoopData));
    if (loop == null) {
        log.err("Could not create event loop", .{});
        return;
    }
    defer usockets.us_loop_free(loop);

    // Initialize loop data for corking
    const loop_data = loop_context.getLoopData(loop.?);
    loop_data.* = loop_context.LoopData{};

    // Create a socket context for HTTP (no SSL)
    const options = usockets.us_socket_context_options_t{
        .key_file_name = null,
        .cert_file_name = null,
        .passphrase = null,
        .dh_params_file_name = null,
        .ca_file_name = null,
        .ssl_ciphers = null,
        .ssl_prefer_low_memory_usage = 0,
    };

    const http_context = usockets.us_create_socket_context(SSL, loop, @sizeOf(HttpContext), options);
    if (http_context == null) {
        log.err("Could not create socket context", .{});
        return;
    }

    const http_context_ext: *HttpContext = @ptrCast(@alignCast(usockets.us_socket_context_ext(SSL, http_context)));
    http_context_ext.backing_allocator = allocator;

    // Set up event handlers
    usockets.us_socket_context_on_open(SSL, http_context, onHttpSocketOpen);
    usockets.us_socket_context_on_data(SSL, http_context, onHttpSocketData);
    usockets.us_socket_context_on_writable(SSL, http_context, onHttpSocketWritable);
    usockets.us_socket_context_on_close(SSL, http_context, onHttpSocketClose);
    usockets.us_socket_context_on_timeout(SSL, http_context, onHttpSocketTimeout);
    usockets.us_socket_context_on_end(SSL, http_context, onHttpSocketEnd);

    // Start serving HTTP connections on localhost:3000
    const listen_socket = usockets.us_socket_context_listen(SSL, http_context, null, 3000, 0, @sizeOf(HttpSocket));

    if (listen_socket != null) {
        log.info("Listening on localhost:3000...", .{});
        usockets.us_loop_run(loop);
    } else {
        log.err("Failed to listen on port 3000!", .{});
    }
}
