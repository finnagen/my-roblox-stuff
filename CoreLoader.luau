--// SERVICES \\--
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerScriptService = game:GetService("ServerScriptService")

--// MODULE \\--
local CoreLoader = {}

--// STATIC VARIABLES \\--
local CONFIG = {
	Debug = false, -- controls misc. debugs like load time
	
	DebugFails = true, -- debug modules failing, independent from Debug
	DebugTimeout = true, -- debug modules timeouting, independent from Debug
	
	DebugTimeToPower = 4, -- to what place should require/init time be debugged; 1 = second, 3 = millisecond, 6 = microsecond
	
	Timeout = 10, -- how long modules can stall on require/init before failing
	
	IgnoreNonTables = true, -- modules that aren't tables are ignored (errors are still logged)
	InitFunction = "Init", -- generic initialization function to call for modules
	
	HaltIfInitFails = true, -- if an init function fails, should the entire module be discarded
	
	PassSelf = false, -- should the module itself be passed as self in the init function (make this true if your modules use :Init() instead of .Init())
	PassContext = false, -- should RunService:IsStudio() be passed as an argument for init functions
}

local CORE_SERVER_MODULES: Instance? = nil -- root instance for core server modules, loaded on default
local CORE_SHARED_MODULES: Instance? = nil -- root instance for core modules that do not require a specific context, loaded when .LoadShared() is called
local CORE_CLIENT_MODULES: Instance? = nil -- root instance for core client modules, loaded on default

--// DYNAMIC VARIABLES \\--
local debug_times: {[number]: {[string]: number}} = {}

--// PRIVATE FUNCTIONS \\--
local function sum(t: {number} | {[any]: number})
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

local function logDebugTime(key: string, module: ModuleScript, debug_id: number)
	local power = math.ceil(math.max(CONFIG.DebugTimeToPower, 1))
	print(`[CoreLoader] {module.Name} loaded after {math.round(pullDebugTime(key, debug_id) * 10^power) / 10^power}s`)
end

local function safeRequire(module: ModuleScript)
	local success, result = pcall(require, module)
	
	if success == false then
		if CONFIG.DebugFails == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Failed to load module {module.Name}. Error: {result}`)	
		end
		
		return nil
	elseif (CONFIG.IgnoreNonTables == true and type(result) ~= 'table') then
		if CONFIG.Debug == true then
			warn(`[CoreLoader] Failed to load module {module.Name} as it returned a non-table value.`)
		end
		
		return nil
	end
	
	return result
end

local function timeoutThreaded(func: (...any) -> (...any), on_timeout: () -> ()?, on_fail: (err: any) -> ()?, err_if_nil: boolean, ...): (boolean, any?)
	local thread = coroutine.running()
	local resolved = false

	local timeout_task = task.delay(CONFIG.Timeout, function()
		if on_timeout ~= nil then
			pcall(on_timeout)
		end
		
		resolved = true
		task.spawn(thread, false)
	end)
	
	local closure_args = table.pack(...)
	
	task.defer(function()
		local success, result = pcall(func, table.unpack(closure_args, 1, closure_args.n))
		if resolved == true then
			return
		end
		
		task.cancel(timeout_task)
		if success == false then
			if on_fail ~= nil then
				on_fail(result)
			end
			
			task.spawn(thread, false, result)
		elseif result == nil and err_if_nil == true then
			if on_fail ~= nil then
				on_fail(result)
			end
			
			task.spawn(thread, false)
		else
			task.spawn(thread, true, result)
		end
	end)
	
	return coroutine.yield()
end

local function safeRequireThreaded(module: ModuleScript): (boolean, any?)
	return timeoutThreaded(safeRequire, function()
		if CONFIG.DebugTimeout == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {module.Name} timed out while loading.`)
		end
	end, nil, true, module)
end

local function safeInit(module: any, name: string): (boolean, ...any)
	if type(module) ~= 'table' then
		return true
	end
	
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
	
	local args = table.pack(
		CONFIG.PassSelf == true and module or nil,
		CONFIG.PassContext == true and RunService:IsStudio() or nil
	)
	
	return timeoutThreaded(init_function, function()
		if CONFIG.DebugTimeout == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {name} timed out during init call.`)
		end
	end, function(err) 
		if CONFIG.DebugFails == true or CONFIG.Debug == true then
			warn(`[CoreLoader] Module {name} failed init call: {err}`)
		end	
	end, false, table.unpack(args, 1, args.n))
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
	
	modules = typeof(modules) == 'Instance' and modules:GetDescendants() or modules
	
	local id = os.clock()
	local loaded = {}

	for _, module in modules do
		if typeof(module) ~= 'Instance' or module:IsA("ModuleScript") == false then
			continue
		end

		if async == false then
			local result = CoreLoader.Load(module, true, id)
			if result ~= nil then
				table.insert(loaded, result)
			end
		else
			CoreLoader.LoadAsync(module, true, id)
		end
	end

	if CONFIG.Debug == true then
		local concat_string = "[CoreLoader]:\n-------------------- LOADING COMPLETE! LOAD TIMES:\n"
		
		local times = getDebugIdTimes(id)
		local power = math.ceil(math.max(CONFIG.DebugTimeToPower, 1))
		
		for k, v in times do
			concat_string = concat_string..`\n--------------------   "{k:split('_')[1]}" - {math.round(v * 10^power) / 10^power}s`
		end
		
		concat_string = concat_string..`\n\n-------------------- TOTAL TIME: {math.round((sum(times) or 0) * 10^power) / 10^power}s`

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
				pullDebugTime(key, _debug_id)
				return
			end
			
			if CONFIG.Debug == true and _batch ~= true then
				logDebugTime(key, module, _debug_id)
			elseif CONFIG.Debug == true then
				flipDebugTime(key, _debug_id)
			end
		else
			pullDebugTime(key, _debug_id)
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
			pullDebugTime(key, _debug_id)
			return
		end
		
		if CONFIG.Debug == true and _batch ~= true  then
			logDebugTime(key, module, _debug_id)
		elseif CONFIG.Debug == true then
			flipDebugTime(key, _debug_id)
		end
		
		return result
	else
		pullDebugTime(key, _debug_id)
	end
end

function CoreLoader.LoadBatchAsync(modules: {ModuleScript}?)
	return loadBatch(modules, true)
end

function CoreLoader.LoadBatch(modules: {ModuleScript}?): {}
	return loadBatch(modules, false)
end

function CoreLoader.LoadSharedAsync()
	if CORE_SHARED_MODULES == nil then
		return
	end
	
	return loadBatch(CORE_SHARED_MODULES:GetDescendants(), true)
end

function CoreLoader.LoadShared()
	if CORE_SHARED_MODULES == nil then
		return
	end

	return loadBatch(CORE_SHARED_MODULES:GetDescendants(), false)
end

return CoreLoader
