//! Note: In a real application, you'd want to register cleanup()
//! to be called at program exit, possibly using std.process.exit
//! or a defer in your main function.

const std = @import("std");
const c = @import("c_import.zig").c;
const loop_context_module = @import("loop_context.zig");
const LoopContext = loop_context_module.LoopContext;
const getLoopContext = loop_context_module.getLoopContext;

/// Thread-local loop storage for automatic cleanup
/// Equivalent to uWebSockets' LoopCleaner pattern
const LoopCleaner = struct {
    loop: ?*Loop = null,
    clean_me: bool = false,

    fn deinit(self: *LoopCleaner) void {
        if (self.loop != null and self.clean_me) {
            self.loop.?.free();
        }
    }
};

// Thread-local storage for lazy loop initialization
threadlocal var lazy_loop: LoopCleaner = LoopCleaner{};

/// Register cleanup to be called on thread/program exit
/// This ensures proper resource cleanup
pub fn registerCleanup() void {
    // In a production implementation, you'd register with std.process.exit or similar
    // For now, this is a placeholder for explicit cleanup registration
    lazy_loop.clean_me = true;
}

/// Explicit cleanup function - call before thread/program termination
pub fn cleanupResources() void {
    lazy_loop.deinit();
    lazy_loop = LoopCleaner{};
}

