/// Enum to represent the desired connection behavior after a request completes.
pub const ConnectionAction = enum {
    KeepAlive,
    Close,
};

// HTTP Status enum optimized for HTTP/1.1+ (no reason phrases)
pub const HttpStatus = enum(u8) {
    // 1xx Informational
    continue_status,
    switching_protocols,
    processing,
    early_hints,

    // 2xx Success
    ok,
    created,
    accepted,
    non_authoritative_information,
    no_content,
    reset_content,
    partial_content,
    multi_status,
    already_reported,
    im_used,

    // 3xx Redirection
    multiple_choices,
    moved_permanently,
    found,
    see_other,
    not_modified,
    temporary_redirect,
    permanent_redirect,

    // 4xx Client Error
    bad_request,
    unauthorized,
    payment_required,
    forbidden,
    not_found,
    method_not_allowed,
    not_acceptable,
    proxy_authentication_required,
    request_timeout,
    conflict,
    gone,
    length_required,
    precondition_failed,
    payload_too_large,
    uri_too_long,
    unsupported_media_type,
    range_not_satisfiable,
    expectation_failed,
    im_a_teapot,
    misdirected_request,
    unprocessable_entity,
    locked,
    failed_dependency,
    too_early,
    upgrade_required,
    precondition_required,
    too_many_requests,
    request_header_fields_too_large,
    unavailable_for_legal_reasons,

    // 5xx Server Error
    internal_server_error,
    not_implemented,
    bad_gateway,
    service_unavailable,
    gateway_timeout,
    http_version_not_supported,
    variant_also_negotiates,
    insufficient_storage,
    loop_detected,
    not_extended,
    network_authentication_required,

    const codes = [_][]const u8{
        // 1xx Informational
        "100", "101", "102", "103",
        // 2xx Success
        "200", "201", "202", "203",
        "204", "205", "206", "207",
        "208", "226",
        // 3xx Redirection
        "300", "301",
        "302", "303", "304", "307",
        "308",
        // 4xx Client Error
        "400", "401", "402",
        "403", "404", "405", "406",
        "407", "408", "409", "410",
        "411", "412", "413", "414",
        "415", "416", "417", "418",
        "421", "422", "423", "424",
        "425", "426", "428", "429",
        "431", "451",
        // 5xx Server Error
        "500", "501",
        "502", "503", "504", "505",
        "506", "507", "508", "510",
        "511",
    };

    pub inline fn toCode(self: HttpStatus) []const u8 {
        return codes[@intFromEnum(self)];
    }
};

// const HttpMethod = enum {
//     GET,
//     POST,
//     PUT,
//     DELETE,
//     PATCH,
//     HEAD,
//     OPTIONS,
//     CONNECT,
//     TRACE,

//     pub fn fromString(method: []const u8) !HttpMethod {
//         const method_map = std.StaticStringMap(HttpMethod).initComptime(.{
//             .{ "GET", .GET },
//             .{ "POST", .POST },
//             .{ "PUT", .PUT },
//             .{ "DELETE", .DELETE },
//             .{ "PATCH", .PATCH },
//             .{ "HEAD", .HEAD },
//             .{ "OPTIONS", .OPTIONS },
//             .{ "CONNECT", .CONNECT },
//             .{ "TRACE", .TRACE },
//         });
//         return method_map.get(method) orelse error.InvalidMethod;
//     }
// };
