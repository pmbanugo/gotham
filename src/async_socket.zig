const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const backpressure = @import("backpressure.zig");
const loop_context = @import("loop_context.zig");
const async_socket_data = @import("async_socket_data.zig");
const http_response_data = @import("http_response_data.zig");

const log = std.log.scoped(.gotham);

pub const WriteResult = struct {
    written: i32,
    failed: bool,
};

/// AsyncSocket - equivalent to uWebSockets' AsyncSocket template
/// Implements the 3-tier write system: cork buffer -> syscall -> socket buffer
pub fn AsyncSocket(comptime SSL: bool) type {
    return struct {
        const Self = @This();
        const AsyncSocketData_Type = async_socket_data.AsyncSocketData(SSL);

        // The actual socket is managed by uSockets
        socket: *c.us_socket_t,

        pub fn init(socket: *c.us_socket_t) Self {
            return Self{
                .socket = socket,
            };
        }

        /// Get the loop context for this socket
        pub fn getLoopContext(self: *const Self) *loop_context.LoopContext {
            const loop = c.us_socket_context_loop(constants.sslParam(SSL), c.us_socket_context(constants.sslParam(SSL), self.socket));
            return loop_context.getLoopContext(loop.?);
        }

        /// Get the socket's extension data
        fn getAsyncSocketData(self: *const Self) !*AsyncSocketData_Type {
            const socket_ext = c.us_socket_ext(constants.sslParam(SSL), self.socket);
            if (socket_ext == null) {
                return error.InvalidSocketState;
            }
            const http_data: *http_response_data.HttpResponseData(SSL) = @ptrCast(@alignCast(socket_ext));
            return http_data.getAsyncSocketData();
        }

        /// Get native handle (SSL pointer or FD)
        pub fn getNativeHandle(self: *const Self) *anyopaque {
            return c.us_socket_get_native_handle(constants.sslParam(SSL), self.socket);
        }

        /// Set socket timeout
        pub fn timeout(self: *const Self, seconds: u32) void {
            c.us_socket_timeout(constants.sslParam(SSL), self.socket, seconds);
        }

        /// Clear connection timeout (disable timeout)
        pub fn clearTimeout(self: *const Self) void {
            self.timeout(0);
        }

        /// Shutdown socket
        pub fn shutdown(self: *const Self) void {
            c.us_socket_shutdown(constants.sslParam(SSL), self.socket);
        }

        /// Close socket immediately
        pub fn close(self: *const Self) ?*c.us_socket_t {
            return c.us_socket_close(constants.sslParam(SSL), self.socket, 0, null);
        }

        /// Flush any pending data (force send all buffered data)
        pub fn flush(self: *const Self) void {
            c.us_socket_flush(constants.sslParam(SSL), self.socket);
        }

        /// Cork the socket - starts buffering writes to the loop's cork buffer
        pub fn cork(self: *const Self) void {
            const loop_ctx = self.getLoopContext();

            // If different socket is already corked, safely flush it first
            if (loop_ctx.cork_offset > 0 and loop_ctx.corked_socket != self.socket) {
                std.log.warn("Cork buffer socket mismatch - safely flushing previous socket data", .{});
                if (self.safeFlushOrphanedCorkBuffer()) {
                    // Previous socket flushed successfully, we can now use the cork buffer
                } else {
                    // Flush failed, force cleanup to prevent data corruption
                    loop_ctx.forceCleanupCorkBuffer();
                }
            }

            // Mark this socket as corked
            loop_ctx.corked_socket = self.socket;
        }

        /// Cork without checks (use carefully)
        pub fn corkUnchecked(self: *const Self) void {
            const loop_ctx = self.getLoopContext();
            loop_ctx.corked_socket = self.socket;
        }

        /// Check if this socket is currently corked
        pub fn isCorked(self: *const Self) bool {
            const loop_ctx = self.getLoopContext();
            return loop_ctx.corked_socket == self.socket;
        }

        /// Check if corking is available (no other socket is corked)
        pub fn canCork(self: *const Self) bool {
            const loop_ctx = self.getLoopContext();
            return loop_ctx.corked_socket == null;
        }

        /// Uncork without sending (just remove cork status)
        pub fn uncorkWithoutSending(self: *const Self) void {
            if (self.isCorked()) {
                const loop_ctx = self.getLoopContext();
                loop_ctx.corked_socket = null;
            }
        }

        /// Get buffered amount in socket's backpressure buffer
        pub fn getBufferedAmount(self: *const Self) u32 {
            const socket_data = self.getAsyncSocketData() catch {
                log.err("Failed to get socket data for buffered amount check", .{});
                return 0; // Assume no buffered data on error
            };
            return constants.safeCastToU32(socket_data.buffer.totalLength()) catch {
                log.err("Buffer length too large to represent as u32", .{});
                return std.math.maxInt(u32);
            };
        }

        /// Get buffer for sending data - implements the 3-tier system
        pub fn getSendBuffer(self: *const Self, size: usize) constants.SendBufferResult {
            const loop_ctx = self.getLoopContext();
            const socket_data = self.getAsyncSocketData() catch {
                // If we can't get socket data, fall back to direct socket write
                return constants.SendBufferResult{
                    .buffer = &[_]u8{}, // Empty buffer
                    .attribute = .needs_drain, // Force direct socket write
                };
            };
            const existing_backpressure = socket_data.buffer.length();

            // Cork buffer overflow protection
            const size_u32 = constants.safeCastToU32(size) catch {
                std.log.warn("Send buffer size too large: {}", .{size});
                return constants.SendBufferResult{
                    .buffer = &[_]u8{},
                    .attribute = constants.SendBufferAttribute.needs_drain,
                };
            };

            // First tier: Try cork buffer if no backpressure and space available
            if (existing_backpressure == 0 and (self.isCorked() or self.canCork()) and loop_ctx.getAvailableCorkSpace() >= size_u32) {
                if (self.isCorked()) {
                    // Already corked, just return remaining buffer space
                    const available_buffer = loop_ctx.getCorkBuffer();
                    if (available_buffer.len >= size) {
                        return constants.SendBufferResult{
                            .buffer = available_buffer[0..size],
                            .attribute = constants.SendBufferAttribute.needs_nothing,
                        };
                    }
                } else {
                    // Cork and use buffer
                    self.cork();
                    const cork_buffer = loop_ctx.getCorkBuffer();
                    if (cork_buffer.len >= size) {
                        return constants.SendBufferResult{
                            .buffer = cork_buffer[0..size],
                            .attribute = constants.SendBufferAttribute.needs_uncork,
                        };
                    }
                }
            }

            // Second/third tier: Use backpressure buffer
            // If we are corked and there's data in cork buffer, account for it
            var our_cork_offset: u32 = 0;
            if (self.isCorked() and loop_ctx.cork_offset > 0) {
                our_cork_offset = loop_ctx.cork_offset;
                loop_ctx.resetCorkBuffer();
            }

            // Resize backpressure buffer to accommodate new data
            socket_data.buffer.buffer.resize(our_cork_offset + existing_backpressure + size) catch {
                // Fallback: return a small buffer
                std.log.warn("Failed to resize backpressure buffer", .{});
                return constants.SendBufferResult{
                    .buffer = &[_]u8{},
                    .attribute = constants.SendBufferAttribute.needs_drain,
                };
            };

            // Copy cork buffer data if any
            if (our_cork_offset > 0) {
                @memcpy(socket_data.buffer.buffer.items[existing_backpressure .. existing_backpressure + our_cork_offset], loop_ctx.cork_buffer[0..our_cork_offset]);
            }

            // Return buffer starting after existing backpressure and cork data
            const start_idx = our_cork_offset + existing_backpressure;
            return constants.SendBufferResult{
                .buffer = socket_data.buffer.buffer.items[start_idx .. start_idx + size],
                .attribute = constants.SendBufferAttribute.needs_drain,
            };
        }

        /// Get remote IP address as binary data
        pub fn getRemoteAddress(self: *const Self) []const u8 {
            var buf: [16]u8 = undefined;
            var ip_length: c_int = 16;
            c.us_socket_remote_address(constants.sslParam(SSL), self.socket, &buf, &ip_length);
            return buf[0..constants.safeCastToUsize(ip_length)];
        }

        /// Get remote IP address as text
        pub fn getRemoteAddressAsText(self: *const Self) []const u8 {
            return self.addressAsText(self.getRemoteAddress());
        }

        /// Convert binary IP address to text representation
        fn addressAsText(self: *const Self, binary: []const u8) []const u8 {
            _ = self; // Not used in this function
            var buf: [64]u8 = undefined;

            if (binary.len == 0) return "";

            if (binary.len == 4) {
                // IPv4
                const len = std.fmt.bufPrint(&buf, "{}.{}.{}.{}", .{ binary[0], binary[1], binary[2], binary[3] }) catch 0;
                return buf[0..len];
            } else if (binary.len == 16) {
                // IPv6
                const len = std.fmt.bufPrint(&buf, "{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}:{:02x}{:02x}", .{
                    binary[0],  binary[1],  binary[2],  binary[3],
                    binary[4],  binary[5],  binary[6],  binary[7],
                    binary[8],  binary[9],  binary[10], binary[11],
                    binary[12], binary[13], binary[14], binary[15],
                }) catch 0;
                return buf[0..len];
            }

            return "";
        }

        /// Get local address information as binary data
        pub fn getLocalAddress(self: *const Self) []const u8 {
            var buf: [16]u8 = undefined;
            var ip_length: c_int = 16;
            c.us_socket_local_address(constants.sslParam(SSL), self.socket, &buf, &ip_length);
            return buf[0..constants.safeCastToUsize(ip_length)];
        }

        /// Get local address as text representation
        pub fn getLocalAddressAsText(self: *const Self) []const u8 {
            return self.addressAsText(self.getLocalAddress());
        }

        /// Write data using the 3-tier system (cork-buffer -> syscall -> socket-buffer [backpressure])
        /// Returns (bytes_written_anywhere, polling_for_writable)
        pub fn write(self: *const Self, src: []const u8, optionally: bool, next_length: i32) WriteResult {
            log.debug("async_socket.write() called with data: '{s}' (len={})", .{ src, src.len });

            // Fake success if socket is closed
            if (c.us_socket_is_closed(constants.sslParam(SSL), self.socket) != 0) {
                log.debug("Socket is closed, faking success", .{});
                return .{ .written = constants.safeCastToI32(src.len) catch std.math.maxInt(i32), .failed = false };
            }

            const loop_ctx = self.getLoopContext();
            const socket_data = self.getAsyncSocketData() catch {
                log.err("Failed to get socket data for write operation", .{});
                // Return failure - cannot write without socket data
                return .{ .written = 0, .failed = true };
            };

            // Cork buffer safety check - ensure no orphaned cork state
            if (loop_ctx.corked_socket != null and loop_ctx.corked_socket != self.socket) {
                std.log.warn("Cork buffer state mismatch detected - cleaning up orphaned state", .{});
                if (!self.safeFlushOrphanedCorkBuffer()) {
                    // Force cleanup if safe flush fails
                    loop_ctx.forceCleanupCorkBuffer();
                }
            }

            // If we have backpressure, try to write it first
            if (socket_data.buffer.length() > 0) {
                const buffer_len = constants.safeCastToI32(socket_data.buffer.length()) catch {
                    log.err("Buffer length too large for uSockets API", .{});
                    return .{ .written = 0, .failed = true };
                };

                const written = c.us_socket_write(constants.sslParam(SSL), self.socket, socket_data.buffer.data().ptr, buffer_len, @intFromBool(src.len > 0));

                if (written < buffer_len) {
                    // Still have backpressure, update buffer
                    socket_data.buffer.erase(constants.safeCastToUsize(written));

                    if (optionally) {
                        return .{ .written = 0, .failed = true };
                    } else {
                        // Add new data to backpressure buffer
                        socket_data.buffer.append(src) catch {
                            log.err("Failed to append data to backpressure buffer. This probably shouldn't happen if we properly resized/allocated buffer.", .{});
                        };
                        return .{ .written = constants.safeCastToI32(src.len) catch std.math.maxInt(i32), .failed = true };
                    }
                }

                // Backpressure cleared, continue with normal write
                socket_data.buffer.buffer.clearRetainingCapacity();
            }

            if (src.len > 0) {
                if (loop_ctx.corked_socket == self.socket) {
                    // We are corked - use cork buffer if space available
                    const src_len_u32 = constants.safeCastToU32(src.len) catch {
                        // Source too large, force uncork and write directly
                        std.log.warn("Source data too large for cork buffer - forcing uncork", .{});
                        return self.uncork(src, optionally);
                    };

                    if (loop_ctx.getAvailableCorkSpace() >= src_len_u32) {
                        @memcpy(loop_ctx.cork_buffer[loop_ctx.cork_offset .. loop_ctx.cork_offset + src.len], src);
                        loop_ctx.advanceCorkOffset(src_len_u32);
                        // Fall through to default return
                    } else { // Cork buffer full - handle overflow safely

                        // Strategy differences between SSL and non-SSL regarding minimizing syscall
                        if (comptime SSL) {
                            // SSL optimization: Cork up as much as we can
                            const available_space = constants.CORK_BUFFER_SIZE - loop_ctx.cork_offset;
                            if (available_space > 0) {
                                const to_cork = @min(available_space, src.len);
                                @memcpy(loop_ctx.cork_buffer[loop_ctx.cork_offset .. loop_ctx.cork_offset + to_cork], src[0..to_cork]);
                                loop_ctx.cork_offset = loop_ctx.cork_offset + to_cork;

                                const result = self.uncork(src[to_cork..], optionally);
                                return .{ .written = result.written + constants.safeCastToI32(to_cork) catch 0, .failed = result.failed };
                            } else {
                                // No space at all - just uncork
                                return self.uncork(src, optionally);
                            }
                        } else {
                            // For non-SSL we take the penalty of two syscalls
                            return self.uncork(src, optionally);
                        }
                    }
                } else {
                    // Not corked - write directly to socket
                    const src_len_i32 = constants.safeCastToI32(src.len) catch {
                        log.err("Source data too large for single uSockets write", .{});
                        return .{ .written = 0, .failed = true };
                    };

                    const written = c.us_socket_write(constants.sslParam(SSL), self.socket, src.ptr, src_len_i32, @intFromBool(next_length != 0));

                    if (written < src_len_i32) {
                        if (optionally) {
                            return .{ .written = written, .failed = true };
                        }

                        // Buffer the remaining data
                        if (next_length > 0) {
                            const written_usize = constants.safeCastToUsize(written);
                            const next_length_usize = constants.safeCastToUsize(next_length);
                            socket_data.buffer.buffer.ensureTotalCapacity(socket_data.buffer.buffer.items.len + (src.len - written_usize) + next_length_usize) catch {};
                        }

                        socket_data.buffer.append(src[constants.safeCastToUsize(written)..]) catch {};
                        return .{ .written = constants.safeCastToI32(src.len) catch std.math.maxInt(i32), .failed = true };
                    }
                }
            }

            return .{ .written = constants.safeCastToI32(src.len) catch std.math.maxInt(i32), .failed = false };
        }

        /// Uncork and flush data
        pub fn uncork(self: *const Self, src: []const u8, optionally: bool) WriteResult {
            const loop_ctx = self.getLoopContext();

            if (loop_ctx.corked_socket == self.socket) {
                loop_ctx.corked_socket = null;

                if (loop_ctx.cork_offset > 0) {
                    // Write corked data first
                    const result = self.write(loop_ctx.cork_buffer[0..loop_ctx.cork_offset], false, @intCast(src.len));
                    loop_ctx.resetCorkBuffer();

                    if (result.failed) {
                        // Cleanup on failure to prevent state corruption
                        loop_ctx.forceCleanupCorkBuffer();
                        return .{ .written = 0, .failed = true };
                    }
                }

                // Write the new data
                return self.write(src, optionally, 0);
            } else {
                // Not corked - safety warning if we expected to be corked
                if (loop_ctx.corked_socket != null) {
                    std.log.warn("Uncork called on non-corked socket - potential logic error", .{});
                }
                return .{ .written = 0, .failed = false };
            }
        }

        /// Safely flush cork buffer for orphaned socket to prevent data corruption
        fn safeFlushOrphanedCorkBuffer(self: *const Self) bool {
            const loop_ctx = self.getLoopContext();

            if (loop_ctx.cork_offset > 0 and loop_ctx.corked_socket != null and loop_ctx.corked_socket != self.socket) {
                // Validate the orphaned socket is still valid before attempting to flush
                const orphaned_socket = loop_ctx.corked_socket.?;

                // Check if socket is closed before attempting to write
                if (c.us_socket_is_closed(constants.sslParam(SSL), orphaned_socket) != 0) {
                    std.log.warn("Orphaned cork buffer socket is closed - discarding data", .{});
                    loop_ctx.forceCleanupCorkBuffer();
                    return false;
                }

                // Try to get the original socket and flush
                const original_socket = AsyncSocket(SSL){ .socket = orphaned_socket };
                const result = original_socket.write(loop_ctx.cork_buffer[0..loop_ctx.cork_offset], false, 0);

                if (result.failed) {
                    std.log.err("Failed to flush orphaned cork buffer - forcing cleanup", .{});
                    loop_ctx.forceCleanupCorkBuffer();
                    return false;
                }

                loop_ctx.resetCorkBuffer();
                return true;
            }

            return true; // No orphaned buffer to flush
        }

        /// Legacy method - replaced by safeFlushOrphanedCorkBuffer
        /// Kept for compatibility but now calls the safe version
        fn flushOrphanedCorkBuffer(self: *const Self) void {
            _ = self.safeFlushOrphanedCorkBuffer();
        }

        /// Experimental! (probably partially matching uWebSockets)
        /// Temporarily pauses the socket from reading data to control flow
        pub fn pauseSocket(self: *const Self) void {
            // Use uSockets pause functionality - timeout 0 effectively pauses the socket
            c.us_socket_timeout(constants.sslParam(SSL), self.socket, 0);
        }

        /// Experimental! (?partially matching uWebSockets)
        /// Resumes the socket for reading data after pause
        pub fn resumeSocket(self: *const Self) void {
            // Resume by setting back to HTTP timeout
            c.us_socket_timeout(constants.sslParam(SSL), self.socket, constants.HTTP_TIMEOUT_S);
        }

        /// Check if the socket is valid and not closed
        pub fn isClosed(self: *const Self) bool {
            return c.us_socket_is_closed(constants.sslParam(SSL), self.socket) == 0;
        }
    };
}

// Type aliases for common SSL/non-SSL variants
pub const SSLAsyncSocket = AsyncSocket(true);
pub const PlainAsyncSocket = AsyncSocket(false);
