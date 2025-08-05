//! Gotham - A high-performance, highly concurrent HTTP Server library and micro-framework
//! source: github.com/pmbanugo/gotham

const std = @import("std");
const testing = std.testing;

// Core modules
pub const loop_context = @import("loop_context.zig");
pub const loop = @import("loop.zig");
pub const async_socket = @import("async_socket.zig");
pub const WriteResult = async_socket.WriteResult;
pub const backpressure = @import("backpressure.zig");

// HTTP modules
pub const http_response_data = @import("http_response_data.zig");
pub const http_response = @import("http_response.zig");
pub const http_types = @import("http_types.zig");
pub const http_parser = @import("http_parser.zig");
const http_request = @import("http_request.zig");
pub const HttpRequest = http_request.HttpRequest;

// High-level App API
pub const app = @import("app.zig");
pub const app_context = @import("app_context.zig");
pub const App = app.HttpApp;
pub const SSLApp = app.HttpsApp;
pub const run = app.run;

// Type aliases for convenience
pub const HttpHandler = app.HttpHandler;
pub const SocketContextOptions = app.SocketContextOptions;

// Utilities
pub const constants = @import("constants.zig");
