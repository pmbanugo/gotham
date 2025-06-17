const std = @import("std");
const usockets = @import("c_import.zig").c;
const parser = @import("request_parser.zig");
const backpressure = @import("backpressure.zig");
const http_core = @import("http_core.zig");
const loop_context = @import("loop_context.zig");
const HttpStatus = @import("http_types.zig").HttpStatus;
const constants = @import("constants.zig");

const log = std.log.scoped(.gotham);
const HttpResponse = http_core.HttpResponse;
const HttpSocket = http_core.HttpSocket;

const SSL = constants.SSL;
const CORK_BUFFER_SIZE: u16 = constants.CORK_BUFFER_SIZE;

// HTTP context extension data
pub const HttpContext = struct {
    backing_allocator: std.mem.Allocator,
};

// Event loop callbacks (empty implementations for now)
pub fn onWakeup(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

pub fn onPre(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

pub fn onPost(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

// Define the request handler callback type
/// Callback for handling HTTP requests.
/// The `arena_allocator` is an ArenaAllocator tied to the lifecycle of this specific request.
/// Memory allocated with it will be automatically freed after the handler returns.
pub const HttpRequestHandler = *const fn (arena_allocator: std.mem.Allocator, request: *const parser.HttpRequest, response: *HttpResponse) void;

// Example usage of Phase 4 onWritable callback system:
//
// fn streamingHandler(arena_allocator: std.mem.Allocator, request: *const parser.HttpRequest, response: *HttpResponse) void {
//     _ = arena_allocator;
//     _ = request;
//
//     // Set up streaming response with backpressure handling
//     _ = response.writeStatus(.ok);
//     _ = response.writeHeader("Content-Type", "text/plain");
//     _ = response.writeHeader("Transfer-Encoding", "chunked");
//
//     // Register callback for handling backpressure
//     _ = response.onWritable(onStreamingWritable);
//
//     // Register callback for connection abort
//     _ = response.onAborted(onStreamingAborted);
//
//     // Start writing data
//     _ = response.write("Starting stream...\n") catch {};
// }
//
// fn onStreamingWritable(response: *HttpResponse, offset: u64) bool {
//     // This gets called when socket is ready for more data
//     std.log.info("Socket writable, wrote {} bytes so far", .{offset});
//
//     // Write more data
//     const success = response.write("More streaming data...\n") catch false;
//
//     if (!success) {
//         // Backpressure detected - callback will be called again when ready
//         return true; // Continue receiving writable events
//     }
//
//     // Check if we should continue streaming
//     if (offset < 1024 * 1024) { // Stream 1MB total
//         return true; // Continue receiving events
//     } else {
//         // Finished streaming
//         response.end("Stream complete!\n") catch {};
//         return false; // Stop receiving writable events
//     }
// }
//
// fn onStreamingAborted(response: *HttpResponse) void {
//     // Handle connection abort - cleanup resources
//     std.log.warn("Connection aborted at offset {}", .{response.getWriteOffset()});
//     // Cleanup any resources...
// }

// Default request handler, useful for debugging and as a fallback
/// This is the default request handler that will be used if no user-defined handler is set.
fn defaultRequestHandler(arena_allocator: std.mem.Allocator, request: *const parser.HttpRequest, response: *HttpResponse) void {
    _ = arena_allocator; // Allocator might be used for dynamic responses
    _ = request;

    _ = response.writeStatus(.ok);
    _ = response.writeHeader("Content-Type", "text/plain");
    _ = response.writeHeader("Server", "Gotham/0.1");
    response.end("Hello via default handler!") catch |err| {
        log.err("Failed to send response in default handler: {}", .{err});
    };
}

// Global variable to hold the user-provided request handler
var userRequestHandler: HttpRequestHandler = defaultRequestHandler;

// Enhanced socket writable handler for backpressure recovery (Phase 3 & 4)
// This function is called by the event loop when a socket becomes writable again
// after previously returning EAGAIN/EWOULDBLOCK or a partial write.
pub fn onHttpSocketWritable(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));

    // Only handle if we're actually waiting for writable events
    if (!http_socket.awaiting_writable) {
        return socket;
    }

    // Clear the awaiting flag
    http_socket.awaiting_writable = false;

    // Try to drain any buffered data first
    if (!http_socket.buffer.isEmpty()) {
        const buffer_data = http_socket.buffer.data();
        const result = usockets.us_socket_write(SSL, socket, buffer_data.ptr, @intCast(buffer_data.len), 0);

        if (result > 0) {
            // Successfully wrote some data - socket can accept data again
            http_socket.buffer.erase(@intCast(result));
            http_socket.offset += @intCast(result);

            // If there's still data buffered, we need to wait for writable again
            // This handles cases where we can only write part of the buffer
            if (!http_socket.buffer.isEmpty()) {
                http_socket.awaiting_writable = true;
                return socket; // Don't call user callback yet - still draining
            }
        } else {
            // Still getting EAGAIN/EWOULDBLOCK - socket not ready yet
            // This can happen under extreme load - just wait for the next writable event
            http_socket.awaiting_writable = true;
            return socket; // Don't call user callback - socket still not ready
        }
    }

    // At this point, all buffered data has been written (or there was none)
    // Call user's onWritable callback to let them write more data (Phase 4)
    if (http_socket.on_writable) |callback| {
        var response = HttpResponse.create(socket.?);

        // Call the user callback with current offset
        const should_continue = callback(&response, http_socket.offset);

        // If callback returns false, user wants to stop receiving writable events
        if (!should_continue) {
            http_socket.on_writable = null;
        } else {
            // TODO: see comments below. decide next steps or if complete

            // User wants to continue - check if they wrote data that caused backpressure
            // if (!http_socket.buffer.isEmpty() or http_socket.awaiting_writable) {
            //     // New data was buffered or backpressure detected - will get called again
            //     // when socket becomes writable
            // } else {
            //     // No new data written - user might want to be called again later
            //     // Keep the callback registered for future writable events
            // }
        }
    }

    return socket;
}

pub fn onHttpSocketClose(socket: ?*usockets.us_socket_t, code: i32, reason: ?*anyopaque) callconv(.C) ?*usockets.us_socket_t {
    _ = code;
    _ = reason;

    // Get HttpSocket and invoke onAborted callback if set (Phase 4)
    const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));

    // Call user's onAborted callback if connection was aborted unexpectedly
    if (http_socket.on_aborted) |callback| {
        var response = HttpResponse.create(socket.?);
        callback(&response);
    }

    // Clean up HttpSocket BackPressure system
    http_socket.markDone();
    http_socket.deinit();

    log.debug("Client disconnected", .{});
    return socket;
}

