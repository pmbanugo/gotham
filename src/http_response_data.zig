const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const async_socket_data = @import("async_socket_data.zig");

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

        pub fn init(allocator: std.mem.Allocator) Self {
            return Self{
                .async_socket_data = async_socket_data.AsyncSocketData(SSL).init(allocator),
                .state = ResponseStateFlags{ .response_pending = true },
            };
        }

        pub fn deinit(self: *Self) void {
            self.async_socket_data.deinit();
        }

        /// When we are done with a response we mark it like so
        pub fn markDone(self: *Self) void {
            self.on_aborted = null;
            // Also remove onWritable so that we do not emit when draining behind the scenes
            self.on_writable = null;

            // We are done with this request
            self.state.response_pending = false;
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
    };
}
