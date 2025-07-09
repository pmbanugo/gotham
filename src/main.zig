//! Gotham HTTP Server - Modern TCP Socket Implementation
//!
//! This example demonstrates the new 3-tier TCP socket architecture:
//! - ListenSocket: Handles incoming connections
//! - AsyncSocket: Manages connection state with cork buffer, direct write, and backpressure
//! - LoopContext: Per-loop state management with deferred operations
//!
//! The implementation follows uWebSockets patterns using uSockets as the backend.

const std = @import("std");
const gotham_lib = @import("gotham_lib");

const print = std.debug.print;
const log = std.log.scoped(.gotham);

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    _ = gpa.allocator();

    print("Server stopped.\n", .{});
}
