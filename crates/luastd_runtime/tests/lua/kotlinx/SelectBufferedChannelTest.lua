-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectBufferedChannelTest.kt@1.11.0
---@diagnostic disable: await-in-sync
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest
local capacity = 1

---@return string
local function unreached()
    error("unexpected select clause", 2)
end

local function identity(value)
    return value
end

local function timeout()
    return "timer"
end

describe("SelectBufferedChannelTest", function ()
    local function send_ready(with_timer)
        local channel = async.channel(capacity)
        local receiver = async.launch(function () assert.is_equal(42, channel:receive()) end)
        async.yield()
        local send = channel:on_send(42, function (selected_channel)
            assert.is_equal(channel, selected_channel)
            return "sent"
        end)
        local result
        if with_timer then
            result = async.select(send, async.on_timeout(0, unreached))
        else
            result = async.select(send)
        end
        assert.is_equal("sent", result)
        async.join(receiver)
    end

    local function receive_ready(with_timer)
        local channel = async.channel(capacity)
        assert.is_true((channel:try_send(42)))
        local receive = channel:on_receive(identity)
        local value
        if with_timer then
            value = async.select(receive, async.on_timeout(0, unreached))
        else
            value = async.select(receive)
        end
        assert.is_equal(42, value)
    end

    local function select_receive_after_close(wait, cause)
        local channel = async.channel(capacity)
        if wait then
            async.launch(function () channel:close(cause) end)
        else
            channel:close(cause)
        end
        local success, value, err = async.select(channel:on_receive_catching(function (ok, item, failure)
                return ok, item, failure
            end))
        assert.is_false(success)
        assert.is_nil(value)
        if cause then
            assert.is_true(rawequal(cause, err))
        else
            assert.is_equal("ChannelClosed", err and err.kind)
        end
    end

    local function expect_receive_error(wait)
        local channel = async.channel(capacity)
        if wait then
            async.launch(function () channel:close() end)
        else
            channel:close()
        end
        local err = luastd_test.expect_error(pcall(function ()
                async.select(channel:on_receive(unreached))
            end))
        assert.is_equal("ChannelClosed", err.kind)
    end

    local function test_suspending_handler(catching)
        local channel = async.channel(capacity)
        local sender = async.launch(function () channel:send(42) end)
        local thread = coroutine.running()
        local function handle(value)
            assert.is_equal(thread, coroutine.running())
            assert.is_equal(42, value)
            async.yield()
            return "received"
        end
        local clause
        if catching then
            clause = channel:on_receive_catching(function (ok, value)
                assert.is_true(ok)
                return handle(value)
            end)
        else
            clause = channel:on_receive(handle)
        end
        assert.is_equal("received", async.select(clause))
        async.join(sender)
    end

    it(
        "testSelectSendSuccess",
        runtest(function ()
            send_ready(false)
        end)
    )

    -- adapted: use an immediately ready timer as the default clause.
    it(
        "testSelectSendSuccessWithDefault",
        runtest(function ()
            send_ready(true)
        end)
    )

    it(
        "testSelectSendReceiveBuf",
        runtest(function ()
            local channel = async.channel(1)
            assert.is_equal("sent", async.select(channel:on_send(42, function () return "sent" end)))
            assert.is_equal(42, async.select(channel:on_receive(identity)))
        end)
    )

    it(
        "testSelectSendWait",
        runtest(function ()
            local channel = async.channel(capacity)
            channel:send(-1)
            local receiver = async.launch(function ()
                assert.is_equal(-1, channel:receive())
                assert.is_equal(42, channel:receive())
            end)
            assert.is_equal("sent", async.select(channel:on_send(42, function () return "sent" end)))
            async.join(receiver)
        end)
    )

    it(
        "testSelectReceiveSuccess",
        runtest(function ()
            receive_ready(false)
        end)
    )

    -- adapted: use an immediately ready timer as the default clause.
    it(
        "testSelectReceiveSuccessWithDefault",
        runtest(function ()
            receive_ready(true)
        end)
    )

    -- adapted: use an immediately ready timer as the default clause.
    it(
        "testSelectReceiveWaitWithDefault",
        runtest(function ()
            local channel = async.channel(capacity)
            assert.is_equal("timer", async.select(channel:on_receive(unreached), async.on_timeout(0, timeout)))
        end)
    )

    it(
        "testSelectReceiveWait",
        runtest(function ()
            local channel = async.channel(capacity)
            local sender = async.launch(function () channel:send(42) end)
            assert.is_equal(42, async.select(channel:on_receive(identity)))
            async.join(sender)
        end)
    )

    it(
        "testSelectReceiveClosed",
        runtest(function ()
            expect_receive_error(false)
        end)
    )

    it(
        "testSelectReceiveWaitClosed",
        runtest(function ()
            expect_receive_error(true)
        end)
    )

    -- adapted: use zero-delay timers and check that no losing send survives.
    it(
        "testSelectSendResourceCleanup",
        runtest(function ()
            local channel = async.channel(capacity)
            channel:send(-1)
            for i = 1, 1000 do
                assert.is_equal(
                    "timer",
                    async.select(channel:on_send(i, function () return unreached() end), async.on_timeout(0, timeout))
                )
            end
            assert.is_equal(-1, channel:receive())
            assert.is_false((channel:try_receive()))
        end)
    )

    -- adapted: use zero-delay timers and check that no losing receive survives.
    it(
        "testSelectReceiveResourceCleanup",
        runtest(function ()
            local channel = async.channel(capacity)
            for _ = 1, 1000 do
                assert.is_equal("timer", async.select(channel:on_receive(unreached), async.on_timeout(0, timeout)))
            end
            assert.is_true((channel:try_send(42)))
            assert.is_equal(42, channel:receive())
        end)
    )

    it(
        "testSelectReceiveDispatchNonSuspending",
        runtest(function ()
            local channel = async.channel(1)
            channel:send(42)
            local ran = false
            local peer = async.launch(function () ran = true end)
            assert.is_equal(42, async.select(channel:on_receive(identity)))
            assert.is_false(ran)
            async.join(peer)
        end)
    )

    -- adapted: check that the selected handler can suspend in the selecting coroutine.
    it(
        "testSelectReceiveDispatchNonSuspending2",
        runtest(function ()
            local channel = async.channel(1)
            channel:send(42)
            local thread = coroutine.running()
            async.select(channel:on_receive(function (value)
                    assert.is_equal(thread, coroutine.running())
                    assert.is_equal(42, value)
                    async.yield()
                    assert.is_equal(thread, coroutine.running())
                end))
        end)
    )

    it(
        "testSelectReceiveOrClosedWaitClosed",
        runtest(function ()
            select_receive_after_close(true)
        end)
    )

    it(
        "testSelectReceiveOrClosedWaitClosedWithCause",
        runtest(function ()
            select_receive_after_close(true, luastd_test.TestException())
        end)
    )

    it(
        "testSelectReceiveCatching",
        runtest(function ()
            local channel = async.channel(capacity)
            assert.is_true((channel:try_send(42)))
            local ok, value = async.select(channel:on_receive_catching(function (present, item)
                    return present, item
                end))
            assert.is_true(ok)
            assert.is_equal(42, value)
        end)
    )

    -- adapted: check the selecting coroutine and suspension with Lua's scheduler.
    it(
        "testSelectReceiveOrClosedDispatch",
        runtest(function ()
            test_suspending_handler(true)
        end)
    )

    -- adapted: check closure as a structured error without Kotlin ChannelResult.
    it(
        "testSelectReceiveOrClosedForClosedChannel",
        runtest(function ()
            select_receive_after_close(false)
        end)
    )

    -- adapted: observe buffered data before closure through the Lua result tuple.
    it(
        "testSelectReceiveOrClosedForClosedChannelWithValue",
        runtest(function ()
            local channel = async.channel(1)
            channel:send(42)
            channel:close()
            local clause = channel:on_receive_catching(function (ok, value, err)
                return ok, value, err
            end)
            local ok, value = async.select(clause)
            assert.is_true(ok)
            assert.is_equal(42, value)
            local closed, _, err = async.select(clause)
            assert.is_false(closed)
            assert.is_equal("ChannelClosed", err and err.kind)
        end)
    )
end)
