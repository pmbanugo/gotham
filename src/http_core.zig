const std = @import("std");
const usockets = @import("c_import.zig").c;
const parser = @import("request_parser.zig");
const backpressure = @import("backpressure.zig");
const http_types = @import("http_types.zig");
const HttpStatus = http_types.HttpStatus;
const ConnectionAction = http_types.ConnectionAction;
const constants = @import("constants.zig");
const loop_context = @import("loop_context.zig");

const SSL = constants.SSL;
const CORK_BUFFER_SIZE = constants.CORK_BUFFER_SIZE;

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

// HttpResponse state flags. Later, it could be split into an enum, and move HTTP_CONNECTION_CLOSE as flag/argument that'll be passed to the end method (or where it is needed).
const HTTP_STATUS_WRITTEN: u8 = 1 << 0;
const HTTP_HEADERS_WRITTEN: u8 = 1 << 1;
const HTTP_BODY_STARTED: u8 = 1 << 2;
const HTTP_RESPONSE_ENDED: u8 = 1 << 3;
const HTTP_CONNECTION_CLOSE: u8 = 1 << 4;
const HTTP_CHUNKED_ENCODING: u8 = 1 << 5;

pub const EndResult = struct { success: bool, has_responded: bool };

pub const HttpResponse = struct {
    socket: *usockets.us_socket_t,
    state: u8 = 0, // state with bit flags

    pub fn create(socket: *usockets.us_socket_t) HttpResponse {
        return HttpResponse{
            .socket = socket,
        };
    }

    /// Register a callback for backpressure handling (Phase 4)
    /// The callback will be invoked when the socket becomes writable again after backpressure.
    ///
    /// Parameters:
    ///   - callback: Function called when socket is writable. Parameters:
    ///     * response: HttpResponse for writing more data
    ///     * offset: Total bytes written so far
    ///   - Returns: true to continue receiving writable events, false to stop
    ///
    /// Example:
    ///   response.onWritable(myWritableHandler);
    pub fn onWritable(self: *HttpResponse, callback: *const fn (*HttpResponse, u64) bool) *HttpResponse {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        http_socket.on_writable = callback;
        return self;
    }

    /// Register a callback for connection abort handling (Phase 4)
    /// The callback will be invoked if the connection is aborted/closed unexpectedly.
    ///
    /// Parameters:
    ///   - callback: Function called when connection is aborted
    ///     * response: HttpResponse (may be in invalid state due to abort)
    ///
    /// Example:
    ///   response.onAborted(myAbortHandler);
    pub fn onAborted(self: *HttpResponse, callback: *const fn (*HttpResponse) void) *HttpResponse {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        http_socket.on_aborted = callback;
        return self;
    }

    /// Get the current write offset (total bytes written) (Phase 4)
    pub fn getWriteOffset(self: *HttpResponse) u64 {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        return http_socket.offset;
    }

    /// Get the amount of data currently buffered due to backpressure (Phase 4)
    pub fn getBufferedAmount(self: *HttpResponse) u32 {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        return http_socket.getBufferedAmount();
    }

    /// Check if this response has backpressure (buffered data waiting to be written) (Phase 4)
    pub fn hasBackpressure(self: *HttpResponse) bool {
        return self.getBufferedAmount() > 0;
    }

    /// Clear the onWritable callback (Phase 4)
    /// Useful when you no longer want to receive writable events
    pub fn clearOnWritable(self: *HttpResponse) *HttpResponse {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        http_socket.on_writable = null;
        return self;
    }

    /// Clear the onAborted callback (Phase 4)
    /// Useful for cleanup when you no longer need abort notifications
    pub fn clearOnAborted(self: *HttpResponse) *HttpResponse {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        http_socket.on_aborted = null;
        return self;
    }

    /// Clear both onWritable and onAborted callbacks (Phase 4)
    /// Convenient method to clear all callback registrations at once
    ///
    /// Example:
    ///   response.clearCallbacks(); // Clears both onWritable and onAborted
    ///   // Equivalent to: response.clearOnWritable().clearOnAborted();
    pub fn clearCallbacks(self: *HttpResponse) *HttpResponse {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        http_socket.on_writable = null;
        http_socket.on_aborted = null;
        return self;
    }

    /// Check if onWritable callback is set
    pub fn hasOnWritable(self: *HttpResponse) bool {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        return http_socket.on_writable != null;
    }

    /// Check if onAborted callback is set (Phase 4)
    pub fn hasOnAborted(self: *HttpResponse) bool {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        return http_socket.on_aborted != null;
    }

    /// Check if this socket is currently waiting for writable events (Phase 4)
    /// Useful for debugging backpressure issues
    pub fn isAwaitingWritable(self: *HttpResponse) bool {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
        return http_socket.awaiting_writable;
    }

    // Cork this socket and execute handler, then uncork
    pub fn cork(self: *HttpResponse, handler: *const fn (*HttpResponse) void) void {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = loop_context.getLoopData(loop.?);

        loop_data.cork(self.socket);
        handler(self);
        loop_data.uncork(self.socket);
    }

    /// Get optimal send buffer strategy following uWebSockets pattern (Phase 2)
    /// Returns buffer and strategy for writing data efficiently
    fn getSendBuffer(self: *HttpResponse, size: usize) !SendBufferResult {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = loop_context.getLoopData(loop.?);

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
        const loop_data = loop_context.getLoopData(loop.?);
        return loop_data.corked_socket == self.socket;
    }

    /// Check if we can cork (cork is available)
    fn canCork(self: *HttpResponse) bool {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = loop_context.getLoopData(loop.?);
        return loop_data.corked_socket == null;
    }

    /// Cork without safety checks (internal use)
    fn corkUnchecked(self: *HttpResponse) void {
        const socket_context = usockets.us_socket_context(SSL, self.socket);
        const loop = usockets.us_socket_context_loop(SSL, socket_context);
        const loop_data = loop_context.getLoopData(loop.?);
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
                const loop_data = loop_context.getLoopData(loop.?);
                loop_data.flushCork();
                return true;
            },
            .needs_drain => {
                // Socket buffer used - attempt to drain immediately
                return self.drainSocketBuffer();
            },
        }
    }

    /// Enhanced socket buffer draining with backpressure detection (Phase 3)
    fn drainSocketBuffer(self: *HttpResponse) bool {
        const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));

        if (http_socket.buffer.isEmpty()) return true;

        const buffer_data = http_socket.buffer.data();
        const result = usockets.us_socket_write(SSL, self.socket, buffer_data.ptr, @intCast(buffer_data.len), 0);

        if (result > 0) {
            // Successfully wrote some data - partial or complete write
            http_socket.buffer.erase(@intCast(result));

            // Update offset for tracking
            http_socket.offset += @intCast(result);

            if (http_socket.buffer.isEmpty()) {
                // All data written successfully - no backpressure
                return true;
            } else {
                // PARTIAL WRITE: Socket kernel buffer is full, can't accept more data right now.
                // This happens under high load when the client isn't reading fast enough.
                // We need to wait for the socket to become writable again (EPOLLOUT/kqueue EVFILT_WRITE).
                // The remaining data stays in our buffer until onHttpSocketWritable is called.
                http_socket.awaiting_writable = self.hasOnWritable();
                return false;
            }
        } else {
            // EAGAIN/EWOULDBLOCK: Socket kernel buffer is full, write would block the thread.
            // This is the non-blocking socket's way of saying "try again later".
            // Instead of blocking the entire event loop, we register for writable events
            // and continue when the kernel signals the socket can accept more data.
            // This allows the server to handle thousands of concurrent connections
            // without blocking on slow clients.
            http_socket.awaiting_writable = self.hasOnWritable();
            // Note: The onHttpSocketWritable handler will:
            // 1. First drain any buffered data from http_socket.buffer
            // 2. Then call user's onWritable callback if set
            // 3. Allow user to write more data in the callback
            // 4. Handle any new backpressure that occurs from user writes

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
            const chunk_size = std.fmt.bufPrint(&chunk_header, "{X}\r\n", .{data.len}) catch return false;

            // Write chunk header
            if (!self.writeEfficiently(chunk_size)) return false;
            // Write chunk data
            if (!self.writeEfficiently(data)) return false;
            // Write chunk trailer
            if (!self.writeEfficiently("\r\n")) return false;
        }

        return true;
    }

    /// Tries to end the response by streaming appropriately sized chunks of body. Use in conjunction with onWritable.
    /// Returns: {success, has_responded}
    /// - success: true if write completed without backpressure
    /// - has_responded: true if response is complete but with partial data written, and backpressure detected.
    ///
    /// Parameters:
    ///   - data: Data to write
    ///   - total_size: Total expected size of the response. Server can optimize based on knowing total size
    pub fn tryEnd(self: *HttpResponse, data: []const u8, total_size: u64) !EndResult {
        return self.internalEnd(data, total_size);
    }

    /// Internal end implementation with optional/required mode for writing data.
    /// Parameters:
    ///   - data: Final data to write before ending response
    ///   - total_size: Total expected size of the response
    fn internalEnd(self: *HttpResponse, data: []const u8, total_size: u64) !EndResult {
        if ((self.state & HTTP_RESPONSE_ENDED) != 0) {
            return .{ .success = true, .has_responded = true };
        }

        var write_success = true;

        if (data.len > 0) {
            if ((self.state & HTTP_BODY_STARTED) == 0) {
                // Ensure status is written and add content-length
                if ((self.state & HTTP_STATUS_WRITTEN) == 0) {
                    _ = self.writeStatus(.ok);
                }

                // Build content-length header and write CRLF to end headers
                var content_length_buffer: [64]u8 = undefined;
                const content_length_header = std.fmt.bufPrint(&content_length_buffer, "Content-Length: {d}\r\n\r\n", .{total_size}) catch {
                    return .{ .success = false, .has_responded = false };
                };

                write_success = self.writeEfficiently(content_length_header);
                if (write_success) {
                    write_success = self.writeEfficiently(data);
                }

                if (write_success) {
                    self.state |= HTTP_HEADERS_WRITTEN | HTTP_BODY_STARTED;
                }
            } else {
                // Chunked encoding path - final chunk
                write_success = try self.write(data);
                if (write_success) {
                    write_success = try self.write(""); // Terminating chunk
                }
            }
        } else {
            if ((self.state & HTTP_CHUNKED_ENCODING) != 0) {
                // Terminating chunk only
                write_success = self.writeEfficiently("0\r\n\r\n");
            } else if ((self.state & HTTP_BODY_STARTED) == 0) {
                // Headers only response - ensure we have status line
                if ((self.state & HTTP_STATUS_WRITTEN) == 0) {
                    _ = self.writeStatus(.ok);
                }
                self.endHeaders();
            }
        }

        // Mark response as ended if write was successful
        if (write_success) {
            self.state |= HTTP_RESPONSE_ENDED;

            // Mark the socket as done to prevent further writes
            const http_socket: *HttpSocket = @ptrCast(@alignCast(usockets.us_socket_ext(SSL, self.socket)));
            http_socket.markDone();

            switch (http_socket.connection) {
                .KeepAlive => {
                    // Don't close, but reset timeout for next request
                    _ = usockets.us_socket_timeout(SSL, self.socket, 30);
                },
                .Close => {
                    // Explicitly close the connection if keep-alive is false
                    _ = usockets.us_socket_close(SSL, self.socket, 0, null);
                },
            }
        }

        return .{ .success = write_success, .has_responded = write_success };
    }

    /// Writes data and ends the response
    pub fn end(self: *HttpResponse, data: []const u8) !void {
        _ = try self.internalEnd(data, data.len);
    }
};

// HTTP socket extension data
pub const HttpSocket = struct {
    // Backpressure state tracking
    awaiting_writable: bool = false,
    connection: ConnectionAction = .KeepAlive, // Default to keep-alive for HTTP/1.1

    // Advanced backpressure system (Phase 1 enhancement)
    buffer: backpressure.BackPressure,
    offset: u64 = 0, // Outgoing offset for write tracking

    // Callback functions for backpressure handling (Phase 4)
    on_writable: ?*const fn (*HttpResponse, u64) bool = null,
    on_aborted: ?*const fn (*HttpResponse) void = null,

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
        self.awaiting_writable = false;
        // Clear any pending data
        self.buffer.clear();
        self.offset = 0;
    }
};
