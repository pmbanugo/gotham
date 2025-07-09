pub const SSL: c_int = 0; // 0 for no SSL, 1 for SSL enabled

pub const CORK_BUFFER_SIZE: u16 = 16 * 1024;

// HTTP timeout in seconds
pub const HTTP_TIMEOUT_S: c_int = 10;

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
