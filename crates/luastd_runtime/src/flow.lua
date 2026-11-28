-- luastd.flow: cold flows over channels and coroutines.
-- A Flow is a function `_run(emit)`; operators return a new Flow wrapping upstream.

local async = require("luastd.async")

local Flow = {}
Flow.__index = Flow

local BREAK = {}
local SHARED_NIL = {}

local function encode_shared(value)
    if value == nil then return SHARED_NIL end
    return value
end

local function decode_shared(value)
    if rawequal(value, SHARED_NIL) then return nil end
    return value
end

local function replay_cache(shared)
    local cache = {}
    local has_nil = false
    for index = shared._replay_start, shared._next - 1 do
        local i = index - shared._replay_start + 1
        local decoded = decode_shared(shared._buffer[index])
        if decoded == nil then
            has_nil = true
        else
            cache[i] = decoded
        end
    end
    if has_nil then cache.n = shared._next - shared._replay_start end
    return cache
end

local function shared_index(self, key)
    local shared = rawget(self, "_shared_state") or rawget(self, "_sf") or self
    if key == "replay_cache" then return replay_cache(shared) end
    if key == "subscription_count" then return #shared._subscribers end
    return Flow[key]
end

local function invalid_shared_flow_argument(message)
    error(async._new_error("InvalidArgument", message), 0)
end

local function invalid_flow_buffer_argument(message)
    error(async._new_error("InvalidArgument", message), 0)
end

local BUFFER_OVERFLOW_MODES = {
    SUSPEND = "suspend",
    DROP_OLDEST = "drop_oldest",
    DROP_LATEST = "drop_latest"
}

---@param run async fun(emit: fun(value: any))
local function new_flow(run)
    return setmetatable({ _run = run }, Flow)
end

local flow = {}

function flow.new(body)
    local result = new_flow(function (emit)
        body(function (value)
            async.ensure_active()
            emit(value)
        end)
    end)
    result._cancellable = true
    return result
end

function flow.from_callback(register)
    if type(register) ~= "function" then
        error(async._new_error("InvalidArgument", "from_callback requires a registration function"), 2)
    end
    return flow.new(function (emit)
        async.ensure_active()
        local channel = async.channel(64)
        local active_channel = channel
        local unsubscribe

        local function push(value)
            if not active_channel then
                return false, async._new_error("ChannelClosed", "callback flow collection has ended")
            end
            return active_channel:try_send(encode_shared(value))
        end

        local function close(cause)
            if not active_channel then return false end
            return active_channel:close(cause)
        end

        async.finally(function ()
            unsubscribe = register(push, close)
            if type(unsubscribe) ~= "function" then
                error(
                    async._new_error("IllegalState", "from_callback registration must return an unsubscribe function"),
                    0
                )
            end
            for value in channel:iter() do
                emit(decode_shared(value))
            end
        end,
            function ()
                -- Late callbacks may outlive the collector. Release the queue
                -- and make their push/close functions inert before unregistering.
                active_channel = nil
                if type(unsubscribe) == "function" then unsubscribe() end
            end)
    end)
end

function flow.from(values)
    return new_flow(function (emit)
        for _, v in ipairs(values) do
            emit(v)
        end
    end)
end

function flow.empty()
    return new_flow(function () end)
end

function flow.of_one(value)
    return new_flow(function (emit)
        emit(value)
    end)
end

function Flow:collect(fn)
    self._run(fn)
end

function Flow:collect_indexed(fn)
    local i = 0
    self._run(function (v)
        fn(i, v)
        i = i + 1
    end)
end

function Flow:with_index()
    local up = self
    return new_flow(function (emit)
        local i = 0
        up._run(function (v)
            emit({ index = i, value = v })
            i = i + 1
        end)
    end)
end

function Flow:to_list(target)
    local acc = target or {}
    self._run(function (v) table.insert(acc, v) end)
    return acc
end

function Flow:to_set(target)
    local acc = target or {}
    self._run(function (v) acc[v] = true end)
    return acc
end

function Flow:first(pred)
    local result = nil
    local found = false
    local ok, err = pcall(function ()
        self._run(function (v)
            if found then return end
            if pred == nil or pred(v) then
                result = v
                found = true
                error(BREAK)
            end
        end)
    end)
    if not ok and not rawequal(err, BREAK) then
        error(err, 0)
    end
    if not found then
        error("NoSuchElementException")
    end
    return result
end

function Flow:first_or_null(pred)
    local result = nil
    local found = false
    local ok, err = pcall(function ()
        self._run(function (v)
            if found then return end
            if pred == nil or pred(v) then
                result = v
                found = true
                error(BREAK)
            end
        end)
    end)
    if not ok and not rawequal(err, BREAK) then
        error(err, 0)
    end
    return result
end

function Flow:single_or_null()
    local result = nil
    local found = false
    local ok, err = pcall(function ()
        self._run(function (v)
            if not found then
                result = v
                found = true
            else
                result = nil
                error(BREAK)
            end
        end)
    end)
    if not ok and not rawequal(err, BREAK) then
        error(err, 0)
    end
    if found then return result end
    return nil
end

function Flow:single(pred)
    local count = 0
    local result
    self._run(function (v)
        if pred == nil or pred(v) then
            count = count + 1
            if count == 1 then result = v end
        end
    end)
    if count ~= 1 then
        error("expected a single value")
    end
    return result
end

