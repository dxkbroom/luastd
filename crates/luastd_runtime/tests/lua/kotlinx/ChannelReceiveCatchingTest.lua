-- kotlin: kotlinx-coroutines-core/common/test/channels/ChannelReceiveCatchingTest.kt@1.11.0

local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

describe("ChannelReceiveCatchingTest", function ()
    -- adapted: receive_catching returns a success tuple or a structured error
    -- tuple instead of Kotlin's ChannelResult wrapper.
    it(
        "testChannelOfThrowables",
        runtest(function ()
            local channel = async.channel()
            local cause = luastd_test.TestException("second")
            local first = luastd_test.TestException("first")
            local sender = async.launch(function ()
                channel:send(first)
                channel:close(cause)
            end)
            local first_ok, received = channel:receive_catching()
            assert.is_true(first_ok)
            assert.is_true(first == received)
            async.join(sender)
            local closed_ok, _, err = channel:receive_catching()
            assert.is_false(closed_ok)
            assert.is_true(cause == err)

            local normally_closed = async.channel()
            normally_closed:close()
            local normal_ok, _, normal_err = normally_closed:receive_catching()
            assert.is_false(normal_ok)
            assert.is_equal("ChannelClosed", normal_err.kind)
        end)
    )

    -- not-applicable: luastd channels reject nil payloads, so a nullable
    -- element cannot be distinguished from the absent-value result.
    pending("testNullableIntChanel")

    -- adapted: Lua uses integers directly instead of a UInt wrapper.
    it(
        "testUIntChannel",
        runtest(function (t)
            local channel = async.channel()
            local sender = async.launch(function ()
                t:expect(2)
                channel:send(1)
                async.yield()
                t:expect(4)
                channel:send(4294967294)
                t:expect(5)
            end)
            t:expect(1)
            assert.is_equal(1, channel:receive())
            t:expect(3)
            assert.is_equal(4294967294, channel:receive())
            async.join(sender)
            t:finish(6)
        end)
    )

    -- adapted: channel cancellation is returned as false, nil, and its
    -- structured Cancelled error; caller cancellation still propagates.
    it(
        "testCancelChannel",
        runtest(function (t)
            local channel = async.channel()
            async.launch(function ()
                t:expect(2)
                channel:cancel()
            end)
            t:expect(1)
            async.yield()
            assert.is_true(channel:is_closed())
            assert.is_true(channel:is_closed_for_receive())
            local ok, _, err = channel:receive_catching()
            assert.is_false(ok)
            assert.is_equal("Cancelled", err.kind)

            local waiting = async.channel()
            local receiver = async.async(function () return waiting:receive_catching() end)
            async.yield()
            receiver:cancel()
            local receiver_ok, receiver_err = async.try_await(receiver)
            assert.is_false(receiver_ok)
            assert.is_equal("JobCancelled", receiver_err.kind)
            t:finish(3)
        end)
    )

    -- adapted: nested Kotlin ChannelResult payloads use tagged Lua tables;
    -- receive_catching represents the outer result with its success tuple.
    it(
        "testReceiveResultChannel",
        runtest(function ()
            local channel = async.channel()
            local value_result = { kind = "Value", value = 1 }
            local close_cause = luastd_test.TestException1()
            local close_result = { kind = "Closed", cause = close_cause }
            local outer_cause = luastd_test.TestException2()
            async.launch(function ()
                channel:send(value_result)
                channel:send(close_result)
                channel:close(outer_cause)
            end)

            local value_ok, received_value = channel:receive_catching()
            assert.is_true(value_ok)
            assert.is_equal("Value", received_value.kind)
            assert.is_equal(1, received_value.value)

            local nested_ok, received_close = channel:receive_catching()
            assert.is_true(nested_ok)
            assert.is_equal("Closed", received_close.kind)
            assert.is_true(close_cause == received_close.cause)

            local outer_ok, _, received_outer_cause = channel:receive_catching()
            assert.is_false(outer_ok)
            assert.is_true(outer_cause == received_outer_cause)
        end)
    )

    -- not-applicable: luastd returns tuples and structured errors, with no
    -- ChannelResult wrapper or string representation.
    pending("testToString")
end)
