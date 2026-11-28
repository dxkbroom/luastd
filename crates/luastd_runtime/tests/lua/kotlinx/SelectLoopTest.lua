-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectLoopTest.kt@1.11.0
local async = require("luastd.async")
local luastd_test = require("luastd_test")
local runtest = luastd_test.runtest

describe("SelectLoopTest", function ()
    -- adapted: let one receive commit before failing the parent on the next
    -- iteration, then observe cancellation through the owning scope (ADR 0005).
    it(
        "testChannelSelectLoop",
        runtest(function ()
            local failure = luastd_test.TestException()
            local cleaned = false
            local received = 0
            local err = luastd_test.expect_error(async.try_scope(function (scope)
                    local channel = async.channel()
                    local fail = async.channel(1)
                    local job = scope:launch(function ()
                        channel:send(42)
                        fail:receive()
                        error(failure, 0)
                    end)
                    async.finally(function ()
                        local next_value = channel:on_receive_catching(function (ok, value)
                            assert.is_true(ok)
                            assert.is_equal(42, value)
                            received = received + 1
                            assert.is_equal(1, received)
                            assert.is_true((fail:try_send(true)))
                        end)
                        local joined = async.on_join(job, function () error("join handler ran") end)
                        while true do
                            async.select(next_value, joined)
                        end
                    end, function () cleaned = true end)
                end))
            assert.is_true(rawequal(failure, err))
            assert.is_true(cleaned)
            assert.is_equal(1, received)
        end)
    )
end)
