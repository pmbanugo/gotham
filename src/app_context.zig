//! AppContext - HTTP server context for handling requests
//!
//! This is equivalent to HttpContext in uWebSockets, managing the HTTP server
//! socket context and routing incoming requests to handlers.

const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const loop_module = @import("loop.zig");
const async_socket = @import("async_socket.zig");
const async_socket_data = @import("async_socket_data.zig");
const http_response = @import("http_response.zig");
const http_response_data = @import("http_response_data.zig");
const http_request = @import("http_request.zig");
const http_parser = @import("http_parser.zig");
const HttpRequest = http_request.HttpRequest;

const log = std.log.scoped(.gotham_lib);

/// Request handler function type
pub fn RequestHandler(comptime SSL: bool) type {
    return *const fn (*anyopaque, *http_response.HttpResponse(SSL), *HttpRequest) void;
}

/// Listen socket options
pub const SocketContextOptions = struct {
    key_file_name: ?[]const u8 = null,
    cert_file_name: ?[]const u8 = null,
    passphrase: ?[]const u8 = null,
    dh_params_file_name: ?[]const u8 = null,
    ca_file_name: ?[]const u8 = null,
    ssl_ciphers: ?[]const u8 = null,
    ssl_prefer_low_memory_usage: i32 = 0,

    /// Convert to uSockets options
    pub fn toUSockets(self: SocketContextOptions) c.us_socket_context_options_t {
        return c.us_socket_context_options_t{
            .key_file_name = if (self.key_file_name) |k| k.ptr else null,
            .cert_file_name = if (self.cert_file_name) |c_file| c_file.ptr else null,
            .passphrase = if (self.passphrase) |p| p.ptr else null,
            .dh_params_file_name = if (self.dh_params_file_name) |dh| dh.ptr else null,
            .ca_file_name = if (self.ca_file_name) |ca| ca.ptr else null,
            .ssl_ciphers = if (self.ssl_ciphers) |ciphers| ciphers.ptr else null,
            .ssl_prefer_low_memory_usage = self.ssl_prefer_low_memory_usage,
        };
    }
};

/// Socket context options (mirroring what's needed for uSockets)
// pub const SocketContextOptions = struct {
//     key_file_name: ?[]const u8 = null,
//     cert_file_name: ?[]const u8 = null,
//     passphrase: ?[]const u8 = null,
//     dh_params_file_name: ?[]const u8 = null,
//     ca_file_name: ?[]const u8 = null,
//     ssl_ciphers: ?[]const u8 = null,
//     ssl_prefer_low_memory_usage: i32 = 0,
// };