function Flow:last()
    local result = nil
    local found = false
    self._run(function (v)
        result = v
        found = true
    end)
    if not found then error("NoSuchElementException") end
    return result
end

function Flow:count()
    local n = 0
    self._run(function () n = n + 1 end)
    return n
end

local function short_circuit(self, pred, initial, stop_when_match, terminal)
    local result = initial
    local stop = {}
    local ok, err = pcall(function ()
        self._run(function (v)
            local matches = not not pred(v)
            if matches == stop_when_match then
                result = terminal
                error(stop, 0)
            end
        end)
    end)
    if not ok and not rawequal(err, stop) then error(err, 0) end
    return result
end

function Flow:all(pred)
    return short_circuit(self, pred, true, false, false)
end

function Flow:any(pred)
    return short_circuit(self, pred, false, true, true)
end

function Flow:none(pred)
    return short_circuit(self, pred, true, true, false)
end

function Flow:fold(initial, op)
    local acc = initial
    self._run(function (v) acc = op(acc, v) end)
    return acc
end

function Flow:reduce(op)
    local acc = nil
    local first = true
    self._run(function (v)
        if first then
            acc = v
            first = false
        else
            acc = op(acc, v)
        end
    end)
    if first then error("reduce on empty flow") end
    return acc
end

function Flow:associate(transform)
    return self:associate_to({}, transform)
end

function Flow:associate_to(target, transform)
    self._run(function (value)
        local key, mapped = transform(value)
        target[key] = mapped
    end)
    return target
end

function Flow:associate_by(key_selector, value_transform)
    return self:associate_by_to({}, key_selector, value_transform)
end

function Flow:associate_by_to(target, key_selector, value_transform)
    self._run(function (value)
        local key = key_selector(value)
        local mapped
        if value_transform then
            mapped = value_transform(value)
        else
            mapped = value
        end
        target[key] = mapped
    end)
    return target
end

function Flow:associate_with(value_transform)
    return self:associate_with_to({}, value_transform)
end

function Flow:associate_with_to(target, value_transform)
    self._run(function (value)
        target[value] = value_transform(value)
    end)
    return target
end

function Flow:group_by(key_selector, value_transform)
    return self:group_by_to({}, key_selector, value_transform)
end

function Flow:group_by_to(target, key_selector, value_transform)
    self._run(function (value)
        local key = key_selector(value)
        local mapped
        if value_transform then
            mapped = value_transform(value)
        else
            mapped = value
        end
        local group = target[key]
        if group == nil then
            group = {}
            target[key] = group
        end
        table.insert(group, mapped)
    end)
    return target
end

-- operators
function Flow:map(fn)
    local up = self
    return new_flow(function (emit)
        up._run(function (v) emit(fn(v)) end)
    end)
end

function Flow:map_not_null(fn)
    local up = self
    return new_flow(function (emit)
        up._run(function (v)
            local r = fn(v)
            if r ~= nil then emit(r) end
        end)
    end)
end

function Flow:filter(pred)
    local up = self
    return new_flow(function (emit)
        up._run(function (v)
            if pred(v) then emit(v) end
        end)
    end)
end

function Flow:on_each(fn)
    local up = self
    return new_flow(function (emit)
        up._run(function (v)
            fn(v)
            emit(v)
        end)
    end)
end

function Flow:on_completion(fn)
    local up = self
    return new_flow(function (emit)
        local ok, err = pcall(function () up._run(emit) end)
        fn(ok and nil or err)
        if not ok then error(err) end
    end)
end

local function run_emission_hook(fn, emit)
    local collector = coroutine.running()
    fn(function (value)
        if coroutine.running() ~= collector then
            error(async._new_error("IllegalState", "Flow hook must emit from its collecting coroutine"), 2)
        end
        async.ensure_active()
        emit(value)
    end)
end

function Flow:on_start(fn)
    local up = self
    return new_flow(function (emit)
        run_emission_hook(fn, emit)
        up._run(emit)
    end)
end

function Flow:on_empty(fn)
    local up = self
    return new_flow(function (emit)
        local emitted = false
        up._run(function (v)
            emitted = true
            emit(v)
        end)
        if not emitted then run_emission_hook(fn, emit) end
    end)
end

function Flow:take(n)
    if type(n) ~= "number" or n ~= n or n <= 0 or n == math.huge or n ~= math.floor(n) then
        error(async._new_error("InvalidArgument", "take count must be a positive integer"), 2)
    end
    local up = self
    return new_flow(function (emit)
        local count = 0
        local ok, err = pcall(function ()
            up._run(function (v)
                if count >= n then return end
                count = count + 1
                emit(v)
                if count >= n then error(BREAK) end
            end)
        end)
        if not ok and not rawequal(err, BREAK) then
            error(err, 0)
        end
    end)
end

function Flow:drop(n)
    if type(n) ~= "number" or n ~= n or n < 0 or n == math.huge or n ~= math.floor(n) then
        error(async._new_error("InvalidArgument", "drop count must be a non-negative integer"), 2)
    end
    local up = self
    return new_flow(function (emit)
        local count = 0
        up._run(function (v)
            if count < n then
                count = count + 1
            else
                emit(v)
            end
        end)
    end)
end

function Flow:drop_while(pred)
    local up = self
    return new_flow(function (emit)
        local dropping = true
        up._run(function (v)
            if dropping and pred(v) then
                -- drop
            else
                dropping = false
                emit(v)
            end
        end)
    end)
