-- kotlin: kotlinx-coroutines-core/common/test/channels/UnlimitedChannelTest.kt@1.11.0

local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

describe("UnlimitedChannelTest", function ()
    -- adapted: try_receive returns a boolean/value/error tuple instead of a
    -- ChannelResult; ordering and unlimited buffering remain the same.
    it(
        "testBasic",
        runtest(function ()
            local channel = async.channel(async.UNLIMITED)
            channel:send(1)
            assert.is_true(channel:try_send(2))
            channel:send(3)
            channel:close()
            assert.is_equal(1, channel:receive())
            local ok, value = channel:try_receive()
            assert.is_true(ok)
            assert.is_equal(2, value)
            assert.is_equal(3, channel:receive())
            local closed_ok, _, close_err = channel:try_receive()
            assert.is_false(closed_ok)
            assert.is_equal("ChannelClosed", close_err.kind)
        end)
    )

    -- adapted: cancellation cannot be caught by the receiving coroutine
    -- (ADR 0005), so observe its deferred result as false, JobCancelled.
    it(
        "testConsumeAll",
        runtest(function ()
            local channel = async.channel(async.UNLIMITED)
            for i = 1, 10 do
                channel:send(i)
            end
            channel:cancel()
            assert.is_true(channel:is_closed())
            assert.is_true(channel:is_closed_for_receive())
            local receiving = async.async(function ()
                return channel:receive()
            end)
            local ok, err = async.try_await(receiving)
            assert.is_false(ok)
            assert.is_equal("JobCancelled", err.kind)
        end)
    )

    -- adapted: use luastd's shared cancellation error as Kotlin's cancellation cause;
    -- cancellation is observed as false, JobCancelled through try_await, while
    -- Channel:on_close preserves the supplied cause table.
    it(
        "testCancelWithCause",
        runtest(function ()
            local channel = async.channel(async.UNLIMITED)
            local cause = luastd_test.TestCancellationException("test cancellation")
            channel:on_close(function (received)
                assert.is_equal(cause, received)
            end)
            local receiving = async.async(function ()
                return channel:receive()
            end)
            channel:cancel(cause)
            local ok, err = async.try_await(receiving)
            assert.is_false(ok)
            assert.is_equal("JobCancelled", err.kind)
        end)
    )
end)
