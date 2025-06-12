//! Gotham HTTP Server Example
//! This example demonstrates a simple HTTP server using the Gotham framework.

const std = @import("std");
/// This imports the separate module containing `root.zig`. Take a look in `build.zig` for details.
const lib = @import("gotham_lib");
const usockets = @import("c_import.zig").c;
const parser = @import("parser.zig");
const backpressure = @import("backpressure.zig");

const log = std.log.scoped(.gotham);

// We're not using SSL for this example
const SSL = 1;

// Multi-tier write system types (Phase 2)
const SendBufferAttribute = enum {
    needs_nothing, // Cork buffer success - no further action needed
    needs_uncork, // Cork buffer used - needs flush
    needs_drain, // Must use socket buffer - backpressure detected
};

const SendBufferResult = struct {
    buffer: []u8,
    attribute: SendBufferAttribute,
};

// HttpResponse state flags
const HTTP_STATUS_WRITTEN: u8 = 1 << 0;
const HTTP_HEADERS_WRITTEN: u8 = 1 << 1;
const HTTP_BODY_STARTED: u8 = 1 << 2;
const HTTP_RESPONSE_ENDED: u8 = 1 << 3;
const HTTP_CONNECTION_CLOSE: u8 = 1 << 4;
const HTTP_CHUNKED_ENCODING: u8 = 1 << 5;

const CORK_BUFFER_SIZE: u16 = 16 * 1024;

// Loop data for corking (I need to figure out a better name for this)
const LoopData = struct {
    cork_buffer: [CORK_BUFFER_SIZE]u8 = undefined,
    cork_offset: u16 = 0,
    corked_socket: ?*usockets.us_socket_t = null,

    fn getCorkBuffer(self: *LoopData, bytes: u16) ?[]u8 {
        if (self.cork_offset + bytes <= CORK_BUFFER_SIZE) {
            const start = self.cork_offset;
            self.cork_offset += bytes;
            return self.cork_buffer[start..self.cork_offset];
        }
        return null;
    }

    fn flushCork(self: *LoopData) void {
        if (self.corked_socket != null and self.cork_offset > 0) {
            _ = usockets.us_socket_write(SSL, self.corked_socket, &self.cork_buffer[0], @intCast(self.cork_offset), 0);
            self.cork_offset = 0;
        }
    }

    fn uncork(self: *LoopData, socket: *usockets.us_socket_t) void {
        if (self.corked_socket == socket) {
            self.flushCork();
            self.corked_socket = null;
        }
    }

    fn cork(self: *LoopData, socket: *usockets.us_socket_t) void {
        if (self.corked_socket != socket) {
            self.flushCork(); // Flush any previous socket
            self.corked_socket = socket;
            self.cork_offset = 0;
        }
    }
};

// Get loop data from us_loop_t
fn getLoopData(loop: *usockets.us_loop_t) *LoopData {
    return @ptrCast(@alignCast(usockets.us_loop_ext(loop)));
}

