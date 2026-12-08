//! Blocking queue implementation aimed primarily for message passing
//! between threads.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const compat_thread = @import("../lib/compat/thread.zig");

/// Returns a blocking queue implementation for type T.
///
/// This is tailor made for ghostty usage so it isn't meant to be maximally
/// generic, but I'm happy to make it more generic over time. Traits of this
/// queue that are specific to our usage:
///
///   - Fixed size. We expect our queue to quickly drain and also not be
///     too large so we prefer a fixed size queue for now.
///   - No blocking pop. We use an external event loop mechanism such as
///     eventfd to notify our waiter that there is no data available so
///     we don't need to implement a blocking pop.
///   - Drain function. Most queues usually pop one at a time. We have
///     a mechanism for draining since on every IO loop our TTY drains
///     the full queue so we can get rid of the overhead of a ton of
///     locks and bounds checking and do a one-time drain.
///
/// Each queue has a single consumer, but some, like the app mailbox, have
/// several producers, so this can't assume a single producer. At the time
/// of writing this, the blocking queue implementation
/// is purposely naive to build something quickly, but we should benchmark
/// and make this more optimized as necessary.
///
/// Every call on a given queue must pass the same `std.Io`, because it's
/// used to lock and wait on the queue's shared mutex and condition.
pub fn BlockingQueue(
    comptime T: type,
    comptime capacity: usize,
) type {
    return struct {
        const Self = @This();

        // The type we use for queue size types. We can optimize this
        // in the future to be the correct bit-size for our preallocated
        // size for this queue.
        pub const Size = u32;

        // The bounds of this queue. We recast this to Size so we can do math.
        const bounds: Size = @intCast(capacity);

        /// Specifies the timeout for an operation.
        pub const Timeout = union(enum) {
            /// Fail instantly (non-blocking).
            instant: void,

            /// Wait as long as it takes. A push with this timeout always
            /// succeeds.
            forever: void,

            /// Nanoseconds
            ns: u64,
        };

        /// Our data. The values are undefined until they are written.
        data: [bounds]T = undefined,

        /// The next location to write (next empty loc) and next location
        /// to read (next non-empty loc). The number of written elements.
        write: Size = 0,
        read: Size = 0,
        len: Size = 0,

        /// The big mutex that must be held to read/write.
        mutex: std.Io.Mutex = .init,

        /// A CV for being notified when the queue is no longer full. This is
        /// used for writing. Note we DON'T have a CV for waiting on the
        /// queue not being EMPTY because we use external notifiers for that.
        cond_not_full: std.Io.Condition = .init,
        not_full_waiters: usize = 0,

        /// Counts `wakeWaiters` calls. A `.forever` push that wakes to a full
        /// queue keeps waiting unless this changed while it waited.
        wake_generation: usize = 0,

        /// Allocate the blocking queue on the heap.
        pub fn create(alloc: Allocator) Allocator.Error!*Self {
            const ptr = try alloc.create(Self);
            errdefer alloc.destroy(ptr);

            ptr.* = .{
                .data = undefined,
                .len = 0,
                .write = 0,
                .read = 0,
                .mutex = .init,
                .cond_not_full = .init,
                .not_full_waiters = 0,
                .wake_generation = 0,
            };

            return ptr;
        }

        /// Free all the resources for this queue. This should only be
        /// called once all producers and consumers have quit.
        pub fn destroy(self: *Self, alloc: Allocator) void {
            self.* = undefined;
            alloc.destroy(self);
        }

        /// Push a value to the queue. This returns the total size of the
        /// queue (unread items) after the push. A return value of zero
        /// means that the push failed.
        pub fn push(self: *Self, io: std.Io, value: T, timeout: Timeout) Size {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            if (self.full()) {
                switch (timeout) {
                    // If we're not waiting, then we failed to write.
                    .instant => return 0,

                    // A wakeup doesn't guarantee room: another producer
                    // may have taken the slot first. Only wakeWaiters ends
                    // the wait without room.
                    .forever => {
                        self.not_full_waiters += 1;
                        defer self.not_full_waiters -= 1;
                        const generation = self.wake_generation;
                        while (self.full() and self.wake_generation == generation) {
                            self.cond_not_full.waitUncancelable(io, &self.mutex);
                        }
                    },

                    .ns => |ns| {
                        self.not_full_waiters += 1;
                        defer self.not_full_waiters -= 1;
                        compat_thread.waitTimeout(
                            &self.cond_not_full,
                            io,
                            &self.mutex,
                            .{
                                .duration = .{
                                    .raw = .fromNanoseconds(ns),
                                    .clock = .awake,
                                },
                            },
                        ) catch return 0;
                    },
                }

                // A timed wait can wake with the queue still full and
                // doesn't retry. A forever wait gets here full only after
                // wakeWaiters.
                if (self.full()) return 0;
            }

            // Add our data and update our accounting
            self.data[self.write] = value;
            self.write += 1;
            if (self.write >= bounds) self.write -= bounds;
            self.len += 1;

            return self.len;
        }

        /// Wake every producer parked on a full queue so its push fails
        /// instead of waiting for a consumer that stopped draining.
        ///
        /// Bumping the generation releases only the producers parked now: a
        /// `.forever` push that sees it change stops waiting and returns 0 if
        /// the queue is still full. A later push waits as usual, so the wake
        /// leaves no sticky state on a queue that other surfaces still share.
        pub fn wakeWaiters(self: *Self, io: std.Io) void {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.wake_generation +%= 1;
            if (self.not_full_waiters > 0) self.cond_not_full.broadcast(io);
        }

        /// Pop a value from the queue without blocking.
        pub fn pop(self: *Self, io: std.Io) ?T {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);

            // If we're empty we have nothing
            if (self.len == 0) return null;

            // Get the index we're going to read data from and do some
            // accounting. We don't copy the value here to avoid copying twice.
            const n = self.read;
            self.read += 1;
            if (self.read >= bounds) self.read -= bounds;
            self.len -= 1;

            // If we have consumers waiting on a full queue, notify.
            if (self.not_full_waiters > 0) self.cond_not_full.signal(io);

            return self.data[n];
        }

        /// Return the number of values currently queued.
        ///
        /// Consumers can use this to bound one processing turn to a snapshot
        /// of the queue. Producers may add more values after this returns, but
        /// a single-consumer queue retains at least this many values until that
        /// consumer pops them.
        pub fn count(self: *Self, io: std.Io) Size {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            return self.len;
        }

        /// Pop all values from the queue. This will hold the big mutex
        /// until `deinit` is called on the return value. This is used if
        /// you know you're going to "pop" and utilize all the values
        /// quickly to avoid many locks, bounds checks, and cv signals.
        pub fn drain(self: *Self, io: std.Io) DrainIterator {
            self.mutex.lockUncancelable(io);
            return .{ .queue = self };
        }

        pub const DrainIterator = struct {
            queue: *Self,

            pub fn next(self: *DrainIterator) ?T {
                if (self.queue.len == 0) return null;

                // Read and account
                const n = self.queue.read;
                self.queue.read += 1;
                if (self.queue.read >= bounds) self.queue.read -= bounds;
                self.queue.len -= 1;

                return self.queue.data[n];
            }

            pub fn deinit(self: *DrainIterator, io: std.Io) void {
                // Draining can free every slot, so wake every producer
                // waiting on a full queue.
                if (self.queue.not_full_waiters > 0) self.queue.cond_not_full.broadcast(io);

                // Unlock
                self.queue.mutex.unlock(io);
            }
        };

        /// Returns true if the queue is full. This is not public because
        /// it requires the lock to be held.
        inline fn full(self: *Self) bool {
            return self.len == bounds;
        }
    };
}

