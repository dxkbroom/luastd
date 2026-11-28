-- kotlin: kotlinx-coroutines-core/common/test/selects/SelectJobTest.kt@1.11.0
local async = require("luastd.async")
local runtest = require("luastd_test").runtest

describe("SelectJobTest", function ()
    -- adapted: cancel a standalone supervisor job before selecting it.
    it(
        "testSelectCompleted",
        runtest(function ()
            local completed = async.supervisor_job()
            completed:cancel()
            local ran = false
            local other = async.launch(function () ran = true end)
            assert.is_equal("done", async.select(async.on_join(completed, function () return "done" end)))
            assert.is_false(ran)
            async.join(other)
        end)
    )

    -- adapted: use a standalone supervisor and observe completion with a join clause.
    it(
        "testSelectIncomplete",
        runtest(function ()
            local job = async.supervisor_job()
            local cancel = async.launch(function ()
                async.yield()
                job:cancel()
            end)
            assert.is_equal("done", async.select(async.on_join(job, function () return "done" end)))
            assert.is_true(job:is_completed())
            async.join(cancel)
        end)
    )

    it(
        "testSelectLazy",
        runtest(function (t)
            local job = async.launch_lazy(function () t:expect(2) end)
            t:expect(1)
            assert.is_equal(
                "done",
                async.select(async.on_join(job, function ()
                        t:expect(3)
                        return "done"
                    end))
            )
            t:finish(4)
        end)
    )
end)
