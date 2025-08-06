const c = @import("c_import.zig").c;
const std = @import("std");
const ConnectionAction = @import("http_types.zig").ConnectionAction;

pub const Header = struct {
    name: []const u8,
    value: []const u8,
};

pub const HttpRequest = struct {
    method: []const u8,
    path: []const u8,
    body_chunk: []const u8,
    headers: []Header,
    minor_version: c_int,
    connection: ConnectionAction = .KeepAlive,

    _header_storage: [MAX_HEADERS]Header = undefined,

    pub fn getHeader(self: *const HttpRequest, name_to_find: []const u8) ?[]const u8 {
        for (self.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name_to_find)) {
                return header.value;
            }
        }
        return null;
    }

    pub fn isKeepAlive(self: *const HttpRequest) bool {
        return self.connection == .KeepAlive;
    }

    pub fn isChunked(self: *const HttpRequest) bool {
        if (self.getHeader("Transfer-Encoding")) |encoding| {
            return std.ascii.eqlIgnoreCase(encoding, "chunked");
        }
        return false;
    }

    /// Clean up owned data - only call this for requests created with initOwned
    /// For arena-allocated requests, just reset the arena instead
    pub fn deinit(self: *HttpRequest, allocator: std.mem.Allocator) void {
        // Free owned string data
        allocator.free(self.method);
        allocator.free(self.path);
        allocator.free(self.body_chunk);

        // Free header names and values
        for (self.headers) |header| {
            allocator.free(header.name);
            allocator.free(header.value);
        }
        allocator.free(self.headers);
    }

    /// Initialize with owned data using StackFallbackAllocator for memory efficiency
    pub fn initOwned(
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        body_chunk: []const u8,
        headers: []const Header,
        minor_version: c_int,
    ) !HttpRequest {
        // Validate sizes for safety
        if (method.len > MAX_URI_SIZE) return ParseError.UriTooLarge;
        if (path.len > MAX_URI_SIZE) return ParseError.UriTooLarge;
        if (headers.len > MAX_HEADERS) return ParseError.TooManyHeaders;

        // Allocate owned copies of all string data
        const owned_method = try allocator.dupe(u8, method);
        const owned_path = try allocator.dupe(u8, path);
        const owned_body = try allocator.dupe(u8, body_chunk);

        var request = HttpRequest{
            .method = owned_method,
            .path = owned_path,
            .body_chunk = owned_body,
            .headers = undefined, // Will be set below
            .minor_version = minor_version,
        };

        // Copy headers with owned strings
        for (headers, 0..) |header, i| {
            if (header.name.len > MAX_HEADER_SIZE or header.value.len > MAX_HEADER_SIZE) {
                return ParseError.HeaderTooLarge;
            }
            request._header_storage[i] = Header{
                .name = try allocator.dupe(u8, header.name),
                .value = try allocator.dupe(u8, header.value),
            };
        }
        request.headers = request._header_storage[0..headers.len];

        // Set connection behavior
        if (request.getHeader("Connection")) |conn_header| {
            if (std.ascii.eqlIgnoreCase(conn_header, "close")) {
                request.connection = .Close;
            }
        }

        return request;
    }

    /// Initialize with persistent owned data for pipeline requests
    /// Caller must call deinit() with the same allocator
    pub fn initPersistent(
        allocator: std.mem.Allocator,
        method: []const u8,
        path: []const u8,
        body_chunk: []const u8,
        headers: []const Header,
        minor_version: c_int,
        connection_action: ConnectionAction,
    ) !HttpRequest {
        // Validate sizes for safety
        if (method.len > MAX_URI_SIZE) return ParseError.UriTooLarge;
        if (path.len > MAX_URI_SIZE) return ParseError.UriTooLarge;
        if (headers.len > MAX_HEADERS) return ParseError.TooManyHeaders;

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
            if (header.name.len > MAX_HEADER_SIZE or header.value.len > MAX_HEADER_SIZE) {
                return ParseError.HeaderTooLarge;
            }
            owned_headers[i] = Header{
                .name = try allocator.dupe(u8, header.name),
                .value = try allocator.dupe(u8, header.value),
            };
            headers_initialized += 1;
        }

        const request = HttpRequest{
            .method = owned_method,
            .path = owned_path,
            .body_chunk = owned_body,
            .headers = owned_headers,
            .minor_version = minor_version,
            .connection = connection_action,
        };

        return request;
    }
};