// HTTP Status enum optimized for HTTP/1.1+ (no reason phrases)
const HttpStatus = enum(u8) {
    // 1xx Informational
    continue_status,
    switching_protocols,
    processing,
    early_hints,

    // 2xx Success
    ok,
    created,
    accepted,
    non_authoritative_information,
    no_content,
    reset_content,
    partial_content,
    multi_status,
    already_reported,
    im_used,

    // 3xx Redirection
    multiple_choices,
    moved_permanently,
    found,
    see_other,
    not_modified,
    temporary_redirect,
    permanent_redirect,

    // 4xx Client Error
    bad_request,
    unauthorized,
    payment_required,
    forbidden,
    not_found,
    method_not_allowed,
    not_acceptable,
    proxy_authentication_required,
    request_timeout,
    conflict,
    gone,
    length_required,
    precondition_failed,
    payload_too_large,
    uri_too_long,
    unsupported_media_type,
    range_not_satisfiable,
    expectation_failed,
    im_a_teapot,
    misdirected_request,
    unprocessable_entity,
    locked,
    failed_dependency,
    too_early,
    upgrade_required,
    precondition_required,
    too_many_requests,
    request_header_fields_too_large,
    unavailable_for_legal_reasons,

    // 5xx Server Error
    internal_server_error,
    not_implemented,
    bad_gateway,
    service_unavailable,
    gateway_timeout,
    http_version_not_supported,
    variant_also_negotiates,
    insufficient_storage,
    loop_detected,
    not_extended,
    network_authentication_required,

    const codes = [_]u16{
        // 1xx Informational
        100, 101, 102, 103,
        // 2xx Success
        200, 201, 202, 203,
        204, 205, 206, 207,
        208, 226,
        // 3xx Redirection
        300, 301,
        302, 303, 304, 307,
        308,
        // 4xx Client Error
        400, 401, 402,
        403, 404, 405, 406,
        407, 408, 409, 410,
        411, 412, 413, 414,
        415, 416, 417, 418,
        421, 422, 423, 424,
        425, 426, 428, 429,
        431, 451,
        // 5xx Server Error
        500, 501,
        502, 503, 504, 505,
        506, 507, 508, 510,
        511,
    };

    pub inline fn toCode(self: HttpStatus) u16 {
        return codes[@intFromEnum(self)];
    }
};

// Define the request handler callback type
/// Callback for handling HTTP requests.
/// The `arena_allocator` is an ArenaAllocator tied to the lifecycle of this specific request.
/// Memory allocated with it will be automatically freed after the handler returns.
const HttpRequestHandler = *const fn (arena_allocator: std.mem.Allocator, request: *const parser.HttpRequest, response: *HttpResponse) void;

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

