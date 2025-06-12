const std = @import("std");

/// Backpressure buffer with lazy deallocation optimization.
/// Based on uWebSockets BackPressure implementation patterns.
pub const BackPressure = struct {
    buffer: std.ArrayList(u8),
    pending_removal: u32 = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return Self{
            .buffer = std.ArrayList(u8).init(allocator),
        };
    }

    /// Initialize by moving from another BackPressure (similar to uWebSockets move constructor)
    pub fn initMove(other: *Self) Self {
        const result = Self{
            .buffer = other.buffer,
            .pending_removal = other.pending_removal,
        };
        // Reset the moved-from object
        other.* = Self.init(other.buffer.allocator);
        return result;
    }

    pub fn deinit(self: *Self) void {
        self.buffer.deinit();
    }

    /// Append data to the buffer
    pub fn append(self: *Self, input_data: []const u8) !void {
        try self.buffer.appendSlice(input_data);
    }

    /// Erase bytes from the beginning with lazy deallocation optimization.
    /// Following uWebSockets pattern: only compact when >1/32th needs removal
    pub fn erase(self: *Self, erase_length: u32) void {
        self.pending_removal += erase_length;

        // Always erase a minimum of 1/32th the current backpressure
        if (self.pending_removal > (self.buffer.items.len >> 5)) {
            // Perform the actual removal by moving data
            const remaining_len = self.buffer.items.len - self.pending_removal;
            if (remaining_len > 0) {
                // Move remaining data to front of buffer
                std.mem.copyForwards(u8, self.buffer.items[0..remaining_len], self.buffer.items[self.pending_removal..]); // TODO: would swapRemove() or orderedRemove() be better?
            }

            // Shrink buffer and reset pending removal
            self.buffer.shrinkRetainingCapacity(remaining_len);
            self.pending_removal = 0;
        }
    }

    /// Get effective length (total length - pending removal)
    pub fn length(self: *const Self) usize {
        return self.buffer.items.len - self.pending_removal;
    }

    /// Get pointer to effective data (after pending removal offset). See mutable version below (dataMut)
    pub fn data(self: *const Self) []const u8 {
        return self.buffer.items[self.pending_removal..];
    }

    /// Get mutable pointer to effective data
    pub fn dataMut(self: *Self) []u8 {
        return self.buffer.items[self.pending_removal..];
    }

    /// Clear the entire buffer and reset state
    pub fn clear(self: *Self) void {
        self.pending_removal = 0;
        self.buffer.clearRetainingCapacity(); // TODO: I think clearRetainingCapacity() is sufficient here. Therefore, the shrink() call below is not would not be needed.

        // Force deallocate like uWebSockets buffer.shrink_to_fit().
        self.buffer.shrinkAndFree(0); // Maybe shrinkRetainingCapacity() instead?
    }

    /// Reserve space for future writes (accounting for pending removal)
    pub fn reserve(self: *Self, additional_length: usize) !void {
        // const needed_capacity = self.pending_removal + self.length() + additional_length;
        const needed_capacity = self.pending_removal + additional_length;
        try self.buffer.ensureTotalCapacity(needed_capacity);
    }

    /// Resize buffer to exact size (accounting for pending removal)
    pub fn resize(self: *Self, new_length: usize) !void {
        const total_length = self.pending_removal + new_length;
        try self.buffer.resize(total_length);
    }

    /// Get total buffer length including pending removal (for debugging/metrics)
    pub fn totalLength(self: *const Self) usize {
        return self.buffer.items.len;
    }

    /// Check if buffer is effectively empty
    pub fn isEmpty(self: *const Self) bool {
        return self.length() == 0;
    }

    /// Get current memory usage in bytes
    pub fn memoryUsage(self: *const Self) usize {
        return self.buffer.capacity;
    }
};

// Unit tests
test "BackPressure basic operations" {
    const allocator = std.testing.allocator;

    var bp = BackPressure.init(allocator);
    defer bp.deinit();

    // Test append
    try bp.append("hello");
    try std.testing.expect(bp.length() == 5);
    try std.testing.expectEqualSlices(u8, "hello", bp.data());

    // Test append more data
    try bp.append(" world");
    try std.testing.expect(bp.length() == 11);
    try std.testing.expectEqualSlices(u8, "hello world", bp.data());
}

test "BackPressure lazy deallocation" {
    const allocator = std.testing.allocator;

    var bp = BackPressure.init(allocator);
    defer bp.deinit();

    // Add enough data to trigger lazy deallocation threshold
    const large_data = "x" ** 1024; // 1KB of data
    try bp.append(large_data);

    const initial_len = bp.length();
    try std.testing.expect(initial_len == 1024);

    // Erase small amount - should not trigger compaction
    bp.erase(10);
    try std.testing.expect(bp.length() == 1014);
    try std.testing.expect(bp.pending_removal == 10);
    try std.testing.expect(bp.totalLength() == 1024); // Buffer not compacted yet

    // Erase enough to trigger compaction (>1/32th of 1024 = >32 bytes)
    bp.erase(25); // Total pending = 35 bytes, should trigger compaction
    try std.testing.expect(bp.length() == 989);
    try std.testing.expect(bp.pending_removal == 0); // Should be reset after compaction
    try std.testing.expect(bp.totalLength() == 989); // Buffer compacted
}

test "BackPressure move constructor" {
    const allocator = std.testing.allocator;

    var bp1 = BackPressure.init(allocator);
    defer bp1.deinit();

    try bp1.append("test data");
    try std.testing.expect(bp1.length() == 9);

    var bp2 = BackPressure.initMove(&bp1);
    defer bp2.deinit();

    // bp2 should have the data, bp1 should be reset
    try std.testing.expect(bp2.length() == 9);
    try std.testing.expectEqualSlices(u8, "test data", bp2.data());
    try std.testing.expect(bp1.length() == 0);
}

test "BackPressure clear and memory management" {
    const allocator = std.testing.allocator;

    var bp = BackPressure.init(allocator);
    defer bp.deinit();

    // Use 2048 chars so 4 bytes won't trigger lazy deallocation (2048 >> 5 = 64, so need >64 bytes)
    const test_data = "x" ** 2048;
    try bp.append(test_data);
    bp.erase(4); // Set up pending removal - 4 < 64, so no compaction

    try std.testing.expect(bp.length() == 2044); // 2048 - 4 = 2044
    try std.testing.expect(bp.pending_removal == 4);

    bp.clear();
    try std.testing.expect(bp.length() == 0);
    try std.testing.expect(bp.pending_removal == 0);
    try std.testing.expect(bp.isEmpty());
}