pub const ParseError = error{
    PartialRequest,
    ParserError,
    OutOfMemory,
    TooManyHeaders,
    RequestTooLarge,
    HeaderTooLarge,
    UriTooLarge,
    PipelineRejected,
    PartialTimeoutExceeded,
    TooManyPartialRequests,
    ConnectionAbused,
};

const MAX_HEADERS = 64;
// Safety limits to prevent buffer overflow attacks
pub const MAX_REQUEST_SIZE = 64 * 1024; // 64KB total request size
pub const MAX_HEADER_SIZE = 8 * 1024; // 8KB per header
pub const MAX_URI_SIZE = 4 * 1024; // 4KB URI length
pub const MAX_PIPELINE_DEPTH = 1; // Disable HTTP pipelining for security (like nginx default)
pub const MAX_PARTIAL_ACCUMULATION_TIME_MS = 30000; // 30s max time to accumulate partial requests
pub const MAX_PARTIAL_REQUESTS_PER_CONNECTION = 3; // Maximum partial requests before closing connection

/// Safe HTTP request parsing with memory ownership and buffer overflow protection
/// Uses StackFallbackAllocator (4KB stack buffer) with arena fallback for optimal performance
pub fn parseRequestSafe(
    fallback_allocator: std.mem.Allocator,
    buffer: []const u8,
    previous_buffer_len: usize,
) ParseError!struct { request: HttpRequest, consumed: usize } {
    // Use 4KB stack buffer for typical requests, fallback to heap for large ones
    var stack_fallback = std.heap.stackFallback(4096, fallback_allocator);
    const allocator = stack_fallback.get();
    // Safety checks
    if (buffer.len > MAX_REQUEST_SIZE) {
        return ParseError.RequestTooLarge;
    }

    // Check for request line size limits before parsing
    if (buffer.len > 0) {
        // Find first CRLF to check request line size
        if (std.mem.indexOf(u8, buffer, "\r\n")) |crlf_pos| {
            if (crlf_pos > MAX_URI_SIZE + 32) { // 32 bytes for method + version + spaces
                return ParseError.UriTooLarge;
            }
        }
    }

    var method_ptr: [*c]const u8 = undefined;
    var method_len: usize = 0;
    var path_ptr: [*c]const u8 = undefined;
    var path_len: usize = 0;
    var minor_version: c_int = 0;
    var phr_headers_buf: [MAX_HEADERS]c.phr_header = undefined;
    var num_headers: usize = MAX_HEADERS;

    const ret = c.phr_parse_request(
        buffer.ptr,
        buffer.len,
        &method_ptr,
        &method_len,
        &path_ptr,
        &path_len,
        &minor_version,
        &phr_headers_buf[0],
        &num_headers,
        previous_buffer_len,
    );

    switch (ret) {
        -1 => return ParseError.ParserError,
        -2 => return ParseError.PartialRequest,
        else => {},
    }

    const consumed_by_headers: usize = @intCast(ret);

    // Enhanced safety checks with specific error messages
    if (method_len == 0 or method_len > 16) { // Methods should be reasonable length
        return ParseError.ParserError;
    }
    if (path_len == 0 or path_len > MAX_URI_SIZE) {
        return ParseError.UriTooLarge;
    }
    if (num_headers > MAX_HEADERS) {
        return ParseError.TooManyHeaders;
    }

    // Additional safety checks
    if (method_len > MAX_URI_SIZE) return ParseError.UriTooLarge;
    if (path_len > MAX_URI_SIZE) return ParseError.UriTooLarge;
    if (num_headers > MAX_HEADERS) return ParseError.TooManyHeaders;

    // Create temporary header array for validation and copying
    var temp_headers: [MAX_HEADERS]Header = undefined;
    for (phr_headers_buf[0..num_headers], 0..) |phr_h, i| {
        if (phr_h.name_len > MAX_HEADER_SIZE or phr_h.value_len > MAX_HEADER_SIZE) {
            return ParseError.HeaderTooLarge;
        }
        temp_headers[i] = Header{
            .name = phr_h.name[0..phr_h.name_len],
            .value = phr_h.value[0..phr_h.value_len],
        };
    }

    // Create owned request using StackFallbackAllocator
    const request = try HttpRequest.initOwned(
        allocator,
        method_ptr[0..method_len],
        path_ptr[0..path_len],
        buffer[consumed_by_headers..], // body_chunk
        temp_headers[0..num_headers],
        minor_version,
    );

    return .{ .request = request, .consumed = consumed_by_headers };
}