end

function Flow:take_while(pred)
    local up = self
    return new_flow(function (emit)
        local ok, err = pcall(function ()
            up._run(function (v)
                if not pred(v) then error(BREAK) end
                emit(v)
            end)
        end)
        if not ok and not rawequal(err, BREAK) then error(err, 0) end
    end)
end

function Flow:transform(fn)
    local up = self
    return new_flow(function (emit)
        up._run(function (v) fn(emit, v) end)
    end)
end

function Flow:debounce(ms)
    if type(ms) == "number" and ms == 0 then return self end
    local up = self
    return new_flow(function (emit)
        async.scope(function (scope)
            local ch = async.channel(0)
            scope:launch(function ()
                ---@async
                up._run(function (v) ch:send(v) end)
                ch:close()
            end)
            ch:debounce(ms):each(emit)
        end)
    end)
end

function Flow:timeout(ms)
    local up = self
    return new_flow(function (emit)
        -- Reuse async.with_timeout's argument validation and immediate-timeout
        -- behavior. A timeout of zero or less must not start upstream.
        if type(ms) ~= "number" or ms ~= ms or ms <= 0 then
            async.with_timeout(ms, function () end)
        end

        -- The tagged envelope preserves nil values and distinguishes an
        -- upstream Timeout error from this operator's inactivity timeout.
        local channel = async.produce(function (out)
            local ok, err = pcall(function ()
                ---@async
                up._run(function (value)
                    out:send({ kind = "value", value = value })
                end)
            end)
            if ok then
                out:send({ kind = "complete" })
            else
                out:send({ kind = "error", error = err })
            end
        end, 0)

        local source_finished = false
        async.finally(function ()
            while true do
                local event = async.with_timeout(ms, function ()
                    return channel:receive()
                end)
                if event.kind == "value" then
                    emit(event.value)
                elseif event.kind == "error" then
                    source_finished = true
                    error(event.error, 0)
                else
                    source_finished = true
                    return
                end
            end
        end,
            function ()
                if not source_finished then channel:cancel() end
            end)
    end)
end

function Flow:distinct_until_changed(key, are_equal)
    local requested_key, requested_are_equal = key, are_equal
    if rawget(self, "_state_flow") and requested_key == nil and requested_are_equal == nil then return self end
    local config = rawget(self, "_distinct_until_changed_config")
    if config and config.key == requested_key and config.are_equal == requested_are_equal then
        return self
    end

    key = key or function (x) return x end
    are_equal = are_equal or function (a, b) return a == b end
    local up = self
    local result = new_flow(function (emit)
        local prev = nil
        local has = false
        up._run(function (v)
            local k = key(v)
            if not has then
                has = true
                prev = k
                emit(v)
            else
                if not are_equal(prev, k) then
                    prev = k
                    emit(v)
                end
            end
        end)
    end)
    -- Store the caller's callbacks, not the defaults created above, so repeated
    -- default, key-selector, and equality configurations can be fused by identity.
    result._distinct_until_changed_config = {
        key = requested_key,
        are_equal = requested_are_equal
    }
    return result
end

local function buffered(base, capacity, is_default, overflow)
    local result = new_flow(function (emit)
        async.scope(function (scope)
            local ch = async.channel(capacity, overflow)
            scope:launch(function ()
                for v in ch:iter() do
                    emit(v)
                end
            end)
            scope:launch(function ()
                ---@async
                base._run(function (v) ch:send(v) end)
                ch:close()
            end)
        end)
    end)
    result._buffer_base = base
    result._buffer_capacity = capacity
    result._buffer_default = is_default
    result._buffer_overflow = overflow
    return result
end

local function named_upstream(source, name)
    return new_flow(function (emit)
        local collector_name = async.current_context():coroutine_name()
        async._with_coroutine_name(name, source._run, function (value)
            async._with_coroutine_name(collector_name, emit, value)
        end)
    end)
end

function Flow:flow_on(ctx)
    local up = self
    local name = async._flow_context_name(ctx)
    if not name or up._shared_flow then return up end
    if up._buffer_base then
        local base = named_upstream(up._buffer_base, name)
        return buffered(base, up._buffer_capacity, up._buffer_default, up._buffer_overflow)
    end
    return named_upstream(up, name)
end

function Flow:cancellable()
    if self._shared_flow then return self end
    if self._cancellable then return self end
    local up = self
    local result = new_flow(function (emit)
        up._run(function (value)
            async.ensure_active()
            emit(value)
        end)
    end)
    result._cancellable = true
    return result
end

