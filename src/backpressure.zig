const std = @import("std");

pub const BackPressure = struct {
    buffer: std.ArrayList(u8),
    pending_removal: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) BackPressure {
        return BackPressure{
            .buffer = std.ArrayList(u8).init(allocator),
        };
    }

    pub fn deinit(self: *BackPressure) void {
        self.buffer.deinit();
    }

    pub fn append(self: *BackPressure, input_data: []const u8) !void {
        try self.buffer.appendSlice(input_data);
    }

    // Erase bytes from the beginning with lazy deallocation optimization.
    /// Always erase a minimum of 1/32th the current backpressure
    pub fn erase(self: *BackPressure, erase_length: usize) void {
        const erase_u32 = if (erase_length > std.math.maxInt(u32)) std.math.maxInt(u32) else @as(u32, @intCast(erase_length));
        self.pending_removal += erase_u32;

        // Always erase a minimum of 1/32th the current backpressure
        if (self.pending_removal > (self.buffer.items.len >> 5)) {
            // Perform the actual removal by moving data
            const remaining_len = if (self.buffer.items.len > self.pending_removal)
                self.buffer.items.len - self.pending_removal
            else
                0;

            if (remaining_len > 0 and self.pending_removal < self.buffer.items.len) {
                // Use memmove-style operation for potentially overlapping regions
                std.mem.copyBackwards(u8, self.buffer.items[0..remaining_len], self.buffer.items[self.pending_removal..]);
            }

            // Shrink buffer and reset pending removal
            self.buffer.shrinkRetainingCapacity(remaining_len);
            self.pending_removal = 0;
        }
    }

    /// Get effective length (buffer length - pending removal)
    pub fn length(self: *const BackPressure) usize {
        return if (self.buffer.items.len > self.pending_removal) self.buffer.items.len - self.pending_removal else 0;
    }

    /// Get total buffer length including pending removal (useful for debugging/metrics)
    pub fn totalLength(self: *const BackPressure) usize {
        return self.buffer.items.len;
    }

    /// Get pointer to effective data (after pending removal offset). See mutable - dataMut
    pub fn data(self: *const BackPressure) []const u8 {
        return if (self.pending_removal < self.buffer.items.len)
            self.buffer.items[self.pending_removal..]
        else
            self.buffer.items[self.buffer.items.len..]; // Empty slice
    }

    /// Get mutable pointer to effective data
    pub fn dataMut(self: *BackPressure) []u8 {
        return if (self.pending_removal < self.buffer.items.len)
            self.buffer.items[self.pending_removal..]
        else
            self.buffer.items[self.buffer.items.len..]; // Empty slice
    }

    /// Clear the entire buffer and reset state
    pub fn clear(self: *BackPressure) void {
        self.pending_removal = 0;
        self.buffer.clearAndFree();
    }

    /// Reserve space for future writes (accounting for pending removal)
    /// Use length() to determine current effective data size if needed.
    /// Example: reserve(length() + 512) to ensure space for 512 additional bytes.
    pub fn reserve(self: *BackPressure, effective_length: usize) !void {
        try self.buffer.ensureTotalCapacity(self.pending_removal + effective_length);
    }

    /// Resize buffer to exact size (accounting for pending removal)
    pub fn resize(self: *BackPressure, new_length: usize) !void {
        const total_length = self.pending_removal + new_length;
        try self.buffer.resize(total_length);
    }

    /// Check if buffer is effectively empty
    pub fn isEmpty(self: *const BackPressure) bool {
        return self.length() == 0;
    }

    /// Get current allocated/reserved memory size.
    pub fn memoryUsage(self: *const BackPressure) usize {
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

test "BackPressure reserve capacity" {
    const allocator = std.testing.allocator;

    var bp = BackPressure.init(allocator);
    defer bp.deinit();

    try bp.reserve(100);
    try std.testing.expect(bp.memoryUsage() >= 100);

    // Add some data and set up pending removal
    try bp.append("hello world");
    bp.erase(6); // Remove "hello ", leaving "world"

    const effective_len = bp.length(); // Should be 5 ("world")
    try std.testing.expect(effective_len == 5);

    // Reserve space for effective length + additional bytes
    // This should account for pending_removal (6) + effective data (5) + new space (50)
    try bp.reserve(effective_len + 50);
    try std.testing.expect(bp.memoryUsage() >= 6 + 5 + 50); // pending_removal + effective_len + requested_additional

    // Verify we can actually append the reserved amount
    const large_append = "x" ** 50;
    try bp.append(large_append);
    try std.testing.expect(bp.length() == 55); // 5 + 50
}