pub fn onHttpSocketEnd(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    // HTTP does not support half-closed sockets
    _ = usockets.us_socket_shutdown(SSL, socket);
    return usockets.us_socket_close(SSL, socket, 0, null);
}

pub fn onHttpSocketData(socket: ?*usockets.us_socket_t, data_ptr: [*c]u8, length: c_int) callconv(.C) ?*usockets.us_socket_t {
    const http_context_ext: *HttpContext = @ptrCast(@alignCast(usockets.us_socket_context_ext(SSL, usockets.us_socket_context(SSL, socket.?))));
    const backing_allocator = http_context_ext.backing_allocator;

    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();

    // Create response object early for use in error reporting too
    var response = HttpResponse.create(socket.?);

    // Get LoopData for manual corking/uncorking
    const socket_context = usockets.us_socket_context(SSL, response.socket);
    const loop = usockets.us_socket_context_loop(SSL, socket_context);
    const loop_data = loop_context.getLoopData(loop.?);

    var http_request: parser.HttpRequest = undefined;

    // TODO: Implement proper handling for previous_buffer_len for requests spanning multiple data events.
    // For now, assuming each data event is a new/complete header set or an error.
    // Ensure length is non-negative; c_int can be negative on error from underlying layers, though unlikely here.
    const data_len: usize = @intCast(length);
    const parse_result = parser.parseRequest(&http_request, data_ptr[0..data_len], 0);

    if (parse_result) |consumed_bytes| {
        _ = consumed_bytes; // consumed_bytes might be used later for body processing

        // Set keep-alive based on parsed request
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));
        http_socket.connection = http_request.connection;

        // Successfully parsed the request
        loop_data.cork(response.socket);
        userRequestHandler(arena_allocator, &http_request, &response); // Call the user-defined handler
        loop_data.uncork(response.socket);
    } else |parse_err| {
        // Handle parsing errors by sending an HTTP error response
        log.warn("Request parsing failed: {}", .{parse_err});
        loop_data.cork(response.socket); // Cork for error response

        switch (parse_err) {
            error.PartialRequest => {
                _ = response.writeStatus(.bad_request);
                response.end("400 Bad Request - Partial request data") catch |e| {
                    log.err("Failed to send 400 error (PartialRequest): {}", .{e});
                };
            },
            error.ParserError => {
                _ = response.writeStatus(.bad_request);
                response.end("400 Bad Request - Malformed HTTP request") catch |e| {
                    log.err("Failed to send 400 error (ParserError): {}", .{e});
                };
            },
            error.OutOfMemory => {
                // This error is critical, might not be able to send a response if allocator failed.
                _ = response.writeStatus(.internal_server_error);
                response.end("500 Internal Server Error - Out of memory") catch |e| {
                    log.err("Failed to send 500 error (OutOfMemory): {}", .{e});
                };
                // Consider closing the connection directly if response sending also fails.
            },
            error.TooManyHeaders => {
                _ = response.writeStatus(.payload_too_large); // HTTP 413
                response.end("413 Payload Too Large - Too many headers") catch |e| {
                    log.err("Failed to send 413 error (TooManyHeaders): {}", .{e});
                };
            },
        }
        loop_data.uncork(response.socket);
    }

    // Reset idle timer (30 seconds)
    // usockets.us_socket_timeout(SSL, socket, 30);// Not needed because I check for keep-alive in internalEnd(). Whereby I set a keep-alive timeout or close the connection.

    return socket;
}

pub fn onHttpSocketOpen(socket: ?*usockets.us_socket_t, is_client: i32, ip: [*c]u8, ip_length: i32) callconv(.C) ?*usockets.us_socket_t {
    _ = is_client;
    _ = ip;
    _ = ip_length;

    // Get the allocator from context
    const http_context_ext: *HttpContext = @ptrCast(@alignCast(usockets.us_socket_context_ext(SSL, usockets.us_socket_context(SSL, socket.?))));
    const allocator = http_context_ext.backing_allocator;

    // Initialize HttpSocket with BackPressure system
    const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));
    http_socket.* = HttpSocket.init(allocator);

    // Timeout idle HTTP connections
    usockets.us_socket_timeout(SSL, socket, 30);

    log.debug("Client connected", .{});

    return socket;
}

pub fn onHttpSocketTimeout(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    // Close idle HTTP sockets
    return usockets.us_socket_close(SSL, socket, 0, null);
}