/// HTTP server context - manages socket context and request routing
pub fn AppContext(comptime SSL: bool) type {
    return struct {
        const Self = @This();
        const HttpResponse_Type = http_response.HttpResponse(SSL);
        const HttpResponseData_Type = http_response_data.HttpResponseData(SSL);

        // Core uSockets context
        socket_context: *c.us_socket_context_t,
        allocator: std.mem.Allocator,

        // Request routing
        app_ptr: ?*anyopaque = null,
        request_handler: ?RequestHandler(SSL) = null,

        /// Create new AppContext instance
        pub fn create(allocator: std.mem.Allocator, options: SocketContextOptions) !*Self {
            // Create uSockets options
            const us_options = c.us_socket_context_options_t{
                .key_file_name = if (options.key_file_name) |k| k.ptr else null,
                .cert_file_name = if (options.cert_file_name) |cert| cert.ptr else null,
                .passphrase = if (options.passphrase) |pass| pass.ptr else null,
                .dh_params_file_name = if (options.dh_params_file_name) |dh| dh.ptr else null,
                .ca_file_name = if (options.ca_file_name) |ca| ca.ptr else null,
                .ssl_ciphers = if (options.ssl_ciphers) |ciphers| ciphers.ptr else null,
                .ssl_prefer_low_memory_usage = options.ssl_prefer_low_memory_usage,
            };

            // Get the current loop
            const current_loop = try loop_module.Loop.get(null, allocator);

            // Create socket context
            const socket_context = c.us_create_socket_context(constants.sslParam(SSL), current_loop.us_loop, @sizeOf(Self), us_options);

            if (socket_context == null) {
                return error.FailedToCreateSocketContext;
            }

            // Initialize AppContext in the socket context's extension area
            const self: *Self = @ptrCast(@alignCast(c.us_socket_context_ext(constants.sslParam(SSL), socket_context)));
            self.* = Self{
                .socket_context = socket_context.?,
                .allocator = allocator,
            };

            // Set up socket event handlers
            c.us_socket_context_on_open(constants.sslParam(SSL), socket_context, onSocketOpen);
            c.us_socket_context_on_data(constants.sslParam(SSL), socket_context, onSocketData);
            c.us_socket_context_on_close(constants.sslParam(SSL), socket_context, onSocketClose);
            c.us_socket_context_on_end(constants.sslParam(SSL), socket_context, onSocketEnd);
            c.us_socket_context_on_writable(constants.sslParam(SSL), socket_context, onSocketWritable);
            c.us_socket_context_on_timeout(constants.sslParam(SSL), socket_context, onSocketTimeout);

            return self;
        }

        /// Free the AppContext and its resources
        pub fn free(self: *Self) void {
            c.us_socket_context_free(constants.sslParam(SSL), self.socket_context);
        }

        /// Set the request handler for this context
        pub fn setRequestHandler(self: *Self, app_ptr: *anyopaque, handler: RequestHandler(SSL)) !void {
            self.app_ptr = app_ptr;
            self.request_handler = handler;
        }

        /// Start listening on specified host and port
        pub fn listen(self: *Self, host: ?[]const u8, port: u16) ?*c.us_listen_socket_t {
            const host_ptr = if (host) |h| h.ptr else null;

            return c.us_socket_context_listen(
                constants.sslParam(SSL),
                self.socket_context,
                host_ptr,
                port,
                0, // options
                @sizeOf(http_response_data.HttpResponseData(SSL)), // size of extension data
            );
        }

        /// Close all sockets in this context
        pub fn close(self: *Self) void {
            c.us_socket_context_close(constants.sslParam(SSL), self.socket_context);
        }

        /// Socket open handler
        fn onSocketOpen(socket: ?*c.us_socket_t, is_client: c_int, ip: [*c]u8, ip_length: c_int) callconv(.C) ?*c.us_socket_t {
            _ = is_client;
            _ = ip;
            _ = ip_length;

            if (socket == null) return null;

            log.debug("Socket opened", .{});

            // Get the AppContext from the socket context extension to access the allocator
            const socket_context = c.us_socket_context(constants.sslParam(SSL), socket);
            if (socket_context == null) {
                log.err("Socket context is null in onSocketOpen", .{});
                return null;
            }

            // Validate socket context extension before casting
            const socket_context_ext = c.us_socket_context_ext(constants.sslParam(SSL), socket_context);
            if (socket_context_ext == null) {
                log.err("Socket context extension is null in onSocketOpen", .{});
                return null;
            }

            const self: *Self = @ptrCast(@alignCast(socket_context_ext));

            // Validate socket extension before initializing HttpResponseData
            const socket_ext = c.us_socket_ext(constants.sslParam(SSL), socket);
            if (socket_ext == null) {
                log.err("Socket extension is null in onSocketOpen", .{});
                return null;
            }

            const http_response_data_ptr: *HttpResponseData_Type = @ptrCast(@alignCast(socket_ext));

            // Initialize the HttpResponseData structure using the proper allocator from AppContext
            http_response_data_ptr.* = HttpResponseData_Type.init(self.allocator);

            // Set initial timeout for new connections (matching uWebSockets HTTP_IDLE_TIMEOUT_S)
            c.us_socket_timeout(constants.sslParam(SSL), socket, constants.HTTP_IDLE_TIMEOUT_S);

            return socket;
        }

        /// Parse multiple HTTP requests from buffer (pipeline support)
        fn parseMultipleRequests(
            self: *Self,
            buffer: []const u8,
            http_response_data_ptr: *HttpResponseData_Type,
            request_allocator: std.mem.Allocator,
        ) !struct {
            first_request: ?http_request.HttpRequest,
            pipeline_requests: u32,
            remaining_buffer: []const u8,
        } {
            log.debug("parseMultipleRequests called with buffer length: {}", .{buffer.len});

            // Use the new unified HTTP parser
            var parse_results = http_parser.HttpParser.parsePipelined(
                self.allocator,
                request_allocator,
                buffer,
                http_response_data_ptr.pipeline_max_depth,
            ) catch |err| {
                return err;
            };
            defer parse_results.deinit(); // Clean up pipeline requests on error

            // Add pipeline requests to the queue if pipelining is safe
            var added_count: u32 = 0;
            if (http_response_data_ptr.isPipelineSafe()) {
                log.debug("Adding {} pipeline requests to queue", .{parse_results.pipeline_requests.len});

                for (parse_results.pipeline_requests) |pipeline_req| {
                    const added = http_response_data_ptr.addToPipeline(self.allocator, pipeline_req) catch |err| {
                        log.err("Failed to add request to pipeline: {}", .{err});
                        // Clean up remaining requests
                        var cleanup_req = pipeline_req;
                        cleanup_req.deinit();
                        break;
                    };

                    if (added) {
                        added_count += 1;
                    } else {
                        // Pipeline full - clean up this request and stop adding more
                        var cleanup_req = pipeline_req;
                        cleanup_req.deinit();
                        log.debug("Pipeline full, stopped adding requests", .{});
                        break;
                    }
                }
            } else {
                log.debug("Pipeline not safe, cleaning up {} requests", .{parse_results.pipeline_requests.len});
                // Clean up all pipeline requests since we can't use them
                for (parse_results.pipeline_requests) |pipeline_req| {
                    var cleanup_req = pipeline_req;
                    cleanup_req.deinit();
                }
            }

            // Prevent double cleanup by clearing the slice
            // (we've already handled all requests above)
            parse_results.pipeline_requests = &[_]http_response_data.PipelineRequest{};

            return .{
                .first_request = parse_results.first_request,
                .pipeline_requests = added_count,
                .remaining_buffer = parse_results.remaining_buffer,
            };
        }

        /// Socket data handler - this is where HTTP parsing happens
        fn onSocketData(socket: ?*c.us_socket_t, data: [*c]u8, length: c_int) callconv(.C) ?*c.us_socket_t {
            if (socket == null or data == null or length <= 0) return socket;

            // Get the context from the socket
            const socket_context = c.us_socket_context(constants.sslParam(SSL), socket);
            if (socket_context == null) {
                log.err("Socket context is null in onSocketData", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            }

            const socket_context_ext = c.us_socket_context_ext(constants.sslParam(SSL), socket_context);
            if (socket_context_ext == null) {
                log.err("Socket context extension is null in onSocketData", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            }

            const self: *Self = @ptrCast(@alignCast(socket_context_ext));

            // Get HttpResponseData from socket extension
            const socket_ext = c.us_socket_ext(constants.sslParam(SSL), socket);
            if (socket_ext == null) {
                log.err("Socket extension is null in onSocketData", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            }

            const http_response_data_ptr: *HttpResponseData_Type = @ptrCast(@alignCast(socket_ext));

            // Convert length to usize for safety
            const data_length: usize = @intCast(length);
            const data_slice: []const u8 = data[0..data_length];

            // Track received bytes for abuse detection
            http_response_data_ptr.trackReceivedBytes(data_length);

            // Check for connection abuse patterns before processing
            if (http_response_data_ptr.shouldCloseConnection()) {
                log.warn("Closing connection due to abuse patterns detected", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            }

            // Check if we have an active data stream handler (for request body streaming)
            if (http_response_data_ptr.in_stream) |data_handler| {
                // THROUGHPUT PROTECTION: Track received bytes for slow loris protection
                http_response_data_ptr.received_bytes_per_timeout += @intCast(data_length);

                // Call the user's data handler
                const is_last = false; // We don't know if this is the last chunk in this context
                data_handler(data_slice, is_last);

                // Only reset timeout if we've received sufficient data (slow loris protection)
                const min_bytes_required = constants.HTTP_RECEIVE_THROUGHPUT_BYTES * constants.HTTP_IDLE_TIMEOUT_S;
                if (http_response_data_ptr.received_bytes_per_timeout >= min_bytes_required) {
                    // Reset timeout and counter when sufficient throughput is achieved
                    c.us_socket_timeout(constants.sslParam(SSL), socket, constants.HTTP_IDLE_TIMEOUT_S);
                    http_response_data_ptr.received_bytes_per_timeout = 0;
                }

                return socket;
            }

            // Check if we're already processing a request (prevent async pipelining like uWebSockets)
            if (http_response_data_ptr.state.response_pending) {
                log.warn("Closing connection due to async pipelining attempt", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            }

            // Reset timeout when processing new request (matching uWebSockets behavior)
            c.us_socket_timeout(constants.sslParam(SSL), socket, 0);

            // Reset HttpResponseData for new request (matching uWebSockets state reset)
            http_response_data_ptr.resetForNewRequest();

            // Initialize request arena for memory safety
            http_response_data_ptr.initRequestArena(self.allocator) catch {
                log.err("Failed to initialize request arena", .{});
                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
            };

            const request_allocator = http_response_data_ptr.getRequestAllocator().?;

            // Handle partial requests - accumulate data if needed
            const parsing_buffer = blk: {
                if (http_response_data_ptr.partial_buffer) |*partial| {
                    // We have accumulated partial data, append new data
                    partial.appendSlice(data_slice) catch {
                        log.err("Failed to append to partial buffer", .{});
                        return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                    };
                    break :blk partial.items;
                } else {
                    // First attempt - use incoming data directly
                    break :blk data_slice;
                }
            };

            // Parse HTTP request(s) with pipeline support
            const parse_results = self.parseMultipleRequests(parsing_buffer, http_response_data_ptr, request_allocator) catch |err| {
                switch (err) {
                    http_request.ParseError.PartialRequest => {
                        // Initialize partial buffer if needed
                        if (http_response_data_ptr.partial_buffer == null) {
                            http_response_data_ptr.partial_buffer = std.ArrayList(u8).init(self.allocator);
                            // Start timing for partial request accumulation
                            http_response_data_ptr.startPartialRequestTiming();
                            // Copy current data to partial buffer
                            http_response_data_ptr.partial_buffer.?.appendSlice(data_slice) catch {
                                log.err("Failed to initialize partial buffer", .{});
                                return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                            };
                        }

                        // Check if partial buffer is getting too large (protection against slow loris)
                        if (http_response_data_ptr.partial_buffer.?.items.len > http_request.MAX_REQUEST_SIZE) {
                            log.warn("Partial request buffer too large, closing connection", .{});
                            return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                        }

                        // Check for partial request timeout
                        if (http_response_data_ptr.hasPartialRequestTimedOut()) {
                            log.warn("Partial request timeout exceeded, closing connection", .{});
                            return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                        }

                        // Request is incomplete, wait for more data
                        c.us_socket_timeout(constants.sslParam(SSL), socket, constants.HTTP_IDLE_TIMEOUT_S);
                        return socket;
                    },
                    http_request.ParseError.RequestTooLarge, http_request.ParseError.HeaderTooLarge, http_request.ParseError.UriTooLarge => {
                        log.warn("Request exceeds size limits: {}", .{err});
                        _ = c.us_socket_write(constants.sslParam(SSL), socket, "HTTP/1.1 413 Request Entity Too Large\r\n\r\n", 43, 0);
                        return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                    },
                    else => {
                        log.err("Failed to parse HTTP request: {}", .{err});
                        _ = c.us_socket_write(constants.sslParam(SSL), socket, "HTTP/1.1 400 Bad Request\r\n\r\n", 28, 0);
                        return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                    },
                }
            };

            // Check if we got a first request to process
            if (parse_results.first_request == null) {
                // No complete request yet, return and wait for more data
                return socket;
            }

            var request = parse_results.first_request.?;

            // Log pipeline activity for debugging
            if (parse_results.pipeline_requests > 0) {
                log.debug("Pipeline detected: {} additional requests queued", .{parse_results.pipeline_requests});
            }

            // Clear partial buffer since we successfully parsed and reset tracking
            if (http_response_data_ptr.partial_buffer) |*partial| {
                partial.deinit();
                http_response_data_ptr.partial_buffer = null;
            }
            http_response_data_ptr.resetPartialRequestTracking();

            // Increment request count for this connection
            http_response_data_ptr.request_count += 1;

            // Mark request as pending (matching uWebSockets HTTP_RESPONSE_PENDING)
            http_response_data_ptr.state.response_pending = true;

            // Determine if connection should close based on HTTP version and headers (matching uWebSockets logic)
            const should_close_connection = blk: {
                // HTTP/1.0 defaults to close unless Connection: keep-alive
                if (request.minor_version == 0) {
                    if (request.getHeader("Connection")) |conn| {
                        break :blk !std.ascii.eqlIgnoreCase(conn, "keep-alive");
                    }
                    break :blk true; // HTTP/1.0 defaults to close
                }

                // HTTP/1.1 defaults to keep-alive unless Connection: close
                if (request.getHeader("Connection")) |conn| {
                    break :blk std.ascii.eqlIgnoreCase(conn, "close");
                }
                break :blk false; // HTTP/1.1 defaults to keep-alive
            };

            // Set connection close flag if needed (matching uWebSockets HTTP_CONNECTION_CLOSE)
            if (should_close_connection) {
                http_response_data_ptr.state.connection_close = true;
            }

            // Create HTTP response using existing socket (reuse socket state)
            var response = HttpResponse_Type.init(socket.?);
            var socket_wrapper = async_socket.AsyncSocket(SSL).init(socket.?);

            // AUTOMATIC CORKING: Cork the socket before calling user handler
            // This ensures all user response writes are buffered efficiently
            socket_wrapper.cork();

            // Call the request handler if available
            if (self.request_handler) |handler| {
                if (self.app_ptr) |app_ptr| {
                    handler(app_ptr, &response, &request);
                }
            }

            // AUTOMATIC UNCORKING: Uncork after user handler returns
            // This sends all buffered data efficiently in a single syscall
            const uncork_result = socket_wrapper.uncork(&[_]u8{}, false);
            if (uncork_result.failed) {
                // Handle uncork failure by setting a timeout (matching uWebSockets behavior)
                socket_wrapper.timeout(constants.HTTP_TIMEOUT_S);
            }

            // NOTE: Connection close logic moved to onSocketWritable to ensure
            // we only close after all data is actually sent, not just buffered

            // If the response is already finished, set idle timeout for keep-alive.
            // Otherwise, the timeout is managed by the response streaming logic.
            if (!http_response_data_ptr.state.response_pending) {
                socket_wrapper.timeout(constants.HTTP_IDLE_TIMEOUT_S);
            }

            return socket;
        }

        /// Process the next request from the pipeline queue
        fn processPipelineRequest(self: *Self, socket: *c.us_socket_t, http_response_data_ptr: *HttpResponseData_Type) !void {
            // Verify socket is still valid before processing
            if (c.us_socket_is_closed(constants.sslParam(SSL), socket) != 0) {
                log.warn("Attempted to process pipeline request on closed socket", .{});
                return;
            }

            // Double-check that we're not already processing a request (race condition protection)
            if (http_response_data_ptr.state.response_pending) {
                log.warn("Pipeline processing attempted while response is pending", .{});
                return;
            }

            // Check if we're already processing a pipeline request
            if (http_response_data_ptr.pipeline_processing) {
                log.warn("Pipeline processing already in progress", .{});
                return;
            }

            // Get next pipeline request BEFORE setting processing flag
            const pipeline_req = http_response_data_ptr.getNextPipelineRequest() orelse {
                log.debug("No pipeline requests available", .{});
                return;
            };

            // Mark that we're starting to process a pipeline request
            http_response_data_ptr.pipeline_processing = true;
            defer http_response_data_ptr.pipeline_processing = false;

            // Ensure pipeline request is cleaned up on error
            errdefer {
                var cleanup_req = pipeline_req;
                cleanup_req.deinit();
            }

            // Reset HTTP response data for new request
            http_response_data_ptr.resetForNewRequest();

            // Initialize request arena for memory safety
            try http_response_data_ptr.initRequestArena(self.allocator);
            const request_allocator = http_response_data_ptr.getRequestAllocator().?;

            // Convert PipelineRequest back to HttpRequest
            var request = http_request.HttpRequest.initOwned(
                request_allocator,
                pipeline_req.method,
                pipeline_req.path,
                pipeline_req.body_chunk,
                pipeline_req.headers,
                pipeline_req.minor_version,
            ) catch |err| {
                log.err("Failed to convert pipeline request to HttpRequest: {}", .{err});
                // Clean up the pipeline request
                var cleanup_req = pipeline_req;
                cleanup_req.deinit();
                return;
            };
            request.connection = pipeline_req.connection_action;

            // Clean up the pipeline request data (we've copied everything we need)
            var cleanup_req = pipeline_req;
            cleanup_req.deinit();

            // Increment request count for this connection
            http_response_data_ptr.request_count += 1;

            // Mark request as pending AFTER all setup is complete
            http_response_data_ptr.state.response_pending = true;

            // Determine connection close behavior
            const should_close_connection = blk: {
                // HTTP/1.0 defaults to close unless Connection: keep-alive
                if (request.minor_version == 0) {
                    if (request.getHeader("Connection")) |conn| {
                        break :blk !std.ascii.eqlIgnoreCase(conn, "keep-alive");
                    }
                    break :blk true; // HTTP/1.0 defaults to close
                }

                // HTTP/1.1 defaults to keep-alive unless Connection: close
                if (request.getHeader("Connection")) |conn| {
                    break :blk std.ascii.eqlIgnoreCase(conn, "close");
                }
                break :blk false; // HTTP/1.1 defaults to keep-alive
            };

            // Set connection close flag if needed
            if (should_close_connection) {
                http_response_data_ptr.state.connection_close = true;
            }

            log.debug("Processing pipeline request: {s} {s}", .{ request.method, request.path });

            // Create HTTP response for this request
            var response = HttpResponse_Type.init(socket);

            // Call the application handler with proper error handling
            if (self.request_handler) |handler| {
                if (self.app_ptr) |app_ptr| {
                    handler(app_ptr, &response, &request);
                } else {
                    log.err("App pointer is null during pipeline request processing", .{});
                    // Mark response as done to avoid hanging
                    http_response_data_ptr.markDone();
                }
            } else {
                log.err("Request handler is null during pipeline request processing", .{});
                // Send default response and mark as done
                _ = response.writeStatus("501 Not Implemented")
                    .writeHeader("Content-Type", "text/plain")
                    .end("No handler configured", true);
            }

            log.debug("Pipeline request processing complete", .{});
        }

        /// Socket close handler
        fn onSocketClose(socket: ?*c.us_socket_t, code: c_int, reason: ?*anyopaque) callconv(.C) ?*c.us_socket_t {
            _ = code;
            _ = reason;

            if (socket != null) {
                // Validate socket extension before cleanup
                const socket_ext = c.us_socket_ext(constants.sslParam(SSL), socket);
                if (socket_ext != null) {
                    const http_response_data_ptr: *HttpResponseData_Type = @ptrCast(@alignCast(socket_ext));

                    // Call onAborted handler if present (matching uWebSockets behavior)
                    if (http_response_data_ptr.on_aborted) |on_aborted| {
                        on_aborted();
                    }

                    // Get socket context to access AppContext allocator for pipeline cleanup
                    const socket_context = c.us_socket_context(constants.sslParam(SSL), socket);
                    if (socket_context != null) {
                        const socket_context_ext = c.us_socket_context_ext(constants.sslParam(SSL), socket_context);
                        if (socket_context_ext != null) {
                            // Clean up pipeline queue before deinit
                            http_response_data_ptr.clearPipeline();
                        }
                    }

                    // Clean up the HttpResponseData
                    http_response_data_ptr.deinit();
                } else {
                    log.warn("Socket extension was null during close cleanup", .{});
                }
            }

            log.debug("Socket closed", .{});
            return null;
        }

        /// Socket writable handler - handles backpressure drainage and connection management
        fn onSocketWritable(socket: ?*c.us_socket_t) callconv(.C) ?*c.us_socket_t {
            if (socket == null) return socket;

            // Validate socket extension before accessing HttpResponseData
            const socket_ext = c.us_socket_ext(constants.sslParam(SSL), socket);
            if (socket_ext == null) {
                log.err("Socket extension is null in onSocketWritable", .{});
                return socket;
            }

            const http_response_data_ptr: *HttpResponseData_Type = @ptrCast(@alignCast(socket_ext));

            var socket_wrapper = async_socket.AsyncSocket(SSL).init(socket.?);

            // Call onWritable handler if present (matching uWebSockets behavior)
            if (http_response_data_ptr.on_writable) |_| {
                // Reset timeout while writable, user controls timing
                c.us_socket_timeout(constants.sslParam(SSL), socket, 0);

                // Call the user's writable handler
                const success = http_response_data_ptr.callOnWritable(http_response_data_ptr.offset);

                // If user handler failed, don't drain - just return
                if (!success) {
                    return socket;
                }
            }

            // Drain any socket buffer (matching uWebSockets drainage pattern)
            _ = socket_wrapper.write(&[_]u8{}, true, 0);

            // Check if we should close connection after drainage (matching uWebSockets logic)
            if (http_response_data_ptr.state.connection_close and
                !http_response_data_ptr.state.response_pending and
                socket_wrapper.getBufferedAmount() == 0)
            {
                socket_wrapper.shutdown();
                return socket_wrapper.close();
            }

            // Process pipeline requests if response is complete and not already processing
            if (!http_response_data_ptr.state.response_pending and
                !http_response_data_ptr.pipeline_processing and
                http_response_data_ptr.hasPipelineRequests())
            {
                const socket_context = c.us_socket_context(constants.sslParam(SSL), socket);
                if (socket_context != null) {
                    const socket_context_ext = c.us_socket_context_ext(constants.sslParam(SSL), socket_context);
                    if (socket_context_ext != null) {
                        const self: *Self = @ptrCast(@alignCast(socket_context_ext));
                        self.processPipelineRequest(socket.?, http_response_data_ptr) catch |err| {
                            log.err("Error processing pipeline request: {}", .{err});
                            // Clear remaining pipeline to prevent infinite loops
                            http_response_data_ptr.clearPipeline();
                            return c.us_socket_close(constants.sslParam(SSL), socket, 0, null);
                        };
                        return socket; // Pipeline processing started, return early
                    }
                }
            }

            // Set idle timeout only if the response is complete and we are ready for the next request.
            if (!http_response_data_ptr.state.response_pending) {
                socket_wrapper.timeout(constants.HTTP_IDLE_TIMEOUT_S);
            }

            return socket;
        }

        /// Socket timeout handler - closes idle or stalled connections
        fn onSocketTimeout(socket: ?*c.us_socket_t) callconv(.C) ?*c.us_socket_t {
            if (socket == null) return null;

            log.debug("Socket timeout, force closing connection", .{});

            // Force close rather than graceful shutdown (matching uWebSockets behavior)
            var socket_wrapper = async_socket.AsyncSocket(SSL).init(socket.?);
            return socket_wrapper.close();
        }

        /// Socket end handler
        fn onSocketEnd(socket: ?*c.us_socket_t) callconv(.C) ?*c.us_socket_t {
            if (socket != null) {
                // HTTP does not support half-closed sockets, close immediately (matching uWebSockets)
                const socket_wrapper = async_socket.AsyncSocket(SSL).init(socket.?);
                return socket_wrapper.close();
            }
            log.debug("Socket ended", .{});
            return null;
        }
    };
}
