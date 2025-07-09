const std = @import("std");
const backpressure = @import("backpressure.zig");

// equivalent to AsyncSocketData in uWebSockets
pub fn AsyncSocketData(comptime SSL: bool) type {
    _ = SSL; // TODO: consider removing since it's not used in this context
    return struct {
        const Self = @This();

        // Backpressure buffer for when direct socket writes fail
        buffer: backpressure.BackPressure,

        pub fn init(allocator: std.mem.Allocator) Self {
            return Self{
                .buffer = backpressure.BackPressure.init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.buffer.deinit();
        }
    };
}
