const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const async_socket_data = @import("async_socket_data.zig");

const log = std.log.scoped(.gotham);

// Pipeline request structure for queueing multiple HTTP requests
pub const PipelineRequest = struct {
    // All strings are owned copies allocated with the pipeline allocator
    method: []const u8,
    path: []const u8,
    body_chunk: []const u8,
    headers: []Header, // Note: not const - we own these
    minor_version: c_int,
    connection_action: ConnectionAction,

    // Memory management - track allocator used for this request
    allocator: std.mem.Allocator,

    pub fn deinit(self: *PipelineRequest) void {
        // Free owned string data
        self.allocator.free(self.method);
        self.allocator.free(self.path);
        self.allocator.free(self.body_chunk);

        // Free header names and values
        for (self.headers) |header| {
            self.allocator.free(header.name);
            self.allocator.free(header.value);
        }
        self.allocator.free(self.headers);
    }

    /// Create a pipeline request with owned copies of all data
    pub fn initOwned(
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        body_chunk: []const u8,
        headers: []const Header,
        minor_version: c_int,
        connection_action: ConnectionAction,
    ) !PipelineRequest {
        // Create owned copies of all string data
        const owned_method = try allocator.dupe(u8, method);
        errdefer allocator.free(owned_method);

        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        const owned_body = try allocator.dupe(u8, body_chunk);
        errdefer allocator.free(owned_body);

        // Create owned copies of headers
        const owned_headers = try allocator.alloc(Header, headers.len);
        errdefer allocator.free(owned_headers);

        var headers_initialized: usize = 0;
        errdefer {
            // Clean up any headers that were successfully allocated
            for (owned_headers[0..headers_initialized]) |header| {
                allocator.free(header.name);
                allocator.free(header.value);
            }
        }

        for (headers, 0..) |header, i| {
            owned_headers[i] = Header{
                .name = try allocator.dupe(u8, header.name),
                .value = try allocator.dupe(u8, header.value),
            };
            headers_initialized += 1;
        }

        return PipelineRequest{
            .method = owned_method,
            .path = owned_path,
            .body_chunk = owned_body,
            .headers = owned_headers,
            .minor_version = minor_version,
            .connection_action = connection_action,
            .allocator = allocator,
        };
    }
};

// Forward declarations for imports
const ConnectionAction = @import("http_types.zig").ConnectionAction;
const Header = @import("http_request.zig").Header;

// Function pointer types matching uWebSockets' MoveOnlyFunction signatures
pub const OnWritableFn = *const fn (offset: usize) bool;
pub const OnAbortedFn = *const fn () void;
pub const OnDataFn = *const fn (data: []const u8, is_last: bool) void;

// Placeholder function for borrowing pattern in callOnWritable
fn writablePlaceholder(_: usize) bool {
    return true;
}

/// HTTP Response state flags (matching uWebSockets exactly)
pub const ResponseStateFlags = packed struct(u8) {
    status_called: bool = false, // HTTP_STATUS_CALLED = 1
    write_called: bool = false, // HTTP_WRITE_CALLED = 2
    end_called: bool = false, // HTTP_END_CALLED = 4
    response_pending: bool = false, // HTTP_RESPONSE_PENDING = 8
    connection_close: bool = false, // HTTP_CONNECTION_CLOSE = 16
    _padding: u3 = 0, // Padding to align to byte boundary

    /// Convert to the raw u8 value for compatibility
    pub fn toRaw(self: ResponseStateFlags) u8 {
        return @bitCast(self);
    }

    /// Create from raw u8 value for compatibility
    pub fn fromRaw(value: u8) ResponseStateFlags {
        return @bitCast(value);
    }
};

