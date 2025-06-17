pub const SSL: c_int = 1; // Or 0, depending the the build configuration

pub const CORK_BUFFER_SIZE: u16 = 16 * 1024;

// HttpResponse state flags
pub const HTTP_STATUS_WRITTEN: u8 = 1 << 0;
pub const HTTP_HEADERS_WRITTEN: u8 = 1 << 1;
pub const HTTP_BODY_STARTED: u8 = 1 << 2;
pub const HTTP_RESPONSE_ENDED: u8 = 1 << 3;
pub const HTTP_CONNECTION_CLOSE: u8 = 1 << 4;
pub const HTTP_CHUNKED_ENCODING: u8 = 1 << 5;

// // Multi-tier write system types
// pub const SendBufferAttribute = enum {
//     needs_nothing, // Cork buffer success - no further action needed
//     needs_uncork, // Cork buffer used - needs flush
//     needs_drain, // Must use socket buffer - backpressure detected
// };

// pub const SendBufferResult = struct {
//     buffer: []u8,
//     attribute: SendBufferAttribute,
// };