function Flow:buffer(cap, overflow)
    if overflow == nil then overflow = "SUSPEND" end
    if type(overflow) ~= "string" or BUFFER_OVERFLOW_MODES[overflow] == nil then
        invalid_flow_buffer_argument("invalid flow buffer overflow mode")
    end
    overflow = BUFFER_OVERFLOW_MODES[overflow]
    local conflated = cap == async.CONFLATED
    if conflated then
        if overflow ~= "suspend" then
            invalid_flow_buffer_argument("conflated capacity cannot be combined with an overflow mode")
        end
        cap = 1
        overflow = "drop_oldest"
    end
    if cap ~= nil and (type(cap) ~= "number" or cap < 0 or cap % 1 ~= 0) then
        invalid_flow_buffer_argument("flow buffer capacity must be a non-negative integer")
    end
    if self._state_flow and (
        (conflated and overflow == "suspend")
        or (cap == 0 and overflow == "suspend")
        or overflow == "drop_oldest"
    ) then
        return self
    end
    if self._shared_flow and cap == 0 and overflow == "suspend" then return self end
    local base = self._buffer_base or self
    local previous_capacity = self._buffer_capacity
    local previous_default = self._buffer_default
    local previous_overflow = self._buffer_overflow or "suspend"
    local is_default = cap == nil and overflow == "suspend" and (previous_capacity == nil or previous_default)
    local capacity
    if overflow ~= "suspend" then
        capacity = math.max(cap == nil and 1 or cap, 1)
    elseif previous_capacity == nil then
        capacity = cap == nil and 64 or cap
    elseif previous_overflow ~= "suspend" then
        capacity = cap == nil and previous_capacity or cap
        overflow = previous_overflow
    elseif previous_default and cap == nil then
        capacity = 64
    elseif previous_default then
        capacity = cap
    elseif cap == nil then
        capacity = previous_capacity
    else
        capacity = previous_capacity + cap
    end
    return buffered(base, capacity, is_default, overflow)
end

function Flow:catch(handler)
    local up = self
    return new_flow(function (emit)
        local downstream_failure = {}
        local downstream_error
        local downstream_failed = false
        local ok, err = pcall(function ()
            up._run(function (value)
                local emit_ok, emit_err = pcall(function () emit(value) end)
                if not emit_ok then
                    downstream_failed = true
                    downstream_error = emit_err
                    error(downstream_failure, 0)
                end
            end)
        end)
        if not ok and rawequal(err, downstream_failure) then
            error(downstream_error, 0)
        end
        if downstream_failed then
            if not ok then error(err, 0) end
            error(downstream_error, 0)
        end
        if not ok then
            if rawequal(err, BREAK) then error(err) end
            handler(emit, err)
        end
    end)
end

-- Run the latest action for each upstream value. Upstream uses a rendezvous
-- channel so the coordinator can switch actions before accepting the next
-- value; action emissions go directly downstream so buffer operators retain
-- control of backpressure.
---@async
local function run_latest(up, action, emit)
    async.scope(function (scope)
        local values = async.channel(async.RENDEZVOUS)
        local current

        scope:launch(function ()
            ---@async
            up._run(function (value)
                values:send(encode_shared(value))
            end)
            values:close()
        end)

        for value in values:iter() do
            if current then
                current:cancel()
                async.join(current)
            end
            current = scope:launch(function ()
                action(emit, decode_shared(value))
            end)
            -- Give the new action a turn before receiving another upstream
            -- value. It can finish synchronously, or suspend and be cancelled
            -- when the next value arrives.
            async.yield()
        end

        if current then
            async.join(current)
        end
    end)
end

-- deferred operators
function Flow:flat_map_concat(fn)
    local up = self
    return new_flow(function (emit)
        up._run(function (v)
            local inner = fn(v)
            inner._run(emit)
        end)
    end)
end

function Flow:flat_map_latest(fn)
    local up = self
    return new_flow(function (emit)
        run_latest(up, function (out, value)
            local inner = fn(value)
            inner._run(out)
        end, emit)
    end)
end

function Flow:transform_latest(fn)
    local up = self
    return new_flow(function (emit)
        run_latest(up, function (out, value)
            fn(out, value)
        end, emit)
    end)
end

function Flow:transform_while(fn)
    local up = self
    return new_flow(function (emit)
        local ok, err = pcall(function ()
            up._run(function (v)
                if fn(emit, v) == false then error(BREAK) end
            end)
        end)
        if not ok and not rawequal(err, BREAK) then
            error(err, 0)
        end
    end)
end

function Flow:scan(initial, op)
    local up = self
    return new_flow(function (emit)
        local acc = initial
        emit(acc)
        up._run(function (v)
            acc = op(acc, v)
            emit(acc)
        end)
    end)
end

function Flow:retry(n, predicate)
    n = n or 1
    local up = self
    return new_flow(function (emit)
        local attempts = 0
        while true do
            local downstream_failure = {}
            local downstream_error
            local downstream_failed = false
            local ok, err = pcall(function ()
                up._run(function (value)
                    local emit_ok, emit_err = pcall(function () emit(value) end)
                    if not emit_ok then
                        downstream_failed = true
                        downstream_error = emit_err
                        error(downstream_failure, 0)
                    end
                end)
            end)
            if not ok and rawequal(err, downstream_failure) then error(downstream_error, 0) end
            if downstream_failed then
                if not ok then error(err, 0) end
                error(downstream_error, 0)
            end
            if ok then break end
            attempts = attempts + 1
            if attempts > n or (predicate and not predicate(err)) then error(err, 0) end
        end
    end)
end

function Flow:retry_when(predicate)
    local up = self
    return new_flow(function (emit)
        local attempt = 0
        while true do
            local downstream_failure = {}
            local downstream_error
            local downstream_failed = false
            local ok, err = pcall(function ()
                up._run(function (value)
                    local emit_ok, emit_err = pcall(function () emit(value) end)
                    if not emit_ok then
                        downstream_failed = true
                        downstream_error = emit_err
                        error(downstream_failure, 0)
                    end
                end)
            end)
            if not ok and rawequal(err, downstream_failure) then error(downstream_error, 0) end
            if downstream_failed then
                if not ok then error(err, 0) end
                error(downstream_error, 0)
            end
            if ok then break end
            if not predicate(err, attempt) then error(err, 0) end
            attempt = attempt + 1
        end
    end)
