-- Port of kotlinx.coroutines' IdFlowTest.
local async = require("luastd.async")
local flow = require("luastd.flow")
local runtest = require("luastd_test").runtest

---@param source luastd.flow.Flow<integer>
local function identity_pipe(source)
    return flow.new(function (emit)
        async.scope(function (scope)
            local values = async.channel(0)
            scope:launch(function (producer)
                async.finally(function ()
                    source:collect(function (value) values:send(value) end)
                end,
                    function ()
                        if producer:is_cancelled() then scope:cancel() end
                        values:close()
                    end)
            end)
            values:each(emit)
        end)
    end)
end

-- kotlin: kotlinx-coroutines-core/common/test/flow/IdFlowTest.kt@1.11.0
describe("IdFlowTest", function ()
    -- adapted: observe cancellation from the collector's job (ADR 0005).
    it(
        "testCancelInCollect",
        runtest(function ()
            local cleaned, delivered = false, false
            local source = flow.new(function (emit)
                async.finally(function ()
                    emit(1)
                    async.await_cancellation()
                end, function () cleaned = true end)
            end)
            local collector = async.launch(function ()
                identity_pipe(source):collect(function (value)
                    assert.is_equal(1, value)
                    delivered = true
                    async.current():cancel()
                end)
                error("collector returned after cancellation")
            end)
            async.join(collector)
            assert.is_true(collector:is_cancelled())
            assert.is_true(delivered and cleaned)
        end)
    )

    -- adapted: the identity pipe explicitly forwards producer cancellation
    -- to its scope, and the caller observes cancellation by joining its job.
    it(
        "testCancelInFlow",
        runtest(function ()
            local source = flow.new(function (emit)
                emit(1)
                async.current():cancel()
            end)
            local values = {}
            local collector = async.launch(function ()
                identity_pipe(source):collect(function (value) table.insert(values, value) end)
                error("collector returned after cancellation")
            end)
            async.join(collector)
            assert.is_true(collector:is_cancelled())
            assert.same({ 1 }, values)
        end)
    )
end)