const HttpResponse = struct {
    socket: *usockets.us_socket_t,
    state: u8 = 0, // state with bit flags

    pub fn create(socket: *usockets.us_socket_t) HttpResponse {
        return HttpResponse{
            .socket = socket,
        };
    }

    // Cork this socket and execute handler, then uncork
    pub fn cork(self: *HttpResponse, handler: *const fn (*HttpResponse) void) void {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = getLoopData(loop.?);

        loop_data.cork(self.socket);
        handler(self);
        loop_data.uncork(self.socket);
    }

    /// Get optimal send buffer strategy following uWebSockets pattern (Phase 2)
    /// Returns buffer and strategy for writing data efficiently
    fn getSendBuffer(self: *HttpResponse, size: usize) !SendBufferResult {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = getLoopData(loop.?);

        // Get the socket's backpressure buffer
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        const existing_backpressure = http_socket.buffer.length();

        // First step: determine if we already have backpressure or not
        if (existing_backpressure == 0 and (self.isCorked() or self.canCork()) and
            (loop_data.cork_offset + size < CORK_BUFFER_SIZE))
        {

            // Fast path: use cork buffer
            if (self.isCorked()) {
                const send_buffer = loop_data.cork_buffer[loop_data.cork_offset .. loop_data.cork_offset + size];
                loop_data.cork_offset += @intCast(size);
                return SendBufferResult{
                    .buffer = send_buffer,
                    .attribute = .needs_nothing,
                };
            } else {
                // Auto-cork and use cork buffer
                self.corkUnchecked();
                const send_buffer = loop_data.cork_buffer[loop_data.cork_offset .. loop_data.cork_offset + size];
                loop_data.cork_offset += @intCast(size);
                return SendBufferResult{
                    .buffer = send_buffer,
                    .attribute = .needs_uncork,
                };
            }
        } else {
            // Slow path: use socket buffer for backpressure handling

            // If we're corked and there's data in cork buffer, save our offset
            var our_cork_offset: u32 = 0;
            if (self.isCorked() and loop_data.cork_offset > 0) {
                our_cork_offset = loop_data.cork_offset;
                loop_data.cork_offset = 0;
            }

            // Resize socket buffer to accommodate new data
            const total_needed = our_cork_offset + existing_backpressure + size;
            try http_socket.buffer.resize(total_needed);

            // Slice to the socket's buffer
            const socket_buffer_data = http_socket.buffer.dataMut();

            // Copy cork buffer data to socket buffer if needed
            if (our_cork_offset > 0) {
                @memcpy(socket_buffer_data[existing_backpressure .. existing_backpressure + our_cork_offset], loop_data.cork_buffer[0..our_cork_offset]);
            }

            // Return pointer to where new data should be written
            const write_offset = our_cork_offset + existing_backpressure;
            return SendBufferResult{
                .buffer = socket_buffer_data[write_offset .. write_offset + size],
                .attribute = .needs_drain,
            };
        }
    }

    /// Check if this response is corked
    fn isCorked(self: *HttpResponse) bool {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = getLoopData(loop.?);
        return loop_data.corked_socket == self.socket;
    }

    /// Check if we can cork (cork is available)
    fn canCork(self: *HttpResponse) bool {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = getLoopData(loop.?);
        return loop_data.corked_socket == null;
    }

    /// Cork without safety checks (internal use)
    fn corkUnchecked(self: *HttpResponse) void {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = getLoopData(loop.?);
        loop_data.corked_socket = self.socket;
    }

    // Enhanced multi-tier write system (Phase 2)
    fn writeEfficiently(self: *HttpResponse, data: []const u8) bool {
        if (data.len == 0) return true;

        // Use sophisticated buffer strategy
        const send_result = self.getSendBuffer(data.len) catch return false;

        // Copy data to the determined buffer
        @memcpy(send_result.buffer, data);

        // Handle the required action based on strategy
        switch (send_result.attribute) {
            .needs_nothing => {
                // Cork buffer used, no further action needed
                return true;
            },
            .needs_uncork => {
                // Cork buffer used but needs to be flushed
                const socket_context = usockets.us_socket_context(SSL, self.socket);
                const loop = usockets.us_socket_context_loop(SSL, socket_context);
                const loop_data = getLoopData(loop.?);
                loop_data.flushCork();
                return true;
            },
            .needs_drain => {
                // Socket buffer used - attempt to drain immediately
                return self.drainSocketBuffer();
            },
        }
    }

    /// Attempt to drain the socket buffer (Phase 2)
    fn drainSocketBuffer(self: *HttpResponse) bool {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));

        if (http_socket.buffer.isEmpty()) return true;

        const buffer_data = http_socket.buffer.data();
        const result = usockets.us_socket_write(SSL, self.socket, buffer_data.ptr, @intCast(buffer_data.len), 0);

        if (result > 0) {
            // Successfully wrote some data
            http_socket.buffer.erase(@intCast(result));

            if (http_socket.buffer.isEmpty()) {
                // All data written successfully
                return true;
            } else {
                // Partial write - backpressure detected
                // TODO: Phase 4 will set up onWritable callback here
                return false;
            }
        } else {
            // Write would block - backpressure detected
            // TODO: Phase 4 will set up onWritable callback here
            return false;
        }
    }

    pub fn writeStatus(self: *HttpResponse, status: HttpStatus) *HttpResponse {
        if ((self.state & HTTP_STATUS_WRITTEN) != 0 or (self.state & HTTP_RESPONSE_ENDED) != 0) return self;

        const code = status.toCode();

        var status_buffer: [16]u8 = undefined; // Format: "HTTP/1.1 {code}\r\n" = 9 + 3 + 2 = 14 bytes max

        // Build status line directly - HTTP/1.1 allows omitting reason phrase, and HTTP/2 omits it entirely
        const status_line = std.fmt.bufPrint(&status_buffer, "HTTP/1.1 {d}\r\n", .{code}) catch return self;

        _ = self.writeEfficiently(status_line);
        self.state |= HTTP_STATUS_WRITTEN;

        return self;
    }

    pub fn writeHeader(self: *HttpResponse, name: []const u8, value: []const u8) *HttpResponse {
        if ((self.state & HTTP_HEADERS_WRITTEN) != 0 or (self.state & HTTP_RESPONSE_ENDED) != 0) return self;

        if ((self.state & HTTP_STATUS_WRITTEN) == 0) {
            _ = self.writeStatus(.ok);
        }

        // Build header line directly and write via efficient write
        var header_buffer: [512]u8 = undefined;
        const header_line = std.fmt.bufPrint(&header_buffer, "{s}: {s}\r\n", .{ name, value }) catch return self;

        _ = self.writeEfficiently(header_line);

        return self;
    }

    fn endHeaders(self: *HttpResponse) void {
        if ((self.state & HTTP_HEADERS_WRITTEN) == 0) {
            // Write final CRLF to end headers section
            _ = self.writeEfficiently("\r\n");
            self.state |= HTTP_HEADERS_WRITTEN;
        }
    }

    pub fn write(self: *HttpResponse, data: []const u8) !bool {
        if ((self.state & HTTP_RESPONSE_ENDED) != 0) return false; // Response already ended

        if ((self.state & HTTP_BODY_STARTED) == 0) {
            // First write - close headers and start chunked encoding
            _ = self.writeHeader("Transfer-Encoding", "chunked");
            self.endHeaders(); // End headers section
            self.state |= HTTP_BODY_STARTED | HTTP_CHUNKED_ENCODING;
        }

        // Handle zero-length write (end chunked encoding)
        if (data.len == 0 and (self.state & HTTP_CHUNKED_ENCODING) != 0) {
            _ = self.writeEfficiently("0\r\n\r\n");
            self.state |= HTTP_RESPONSE_ENDED;
            return true;
        }

        if ((self.state & HTTP_CHUNKED_ENCODING) != 0 and data.len > 0) {
            // Build chunk header
            var chunk_header: [32]u8 = undefined;
            const chunk_size_str = std.fmt.bufPrint(&chunk_header, "{X}\r\n", .{data.len}) catch return false;

            // Write chunk header
            _ = self.writeEfficiently(chunk_size_str);

            // Write chunk data
            _ = self.writeEfficiently(data);

            // Write chunk trailer
            _ = self.writeEfficiently("\r\n");
        }

        // For now, always return true (no backpressure handling yet)
        return true;
    }

    pub fn end(self: *HttpResponse, data: []const u8) !void {
        if ((self.state & HTTP_RESPONSE_ENDED) != 0) return; // Already ended, ignore

        if (data.len > 0) {
            if ((self.state & HTTP_BODY_STARTED) == 0) {
                // Ensure status is written and add content-length
                if ((self.state & HTTP_STATUS_WRITTEN) == 0) {
                    _ = self.writeStatus(.ok);
                }

                // Build content-length header and write CRLF to end headers
                var content_length_buffer: [64]u8 = undefined;
                const content_length_header = std.fmt.bufPrint(&content_length_buffer, "Content-Length: {d}\r\n\r\n", .{data.len}) catch return;

                _ = self.writeEfficiently(content_length_header);
                _ = self.writeEfficiently(data);

                self.state |= HTTP_HEADERS_WRITTEN | HTTP_BODY_STARTED;
            } else {
                // Final chunk in chunked encoding
                _ = try self.write(data);
                _ = try self.write(""); // Terminating chunk
            }
        } else {
            if ((self.state & HTTP_CHUNKED_ENCODING) != 0) {
                // Terminating chunk only
                _ = self.writeEfficiently("0\r\n\r\n");
            } else if ((self.state & HTTP_BODY_STARTED) == 0) {
                // Headers only response - ensure we have status line
                if ((self.state & HTTP_STATUS_WRITTEN) == 0) {
                    _ = self.writeStatus(.ok);
                }
                self.endHeaders();
            }
        }

        self.state |= HTTP_RESPONSE_ENDED;
    }

    // TODO: Implement tryEnd for backpressure handling
    // pub fn tryEnd(self: *HttpResponse, data: []const u8) !bool {
    //     // Should check if socket write buffer has space
    //     // Return false if would block, queue data for later
    //     return false;
    // }
};

