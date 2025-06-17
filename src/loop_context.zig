const std = @import("std");
const usockets = @import("c_import.zig").c;
const constants = @import("constants.zig");

const SSL = constants.SSL;
const CORK_BUFFER_SIZE = constants.CORK_BUFFER_SIZE;

// Loop data for corking (I need to figure out a better name for this)
pub const LoopData = struct {
    corked_socket: ?*usockets.us_socket_t = null,
    cork_buffer: [CORK_BUFFER_SIZE]u8 = undefined,

    cork_offset: u16 = 0,

    pub fn getCorkBuffer(self: *LoopData, bytes: u16) ?[]u8 {
        if (self.cork_offset + bytes <= CORK_BUFFER_SIZE) {
            const start = self.cork_offset;
            self.cork_offset += bytes;
            return self.cork_buffer[start..self.cork_offset];
        }
        return null;
    }

    pub fn flushCork(self: *LoopData) void {
        if (self.corked_socket != null and self.cork_offset > 0) {
            _ = usockets.us_socket_write(SSL, self.corked_socket, &self.cork_buffer[0], @intCast(self.cork_offset), 0);
            self.cork_offset = 0;
        }
    }

    pub fn uncork(self: *LoopData, socket: *usockets.us_socket_t) void {
        if (self.corked_socket == socket) {
            self.flushCork();
            self.corked_socket = null;
        }
    }

    pub fn cork(self: *LoopData, socket: *usockets.us_socket_t) void {
        if (self.corked_socket != socket) {
            self.flushCork(); // Flush any previous socket
            self.corked_socket = socket;
            self.cork_offset = 0;
        }
    }
};

// Get loop data from us_loop_t
pub fn getLoopData(loop: *usockets.us_loop_t) *LoopData {
    return @ptrCast(@alignCast(usockets.us_loop_ext(loop)));
}