test "wakeWaiters releases a producer parked on a full queue" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 2);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 2), q.push(io, 2, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 3, .{ .instant = {} }));

    const Ctx = struct {
        q: *Q,
        io: std.Io,
        result: Q.Size = std.math.maxInt(Q.Size),

        fn run(self: *@This()) void {
            self.result = self.q.push(self.io, 4, .{ .forever = {} });
        }
    };
    var ctx: Ctx = .{ .q = q, .io = io };
    const thread = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});

    // Wait for the producer to park. Surface teardown wakes waiters it cannot
    // serve, so a parked producer must fail its push rather than wait.
    var parked = false;
    for (0..2000) |_| {
        q.mutex.lockUncancelable(io);
        const waiters = q.not_full_waiters;
        q.mutex.unlock(io);
        if (waiters > 0) {
            parked = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(parked);

    q.wakeWaiters(io);
    thread.join();
    try testing.expectEqual(@as(Q.Size, 0), ctx.result);
}

test "a forever push started after wakeWaiters still waits for room" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    q.wakeWaiters(io);

    const Ctx = struct {
        q: *Q,
        io: std.Io,
        result: Q.Size = std.math.maxInt(Q.Size),

        fn run(self: *@This()) void {
            self.result = self.q.push(self.io, 2, .{ .forever = {} });
        }
    };
    var ctx: Ctx = .{ .q = q, .io = io };
    const thread = try std.Thread.spawn(.{}, Ctx.run, .{&ctx});

    var parked = false;
    for (0..2000) |_| {
        q.mutex.lockUncancelable(io);
        const waiters = q.not_full_waiters;
        q.mutex.unlock(io);
        if (waiters > 0) {
            parked = true;
            break;
        }
        std.Io.sleep(io, .fromMilliseconds(1), .awake) catch {};
    }
    try testing.expect(parked);

    try testing.expectEqual(@as(u64, 1), q.pop(io).?);
    thread.join();
    try testing.expectEqual(@as(Q.Size, 1), ctx.result);
    try testing.expectEqual(@as(u64, 2), q.pop(io).?);
}