// HTTP socket extension data
const HttpSocket = struct {
    response: ?*HttpResponse = null, // TODO: Use for queued writes in backpressure handling

    // Advanced backpressure system (Phase 1 enhancement)
    buffer: backpressure.BackPressure,
    offset: u64 = 0, // Outgoing offset for write tracking

    // Callback functions for backpressure handling (Phase 4)
    on_writable: ?*const fn (*HttpResponse, u64) bool = null,
    on_aborted: ?*const fn (*HttpResponse) void = null,

    // Metrics for timeout and performance tracking
    received_bytes_per_timeout: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) HttpSocket {
        return HttpSocket{
            .buffer = backpressure.BackPressure.init(allocator),
        };
    }

    pub fn deinit(self: *HttpSocket) void {
        self.buffer.deinit();
    }

    /// Get the buffered amount in bytes (effective length)
    pub fn getBufferedAmount(self: *const HttpSocket) u32 {
        return @intCast(self.buffer.length());
    }

    /// Mark response as done and clean up callbacks (following uWebSockets markDone pattern)
    pub fn markDone(self: *HttpSocket) void {
        self.on_aborted = null;
        self.on_writable = null;
        // Clear any pending data
        self.buffer.clear();
        self.offset = 0;
    }
};

// HTTP context extension data
const HttpContext = struct {
    backing_allocator: std.mem.Allocator,
};

