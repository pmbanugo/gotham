const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const http_types = @import("http_types.zig");
const async_socket = @import("async_socket.zig");
const http_response_data = @import("http_response_data.zig");
const loop_context = @import("loop_context.zig");

const log = std.log.scoped(.gotham);

// Pre-defined status constants to use with writeStatus
pub const HTTP_200_OK = "200 OK";

// Equivalent to uWS C++: struct HttpResponse : public AsyncSocket<SSL>
/// An HttpResponse is the channel on which you send back a response
pub fn HttpResponse(comptime SSL: bool) type {
    return struct {
        const Self = @This();
        const AsyncSocket_Type = async_socket.AsyncSocket(SSL);
        const HttpResponseData_Type = http_response_data.HttpResponseData(SSL);

        // AsyncSocket via composition
        async_socket: AsyncSocket_Type,

        pub fn init(socket: *c.us_socket_t) Self {
            return Self{
                .async_socket = AsyncSocket_Type.init(socket),
            };
        }

        /// Get the HttpResponseData for this response (equivalent to getHttpResponseData in uWS)
        fn getHttpResponseData(self: *const Self) ?*HttpResponseData_Type {
            // Get the socket's extension data and validate before casting
            const socket_ext = c.us_socket_ext(constants.sslParam(SSL), self.async_socket.socket);
            if (socket_ext == null) {
                log.err("Socket extension is null when accessing HttpResponseData", .{});
                return null;
            }
            return @ptrCast(@alignCast(socket_ext));
        }

        /// Write an unsigned 32-bit integer in hex
        fn writeUnsignedHex(self: *Self, value: u32) void {
            var buf: [8]u8 = undefined;
            const length = std.fmt.formatIntBuf(buf[0..], value, 16, .lower, .{});

            // For now we do this copy
            _ = self.async_socket.write(buf[0..length], false, 0);
        }

        /// Write an unsigned 64-bit integer
        fn writeUnsigned64(self: *Self, value: u64) void {
            var buf: [20]u8 = undefined;
            const length = std.fmt.formatIntBuf(buf[0..], value, 10, .lower, .{});

            // For now we do this copy
            _ = self.async_socket.write(buf[0..length], false, 0);
        }

        /// Called only once per request
        fn writeMark(self: *Self) void {
            // Date is always written (get from loop context like uWebSockets)
            const loop_ctx = self.async_socket.getLoopContext();
            _ = self.writeHeader("Date", loop_ctx.getDate());

            // Much like uWebSockets UWS_HTTPRESPONSE_NO_WRITEMARK
            // If I decide I don't want it, and LoopContext.no_mark isn't used anywhere else, I can remove that field and this code.
            // TODO: use Zig build option to determine this, and remove the field from struct
            if (!loop_ctx.no_mark) {
                // Write the server header
                _ = self.writeHeader("Server", "Gotham");
            }
        }

        pub fn writeStatus(self: *Self, status: []const u8) *Self {
            log.debug("writeStatus() called with status: '{s}'", .{status});

            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot write status - HttpResponseData is null", .{});
                return self;
            };

            // Do not allow writing more than one status
            if (http_response_data_ptr.state.status_called) {
                log.debug("writeStatus called but status already written, ignoring", .{});
                return self;
            }

            // Update status
            http_response_data_ptr.state.status_called = true;

            log.debug("Writing HTTP status line: 'HTTP/1.1 {s}'", .{status});
            _ = self.async_socket.write("HTTP/1.1 ", false, 0);
            _ = self.async_socket.write(status, false, 0);
            _ = self.async_socket.write("\r\n", false, 0);

            return self;
        }

        /// Write an HTTP header with string value
        pub fn writeHeader(self: *Self, key: []const u8, value: []const u8) *Self {
            _ = self.writeStatus(HTTP_200_OK);

            log.debug("Writing header: '{s}: {s}'", .{ key, value });
            _ = self.async_socket.write(key, false, 0);
            _ = self.async_socket.write(": ", false, 0);
            _ = self.async_socket.write(value, false, 0);
            _ = self.async_socket.write("\r\n", false, 0);

            return self;
        }

        /// Write an HTTP header with unsigned int value
        pub fn writeHeaderInt(self: *Self, key: []const u8, value: u64) *Self {
            _ = self.writeStatus(HTTP_200_OK);

            _ = self.async_socket.write(key, false, 0);
            _ = self.async_socket.write(": ", false, 0);
            self.writeUnsigned64(value);
            _ = self.async_socket.write("\r\n", false, 0);

            return self;
        }

        /// Write parts of the response in chunking fashion
        /// Returns false if failed to write (backpressure), true otherwise
        pub fn write(self: *Self, data: []const u8) bool {
            _ = self.writeStatus(HTTP_200_OK);

            // Do not allow sending 0 chunks, they mark end of response
            if (data.len == 0) {
                return true;
            }

            const response_data = self.getHttpResponseData() orelse {
                log.err("Cannot write data - HttpResponseData is null", .{});
                return false;
            };

            if (!response_data.state.write_called) {
                // Write mark on first call to write
                self.writeMark();

                _ = self.writeHeader("Transfer-Encoding", "chunked");
                _ = self.async_socket.write("\r\n", false, 0); // End headers before first chunk
                response_data.state.write_called = true;
            }

            // Write chunk size in hex, then CRLF, then data
            self.writeUnsignedHex(@intCast(data.len));
            _ = self.async_socket.write("\r\n", false, 0);

            const write_result = self.async_socket.write(data, false, 0);

            // Write CRLF after chunk data
            _ = self.async_socket.write("\r\n", false, 0);

            if (write_result.failed) {
                // Set timeout on failure
                c.us_socket_timeout(constants.sslParam(SSL), self.async_socket.socket, constants.HTTP_TIMEOUT_S);
            }

            // If we did not fail the write, accept more
            return !write_result.failed;
        }

        /// the core of response handling
        /// Returns true on success, indicating that it might be feasible to write more data.
        /// Will start timeout if stream reaches totalSize or write failure.
        fn internalEnd(self: *Self, data: []const u8, total_size: usize, optional: bool, should_flush: bool, close_connection: bool) bool {
            // Write status if not already done
            _ = self.writeStatus(HTTP_200_OK);

            // If no total size given then assume this chunk is everything
            const computed_total_size = if (total_size == 0) data.len else total_size;

            const response_data = self.getHttpResponseData() orelse {
                log.err("Cannot end response - HttpResponseData is null", .{});
                return false;
            };

            // In some cases, such as when refusing huge data we want to close the connection when drained
            if (close_connection) {
                // HTTP 1.1 must send this back unless the client already sent it to us.
                // It is a connection close when either of the two parties say so but the
                // one party must tell the other one so.
                // This check also serves to limit writing the header only once.
                if (!response_data.state.connection_close) {
                    _ = self.writeHeader("Connection", "close");
                }
                response_data.state.connection_close = true;
            }

            if (response_data.state.write_called) {
                // We are in chunked mode

                // Do not allow sending 0 chunk here
                if (data.len > 0) {
                    self.writeUnsignedHex(@intCast(data.len));
                    _ = self.async_socket.write("\r\n", false, 0);

                    // Ignoring optional for now
                    _ = self.async_socket.write(data, false, 0);
                    _ = self.async_socket.write("\r\n", false, 0);
                }

                // Terminating 0 chunk
                _ = self.async_socket.write("0\r\n\r\n", false, 0);

                response_data.markDone();

                // Check if we should close this socket
                if (!self.async_socket.isCorked() and
                    response_data.state.connection_close and
                    !response_data.state.response_pending and
                    self.async_socket.getBufferedAmount() == 0)
                {
                    self.async_socket.shutdown();
                    // Force close after sending FIN to prevent clients from sending more data
                    _ = self.async_socket.close();
                    return true;
                }

                // tryEnd can never fail when in chunked mode, since we do not have tryWrite (yet), only write
                c.us_socket_timeout(constants.sslParam(SSL), self.async_socket.socket, constants.HTTP_TIMEOUT_S);
                return true;
            } else {
                // Write content-length on first call
                if (!response_data.state.end_called) {
                    self.writeMark();

                    // Write Content-Length for pipeline compatibility
                    _ = self.async_socket.write("Content-Length: ", false, 0);
                    self.writeUnsigned64(computed_total_size);
                    _ = self.async_socket.write("\r\n\r\n", false, 0);

                    response_data.state.end_called = true;
                }

                // Even if we supply no new data to write, its failed boolean is useful to know
                // if it failed to drain any prior failed header writes

                // Write as much as possible without causing backpressure
                var written: usize = 0;
                var failed = false;
                while (written < data.len and !failed) {
                    // uSockets only deals with int sizes, so pass chunks of max signed int size
                    const chunk_size = @min(data.len - written, std.math.maxInt(i32));
                    const write_result = self.async_socket.write(data[written .. written + chunk_size], optional, 0);

                    written += @intCast(write_result.written);
                    // written += @as(usize, @intCast(write_result.written));
                    failed = write_result.failed;
                }

                response_data.offset += written;

                // Success is when we wrote the entire thing without any failures
                const success = written == data.len and !failed;

                // If we are now at the end, start a timeout. Also start a timeout if we failed.
                if (!success or response_data.offset == computed_total_size) {
                    self.async_socket.timeout(constants.HTTP_TIMEOUT_S);
                }

                // Remove onAborted, onWritable function and mark done if we reach the end, or if we were given no data (faked size like in HEAD response)
                // TODO: Should probably separate endWithoutBody and tryEnd with fake length into two separate calls with a boolean that explicitly marks isHeadOnly, which could improve this part of the code?
                if (response_data.offset == computed_total_size or data.len == 0) {
                    response_data.markDone();

                    // Pipeline batching: flush if this is the last response in batch
                    if (should_flush) {
                        self.async_socket.flush();
                        log.debug("Flushed pipeline batch to network", .{});
                    }

                    // Check if we should close this socket
                    if (!self.async_socket.isCorked() and
                        response_data.state.connection_close and
                        !response_data.state.response_pending and
                        self.async_socket.getBufferedAmount() == 0)
                    {
                        self.async_socket.shutdown();
                        // Force close after sending FIN to prevent clients from sending more data
                        _ = self.async_socket.close();
                    }
                }

                return success;
            }
        }

        /// End the response with an optional data chunk
        pub fn end(self: *Self, data: []const u8, close_connection: bool) void {
            log.debug("end() called with data: '{s}', close_connection: {}", .{ data, close_connection });

            // Check if we have pipeline requests pending to optimize batching
            const should_flush = blk: {
                const response_data = self.getHttpResponseData() orelse break :blk true;
                // Flush if no more pipeline requests, or if connection will close
                break :blk !response_data.hasPipelineRequests() or close_connection;
            };

            _ = self.internalEnd(data, data.len, false, should_flush, close_connection);

            // If we didn't flush above but finished the response, the pipeline will handle flushing
            if (!should_flush) {
                log.debug("Response batched for pipeline - deferring flush", .{});
            }
        }

        /// Try and end the response. Returns [ok, hasResponded]
        /// Starts a timeout in some cases. Returns success and completion status
        pub fn tryEnd(self: *Self, data: []const u8, total_size: usize, close_connection: bool) struct { ok: bool, has_responded: bool } {
            // tryEnd always flushes since it's not part of pipeline batching
            const ok = self.internalEnd(data, total_size, true, true, close_connection);
            return .{ .ok = ok, .has_responded = self.hasResponded() };
        }

        /// End without a body (no content-length)
        pub fn endWithoutBody(self: *Self, close_connection: bool) void {
            // Always flush for non-content-length responses
            _ = self.internalEnd(&[_]u8{}, 0, false, true, close_connection);
        }

        /// End without a body and a spoofed content-length
        pub fn endWithoutBodySpoofed(self: *Self, content_length: usize, close_connection: bool) void {
            // Always flush for spoofed responses
            _ = self.internalEnd(&[_]u8{}, content_length, false, true, close_connection);

            // the uWS API has one endWithoutBody that takes optional content_length. The API is cleaner if it's separated into two methods. The code comment below mimics the uWS code but commented out to keep in my why I did this anyway.
            // if (reported_content_length) |length| {
            //     _ = self.internalEnd(&[_]u8{}, length, false, true, close_connection);
            // } else {
            //     _ = self.internalEnd(&[_]u8{}, 0, false, false, close_connection);
            // }
        }

        /// Write 100 Continue, can be done any amount of times
        pub fn writeContinue(self: *Self) *Self {
            _ = self.async_socket.write("HTTP/1.1 100 Continue\r\n\r\n", false, 0);
            return self;
        }

        /// Get the current byte write offset for this Http response
        pub fn getWriteOffset(self: *const Self) usize {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot get write offset - HttpResponseData is null", .{});
                return 0;
            };
            return http_response_data_ptr.offset;
        }

        /// If you are messing around with sendfile you might want to override the offset (matching uWebSockets)
        pub fn overrideWriteOffset(self: *Self, offset: usize) *Self {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot override write offset - HttpResponseData is null", .{});
                return self;
            };
            http_response_data_ptr.offset = offset;
            return self;
        }

        /// Cork the response if possible. Leaves already corked socket be.
        /// This integrates with the loop cork buffer for efficient batched writing
        pub fn cork(self: *Self, handler: *const fn (*Self) void) *Self {
            if (!self.async_socket.isCorked() and self.async_socket.canCork()) {
                const loop_ctx = self.async_socket.getLoopContext();
                std.log.info("CORK: Starting cork operation", .{});
                self.async_socket.cork();
                std.log.info("CORK: Socket corked, calling handler", .{});
                handler(self);
                std.log.info("CORK: Handler completed", .{});

                // If nobody is corked, it means most probably that large amounts of data has
                // been written and the cork buffer has already been sent off and uncorked.
                // We are done here, if that is the case.
                if (loop_ctx.corked_socket == null) {
                    std.log.info("CORK: Socket already uncorked, returning", .{});
                    return self;
                }

                std.log.info("CORK: Calling uncork", .{});
                // Timeout on uncork failure, since most writes will succeed while corked
                const uncork_result = self.async_socket.uncork(&[_]u8{}, false);

                // const new_corked_socket = loop_ctx.corked_socket;
                //
                // TODO(INFO): This was done to experiment with matching uWebSockets exactly, but we don't have a WebSocket upgrade yet (because I chose not to implement it YET). Therefore, this code is not actually used and is commented out.
                // https://github.com/uNetworking/uWebSockets/blob/65f0af84fd0a43d8fb71574ae89f4155bd15be8b/src/HttpResponse.h#L524
                //
                // If we are no longer an HTTP socket then early return the current "self".
                // if (self.async_socket.socket != new_corked_socket) {
                //     return self;
                // }

                if (uncork_result.failed) {
                    // This behavior should equal the behavior in HttpContext when uncorking fails
                    self.async_socket.timeout(constants.HTTP_TIMEOUT_S);
                }

                // If we have no backbuffer and we are connection close and we responded fully then close
                if (self.getHttpResponseData()) |http_response_data_ptr| {
                    if (http_response_data_ptr.state.connection_close) {
                        if (!http_response_data_ptr.state.response_pending) {
                            if (self.async_socket.getBufferedAmount() == 0) {
                                self.async_socket.shutdown();
                                // We need to force close after sending FIN since we want to hinder
                                // clients from keeping to send their huge data
                                _ = self.async_socket.close();
                            }
                        }
                    }
                } else {
                    log.err("Cannot check connection close status - HttpResponseData is null", .{});
                }
            } else {
                // We are already corked or can't cork, so let's just call the handler
                handler(self);
            }

            return self;
        }

        /// Attach handler for writable HTTP response
        pub fn onWritable(self: *Self, handler: http_response_data.OnWritableFn) *Self {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot attach onWritable handler - HttpResponseData is null", .{});
                return self;
            };
            http_response_data_ptr.on_writable = handler;
            return self;
        }

        /// Attach handler for aborted HTTP request
        pub fn onAborted(self: *Self, handler: http_response_data.OnAbortedFn) *Self {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot attach onAborted handler - HttpResponseData is null", .{});
                return self;
            };
            http_response_data_ptr.on_aborted = handler;
            return self;
        }

        /// Attach a read handler for data sent
        pub fn onData(self: *Self, handler: http_response_data.OnDataFn) void {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot attach onData handler - HttpResponseData is null", .{});
                return;
            };
            http_response_data_ptr.in_stream = handler;

            // Always reset this counter here
            http_response_data_ptr.received_bytes_per_timeout = 0;
        }

        /// Check if we have fully responded and are ready for another request
        pub fn hasResponded(self: *const Self) bool {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot check response status - HttpResponseData is null", .{});
                return true; // Assume responded to prevent further operations
            };
            return !http_response_data_ptr.state.response_pending;
        }

        /// Immediately terminate this Http response
        pub fn close(self: *Self) void {
            _ = self.async_socket.close();
        }

        // /// Perhaps a better abort than the above `close()`, if but a few more function calls just to abruptly close the socket.
        // pub fn abort(self: *Self) void {
        //     const http_response_data_ptr = self.getHttpResponseData();

        //     // Mark as aborted
        //     http_response_data_ptr.markDone();
        //     http_response_data_ptr.state.connection_close = true;

        //     // Call abort handler if set
        //     if (http_response_data_ptr.on_aborted) |handler| {
        //         handler();
        //     }

        //     // Force close the socket
        //     _ = self.async_socket.close();
        // }

        // See AsyncSocket - delegate to async_socket
        /// Get remote IP address as binary data
        pub fn getRemoteAddress(self: *const Self) []const u8 {
            return self.async_socket.getRemoteAddress();
        }

        /// Get remote IP address as text
        pub fn getRemoteAddressAsText(self: *const Self) []const u8 {
            return self.async_socket.getRemoteAddressAsText();
        }

        /// Get native handle (SSL pointer or FD)
        pub fn getNativeHandle(self: *const Self) c_int {
            return self.async_socket.getNativeHandle();
        }

        /// Send a JSON response with proper headers (convenience method)
        pub fn json(self: *Self, json_data: []const u8) void {
            _ = self.writeStatus(http_types.HttpStatus.ok.toCode())
                .writeHeader("Content-Type", constants.MIME_TYPE.APPLICATION_JSON)
                .writeHeader("Cache-Control", "no-cache");
            self.end(json_data);
        }

        /// Send an HTML response with proper headers (convenience method)
        pub fn html(self: *Self, html_data: []const u8) void {
            _ = self.writeStatus(HTTP_200_OK)
                .writeHeader("Content-Type", constants.MIME_TYPE.TEXT_HTML);
            self.end(html_data);
        }

        /// Send a plain text response (convenience method)
        pub fn text(self: *Self, text_data: []const u8) void {
            _ = self.writeStatus(HTTP_200_OK)
                .writeHeader("Content-Type", constants.MIME_TYPE.TEXT_PLAIN);
            self.end(text_data);
        }

        /// Send a redirect response (convenience method)
        pub fn redirect(self: *Self, location: []const u8, permanent: bool) void {
            const status = if (permanent)
                http_types.HttpStatus.moved_permanently.toCode()
            else
                http_types.HttpStatus.found.toCode();
            _ = self.writeStatus(status)
                .writeHeader("Location", location);
            self.endWithoutBody(null, false);
        }

        /// Send an error response with status and message (convenience method)
        pub fn sendError(self: *Self, status: http_types.HttpStatus, message: []const u8) void {
            _ = self.writeStatus(status.toCode())
                .writeHeader("Content-Type", constants.MIME_TYPE.TEXT_PLAIN);
            self.end(message);
        }

        // /// Get local address for this connection
        // pub fn getLocalAddress(self: *const Self) []const u8 {
        //     return self.async_socket.getLocalAddress();
        // }

        // /// Get local address as text
        // pub fn getLocalAddressAsText(self: *const Self) []const u8 {
        //     return self.async_socket.getLocalAddressAsText();
        // }

        /// Experimental! Throttle reads and writes (matching uWebSockets - pause())
        pub fn pauseSocket(self: *Self) *Self {
            self.async_socket.pauseSocket();
            return self;
        }

        /// Experimental! Resume reads and writes (matching uWebSockets - resume())
        pub fn resumeSocket(self: *Self) *Self {
            self.async_socket.resumeSocket();
            return self;
        }

        /// Set socket timeout to specific value
        /// Functional but exposed as experimental public API
        pub fn setTimeout(self: *Self, seconds: u32) *Self {
            self.async_socket.timeout(seconds);
            return self;
        }

        /// Clear connection timeout (disable timeout)
        pub fn clearTimeout(self: *Self) *Self {
            self.async_socket.clearTimeout();
            return self;
        }

        /// Check if socket is closed
        pub fn isClosed(self: *const Self) bool {
            return !self.async_socket.isClosed();
        }

        /// Get current HTTP response state for debugging (Zig-specific helper)
        pub fn getState(self: *const Self) http_response_data.ResponseStateFlags {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot get response state - HttpResponseData is null", .{});
                // Return a safe default state
                return http_response_data.ResponseStateFlags{};
            };
            return http_response_data_ptr.state;
        }

        /// Check if currently in chunked transfer mode (Zig-specific debug helper)
        pub fn isChunked(self: *const Self) bool {
            const http_response_data_ptr = self.getHttpResponseData() orelse {
                log.err("Cannot check chunked status - HttpResponseData is null", .{});
                return false;
            };
            return http_response_data_ptr.state.write_called;
        }
    };
}

// Type aliases for common SSL/non-SSL variants
pub const SSLHttpResponse = HttpResponse(true);
pub const PlainHttpResponse = HttpResponse(false);
