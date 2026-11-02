--// SERVICES \\--
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

--// MODULE \\--
local CoreLoader = {}

--// STATIC VARIABLES \\--
local CONFIG = {
	Debug = false, -- controls misc. debugs like load time
	
	DebugFails = true, -- debug modules failing, independent from Debug
	DebugTimeout = true, -- debug modules timeouting, independent from Debug
	
	DebugTimeToPower = 4, -- to what place should require/init time be debugged; 1 = second, 3 = millisecond, 6 = microsecond
	
	Timeout = 5, -- how long modules can stall on require/init before failing
	
	IgnoreNonTables = true, -- modules that aren't tables are ignored (errors are still logged)
	InitFunction = "Init", -- generic initialization function to call for modules
	
	HaltIfInitFails = false, -- if an init function fails, should the entire load be discarded
	
	PassSelf = false, -- should the module itself be passed as self in the init function (make this true if your modules use :Init() instead of .Init())
	PassContext = false, -- should RunService:IsStudio() be passed as an argument for init functions
}

local CORE_SERVER_MODULES: Instance? = nil -- root instance for core server modules, loaded on default
local CORE_CLIENT_MODULES: Instance? = nil -- root instance for core client modules, loaded on default

--// DYNAMIC VARIABLES \\--
local debug_times: {[number]: {[string]: number}} = {}

--// PRIVATE FUNCTIONS \\--
local function sum(t: {number} | {[any]: number})
	if #t == 0 then
		return 0
	end
	
	local total = 0
	
	for k, v in t do
		if type(v) == 'number' then
			total += v
		else
			error(`Invalid value at index/key {k}: Expected type "number", got type "{type(v)}.`)
		end
	end
	
	return total
end

local function getDebugIdTimes(debug_id: number)
	local times = debug_times[debug_id]
	
	if times == nil then
		times = {}
		debug_times[debug_id] = times
	end
	
	return times
end

local function storeDebugTime(key: string, debug_id: number)
	local times = getDebugIdTimes(debug_id)
	
	local clock = os.clock()
	local clock_key = `{key}_{clock}`
	
	times[clock_key] = clock
	return clock_key
end

local function flipDebugTime(key: string, debug_id: number)
	local times = getDebugIdTimes(debug_id)
	
	local val = times[key]
	if val == nil then
		return
	end
	
	times[key] = os.clock() - val
end

local function pullDebugTime(key: string, debug_id: number)
	local times = getDebugIdTimes(debug_id)
	
	local val = times[key]
	if val == nil then
		return
	end
	
	times[key] = nil
	return os.clock() - val
end

local function logDebugTime(key: string, module: ModuleScript)
	local power = math.ceil(math.max(CONFIG.DebugTimeToPower, 1))
	print(`[CoreLoader] {module.Name} loaded after {math.round(pullDebugTime(key) * 10^power) / 10^power}s`)
end

local function safeRequire(module: ModuleScript)
	local success, result = pcall(require, module)
	
	if success == false then
		if success == false and (CONFIG.DebugFails == true or CONFIG.Debug == true) then
			warn(`[CoreLoader] Failed to load module {module.Name}. Error: {result}`)	
		end
		
		return
	elseif (CONFIG.IgnoreNonTables == true and type(result) ~= 'table') then
		return
	end
	
	return result
end

local function timeoutThreaded(func: (...any) -> (...any), on_timeout: () -> ()?, on_fail: (err: any) -> ()?, ...): (boolean, any?)
	local thread = coroutine.running()
	local resolved = false

	local timeout_task = task.delay(CONFIG.Timeout, function()
		if on_timeout ~= nil then
			pcall(on_timeout)
		end
		
		resolved = true
		task.defer(thread, false)
	end)
	
	local closure_args = {...}
	task.spawn(function()
		local success, result = pcall(func, table.unpack(closure_args))
		if resolved == true then
			return
		end

		task.cancel(timeout_task)
		if result == nil then
			task.defer(thread, false)
		elseif success == false then
			if on_fail ~= nil then
				on_fail(result)
			end
		else
			task.defer(thread, true, result)
		end
	end)

	return coroutine.yield()