end

function Flow:chunked(size)
    if type(size) ~= "number" or size <= 0 then
        error("IllegalArgumentException")
    end
    local up = self
    return new_flow(function (emit)
        local chunk = {}
        up._run(function (v)
            table.insert(chunk, v)
            if #chunk >= size then
                emit(chunk)
                chunk = {}
            end
        end)
        if #chunk > 0 then emit(chunk) end
    end)
end

function Flow:conflate()
    return self:buffer(async.CONFLATED)
end

---@async
function Flow:collect_latest(fn)
    run_latest(self, function (_, value)
        fn(value)
    end)
end

function Flow:zip(other, transform)
    local up = self
    return new_flow(function (emit)
        async.scope(function (scope)
            -- Two slots let both sources publish a value before pairing.
            local events = async.channel(2)
            local consumed = { async.channel(1), async.channel(1) }
            ---@type { value: any }?, { value: any }?
            local first, second
            local stopping = false

            local function collect_source(source, side)
                return scope:launch(function (source_scope)
                    async.finally(function ()
                        ---@async
                        local function emit_value(value)
                            events:send({ side = side, value = value })
                            -- Keep at most one unpaired value per source, and
                            -- let downstream finish before accepting another.
                            consumed[side]:receive()
                        end
                        source._run(emit_value)
                    end,
                        function ()
                            if not stopping and source_scope:is_cancelled() then
                                scope:cancel()
                            end
                            events:try_send({ side = side, done = true })
                        end)
                end)
            end

            local left = collect_source(up, 1)
            local right = collect_source(other, 2)
            while true do
                local event = events:receive()
                -- A source can finish only after its last value was paired.
                if event.done then
                    stopping = true
                    local remaining = event.side == 1 and right or left
                    remaining:cancel()
                    break
                end
                if event.side == 1 then
                    first = event
                else
                    second = event
                end
                if first and second then
                    local a, b = first.value, second.value
                    if transform then
                        emit(transform(a, b))
                    else
                        emit({ a, b, n = 2 })
                    end
                    first, second = nil, nil
                    consumed[1]:send(true)
                    consumed[2]:send(true)
                end
            end
        end)
    end)
end

function Flow:combine(other, transform)
    local up = self
    return new_flow(function (emit)
        local absent = {}
        local nil_value = {}
        async.scope(function (scope)
            local events = async.channel(async.RENDEZVOUS)
            local remaining = 2
            local latest = { absent, absent }
            local jobs = {}
            local function launch_source(source, index)
                jobs[index] = scope:launch(function ()
                    ---@async
                    source._run(function (value)
                        events:send({ index = index, value = value == nil and nil_value or value })
                        async.yield()
                    end)
                    events:send({ index = index, done = true })
                    remaining = remaining - 1
                    if remaining == 0 then events:close() end
                end)
            end
            launch_source(up, 1)
            launch_source(other, 2)
            for event in events:iter() do
                if event.done then
                    if latest[event.index] == absent then
                        local other_job = jobs[3 - event.index]
                        if other_job then other_job:cancel() end
                        break
                    end
                else
                    latest[event.index] = event.value
                    if latest[1] ~= absent and latest[2] ~= absent then
                        local a, b = latest[1], latest[2]
                        if a == nil_value then a = nil end
                        if b == nil_value then b = nil end
                        if transform then
                            emit(transform(a, b))
                        else
                            emit({ a, b })
                        end
                    end
                end
            end
        end)
    end)
end

function flow.merge(flows)
    return new_flow(function (emit)
        async.scope(function (scope)
            local ch = async.channel(16)
            local remaining = #flows
            if remaining == 0 then ch:close() end
            for _, f in ipairs(flows) do
                scope:launch(function ()
                    async.finally(function ()
                        ---@async
                        local function emit_value(value)
                            ch:send({ kind = "value", value = value })
                        end
                        f._run(emit_value)
                    end,
                        function ()
                            remaining = remaining - 1
                            if remaining == 0 then ch:close() end
                        end)
                end)
            end
            for event in ch:iter() do
                emit(event.value)
            end
        end)
    end)
end

function Flow:merge(other)
    return flow.merge({ self, other })
end

function Flow:flat_map_merge(fn)
    local up = self
    return new_flow(function (emit)
        async.supervisor_scope(function (scope)
            local ch = async.channel(16)
            scope:launch(function ()
                up._run(function (v)
                    local inner = fn(v)
                    ---@async
                    inner._run(function (iv) ch:send(iv) end)
                end)
                ch:close()
            end)
            for v in ch:iter() do
                emit(v)
            end
        end)
    end)
end

-- ---------- SharedFlow / StateFlow ----------

local function oldest_unread(shared)
    local oldest = shared._next
    for _, subscriber in ipairs(shared._subscribers) do
        oldest = math.min(oldest, subscriber.next)
    end
    return oldest
end

local function trim_shared_buffer(shared, oldest)
    local keep = math.min(oldest, shared._replay_start)
    for index = shared._head, keep - 1 do
        shared._buffer[index] = nil
    end
    shared._head = keep
end

local function wake_subscribers(shared)
    for _, subscriber in ipairs(shared._subscribers) do
        subscriber.wake:try_send(true)
    end
end

