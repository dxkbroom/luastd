---@meta luastd.process

---@alias luastd.process.OutputMode "pipe" | "inherit" | "ignore" | { file: string | luastd.path.Path }
---@alias luastd.process.InputMode luastd.process.OutputMode | { bytes: string }

---@class luastd.process.Options
---@field cwd?       string | luastd.path.Path
---@field env?       table<string, string>
---@field clear_env? boolean
---@field stdin?     luastd.process.InputMode
---@field stdout?    luastd.process.OutputMode
---@field stderr?    luastd.process.OutputMode

---@class luastd.process.RunOptions: luastd.process.Options
---@field max_output_bytes? integer Limit per captured stream, default 8 MiB.

---@class luastd.process.Status
---@field success boolean
---@field code?   integer
---@field signal? integer

---@class luastd.process.Result
---@field status  luastd.process.Status
---@field stdout? string
---@field stderr? string

---@class luastd.process.Reader
local Reader = {}

--- Read at most n bytes. Returns nil at EOF.
---@async
---@param n integer
---@return string?
function Reader:read(n) end

--- Read through EOF, bounded by max_bytes (default 8 MiB).
---@async
---@param max_bytes? integer
---@return string
function Reader:read_all(max_bytes) end

--- Iterate lines without their newline or CRLF delimiter.
---@return (async fun(): string?)
function Reader:lines() end

---@class luastd.process.Writer
local Writer = {}

---@async
---@param bytes string
function Writer:write(bytes) end

--- Close the pipe to send EOF.
---@async
function Writer:close() end

--- A bidirectional pseudoterminal. Available with the process-pty feature.
---@class luastd.process.Terminal
local Terminal = {}

---@async
---@param n integer
---@return string?
function Terminal:read(n) end

---@async
---@param bytes string
function Terminal:write(bytes) end

---@async
---@param cols integer
---@param rows integer
function Terminal:resize(cols, rows) end

--- Close the terminal, terminating and reaping its child if it is still running.
---@async
function Terminal:close() end

---@class luastd.process.Child
local Child = {}

---@return integer
function Child:pid() end

--- Request forced termination. Wait to observe the reaped status.
function Child:kill() end

---@async
---@return luastd.process.Status
function Child:wait() end

---@return luastd.process.Writer?
function Child:stdin() end

---@return luastd.process.Reader?
function Child:stdout() end

---@return luastd.process.Reader?
function Child:stderr() end

--- Get the attached terminal. This method requires the process-pty feature.
---@return luastd.process.Terminal?
function Child:terminal() end

--- Iterate piped stdout lines.
---@return (async fun(): string?)
function Child:lines() end

--- Permission-checked subprocesses. Use async.with_timeout around launch and I/O
--- to apply a deadline to the owning scope.
---@class luastd.process
local process = {}

--- Start a child owned by the current scope.
---@async
---@param argv  string[]
---@param opts? luastd.process.SpawnOptions
---@return luastd.process.Child
function process.spawn(argv, opts) end

--- Run a command and capture both output streams by default.
---@async
---@param argv  string[]
---@param opts? luastd.process.RunOptions
---@return luastd.process.Result
function process.run(argv, opts) end

---@async
---@param argv  string[]
---@param opts? luastd.process.RunOptions
---@return boolean ok
---@return luastd.process.Result | luastd.Error
---@return_overload true, luastd.process.Result
---@return_overload false, luastd.Error
function process.try_run(argv, opts) end

---@class luastd.process.PipelineOptions
---@field cwd?       string | luastd.path.Path
---@field env?       table<string, string>
---@field clear_env? boolean
---@field stdin?     luastd.process.InputMode
---@field stdout?    luastd.process.OutputMode
---@field stderr?    "inherit" | "ignore"

---@class luastd.process.PipelineStatus
---@field success boolean                 True when every stage succeeded.
---@field stages  luastd.process.Status[] Statuses in argv order.

---@class luastd.process.Pipeline
local Pipeline = {}

---@return luastd.process.Writer?
function Pipeline:stdin() end

---@return luastd.process.Reader?
function Pipeline:stdout() end

---@return (async fun(): string?)
function Pipeline:lines() end

function Pipeline:kill() end

---@async
---@return luastd.process.PipelineStatus
function Pipeline:wait() end

--- Start and connect commands in the current scope.
---@async
---@param stages string[][]
---@param opts?  luastd.process.PipelineOptions
---@return luastd.process.Pipeline
function process.pipeline(stages, opts) end

return process
