-- Port of kotlinx.coroutines' BasicOperationsTest.
-- luastd channels have send/receive/try_send/close/cancel/on_close/iter/each;
-- receive_catching and an iterator protocol are not available.

local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

-- kotlin: kotlinx-coroutines-core/common/test/channels/BasicOperationsTest.kt@1.11.0
describe("BasicOperationsTest", function ()
    it(
        "testSimpleSendReceive",
        runtest(function ()
            -- adapted: no TestChannelKind matrix; rendezvous and buffered
            -- channels send every value in order and then close.
            for _, cap in ipairs({ 0, 1, 20 }) do
                local channel = async.channel(cap)
                async.launch(function ()
                    for i = 0, 19 do
                        channel:send(i)
                    end
                    channel:close()
                end)
                local expected = 0
                for x in channel:iter() do
                    assert.is_equal(expected, x)
                    expected = expected + 1
                end
                assert.is_equal(20, expected)
            end
        end)
    )

    it(
        "testTrySendToFullChannel",
        runtest(function ()
            local channel = async.channel(1)
            assert.is_true(channel:try_send(1))
            local ok, err = channel:try_send(2)
            assert.is_false(ok)
            assert.is_equal("ChannelFull", err.kind)
        end)
    )

    it(
        "testTrySendAfterClose",
        runtest(function ()
            local channel = async.channel()
            channel:close()
            local ok, err = channel:try_send(1)
            assert.is_false(ok)
            assert.is_equal("ChannelClosed", err.kind)
        end)
    )

    it(
        "testSendAfterClose",
        runtest({ expected = "ChannelClosed" }, function ()
            local channel = async.channel()
            channel:close()
            async.launch(function ()
                channel:send(1)
            end)
        end)
    )

    -- adapted: no receive_catching/ChannelResult API or TestChannelKind matrix;
    -- compare receive and try_receive success/closed behavior instead.
    it(
        "testReceiveCatching",
        runtest(function (t)
            local channel = async.channel()
            async.launch(function ()
                t:expect(2)
                channel:send(1)
            end)
            t:expect(1)
            assert.is_equal(1, channel:receive())
            t:expect(3)
            async.launch(function ()
                t:expect(4)
                channel:close()
            end)
            local err = luastd_test.expect_error(pcall(function () channel:receive() end))
            assert.is_equal("ChannelClosed", err.kind)
            t:expect(5)
            local received, _, try_err = channel:try_receive()
            assert.is_false(received)
            assert.is_equal("ChannelClosed", try_err.kind)
            t:finish(6)
        end)
    )

    -- adapted: no TestChannelKind matrix; use a buffered channel and represent
    -- Kotlin's AssertionError with luastd_test.TestException.
    it(
        "testInvokeOnClose",
        runtest(function (t)
            local channel = async.channel(1)
            channel:on_close(function (cause)
                assert.is_not_nil(cause)
                assert.is_equal("TestException", cause.kind)
                t:expect(3)
            end)
            t:expect(1)
            assert.is_true(channel:try_send(42))
            t:expect(2)
            channel:close(luastd_test.TestException())
            t:finish(4)
        end)
    )

    -- adapted: duplicate registration raises a structured luastd.Error rather
    -- than Kotlin's IllegalStateException.
    it(
        "testInvokeOnClosed",
        runtest(function (t)
            local channel = async.channel()
            t:expect(1)
            channel:close()
            channel:on_close(function (cause)
                assert.is_nil(cause)
                t:expect(2)
            end)
            local err = luastd_test.expect_error(pcall(function ()
                    channel:on_close(function () t:expect(3) end)
                end))
            assert.is_equal("ChannelCloseHandlerAlreadyRegistered", err.kind)
            t:finish(3)
        end)
    )

    -- adapted: duplicate registration raises a structured luastd.Error rather
    -- than Kotlin's IllegalStateException.
    it(
        "testMultipleInvokeOnClose",
        runtest(function (t)
            local channel = async.channel()
            channel:on_close(function (cause)
                assert.is_nil(cause)
                t:expect(3)
            end)
            t:expect(1)
            local err = luastd_test.expect_error(pcall(function () channel:on_close(function () end) end))
            assert.is_equal("ChannelCloseHandlerAlreadyRegistered", err.kind)
            t:expect(2)
            channel:close()
            t:finish(4)
        end)
    )

    -- not-applicable: Kotlin's iterator separates suspending hasNext from
    -- synchronous next; Lua's iterator is one closure call per received value.
    -- Its protocol has no separate next call whose ordering can be invalid.
    pending("testIteratorHasNextMustPrecedeNext")

    -- adapted: the callback receives luastd's Cancelled error table in place
    -- of Kotlin's CancellationException.
    it(
        "testCancelledChannelInvokeOnClose",
        runtest(function ()
            local channel = async.channel()
            channel:on_close(function (cause)
                assert.is_not_nil(cause)
                assert.is_equal("Cancelled", cause.kind)
            end)
            channel:cancel()
        end)
    )

    -- adapted: kotlinx passes TimeoutCancellationException; luastd represents
    -- the same cause with its structured Timeout error table.
    it(
        "testCancelledChannelWithCauseInvokeOnClose",
        runtest(function ()
            local channel = async.channel()
            local cause = luastd_test.expect_error(pcall(function () async.with_timeout(0, function () end) end))
            assert.is_equal("Timeout", cause.kind)
            channel:on_close(function (received)
                assert.is_equal(cause, received)
            end)
            channel:cancel(cause)
        end)
    )

    -- adapted: luastd callback errors are structured Error tables, rather than
    -- Kotlin exceptions, and are raised synchronously by close.
    it(
        "testThrowingInvokeOnClose",
        runtest(function (t)
            local channel = async.channel()
            channel:on_close(function (cause)
                assert.is_nil(cause)
                t:expect(3)
                error(luastd_test.TestException())
            end)
            t:expect(1)
            t:expect(2)
            local err = luastd_test.expect_error(pcall(function () channel:close() end))
            assert.is_equal("TestException", err.kind)
            t:expect(4)
            assert.is_true(channel:is_closed())
            assert.is_true(channel:is_closed_for_receive())
            assert.is_false(channel:close())
            t:finish(5)
        end)
    )
end)