/// Zig equivalent of uWebSockets Loop.h
/// Wraps us_loop_t and provides high-level loop management
pub const Loop = struct {
    // Note: The Loop struct in C++ is actually a typedef/cast of us_loop_t
    // We'll store a pointer to the underlying us_loop_t for the same effect
    us_loop: *c.us_loop_t,

    // const Self = Loop;
    const Self = @This();

    /// Wakeup callback - handles deferred function execution
    /// Equivalent to uWebSockets' wakeupCb
    fn wakeupCallback(loop: ?*c.us_loop_t) callconv(.C) void {
        if (loop == null) return;

        const loop_context = loop_context_module.getLoopContext(loop.?);
        loop_context.executeDeferredFunctions();
    }

    /// Pre-iteration callback - called before each event loop iteration
    /// Equivalent to uWebSockets' preCb
    fn preCallback(loop: ?*c.us_loop_t) callconv(.C) void {
        if (loop == null) return;

        const loop_context = loop_context_module.getLoopContext(loop.?);

        // Execute pre-handlers
        var iterator = loop_context.pre_handlers.iterator();
        while (iterator.next()) |entry| {
            const handler = entry.value_ptr.*;
            handler(entry.key_ptr.*);
        }
    }

    /// Post-iteration callback - called after each event loop iteration
    /// Equivalent to uWebSockets' postCb
    fn postCallback(loop: ?*c.us_loop_t) callconv(.C) void {
        if (loop == null) return;

        var loop_ctx = loop_context_module.getLoopContext(loop.?);

        // Cork buffer should be consumed within callback, not held across iterations
        if (loop_ctx.corked_socket != null) {
            // Force cleanup instead of panic - this is a safety recovery
            std.log.warn("Cork buffer held across loop iterations - forcing cleanup to prevent memory leak", .{});
            loop_ctx.forceCleanupCorkBuffer();
        }
    }

    /// Initialize LoopContext data in us_loop_t extension area
    /// Equivalent to uWebSockets' Loop::init()
    fn init(self: *Self, allocator: std.mem.Allocator) !*Self {
        // Get the extension area of the us_loop_t
        const ext_ptr = c.us_loop_ext(self.us_loop);

        // Initialize LoopContext in the extension area
        const loop_context: *LoopContext = @ptrCast(@alignCast(ext_ptr));
        loop_context.* = try LoopContext.init(allocator);

        // Set up the date timer (equivalent to dateTimer setup in uWebSockets)
        const timer = c.us_create_timer(self.us_loop, 1, @sizeOf(*LoopContext));
        if (timer != null) {
            loop_context.date_timer = timer;

            // Store pointer to LoopContext in timer extension
            const timer_ext = c.us_timer_ext(timer);
            const timer_data: **LoopContext = @ptrCast(@alignCast(timer_ext));
            timer_data.* = loop_context;

            // Set timer to update date every second
            _ = c.us_timer_set(timer, dateTimerCallback, 1000, 1000);
        }

        return self;
    }

    /// Timer callback for updating cached date
    /// Equivalent to the lambda in uWebSockets' Loop::create()
    fn dateTimerCallback(timer: ?*c.us_timer_t) callconv(.C) void {
        if (timer == null) return;

        const timer_ext = c.us_timer_ext(timer.?);
        const timer_data: **LoopContext = @ptrCast(@alignCast(timer_ext));
        const loop_context = timer_data.*;

        loop_context.updateDate();
    }

    /// Create a new loop with callbacks
    /// Equivalent to uWebSockets' Loop::create()
    fn create(hint: ?*anyopaque, allocator: std.mem.Allocator) !*Self {
        // Create us_loop_t with our callbacks and LoopContext size
        const us_loop = c.us_create_loop(hint, wakeupCallback, preCallback, postCallback, @sizeOf(LoopContext));

        if (us_loop == null) {
            return error.LoopCreationFailed;
        }

        // Create our Loop wrapper
        const loop = try allocator.create(Self);
        loop.* = Self{ .us_loop = us_loop.? };

        // Initialize the loop with LoopContext
        return try loop.init(allocator);
    }

    /// Get or create thread-local loop
    /// Equivalent to uWebSockets' Loop::get()
    pub fn get(existing_native_loop: ?*anyopaque, allocator: std.mem.Allocator) !*Self {
        if (lazy_loop.loop == null) {
            if (existing_native_loop != null) {
                // Use existing native loop (advanced usage)
                lazy_loop.loop = try create(existing_native_loop, allocator);
                // Cannot register automatic cleanup for external loops
                lazy_loop.clean_me = false;
            } else {
                // Create new loop
                lazy_loop.loop = try create(null, allocator);
                lazy_loop.clean_me = true;
            }
        }

        return lazy_loop.loop.?;
    }

    /// Free the loop and its resources. Should be called when the loop is no longer needed.
    /// Equivalent to uWebSockets' Loop::free()
    pub fn free(self: *Self, allocator: std.mem.Allocator) void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);

        // Stop and free date timer
        c.us_timer_close(loop_context.date_timer);

        loop_context.deinit();

        // Free us_loop_t (uSockets will track ownership)
        c.us_loop_free(self.us_loop);

        // Reset thread-local lazy loop if this is it
        if (lazy_loop.loop == self) {
            lazy_loop.loop = null;
            lazy_loop.clean_me = false;
        }

        allocator.destroy(self);
    }

    /// Add a post-iteration handler
    /// Equivalent to uWebSockets' Loop::addPostHandler()
    pub fn addPostHandler(self: *Self, key: *anyopaque, handler: *const fn (*anyopaque) void) !void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        try loop_context.post_handlers.put(key, handler);
    }

    /// Remove a post-iteration handler
    /// Equivalent to uWebSockets' Loop::removePostHandler()
    pub fn removePostHandler(self: *Self, key: *anyopaque) void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        _ = loop_context.post_handlers.remove(key);
    }

    /// Add a pre-iteration handler
    /// Equivalent to uWebSockets' Loop::addPreHandler()
    pub fn addPreHandler(self: *Self, key: *anyopaque, handler: *const fn (*anyopaque) void) !void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        try loop_context.pre_handlers.put(key, handler);
    }

    /// Remove a pre-iteration handler
    /// Equivalent to uWebSockets' Loop::removePreHandler()
    pub fn removePreHandler(self: *Self, key: *anyopaque) void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        _ = loop_context.pre_handlers.remove(key);
    }

    /// Defer a function to be executed later
    /// Equivalent to uWebSockets' Loop::defer()
    pub fn deferFunction(self: *Self, func: *const fn () void) !void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        try loop_context.deferFunction(self.us_loop, func);
    }

    /// Run the event loop (blocking)
    /// Equivalent to uWebSockets' Loop::run()
    pub fn run(self: *Self) void {
        c.us_loop_run(self.us_loop);
    }

    /// Set silent mode
    /// Equivalent to uWebSockets' Loop::setSilent()
    pub fn setSilent(self: *Self, silent: bool) void {
        const loop_context = loop_context_module.getLoopContext(self.us_loop);
        loop_context.no_mark = silent;
    }

    /// Get the underlying us_loop_t pointer
    /// Utility method for interop with uSockets functions
    pub fn getUsLoop(self: *Self) *c.us_loop_t {
        return self.us_loop;
    }

    /// Get the LoopContext associated with this loop
    /// Utility method for accessing loop data
    pub fn getLoopContext(self: *Self) *LoopContext {
        return loop_context_module.getLoopContext(self.us_loop);
    }
};

/// Global function to run the thread-local loop
/// Equivalent to uWebSockets' global run() function
pub fn run(allocator: std.mem.Allocator) !void {
    const loop = try Loop.get(null, allocator);
    loop.run();
}

/// Cleanup function to be called at program exit (using defer or std.process.exit)
/// Handles automatic cleanup of thread-local loops
pub fn cleanup() void {
    lazy_loop.deinit();
}
