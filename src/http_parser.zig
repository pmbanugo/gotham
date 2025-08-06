//! Unified HTTP Parser Module
//!
//! Consolidates all HTTP parsing logic including single requests and pipelines.
//! Uses safe memory management with arena allocators to prevent dangling pointers.

const std = @import("std");
const c = @import("c_import.zig").c;
const http_request = @import("http_request.zig");
const http_response_data = @import("http_response_data.zig");

const log = std.log.scoped(.gotham);

/// Result of parsing a single HTTP request
pub const ParseResult = struct {
    request: http_request.HttpRequest,
    consumed: usize,
};

/// Result of parsing multiple pipelined HTTP requests
pub const PipelineParseResult = struct {
    first_request: ?http_request.HttpRequest,
    pipeline_requests: []http_request.HttpRequest,
    remaining_buffer: []const u8,
    allocator: std.mem.Allocator, // Track allocator for cleanup

    /// Clean up all pipeline requests
    pub fn deinit(self: *PipelineParseResult) void {
        for (self.pipeline_requests) |*req| {
            req.deinit(self.allocator);
        }
        // Free the slice itself
        self.allocator.free(self.pipeline_requests);
    }
};

/// Unified HTTP Parser for single and pipelined requests
pub const HttpParser = struct {
    /// Parse a single HTTP request safely using StackFallbackAllocator
    pub fn parseSingle(fallback_allocator: std.mem.Allocator, buffer: []const u8) !ParseResult {
        const result = try http_request.parseRequestSafe(fallback_allocator, buffer, 0);
        return ParseResult{
            .request = result.request,
            .consumed = result.consumed,
        };
    }

    /// Parse multiple HTTP requests from buffer with pipeline support
    pub fn parsePipelined(
        allocator: std.mem.Allocator,
        fallback_allocator: std.mem.Allocator,
        buffer: []const u8,
        max_requests: u32,
    ) !PipelineParseResult {
        log.debug("parsePipelined called with buffer length: {}", .{buffer.len});

        var current_buffer = buffer;
        var first_request: ?http_request.HttpRequest = null;
        var pipeline_requests = std.ArrayList(http_request.HttpRequest).init(allocator);
        defer pipeline_requests.deinit(); // Clean up on error

        var request_count: u32 = 0;

        while (current_buffer.len > 0 and request_count < max_requests) {
            log.debug("Parsing attempt with buffer length: {}, attempt: {}", .{ current_buffer.len, request_count + 1 });

            // Try to parse a complete HTTP request
            const parse_result = parseSingle(fallback_allocator, current_buffer) catch |err| switch (err) {
                http_request.ParseError.PartialRequest => {
                    // No more complete requests in buffer
                    log.debug("Partial request detected, stopping pipeline parsing", .{});
                    break;
                },
                else => {
                    // Real parsing error, propagate it
                    log.err("HTTP parsing error: {}", .{err});
                    return err;
                },
            };

            log.debug("Successfully parsed request: {s} {s}", .{ parse_result.request.method, parse_result.request.path });

            if (first_request == null) {
                // This is the first request - store it for immediate processing
                first_request = parse_result.request;
                log.debug("Set first request: {s} {s}", .{ parse_result.request.method, parse_result.request.path });
            } else {
                // This is an additional pipelined request - create persistent copy
                log.debug("Processing additional pipelined request: {s} {s}", .{ parse_result.request.method, parse_result.request.path });

                // Create persistent request with owned data copies
                const pipeline_req = http_request.HttpRequest.initPersistent(
                    allocator,
                    parse_result.request.method,
                    parse_result.request.path,
                    parse_result.request.body_chunk,
                    parse_result.request.headers,
                    parse_result.request.minor_version,
                    parse_result.request.connection,
                ) catch |err| {
                    log.err("Failed to create pipeline request: {}", .{err});
                    break; // Stop pipeline processing on memory errors
                };

                // Add to our list of pipeline requests
                pipeline_requests.append(pipeline_req) catch |err| {
                    log.err("Failed to add pipeline request to list: {}", .{err});
                    // Clean up the request we just created
                    var cleanup_req = pipeline_req;
                    cleanup_req.deinit(allocator);
                    break;
                };
            }

            request_count += 1;
            // Move to next request in buffer
            current_buffer = current_buffer[parse_result.consumed..];
        }

        // Transfer ownership of pipeline requests to caller
        const owned_pipeline_requests = pipeline_requests.toOwnedSlice() catch |err| {
            log.err("Failed to transfer pipeline requests ownership: {}", .{err});
            return err;
        };

        return PipelineParseResult{
            .first_request = first_request,
            .pipeline_requests = owned_pipeline_requests,
            .remaining_buffer = current_buffer,
            .allocator = allocator,
        };
    }

    /// Validate HTTP request headers for common issues
    pub fn validateRequest(request: *const http_request.HttpRequest) bool {
        // Check for required Host header in HTTP/1.1
        if (request.minor_version >= 1) {
            if (request.getHeader("Host") == null) {
                log.warn("HTTP/1.1 request missing required Host header", .{});
                return false;
            }
        }

        // Check for reasonable content length
        if (request.getHeader("Content-Length")) |content_length_str| {
            const content_length = std.fmt.parseInt(usize, content_length_str, 10) catch {
                log.warn("Invalid Content-Length header: {s}", .{content_length_str});
                return false;
            };

            // Reasonable limit for content length (100MB)
            if (content_length > 100 * 1024 * 1024) {
                log.warn("Content-Length too large: {}", .{content_length});
                return false;
            }
        }

        return true;
    }

    /// Check if request method supports request body
    pub fn methodSupportsBody(method: []const u8) bool {
        return std.ascii.eqlIgnoreCase(method, "POST") or
            std.ascii.eqlIgnoreCase(method, "PUT") or
            std.ascii.eqlIgnoreCase(method, "PATCH") or
            std.ascii.eqlIgnoreCase(method, "DELETE");
    }

    /// Get expected body size from headers
    pub fn getExpectedBodySize(request: *const http_request.HttpRequest) ?usize {
        if (request.getHeader("Content-Length")) |content_length_str| {
            return std.fmt.parseInt(usize, content_length_str, 10) catch null;
        }
        return null;
    }
};

// Unit tests
test "HttpParser single request parsing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fallback_allocator = arena.allocator();
    const request_data = "GET /test HTTP/1.1\r\nHost: example.com\r\n\r\n";

    const result = try HttpParser.parseSingle(fallback_allocator, request_data);

    try std.testing.expectEqualSlices(u8, "GET", result.request.method);
    try std.testing.expectEqualSlices(u8, "/test", result.request.path);
    try std.testing.expect(HttpParser.validateRequest(&result.request));
}

test "HttpParser method body support" {
    try std.testing.expect(HttpParser.methodSupportsBody("POST"));
    try std.testing.expect(HttpParser.methodSupportsBody("PUT"));
    try std.testing.expect(!HttpParser.methodSupportsBody("GET"));
    try std.testing.expect(!HttpParser.methodSupportsBody("HEAD"));
}