end

local function safeRequireThreaded(module: ModuleScript): (boolean, any?)
	return timeoutThreaded(safeRequire, function()
		if CONFIG.DebugTimeout == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {module.Name} timed out while loading.`)
		end
	end, nil, module)
end

local function safeInit(module: {}, name: string): (boolean, ...any)
	local success, init_function = pcall(function() -- prevents modules that error on newindex from erroring
		local func = module[CONFIG.InitFunction]
		if type(func) ~= 'function' then
			error("Init function does not exist.")
		end
		
		return func		
	end)
	
	if success == false then
		return false
	end
	
	local args = {}
	
	if CONFIG.PassSelf == true then
		table.insert(args, module)
	end
	
	if CONFIG.PassContext == true then
		table.insert(args, RunService:IsStudio())
	end
	
	return timeoutThreaded(init_function, function()
		if CONFIG.DebugTimeout == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {name} timed out during init call.`)
		end
	end, function(err) 
		if CONFIG.DebugFails == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {name} failed init call: {err}`)
		end	
	end, table.unpack(args))
end

local function loadBatch(modules: {ModuleScript}?, async: boolean)
	if modules == nil then
		modules = RunService:IsServer() and CORE_SERVER_MODULES or CORE_CLIENT_MODULES
	elseif type(modules) ~= 'table' then
		return
	end

	if modules == nil then
		return
	end

	local id = os.clock()
	local loaded = {}

	for _, module in modules do
		if typeof(module) ~= 'Instance' or module:IsA("ModuleScript") == false then
			continue
		end

		if async == false then
			table.insert(loaded, CoreLoader.Load(module, true, id))
		else
			CoreLoader.LoadAsync(module, true, id)
		end
	end

	if CONFIG.Debug == true then
		local concat_string = "LOADING COMPLETE! TOTAL TIME:"
		
		local times = getDebugIdTimes(id)
		
		for k, v in times do
			local power = math.ceil(math.max(CONFIG.DebugTimeToPower, 1))
			concat_string = concat_string..`/n "{k:split('_')[1]}" - {math.round(v * 10^power) / 10^power}s`
		end
		
		concat_string = concat_string..`/n---------------------/nTOTAL TIME: {sum(times)}`

		print(concat_string)
		debug_times[id] = nil
	end

	return async == false and loaded or nil
end

--// MAIN FUNCTIONS \\--
function CoreLoader.LoadAsync(module: ModuleScript, _batch: boolean?, _debug_id: number?)
	local key
	if CONFIG.Debug == true then
		_debug_id = _debug_id or os.clock()
		key = storeDebugTime(module.Name, _debug_id)
	end
	
	task.spawn(function()
		local success, result = safeRequireThreaded(module)
		
		if success == true then
			local init_success, _ = safeInit(result, module.Name)
			if CONFIG.HaltIfInitFails == true and init_success ~= true then
				return
			end
			
			if CONFIG.Debug == true and _batch ~= true then
				logDebugTime(key, module, _debug_id)
			elseif CONFIG.Debug == true then
				flipDebugTime(key, _debug_id)
			end
		end
	end)
end

function CoreLoader.Load(module: ModuleScript, _batch: boolean, _debug_id: number)
	local key
	if CONFIG.Debug == true then
		_debug_id = _debug_id or os.clock()
		key = storeDebugTime(module.Name, _debug_id)
	end
	
	local success, result = safeRequireThreaded(module)

	if success == true then
		local init_success, _ = safeInit(result, module.Name)
		if CONFIG.HaltIfInitFails == true and init_success ~= true then
			return
		end
		
		if CONFIG.Debug == true and _batch ~= true  then
			logDebugTime(key, module, _debug_id)
		elseif CONFIG.Debug == true then
			flipDebugTime(key, _debug_id)
		end
		
		return result
	end
end

function CoreLoader.LoadBatchAsync(modules: {ModuleScript}?)
	return loadBatch(modules, true)
end

function CoreLoader.LoadBatch(modules: {ModuleScript}?): {}
	return loadBatch(modules, false)
end

return CoreLoader