/// HttpResponseData - equivalent to uWebSockets' HttpResponseData template
/// Inherits from AsyncSocketData and provides HTTP response-specific functionality
pub fn HttpResponseData(comptime SSL: bool) type {
    return struct {
        const Self = @This();

        // Include AsyncSocketData functionality via composition (Zig idiom instead of inheritance)
        async_socket_data: async_socket_data.AsyncSocketData(SSL), // TODO: should this be pointer reference?

        // Per-socket event handlers (matching uWebSockets' MoveOnlyFunction fields)
        on_writable: ?OnWritableFn = null,
        on_aborted: ?OnAbortedFn = null,
        in_stream: ?OnDataFn = null, // onData handler

        // Outgoing offset (matching uWebSockets' uintmax_t offset)
        offset: usize = 0,

        // Track number of bytes since last timeout reset in data handler
        received_bytes_per_timeout: u32 = 0,

        // Current state
        state: ResponseStateFlags,

        // Request-scoped arena allocator for safe memory management
        request_arena: ?std.heap.ArenaAllocator = null,

        // Partial request buffer for incomplete HTTP requests
        partial_buffer: ?std.ArrayList(u8) = null,

        // Pipeline protection - timestamp when partial request started accumulating
        partial_request_start_time: ?i64 = null,

        // Pipeline protection - count of complete requests processed on this connection
        request_count: u32 = 0,

        // Pipeline protection - count of partial requests to detect abuse
        partial_request_count: u32 = 0,

        // Connection abuse protection - total bytes received on this connection
        total_bytes_received: u64 = 0,

        // HTTP/1.1 Pipeline support with static buffer for predictable performance
        pipeline_queue: std.fifo.LinearFifo(PipelineRequest, .{ .Static = 8 }) = std.fifo.LinearFifo(PipelineRequest, .{ .Static = 8 }).init(),
        pipeline_processing: bool = false,
        pipeline_depth: u32 = 0,
        pipeline_max_depth: u32 = 4, // RFC 2616 suggests reasonable limit

        pub fn init(allocator: std.mem.Allocator) Self {
            return Self{
                .async_socket_data = async_socket_data.AsyncSocketData(SSL).init(allocator),
                .state = ResponseStateFlags{ .response_pending = false },
                .request_arena = null,
                .partial_buffer = null,
                .partial_request_start_time = null,
                .request_count = 0,
            };
        }

        pub fn deinit(self: *Self) void {
            self.async_socket_data.deinit();

            // Clean up request arena if it exists
            if (self.request_arena) |*arena| {
                arena.deinit();
            }

            // Clean up partial buffer if it exists
            if (self.partial_buffer) |*buffer| {
                buffer.deinit();
            }

            // Clean up any remaining pipeline requests
            self.clearPipeline();
        }

        /// Initialize request arena for safe memory management
        pub fn initRequestArena(self: *Self, base_allocator: std.mem.Allocator) !void {
            if (self.request_arena != null) {
                // Reset existing arena
                self.request_arena.?.deinit();
            }
            self.request_arena = std.heap.ArenaAllocator.init(base_allocator);
        }

        /// Get request-scoped allocator
        pub fn getRequestAllocator(self: *Self) ?std.mem.Allocator {
            if (self.request_arena) |*arena| {
                return arena.allocator();
            }
            return null;
        }

        /// Reset state for new HTTP request on same connection
        pub fn resetForNewRequest(self: *Self) void {
            // Reset all HTTP state flags for new request
            self.state = ResponseStateFlags{};

            // Reset offset for new request
            self.offset = 0;

            // Reset per-request timeout tracking
            self.received_bytes_per_timeout = 0;
        }

        /// Clean up request data after response is complete
        pub fn cleanupRequest(self: *Self) void {
            if (self.request_arena) |*arena| {
                arena.deinit();
                self.request_arena = null;
            }

            // Reset partial request timing when request is complete
            self.partial_request_start_time = null;
        }

        /// When we are done with a response we mark it like so
        pub fn markDone(self: *Self) void {
            self.on_aborted = null;
            // Also remove onWritable so that we do not emit when draining behind the scenes
            self.on_writable = null;

            // We are done with this request
            self.state.response_pending = false;

            // Clean up request-scoped memory
            self.cleanupRequest();
        }

        /// Caller of onWritable. It is possible onWritable calls markDone so we need to borrow it.
        /// (equivalent to uWebSockets callOnWritable)
        pub fn callOnWritable(self: *Self, offset: usize) bool {
            // Borrow real onWritable
            const borrowed_on_writable = self.on_writable;

            // Set onWritable to placeholder to prevent reentrancy
            self.on_writable = writablePlaceholder;

            // Run borrowed onWritable if it exists
            var ret = true;
            if (borrowed_on_writable) |writable_fn| {
                ret = writable_fn(offset);
            }

            // If we still have onWritable (the placeholder) then move back the real one
            // This check prevents restoring if markDone() was called during the callback
            if (self.on_writable == writablePlaceholder) {
                // We haven't reset onWritable, so give it back
                self.on_writable = borrowed_on_writable;
            }

            return ret;
        }

        /// Access the underlying AsyncSocketData (for compatibility with AsyncSocket patterns)
        pub fn getAsyncSocketData(self: *Self) *async_socket_data.AsyncSocketData(SSL) {
            return &self.async_socket_data;
        }

        /// Check if partial request has exceeded timeout
        pub fn hasPartialRequestTimedOut(self: *const Self) bool {
            if (self.partial_request_start_time) |start_time| {
                const current_time = std.time.milliTimestamp();
                const elapsed = current_time - start_time;
                return elapsed > @import("http_request.zig").MAX_PARTIAL_ACCUMULATION_TIME_MS;
            }
            return false;
        }

        /// Mark start of partial request accumulation with abuse detection
        pub fn startPartialRequestTiming(self: *Self) void {
            if (self.partial_request_start_time == null) {
                self.partial_request_start_time = std.time.milliTimestamp();
                self.partial_request_count += 1;
            }
        }

        /// Check if connection should be closed due to abuse patterns
        pub fn shouldCloseConnection(self: *const Self) bool {
            const http_request = @import("http_request.zig");

            // Too many partial requests
            if (self.partial_request_count > http_request.MAX_PARTIAL_REQUESTS_PER_CONNECTION) {
                return true;
            }

            // Partial request timeout exceeded
            if (self.hasPartialRequestTimedOut()) {
                return true;
            }

            // Excessive data received (potential slow loris or buffer stuffing)
            if (self.total_bytes_received > 1024 * 1024) { // 1MB per connection
                return true;
            }

            return false;
        }

        /// Track received bytes for abuse detection
        pub fn trackReceivedBytes(self: *Self, bytes: usize) void {
            self.total_bytes_received += bytes;
        }

        /// Reset partial request tracking when request completes successfully
        pub fn resetPartialRequestTracking(self: *Self) void {
            self.partial_request_start_time = null;
            self.partial_request_count = 0;
        }

        // ==================== HTTP/1.1 Pipeline Management ====================

        /// Add a request to the pipeline queue
        pub fn addToPipeline(self: *Self, allocator: std.mem.Allocator, pipeline_req: PipelineRequest) !bool {
            _ = allocator; // No longer needed with static buffer

            // Safety checks
            if (self.pipeline_processing) {
                log.debug("Cannot add to pipeline while processing", .{});
                return false;
            }

            // Check pipeline depth limit with safety margin
            if (self.pipeline_depth >= self.pipeline_max_depth) {
                log.debug("Pipeline depth limit reached: {}/{}", .{ self.pipeline_depth, self.pipeline_max_depth });
                return false; // Pipeline full
            }

            // Check if static buffer has space
            if (self.pipeline_queue.writableLength() == 0) {
                log.debug("Pipeline static buffer full", .{});
                return false;
            }

            self.pipeline_queue.writeItem(pipeline_req) catch {
                log.err("Failed to write to pipeline queue", .{});
                return false;
            };

            self.pipeline_depth += 1;
            log.debug("Added request to pipeline, depth now: {}", .{self.pipeline_depth});
            return true;
        }

        /// Get next request from pipeline
        pub fn getNextPipelineRequest(self: *Self) ?PipelineRequest {
            if (self.pipeline_queue.readableLength() > 0) {
                const req = self.pipeline_queue.readItem().?;
                self.pipeline_depth -= 1;
                log.debug("Retrieved pipeline request, remaining depth: {}", .{self.pipeline_depth});
                return req;
            } else {
                log.debug("Pipeline queue is empty", .{});
            }
            return null;
        }

        /// Check if pipeline has pending requests
        pub fn hasPipelineRequests(self: *const Self) bool {
            return self.pipeline_queue.readableLength() > 0;
        }

        /// Clear entire pipeline (for connection close or error)
        pub fn clearPipeline(self: *Self) void {
            // Clean up all pending requests
            while (self.pipeline_queue.readableLength() > 0) {
                var req = self.pipeline_queue.readItem().?;
                req.deinit();
            }
            self.pipeline_depth = 0;
            self.pipeline_processing = false;
        }

        /// Check if pipeline processing is safe (no abuse patterns)
        pub fn isPipelineSafe(self: *const Self) bool {
            // Don't allow pipelining if connection shows abuse patterns
            return !self.shouldCloseConnection() and self.pipeline_depth < self.pipeline_max_depth;
        }
    };
}