-- The buffer holds unread values and the replay window in the same sequence.
-- Each collector keeps its own cursor, so only the slowest collector can fill it.
local function admit_buffered(shared, value)
    local oldest = oldest_unread(shared)
    if #shared._subscribers > 0 and shared._next - oldest >= shared._capacity then
        if shared._on_overflow == "SUSPEND" then return false end
        if shared._on_overflow == "DROP_LATEST" then return true end
        oldest = oldest + 1
        for _, subscriber in ipairs(shared._subscribers) do
            subscriber.next = math.max(oldest, subscriber.next)
        end
    end
    shared._buffer[shared._next] = value
    shared._next = shared._next + 1
    shared._replay_start = math.max(shared._replay_start, shared._next - shared._replay)
    if #shared._subscribers == 0 then oldest = shared._next end
    trim_shared_buffer(shared, oldest)
    wake_subscribers(shared)
    return true
end

local function pump_emitters(shared)
    while shared._emitters[1] do
        local entry = shared._emitters[1]
        if entry.is_cancelled() then
            table.remove(shared._emitters, 1)
        else
            if shared._capacity == 0 then
                if not entry.readers then
                    entry.readers = {}
                    entry.remaining = #shared._subscribers
                    for _, subscriber in ipairs(shared._subscribers) do
                        entry.readers[subscriber] = true
                    end
                    wake_subscribers(shared)
                end
                if entry.remaining > 0 then return end
            elseif not admit_buffered(shared, entry.value) then
                return
            end
            table.remove(shared._emitters, 1)
            entry.done:try_send(true)
        end
    end
end

local function finish_rendezvous_read(shared, subscriber)
    local entry = shared._emitters[1]
    if not entry or not entry.readers or not entry.readers[subscriber] then return nil end
    entry.readers[subscriber] = nil
    entry.remaining = entry.remaining - 1
    pump_emitters(shared)
    return entry.value
end

local function take_shared_value(shared, subscriber)
    if shared._capacity == 0 then
        pump_emitters(shared)
        return finish_rendezvous_read(shared, subscriber)
    end
    if subscriber.next == shared._next then return nil end
    local index = subscriber.next
    local value = shared._buffer[index]
    subscriber.next = index + 1
    if index == shared._head and index < shared._replay_start then
        trim_shared_buffer(shared, oldest_unread(shared))
    end
    pump_emitters(shared)
    return value
end