test "basic push and pop" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 4);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Should have no values
    try testing.expect(q.pop(io) == null);

    // Push until we're full
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 2), q.push(io, 2, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 3), q.push(io, 3, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 4), q.push(io, 4, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 5, .{ .instant = {} }));

    // Pop!
    try testing.expect(q.pop(io).? == 1);
    try testing.expect(q.pop(io).? == 2);
    try testing.expect(q.pop(io).? == 3);
    try testing.expect(q.pop(io).? == 4);
    try testing.expect(q.pop(io) == null);

    // Drain does nothing
    var it = q.drain(io);
    try testing.expect(it.next() == null);
    it.deinit(io);

    // Verify we can still push
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
}

test "count snapshots one bounded consumer turn" {
    const testing = std.testing;
    const Q = BlockingQueue(u64, 4);
    const q = try Q.create(testing.allocator);
    defer q.destroy(testing.allocator);

    try testing.expectEqual(@as(Q.Size, 1), q.push(testing.io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 2), q.push(testing.io, 2, .{ .instant = {} }));

    var remaining = q.count(testing.io);
    try testing.expectEqual(@as(Q.Size, 3), q.push(testing.io, 3, .{ .instant = {} }));
    while (remaining > 0) : (remaining -= 1) {
        _ = q.pop(testing.io).?;
    }

    try testing.expectEqual(@as(u64, 3), q.pop(testing.io).?);
    try testing.expectEqual(@as(Q.Size, 0), q.count(testing.io));
}

test "timed push" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 1);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Push
    try testing.expectEqual(@as(Q.Size, 1), q.push(io, 1, .{ .instant = {} }));
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 2, .{ .instant = {} }));

    // Timed push should fail
    try testing.expectEqual(@as(Q.Size, 0), q.push(io, 2, .{ .ns = 1000 }));
}

test "forever push succeeds with competing producers" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    // A tiny queue so producers are almost always waiting for room.
    const Q = BlockingQueue(u64, 2);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    const producers = 4;
    const pushes = 1000;
    const S = struct {
        fn produce(queue: *Q, failed: *std.atomic.Value(usize)) void {
            for (0..pushes) |i| {
                if (queue.push(testing.io, i, .forever) == 0) {
                    _ = failed.fetchAdd(1, .monotonic);
                }
            }
        }
    };

    var failed: std.atomic.Value(usize) = .init(0);
    var threads: [producers]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, S.produce, .{ q, &failed });

    // Consume until every push has either arrived or failed.
    var popped: usize = 0;
    while (popped + failed.load(.monotonic) < producers * pushes) {
        if (q.pop(io) != null) popped += 1 else std.Thread.yield() catch {};
    }

    for (threads) |t| t.join();
    try testing.expectEqual(0, failed.load(.monotonic));
    try testing.expect(q.pop(io) == null);
}

test "drain wakes every producer waiting on a full queue" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;

    const Q = BlockingQueue(u64, 2);
    const q = try Q.create(alloc);
    defer q.destroy(alloc);

    // Fill the queue and block two producers on it.
    for (0..2) |i| try testing.expect(q.push(io, i, .instant) > 0);
    const S = struct {
        fn produce(queue: *Q) void {
            _ = queue.push(testing.io, 2, .forever);
        }

        fn waiters(queue: *Q) usize {
            queue.mutex.lockUncancelable(testing.io);
            defer queue.mutex.unlock(testing.io);
            return queue.not_full_waiters;
        }

        fn len(queue: *Q) Q.Size {
            queue.mutex.lockUncancelable(testing.io);
            defer queue.mutex.unlock(testing.io);
            return queue.len;
        }
    };
    var threads: [2]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, S.produce, .{q});
    while (S.waiters(q) < 2) std.Thread.yield() catch {};

    // Drain both slots. Both producers should get in without any pop.
    var it = q.drain(io);
    while (it.next()) |_| {}
    it.deinit(io);

    // A producer left asleep would never push, so this hangs on failure.
    while (S.len(q) < 2) std.Thread.yield() catch {};
    for (threads) |t| t.join();
}
