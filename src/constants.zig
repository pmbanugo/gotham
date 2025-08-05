const std = @import("std");

// SSL constants for uSockets API (explicit values instead of @intFromBool)
pub const SSL_DISABLED: c_int = 0;
pub const SSL_ENABLED: c_int = 1;

// Helper function to get SSL parameter safely
pub inline fn sslParam(comptime SSL: bool) c_int {
    return if (SSL) SSL_ENABLED else SSL_DISABLED;
}

// Safe integer conversion functions to prevent overflow
pub fn safeCastToU32(value: usize) !u32 {
    if (value > std.math.maxInt(u32)) {
        return error.IntegerOverflow;
    }
    return @intCast(value);
}

pub fn safeCastToI32(value: usize) !i32 {
    if (value > std.math.maxInt(i32)) {
        return error.IntegerOverflow;
    }
    return @intCast(value);
}

pub fn safeCastToUsize(value: c_int) usize {
    if (value < 0) return 0;
    return @intCast(value);
}

pub const CORK_BUFFER_SIZE: u16 = 16 * 1024;

// HTTP timeout constants (aligned with uSockets 4-second granularity)
pub const HTTP_TIMEOUT_S: c_int = 12; // 12 seconds, rounded to next 4-second boundary
pub const HTTP_IDLE_TIMEOUT_S: c_int = 12; // Maximum delay until HTTP connection is terminated

/// Minimum receive throughput per second for slow loris protection.
/// Clients uploading less than 16KB/sec get dropped to prevent slow loris attacks.
/// Used in combination with HTTP_IDLE_TIMEOUT_S to ensure clients send at least
/// HTTP_RECEIVE_THROUGHPUT_BYTES * HTTP_IDLE_TIMEOUT_S bytes per timeout period.
pub const HTTP_RECEIVE_THROUGHPUT_BYTES: c_int = 16 * 1024;

// Common MIME types for Content-Type headers
pub const MIME_TYPE = struct {
    pub const TEXT_PLAIN = "text/plain";
    pub const TEXT_HTML = "text/html; charset=utf-8";
    pub const APPLICATION_JSON = "application/json";
    pub const APPLICATION_XML = "application/xml";
    pub const APPLICATION_OCTET_STREAM = "application/octet-stream";
    pub const APPLICATION_FORM_URLENCODED = "application/x-www-form-urlencoded";
    pub const MULTIPART_FORM_DATA = "multipart/form-data";
    pub const IMAGE_JPEG = "image/jpeg";
    pub const IMAGE_PNG = "image/png";
    pub const IMAGE_GIF = "image/gif";
    pub const TEXT_CSS = "text/css";
    pub const APPLICATION_JAVASCRIPT = "application/javascript";
};

// Multi-tier write system types
pub const SendBufferAttribute = enum {
    needs_nothing, // Cork buffer success - no further action needed
    needs_uncork, // Cork buffer used - needs flush
    needs_drain, // Must use socket buffer - backpressure detected
};

pub const SendBufferResult = struct {
    buffer: []u8,
    attribute: SendBufferAttribute,
};