local function publish_subscription_count(shared)
    if shared._subscription_counts and not shared._sharing_job:is_cancelled() then
        shared._subscription_counts:try_send(#shared._subscribers)
    end
end

local function make_shared_flow(sf, subscription_hooks)
    local shared = new_flow(function (emit)
        async.ensure_active()
        local subscriber = { next = sf._replay_start, wake = async.channel(1) }
        table.insert(sf._subscribers, subscriber)
        publish_subscription_count(sf)

        async.finally(function ()
            local ok, err = pcall(function ()
                for _, hook in ipairs(subscription_hooks or {}) do
                    hook(emit)
                end
                local previous
                while true do
                    async.ensure_active()
                    local encoded = take_shared_value(sf, subscriber)
                    if encoded == nil then
                        subscriber.wake:receive()
                    elseif not sf._deduplicate or encoded ~= previous then
                        previous = encoded
                        emit(decode_shared(encoded))
                    end
                end
            end)
            if not ok and not rawequal(err, BREAK) then error(err, 0) end
        end,
            function ()
                for i, current in ipairs(sf._subscribers) do
                    if current == subscriber then
                        table.remove(sf._subscribers, i)
                        break
                    end
                end
                publish_subscription_count(sf)
                if sf._capacity == 0 then
                    finish_rendezvous_read(sf, subscriber)
                else
                    trim_shared_buffer(sf, oldest_unread(sf))
                end
                pump_emitters(sf)
            end)
    end)
    shared._shared_flow = true
    shared._shared_state = sf
    shared._subscription_hooks = subscription_hooks or {}
    setmetatable(shared, { __index = shared_index })
    return shared
end

function Flow:on_subscription(action)
    if not self._shared_flow then
        error(async._new_error("InvalidArgument", "on_subscription requires a SharedFlow"), 2)
    end
    if type(action) ~= "function" then
        error(async._new_error("InvalidArgument", "on_subscription requires a function"), 2)
    end
    local shared_state = rawget(self, "_shared_state") or rawget(self, "_sf") or self
    local hooks = {}
    for i, hook in ipairs(rawget(self, "_subscription_hooks") or {}) do
        hooks[i] = hook
    end
    hooks[#hooks + 1] = action
    return make_shared_flow(shared_state, hooks)
end

function flow.mutable_shared_flow(replay, extra, on_overflow)
    replay = replay or 0
    extra = extra or 0
    on_overflow = on_overflow or "SUSPEND"
    if type(replay) ~= "number" or replay % 1 ~= 0 or replay < 0 then
        invalid_shared_flow_argument("replay must be a non-negative integer")
    end
    if type(extra) ~= "number" or extra % 1 ~= 0 or extra < 0 then
        invalid_shared_flow_argument("extra_buffer must be a non-negative integer")
    end
    if on_overflow ~= "SUSPEND" and on_overflow ~= "DROP_OLDEST" and on_overflow ~= "DROP_LATEST" then
        invalid_shared_flow_argument("invalid shared flow overflow mode")
    end
    if replay + extra == 0 and on_overflow ~= "SUSPEND" then
        invalid_shared_flow_argument("overflow mode requires a replay or extra buffer")
    end
    local capacity = replay + extra
    local sf = {
        _replay = replay,
        _capacity = capacity,
        _on_overflow = on_overflow,
        _buffer = {},
        _head = 1,
        _next = 1,
        _replay_start = 1,
        _subscribers = {},
        _emitters = {}
    }
    function sf:try_emit(value)
        if self._emitters[1] then
            pump_emitters(self)
            if self._emitters[1] then return false end
        end
        return admit_buffered(self, encode_shared(value))
    end

    ---@async
    function sf:emit(value)
        async.ensure_active()
        if self:try_emit(value) then return end
        local entry = {
            value = encode_shared(value),
            is_cancelled = async._cancellation_probe(),
            done = async.channel(1)
        }
        table.insert(self._emitters, entry)
        async.finally(function ()
            pump_emitters(self)
            entry.done:receive()
        end,
            function ()
                for i, queued in ipairs(self._emitters) do
                    if queued == entry then
                        table.remove(self._emitters, i)
                        pump_emitters(self)
                        break
                    end
                end
            end)
    end

    function sf:reset_replay_cache()
        self._replay_start = self._next
        trim_shared_buffer(self, oldest_unread(self))
    end
    local f = make_shared_flow(sf)
    sf._flow = f
    sf._run = f._run
    sf._shared_flow = true
    setmetatable(sf, { __index = shared_index })
    sf.as_shared_flow = function () return f end
    return sf
end

local SharingStarted = {}

local function start_sharing(scope, source, shared, policy, emit, reset)
    if policy == nil then policy = flow.sharing_started.eagerly() end
    if getmetatable(policy) ~= SharingStarted then
        invalid_shared_flow_argument("started must be a built-in SharingStarted policy")
    end

    ---@async
    local function collect()
        source._run(emit)
    end
    if policy.kind == "eagerly" then
        scope:launch(collect)
        return
    end

    local counts = async.channel(async.UNLIMITED)
    shared._subscription_counts = counts
    counts:try_send(0)
    local subscription_count = new_flow(function (publish)
        for count in counts:iter() do
            publish(count)
        end
    end)
    subscription_count.value = 0
    local function stop_observing()
        shared._subscription_counts = nil
        shared._sharing_job = nil
    end

    shared._sharing_job = scope:launch(function (owner)
        async.finally(function ()
            local commands = policy:command(subscription_count)
            if policy.kind == "lazily" then
                commands:first()
                stop_observing()
                collect()
                return
            end

            local upstream
            commands:collect(function (command)
                if command == "START" then
                    if not upstream then upstream = owner:launch(collect) end
                else
                    if upstream then
                        upstream:cancel()
                        async.join(upstream)
                        upstream = nil
                    end
                    if command == "STOP_AND_RESET_REPLAY_CACHE" then reset() end
                end
            end)
        end, stop_observing)
    end)
end

---@async
---@param scope luastd.async.Scope
function Flow:share_in(scope, options)
    if type(scope) ~= "table" or type(scope.launch) ~= "function" or type(scope.coroutine_context) ~= "function" then
        error(async._new_error("InvalidArgument", "share_in requires an async Scope"), 2)
    end
    async.with_context(scope:coroutine_context(), function () async.ensure_active() end)
    if options == nil then
        options = {}
    end
    if type(options) ~= "table" then invalid_shared_flow_argument("share_in options must be a table") end
    local replay = options.replay
    if replay == nil then replay = 0 end
    if type(replay) ~= "number" or replay ~= replay or replay < 0 or replay == math.huge or replay ~= math.floor(replay) then
        invalid_shared_flow_argument("replay must be a non-negative integer")
    end
    local extra = math.max(64 - replay, 0)
    local shared = flow.mutable_shared_flow(replay, extra, "SUSPEND")
    start_sharing(
        scope, self, shared, options.started, function (value) shared:emit(value) end,
        function () shared:reset_replay_cache() end
    )
    return shared:as_shared_flow()
end

function flow.mutable_state_flow(initial)
    local sf = flow.mutable_shared_flow(1, 0, "DROP_OLDEST")
    sf._deduplicate = true
    sf:try_emit(initial)
    local state = { _sf = sf, _value = initial, value = initial, _state_flow = true }
    function state:get_value()
        return self.value
    end
    function state:set_value(v)
        if self.value == v then return end
        self.value = v
        self._value = v
        sf:try_emit(v)
    end
    function state:update(fn)
        self:set_value(fn(self:get_value()))
    end
    function state:compare_and_set(old, new)
        if self:get_value() == old then
            self:set_value(new)
            return true
        end
        return false
    end
    -- make it a Flow
    state._flow = make_shared_flow(sf)
    state._run = state._flow._run
    state._shared_flow = true
    setmetatable(state, { __index = shared_index })
    return state
end

local function readonly_state_flow(state)
    local view = {
        _sf = state._sf,
        _run = state._run,
        _shared_flow = true,
        _state_flow = true
    }
    return setmetatable(view, {
        __index = function (self, key)
            if key == "value" then return state.value end
            return shared_index(self, key)
        end,
        __newindex = function (_, key)
            error(async._new_error("IllegalState", ("StateFlow.%s is read-only"):format(tostring(key))), 2)
        end
    })
end

---@async
---@param scope luastd.async.Scope
function Flow:state_in(scope, ...)
    if type(scope) ~= "table" or type(scope.launch) ~= "function" or type(scope.coroutine_context) ~= "function" then
        error(async._new_error("InvalidArgument", "state_in requires an async Scope"), 2)
    end
    async.with_context(scope:coroutine_context(), function () async.ensure_active() end)

    if select("#", ...) > 0 then
        local initial, started = ...
        local state = flow.mutable_state_flow(initial)
        start_sharing(
            scope, self, state._sf, started, function (value) state:set_value(value) end,
            function () state:set_value(initial) end
        )
        return readonly_state_flow(state)
    end

    local first = async.channel(1)
    local state
    local delivered = false
    local sharing = scope:launch(function ()
        local ok, err = pcall(function ()
            ---@async
            self._run(function (value)
                if state then
                    state:set_value(value)
                else
                    state = flow.mutable_state_flow(value)
                    first:send({ state = state })
                end
            end)
        end)
        if not state then
            if ok then
                err = async._new_error("NoSuchElementException", "state_in requires a flow that emits at least one value")
            end
            first:send({ error = err })
            return
        end
        if not ok then error(err, 0) end
    end)
    local result = async.finally(function ()
        local value = first:receive()
        delivered = true
        return value
    end, function ()
        if not delivered then sharing:cancel() end
    end)
    if result.error then error(result.error, 0) end
    return readonly_state_flow(result.state)
end

SharingStarted.__index = SharingStarted
SharingStarted.__eq = function (a, b)
    return getmetatable(a) == SharingStarted and getmetatable(b) == SharingStarted and a.kind == b.kind
        and a.stop_timeout_ms == b.stop_timeout_ms and a.replay_expiration_ms == b.replay_expiration_ms
end

local function check_sharing_delay(value, name, allow_infinite)
    if type(value) ~= "number" or value ~= value or value < 0 or (value ~= math.huge and value ~= math.floor(value))
        or (not allow_infinite and value == math.huge) then
        error(async._new_error("InvalidArgument", name .. " must be a non-negative integer"), 3)
    end
end

function SharingStarted:command(subscription_count)
    if type(subscription_count) ~= "table" or type(subscription_count._run) ~= "function"
        or type(subscription_count.value) ~= "number" then
        error(async._new_error("InvalidArgument", "command requires a numeric StateFlow"), 2)
    end
    local policy = self
    return new_flow(function (emit)
        if policy.kind == "eagerly" then
            emit("START")
            return
        end
        if policy.kind == "lazily" then
            local started = false
            subscription_count._run(function (count)
                if not started and count > 0 then
                    started = true
                    emit("START")
                end
            end)
            return
        end

        async.scope(function (scope)
            local events = async.channel(async.UNLIMITED)
            scope:launch(function ()
                ---@async
                subscription_count._run(function (count) events:send({ kind = "count", value = count }) end)
            end)

            local previous_count
            local started = false
            local stop_timer
            local reset_timer
            local function cancel_timer(timer)
                if timer then timer:cancel() end
            end
            local function schedule(delay, event_kind, token)
                return scope:launch(function ()
                    async.delay(delay)
                    events:send({ kind = event_kind, token = token })
                end)
            end
            local epoch = 0
            local function stop()
                stop_timer = nil
                started = false
                if policy.replay_expiration_ms == 0 then
                    emit("STOP_AND_RESET_REPLAY_CACHE")
                else
                    emit("STOP")
                    if policy.replay_expiration_ms ~= math.huge then
                        reset_timer = schedule(policy.replay_expiration_ms, "reset", epoch)
                    end
                end
            end

            for event in events:iter() do
                if event.kind == "count" then
                    local count = event.value
                    if count ~= previous_count then
                        previous_count = count
                        if count > 0 then
                            epoch = epoch + 1
                            cancel_timer(stop_timer)
                            cancel_timer(reset_timer)
                            stop_timer = nil
                            reset_timer = nil
                            if not started then
                                started = true
                                emit("START")
                            end
                        elseif started and not stop_timer then
                            epoch = epoch + 1
                            if policy.stop_timeout_ms == 0 then
                                stop()
                            else
                                stop_timer = schedule(policy.stop_timeout_ms, "stop", epoch)
                            end
                        end
                    end
                elseif event.kind == "stop" and event.token == epoch and started then
                    stop()
                elseif event.kind == "reset" and event.token == epoch and not started then
                    reset_timer = nil
                    emit("STOP_AND_RESET_REPLAY_CACHE")
                end
            end
        end)
    end)
end

flow.sharing_started = {
    eagerly = function () return setmetatable({ kind = "eagerly" }, SharingStarted) end,
    lazily = function () return setmetatable({ kind = "lazily" }, SharingStarted) end,
    while_subscribed = function (stop_timeout_ms, replay_expiration_ms)
        stop_timeout_ms = stop_timeout_ms or 0
        replay_expiration_ms = replay_expiration_ms == nil and math.huge or replay_expiration_ms
        check_sharing_delay(stop_timeout_ms, "stop_timeout_ms", false)
        check_sharing_delay(replay_expiration_ms, "replay_expiration_ms", true)
        return setmetatable({
            kind = "while_subscribed",
            stop_timeout_ms = stop_timeout_ms,
            replay_expiration_ms = replay_expiration_ms
        }, SharingStarted)
    end
}

flow.Flow = Flow
return flow, Flow
