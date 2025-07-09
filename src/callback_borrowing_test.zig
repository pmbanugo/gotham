const std = @import("std");
const http_response_data = @import("http_response_data.zig");

/// Test to demonstrate and validate the callback borrowing pattern
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    defer {
        const deinit_status = gpa.deinit();
        if (deinit_status == .leak) {
            std.log.err("❌ Memory leak detected!", .{});
            std.process.exit(1);
        } else {
            std.log.info("✅ No memory leaks detected", .{});
        }
    }
    const allocator = gpa.allocator();

    std.log.info("=== Callback Borrowing Pattern Test ===", .{});

    // Test 1: Normal callback that doesn't call markDone
    try testNormalCallback(allocator);

    // Test 2: Callback that calls markDone (simulating response.end())
    try testCallbackThatCallsMarkDone(allocator);

    // Test 3: Reentrancy protection (callback that tries to call callOnWritable again)
    try testReentrancyProtection(allocator);

    std.log.info("✅ All callback borrowing tests passed!", .{});
}

fn testNormalCallback(allocator: std.mem.Allocator) !void {
    std.log.info("\n--- Test 1: Normal Callback ---", .{});

    var response_data = http_response_data.HttpResponseData(false).init(allocator);
    defer response_data.deinit();

    // Set up a normal callback
    response_data.on_writable = struct {
        fn normalCallback(offset: usize) bool {
            std.log.info("  📝 Normal callback called with offset: {}", .{offset});
            return true;
        }
    }.normalCallback;

    const original_handler = response_data.on_writable;

    // Call the writable handler
    const result = response_data.callOnWritable(1024);

    std.log.info("  ✓ callOnWritable returned: {}", .{result});
    std.log.info("  ✓ Handler preserved: {}", .{response_data.on_writable == original_handler});

    if (response_data.on_writable != original_handler) {
        return error.HandlerNotPreserved;
    }
}

fn testCallbackThatCallsMarkDone(allocator: std.mem.Allocator) !void {
    std.log.info("\n--- Test 2: Callback That Calls markDone ---", .{});

    var response_data = http_response_data.HttpResponseData(false).init(allocator);
    defer response_data.deinit();

    // We'll use a global variable to simulate the callback calling markDone
    // In real usage, this would be a closure that captures the response
    const CallbackState = struct {
        var test_response_data: ?*http_response_data.HttpResponseData(false) = null;

        fn callbackThatCallsMarkDone(offset: usize) bool {
            std.log.info("  📝 Callback called with offset: {}", .{offset});
            std.log.info("  🔚 Callback calling markDone()...", .{});

            // In real usage, this would be something like response.end()
            // which internally calls markDone()
            if (test_response_data) |data| {
                data.markDone();
            }

            std.log.info("  ✓ markDone() called successfully", .{});
            return true;
        }
    };

    CallbackState.test_response_data = &response_data;
    defer CallbackState.test_response_data = null;

    // Simulate starting to handle a request (like uWebSockets does in HttpContext)
    response_data.state.response_pending = true;

    response_data.on_writable = CallbackState.callbackThatCallsMarkDone;

    const original_state = response_data.state;

    // Call the writable handler
    const result = response_data.callOnWritable(2048);

    std.log.info("  ✓ callOnWritable returned: {}", .{result});
    std.log.info("  ✓ Handler correctly cleared: {}", .{response_data.on_writable == null});
    std.log.info("  ✓ State changed (markDone called): {} -> {}", .{ original_state, response_data.state });

    // Verify that the handler was properly cleared and state changed
    if (response_data.on_writable != null) {
        return error.HandlerNotCleared;
    }

    if (response_data.state.response_pending) {
        return error.MarkDoneNotCalled;
    }
}

fn testReentrancyProtection(allocator: std.mem.Allocator) !void {
    std.log.info("\n--- Test 3: Reentrancy Protection ---", .{});

    var response_data = http_response_data.HttpResponseData(false).init(allocator);
    defer response_data.deinit();

    // Use a global state to track reentrancy
    const ReentrantState = struct {
        var test_response_data: ?*http_response_data.HttpResponseData(false) = null;
        var call_count: u32 = 0;

        fn reentrantCallback(offset: usize) bool {
            call_count += 1;
            std.log.info("  📝 Reentrant callback called #{} with offset: {}", .{ call_count, offset });

            if (call_count == 1) {
                std.log.info("  🔄 Attempting recursive callOnWritable...", .{});
                if (test_response_data) |data| {
                    const recursive_result = data.callOnWritable(offset + 100);
                    std.log.info("  ✓ Recursive call returned: {}", .{recursive_result});
                }
            }

            return true;
        }
    };

    ReentrantState.test_response_data = &response_data;
    ReentrantState.call_count = 0;
    defer ReentrantState.test_response_data = null;

    response_data.on_writable = ReentrantState.reentrantCallback;

    // Call the writable handler
    const result = response_data.callOnWritable(3072);

    std.log.info("  ✓ callOnWritable returned: {}", .{result});
    std.log.info("  ✓ Total callback invocations: {}", .{ReentrantState.call_count});
    std.log.info("  ✓ Handler still exists: {}", .{response_data.on_writable != null});

    // The callback should have been called only once because the recursive
    // call sees the placeholder and just returns true without calling the real callback
    if (ReentrantState.call_count != 1) {
        std.log.err("Expected 1 callback invocation, got {}", .{ReentrantState.call_count});
        return error.IncorrectCallCount;
    }
}
