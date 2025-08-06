const std = @import("std");
const http_request = @import("src/http_request.zig");

test "memory safety - owned request data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fallback_allocator = arena.allocator();

    const request_data = "GET /test HTTP/1.1\r\nHost: example.com\r\nContent-Length: 0\r\n\r\n";

    const result = try http_request.parseRequestSafe(fallback_allocator, request_data, 0);
    const request = result.request;

    // Verify all data is properly owned
    try std.testing.expectEqualSlices(u8, "GET", request.method);
    try std.testing.expectEqualSlices(u8, "/test", request.path);
    try std.testing.expectEqual(@as(c_int, 1), request.minor_version);
    try std.testing.expectEqual(@as(usize, 2), request.headers.len);

    // Verify headers are owned
    try std.testing.expectEqualSlices(u8, "Host", request.headers[0].name);
    try std.testing.expectEqualSlices(u8, "example.com", request.headers[0].value);
    try std.testing.expectEqualSlices(u8, "Content-Length", request.headers[1].name);
    try std.testing.expectEqualSlices(u8, "0", request.headers[1].value);

    // Test header access
    const host = request.getHeader("Host");
    try std.testing.expect(host != null);
    try std.testing.expectEqualSlices(u8, "example.com", host.?);
}

test "buffer overflow protection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fallback_allocator = arena.allocator();

    // Create a request that exceeds MAX_REQUEST_SIZE
    var large_request = std.ArrayList(u8).init(std.testing.allocator);
    defer large_request.deinit();

    try large_request.appendSlice("GET /");
    // Add a very long path that exceeds MAX_URI_SIZE
    for (0..http_request.MAX_URI_SIZE + 100) |_| {
        try large_request.append('a');
    }
    try large_request.appendSlice(" HTTP/1.1\r\n\r\n");

    const result = http_request.parseRequestSafe(fallback_allocator, large_request.items, 0);
    try std.testing.expectError(http_request.ParseError.UriTooLarge, result);
}

test "partial request handling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const fallback_allocator = arena.allocator();

    // Partial request - missing final CRLF
    const partial_data = "GET /test HTTP/1.1\r\nHost: example.com\r\n";

    const result = http_request.parseRequestSafe(fallback_allocator, partial_data, 0);
    try std.testing.expectError(http_request.ParseError.PartialRequest, result);
}
