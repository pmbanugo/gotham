const std = @import("std");
const c = @import("c_import.zig").c;
const constants = @import("constants.zig");

/// Equivalent to uWebSockets' LoopData
/// Manages per-loop state including cork buffer and deferred operations
pub const LoopContext = struct {
    const Self = @This();

    // Cork buffer for efficient writing (equivalent to LoopData cork buffer)
    cork_buffer: [constants.CORK_BUFFER_SIZE]u8 = undefined,
    cork_offset: u32 = 0,
    corked_socket: ?*c.us_socket_t = null,

    // Deferred operations (equivalent to LoopData defer queues)
    defer_mutex: std.Thread.Mutex = std.Thread.Mutex{},
    current_defer_queue: u8 = 0,
    defer_queues: [2]std.ArrayList(*const fn () void),

    // Pre/post handlers (equivalent to LoopData pre/post handlers)
    // [I want to revisit this once I'm done with HTTP(S) implementation, then determine if we need still use this]
    pre_handlers: std.HashMap(*anyopaque, *const fn (*anyopaque) void, std.hash_map.AutoContext(*anyopaque), std.hash_map.default_max_load_percentage),
    post_handlers: std.HashMap(*anyopaque, *const fn (*anyopaque) void, std.hash_map.AutoContext(*anyopaque), std.hash_map.default_max_load_percentage),

    // Date caching (equivalent to LoopData date caching)
    date_cache: [32]u8 = undefined,
    cache_timepoint: i64 = 0,

    // Timer for updating date
    date_timer: ?*c.us_timer_t = null,

    // Silent mode flag
    no_mark: bool = true,

    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !Self {
        var self = Self{
            .defer_queues = [_]std.ArrayList(*const fn () void){
                std.ArrayList(*const fn () void).init(allocator),
                std.ArrayList(*const fn () void).init(allocator),
            },
            .pre_handlers = std.HashMap(*anyopaque, *const fn (*anyopaque) void, std.hash_map.AutoContext(*anyopaque), std.hash_map.default_max_load_percentage).init(allocator),
            .post_handlers = std.HashMap(*anyopaque, *const fn (*anyopaque) void, std.hash_map.AutoContext(*anyopaque), std.hash_map.default_max_load_percentage).init(allocator),
            .allocator = allocator,
        };

        self.updateDate();
        return self;
    }

    // TODO: deallocation could be simpler if we used ArenaAllocators? Could be fixed later, for now let's go with the flow
    pub fn deinit(self: *Self) void {
        // Clean up defer queues
        for (&self.defer_queues) |*queue| {
            queue.deinit();
        }

        // Clean up pre/post handlers
        self.pre_handlers.deinit();
        self.post_handlers.deinit();
    }

    /// Update the cached date string (equivalent to LoopData::updateDate)
    pub fn updateDate(self: *Self) void {
        const now = std.time.timestamp();
        self.cache_timepoint = now;

        // Format date as RFC 7231 format: "Day, DD Mon YYYY HH:MM:SS GMT"
        const epoch_seconds: u64 = @intCast(now);
        const epoch_day = std.time.epoch.EpochDay{ .day = @intCast(epoch_seconds / std.time.s_per_day) };
        const day_seconds = epoch_seconds % std.time.s_per_day;
        const year_day = epoch_day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();

        const hours = day_seconds / std.time.s_per_hour;
        const minutes = (day_seconds % std.time.s_per_hour) / std.time.s_per_min;
        const seconds = day_seconds % std.time.s_per_min;
        const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
        const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

        // Calculate day of week (Sunday = 0)
        const days_since_epoch = epoch_day.day;
        const day_of_week = (days_since_epoch + 4) % 7; // Epoch (1970-01-01) was Thursday (4)

        const day_name = day_names[day_of_week];
        const month_name = month_names[@intCast(@as(u8, @intCast(month_day.month.numeric())) - 1)];

        _ = std.fmt.bufPrint(&self.date_cache, "{s}, {:02} {s} {} {:02}:{:02}:{:02} GMT", .{
            day_name,
            month_day.day_index + 1,
            month_name,
            year_day.year,
            hours,
            minutes,
            seconds,
        }) catch {
            // Fallback to a simple format if formatting fails
            _ = std.fmt.bufPrint(&self.date_cache, "Thu, 01 Jan 1970 00:00:00 GMT", .{}) catch {};
        };
    }

    /// Get the cached date string
    pub fn getDate(self: *const Self) []const u8 {
        // Find the null terminator or return the whole buffer
        // TODO (hint): There might be a better way but I'll figure it out later
        for (self.date_cache, 0..) |byte, i| {
            if (byte == 0) return self.date_cache[0..i];
        }
        return &self.date_cache;
    }

    /// Cork buffer access for efficient writing
    pub fn getCorkBuffer(self: *Self) []u8 {
        return self.cork_buffer[self.cork_offset..];
    }

    /// Advance cork buffer offset with bounds checking
    pub fn advanceCorkOffset(self: *Self, bytes: u32) void {
        const new_offset = self.cork_offset + bytes;
        if (new_offset <= constants.CORK_BUFFER_SIZE) {
            self.cork_offset = new_offset;
        } else {
            std.log.err("Cork offset advance would exceed buffer size - clamping to max", .{});
            self.cork_offset = constants.CORK_BUFFER_SIZE;
        }
    }

    /// Reset cork buffer
    pub fn resetCorkBuffer(self: *Self) void {
        self.cork_offset = 0;
        self.corked_socket = null;
    }

    /// Force cleanup cork buffer state - emergency recovery
    pub fn forceCleanupCorkBuffer(self: *Self) void {
        if (self.cork_offset > 0) {
            std.log.warn("Force cleaning cork buffer with {} bytes of data", .{self.cork_offset});
        }
        self.cork_offset = 0;
        self.corked_socket = null;
    }

    /// Get available cork buffer space
    pub fn getAvailableCorkSpace(self: *const Self) u32 {
        return constants.CORK_BUFFER_SIZE - self.cork_offset;
    }

    // It is a way to schedule work to be run "soon," but not right now.
    // Very similar to setImmediate, process.nextTick, or queueMicrotask in Node.js.
    /// Defer a function to be executed later, on the loop's thread of execution
    /// This function adds the callback to the current defer queue and wakes up the loop
    /// to ensure the dual-queue pattern works correctly (matching uWebSockets behavior)
    pub fn deferFunction(self: *Self, loop: *c.us_loop_t, func: *const fn () void) !void {
        self.defer_mutex.lock();
        defer self.defer_mutex.unlock();

        try self.defer_queues[self.current_defer_queue].append(func);
        // self.defer_mutex.unlock();

        // This matches the uWebSockets pattern: defer() -> us_wakeup_loop() -> wakeupCb()
        c.us_wakeup_loop(loop);
    }

    /// Execute all deferred functions
    pub fn executeDeferredFunctions(self: *Self) void {
        // Swap current_defer_queue
        self.defer_mutex.lock();
        const old_defer_queue = self.current_defer_queue;
        // This is accurate as long as we only have 2 queues as per `defer_queues`.
        // Alternatively, you can use to toggle irrespective of the queue size:
        // self.current_defer_queue = (self.current_defer_queue + 1) % 2;
        self.current_defer_queue ^= 1; // Toggle between 0 and 1.
        self.defer_mutex.unlock();

        // Drain the queue (process the OLD queue while new defers go to the NEW queue)
        const queue = &self.defer_queues[old_defer_queue];
        for (queue.items) |func| {
            func();
        }
        queue.clearRetainingCapacity(); // Clear the old queue, reusing allocated memory
    }
};

// Legacy support for existing code (TODO: remove in future versions)
pub const LoopData = LoopContext;

// Get loop data from us_loop_t
// could also be named getLoopData --
pub fn getLoopContext(loop: *c.us_loop_t) *LoopContext {
    return @ptrCast(@alignCast(c.us_loop_ext(loop)));
}
