const std = @import("std");
const net = std.net;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa.deinit();

    std.log.info("Testing true HTTP/1.1 pipelining...", .{});

    // Connect to the server
    const address = try net.Address.parseIp("127.0.0.1", 3000);
    const stream = try net.tcpConnectToAddress(address);
    defer stream.close();

    // Create a single buffer with 3 HTTP requests concatenated
    const pipeline_request =
        "GET / HTTP/1.1\r\n" ++
        "Host: localhost:3000\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n" ++
        "GET /about HTTP/1.1\r\n" ++
        "Host: localhost:3000\r\n" ++
        "Connection: keep-alive\r\n" ++
        "\r\n" ++
        "GET /contact HTTP/1.1\r\n" ++
        "Host: localhost:3000\r\n" ++
        "Connection: close\r\n" ++
        "\r\n";

    // Send all 3 requests in a single TCP packet
    std.log.info("Sending 3 requests in single buffer (length: {})", .{pipeline_request.len});
    _ = try stream.writeAll(pipeline_request);

    // Read response
    var response_buffer: [4096]u8 = undefined;
    const bytes_read = try stream.readAll(&response_buffer);

    std.log.info("Received response ({} bytes):", .{bytes_read});
    std.log.info("{s}", .{response_buffer[0..bytes_read]});
}
