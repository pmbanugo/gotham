//! Gotham HTTP App - Builder pattern for creating HTTP servers
//!
//! This module provides a high-level API similar to uWebSockets' App pattern
//! for building HTTP servers with a fluent interface.

const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");
const loop_module = @import("loop.zig");
const http_response = @import("http_response.zig");
const http_types = @import("http_types.zig");
const HttpRequest = @import("http_request.zig").HttpRequest;
const app_context = @import("app_context.zig");

const log = std.log.scoped(.gotham);

/// Handler function type for HTTP requests
pub fn HttpHandler(comptime SSL: bool) type {
    return *const fn (*http_response.HttpResponse(SSL), *HttpRequest) void;
}

/// Export SocketContextOptions for convenience
pub const SocketContextOptions = app_context.SocketContextOptions;

/// Main App struct - templated for SSL support like uWebSockets
pub fn App(comptime SSL: bool) type {
    return struct {
        const Self = @This();
        const AppContext_Type = app_context.AppContext(SSL);
        const HttpResponse_Type = http_response.HttpResponse(SSL);

        // Core app state
        app_context: ?*AppContext_Type = null,
        allocator: std.mem.Allocator,

        // Single handler for all requests
        request_handler: ?HttpHandler(SSL) = null,

        /// Initialize new App instance
        pub fn init(allocator: std.mem.Allocator, socket_options: SocketContextOptions) !Self {
            var self = Self{
                .allocator = allocator,
            };

            // Create the app context (equivalent to HttpContext in uWebSockets)
            self.app_context = try AppContext_Type.create(allocator, socket_options);

            return self;
        }

        /// Clean up resources
        pub fn deinit(self: *Self) void {
            if (self.app_context) |ctx| {
                ctx.free();
            }
        }

        /// Check if constructor failed (similar to uWebSockets pattern)
        pub fn constructorFailed(self: *const Self) bool {
            return self.app_context == null;
        }

        /// Set handler for all HTTP requests
        pub fn all(self: *Self, handler: HttpHandler(SSL)) *Self {
            self.request_handler = handler;
            return self;
        }

        /// Listen on specified host and port
        pub fn listen(self: *Self, host: ?[]const u8, port: u16, comptime callback: ?*const fn (?*c.us_listen_socket_t) void) !*Self {
            if (self.app_context == null) {
                return self;
            }

            // Set up request handling in the app context
            try self.app_context.?.setRequestHandler(self, handleRequest);

            // Start listening
            const listen_socket = if (host) |h|
                self.app_context.?.listen(h, port)
            else
                self.app_context.?.listen(null, port);

            if (callback) |cb| {
                cb(listen_socket);
            }

            return self;
        }

        /// Convenience method for listening on port only
        pub fn listenPort(self: *Self, port: u16, comptime callback: ?*const fn (?*c.us_listen_socket_t) void) !*Self {
            return self.listen(null, port, callback);
        }

        /// Internal request handler that calls the user handler
        fn handleRequest(app_ptr: *anyopaque, response: *HttpResponse_Type, request: *HttpRequest) void {
            const app: *Self = @ptrCast(@alignCast(app_ptr));

            // Call the user handler if available
            if (app.request_handler) |handler| {
                handler(response, request);
            } else {
                // Default behavior if no handler is set
                _ = response.writeStatus("501 Not Implemented")
                    .writeHeader("Content-Type", "text/plain")
                    .end("No handler configured", true);
            }
        }

        /// Run the event loop
        pub fn run(self: *Self) !void {
            // Delegate to the global run function with our allocator
            try loop_module.run(self.allocator);
        }

        /// Close all sockets
        pub fn close(self: *Self) !*Self {
            if (self.app_context) |ctx| {
                ctx.close();
            }
            return self;
        }
    };
}

/// Type aliases for convenience (similar to uWebSockets)
pub const HttpApp = App(false);
pub const HttpsApp = App(true);

/// Global run function (equivalent to uWS::run())
pub fn run(allocator: std.mem.Allocator) !void {
    try loop_module.run(allocator);
}