// Event loop callbacks (empty implementations for now)
fn onWakeup(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

fn onPre(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

fn onPost(loop: ?*usockets.us_loop_t) callconv(.C) void {
    _ = loop;
}

// Socket event handlers
fn onHttpSocketWritable(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));
    _ = http_socket; // TODO: Use for queued writes in backpressure handling

    // TODO: Implement backpressure handling - should continue writing queued data
    // TODO: This callback is triggered when socket is ready for more data after write() returned false
    // For now, this is just a placeholder

    return socket;
}

fn onHttpSocketClose(socket: ?*usockets.us_socket_t, code: i32, reason: ?*anyopaque) callconv(.C) ?*usockets.us_socket_t {
    _ = code;
    _ = reason;

    // Clean up HttpSocket BackPressure system
    const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, socket)));
    http_socket.markDone();
    http_socket.deinit();

    log.debug("Client disconnected", .{});
    return socket;
}

fn onHttpSocketEnd(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    // HTTP does not support half-closed sockets
    _ = usockets.us_socket_shutdown(SSL, socket);
    return usockets.us_socket_close(SSL, socket, 0, null);
}

fn onHttpSocketData(socket: ?*usockets.us_socket_t, data_ptr: [*c]u8, length: c_int) callconv(.C) ?*usockets.us_socket_t {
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
    const loop_data = getLoopData(loop.?);

    var http_request: parser.HttpRequest = undefined;

    // TODO: Implement proper handling for previous_buffer_len for requests spanning multiple data events.
    // For now, assuming each data event is a new/complete header set or an error.
    // Ensure length is non-negative; c_int can be negative on error from underlying layers, though unlikely here.
    const data_len: usize = @intCast(length);
    const parse_result = parser.parseRequest(&http_request, data_ptr[0..data_len], 0);

    if (parse_result) |consumed_bytes| {
        _ = consumed_bytes; // consumed_bytes might be used later for body processing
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
    usockets.us_socket_timeout(SSL, socket, 30);

    return socket;
}

fn onHttpSocketOpen(socket: ?*usockets.us_socket_t, is_client: i32, ip: [*c]u8, ip_length: i32) callconv(.C) ?*usockets.us_socket_t {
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

fn onHttpSocketTimeout(socket: ?*usockets.us_socket_t) callconv(.C) ?*usockets.us_socket_t {
    // Close idle HTTP sockets
    return usockets.us_socket_close(SSL, socket, 0, null);
}

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Create the event loop with LoopData for corking
    const loop = usockets.us_create_loop(null, onWakeup, onPre, onPost, @sizeOf(LoopData));
    if (loop == null) {
        log.err("Could not create event loop", .{});
        return;
    }
    defer usockets.us_loop_free(loop);

    // Initialize loop data for corking
    const loop_data = getLoopData(loop.?);
    loop_data.* = LoopData{};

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
