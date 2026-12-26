do
	local missing = {}
	for _, check in {
		{ "getgenv", getgenv }, { "getcustomasset", getcustomasset }, { "writefile", writefile },
		{ "isfile", isfile }, { "loadstring", loadstring },
	} do
		if type(check[2]) ~= "function" then table.insert(missing, check[1]) end
	end
	if #missing > 0 then
		error("[UFW] your executor is missing: " .. table.concat(missing, ", "), 0)
	end
end

do
	local env = (getgenv and getgenv()) or _G

	if env.StopKeys then env.StopKeys() end
	if env.KeyLoop then env.KeyLoop:Disconnect() end

	local Players = game:GetService("Players")
	local RunService = game:GetService("RunService")
	local TweenService = game:GetService("TweenService")
	local UserInputService = game:GetService("UserInputService")

	local LocalPlayer = Players.LocalPlayer

	local defaults = {
		BlendTime = 0.15,
		RunThreshold = 12,
		SprintThreshold = 20,
		SprintSpeed = 24,
		SprintKey = Enum.KeyCode.LeftShift,
	}

	local settings = env.KeySettings or {}
	env.KeySettings = settings

	for key, value in pairs(defaults) do
		if settings[key] == nil then
			settings[key] = value
		end
	end

	local controllers = {}
	local clipCache = {}

	local function blank(value)
		return value == nil or value == ""
	end

	local function pickSequence(object)
		if not object then return nil end
		if object:IsA("KeyframeSequence") then return object end
		return object:FindFirstChildWhichIsA("KeyframeSequence", true)
	end

	local function findSequence(source)
		if typeof(source) == "Instance" then
			if not source:IsA("Animation") then
				return pickSequence(source)
			end
			source = source.AnimationId
		end

		source = tostring(source)

		local id = source:match("^rbxassetid://(%d+)$") or source:match("^(%d+)$")
		if id then
			return pickSequence(game:GetObjects("rbxassetid://" .. id)[1])
		end

		if isfile and getcustomasset and isfile(source) then
			return pickSequence(game:GetObjects(getcustomasset(source))[1])
		end

		for _, object in ipairs(game:GetDescendants()) do
			local ok, isSequence = pcall(object.IsA, object, "KeyframeSequence")
			if ok and isSequence and object.Name == source then
				return object
			end
		end

		return nil
	end

	local flipped = { In = "Out", Out = "In", InOut = "InOut" }

	local function toKey(pose, time)
		local style = pose.EasingStyle.Name
		local direction = pose.EasingDirection.Name

		if style == "Cubic" then
			direction = flipped[direction]
		elseif style == "CubicV2" then
			style = "Cubic"
		end

		local key = { time = time, cframe = pose.CFrame, style = style, direction = direction }

		if style ~= "Linear" and style ~= "Constant" then
			key.tweenStyle = Enum.EasingStyle[style]
			key.tweenDirection = Enum.EasingDirection[direction]
		end

		return key
	end

	local function readPose(clip, pose, time)
		if not pose:IsA("Pose") then return end

		if pose.Weight > 0 then
			local track = clip.tracks[pose.Name]
			if not track then
				track = {}
				clip.tracks[pose.Name] = track
			end
			table.insert(track, toKey(pose, time))
		end

		for _, child in ipairs(pose:GetSubPoses()) do
			readPose(clip, child, time)
		end
	end

	local function loadClip(source)
		if blank(source) then return nil end
		if clipCache[source] then return clipCache[source] end

		local ok, sequence = pcall(findSequence, source)
		if not ok or not sequence then
			warn("[Key] Couldn't load a KeyframeSequence from " .. tostring(source))
			return nil
		end

		local frames = sequence:GetKeyframes()
		if #frames == 0 then
			warn("[Key] No keyframes in " .. tostring(source))
			return nil
		end

		table.sort(frames, function(a, b)
			return a.Time < b.Time
		end)

		local clip = {
			tracks = {},
			length = math.max(frames[#frames].Time, 1 / 30),
		}

		for _, frame in ipairs(frames) do
			for _, pose in ipairs(frame:GetPoses()) do
				readPose(clip, pose, frame.Time)
			end
		end

		clipCache[source] = clip
		return clip
	end

	local function sample(track, time, smooth)
		local low, high = 1, #track

		while low < high do
			local middle = math.ceil((low + high) / 2)
			if track[middle].time <= time then
				low = middle
			else
				high = middle - 1
			end
		end

		local current, upcoming = track[low], track[low + 1]

		if not smooth or not upcoming or time <= current.time then
			return current.cframe
		end

		local alpha = (time - current.time) / (upcoming.time - current.time)

		if current.style == "Constant" then
			local jump = current.direction == "In" or (current.direction == "InOut" and alpha >= 0.5)
			return jump and upcoming.cframe or current.cframe
		end

		if current.tweenStyle then
			alpha = TweenService:GetValue(alpha, current.tweenStyle, current.tweenDirection)
		end

		return current.cframe:Lerp(upcoming.cframe, alpha)
	end

	local function mapJoints(model)
		local joints = {}

		for _, object in ipairs(model:GetDescendants()) do
			if object:IsA("Motor6D") then
				if object.Part1 then
					if object.Part1.Name == "HumanoidRootPart" and object.Part0 then
						joints[object.Part0.Name .. "/HumanoidRootPart"] = object
					else
						joints[object.Part1.Name] = object
					end
				end
			elseif object:IsA("AnimationConstraint") then
				local attachment = object.Attachment1
				if attachment and attachment.Parent then
					joints[attachment.Parent.Name] = object
				end
			elseif object:IsA("Bone") then
				joints[object.Name] = object
			end
		end

		return joints
	end

	local function findTarget(target)
		if typeof(target) == "Instance" then
			if target:IsA("Player") then
				return target.Character
			end
			return target
		end

		local wanted = string.lower(tostring(target))

		for _, player in ipairs(Players:GetPlayers()) do
			if player.Name:lower() == wanted or player.DisplayName:lower() == wanted then
				return player.Character
			end
		end

		for _, object in ipairs(workspace:GetDescendants()) do
			if object:IsA("Model") and object.Name:lower() == wanted and object:FindFirstChildOfClass("Humanoid") then
				return object
			end
		end

		return nil
	end

	local function disconnect(connections)
		for _, connection in ipairs(connections) do
			connection:Disconnect()
		end
		table.clear(connections)
	end

	local Controller = {}
	Controller.__index = Controller

	function Controller:release(weight, keep)
		for name, last in pairs(self.applied) do
			if keep and keep[name] then continue end

			local joint = self.joints[name]

			if not joint then
				self.applied[name] = nil
			elseif weight >= 1 then
				if joint.Transform == last then
					joint.Transform = CFrame.identity
				end
				self.applied[name] = nil
			else
				local now = joint.Transform
				local goal = if now == last then CFrame.identity else now
				joint.Transform = (self.from[name] or last):Lerp(goal, weight)
				self.applied[name] = joint.Transform
			end
		end
	end

	function Controller:setSprint(humanoid, on)
		if self.boosted and (not on or self.boosted ~= humanoid) then
			if self.boosted.Parent then
				self.boosted.WalkSpeed = self.normalSpeed
			end
			self.boosted = nil
		end

		if on and not self.boosted then
			self.boosted = humanoid
			self.normalSpeed = humanoid.WalkSpeed
			humanoid.WalkSpeed = settings.SprintSpeed
		end
	end

	function Controller:attach(character)
		self:release(1)
		disconnect(self.characterEvents)

		self.char = character
		self.joints = mapJoints(character)
		self.applied, self.from, self.clip = {}, {}, nil
		self.dirty = false

		local function changed()
			self.dirty = true
		end

		table.insert(self.characterEvents, character.DescendantAdded:Connect(changed))
		table.insert(self.characterEvents, character.DescendantRemoving:Connect(changed))
	end

	function Controller:resolve()
		if not self.target then
			return LocalPlayer.Character
		end

		if self.char and self.char.Parent then
			return self.char
		end

		if os.clock() < self.nextSearch then return nil end
		self.nextSearch = os.clock() + 1

		return findTarget(self.target)
	end

	function Controller:watchTool()
		local character = LocalPlayer.Character
		local tool = character and character:FindFirstChild(self.toolName)

		if not tool or not tool:IsA("Tool") then
			self.held = false
			return
		end

		if tool == self.tool then return end

		disconnect(self.toolEvents)
		self.tool = tool
		self.held = false

		local function letGo()
			self.held = false
		end

		table.insert(self.toolEvents, tool.Activated:Connect(function()
			self.held, self.done, self.restart = true, false, true
		end))
		table.insert(self.toolEvents, tool.Deactivated:Connect(letGo))
		table.insert(self.toolEvents, tool.Unequipped:Connect(letGo))
	end

	function Controller:movement(character, humanoid)
		local root = character:FindFirstChild("HumanoidRootPart")
		if not root then return nil end

		local velocity = root.AssemblyLinearVelocity
		local speed = Vector3.new(velocity.X, 0, velocity.Z).Magnitude
		local isMe = character == LocalPlayer.Character
		local sprinting = false

		if isMe and self.sprint then
			sprinting = UserInputService:IsKeyDown(settings.SprintKey)
				and not UserInputService:GetFocusedTextBox()
			self:setSprint(humanoid, sprinting)
		end

		if speed < 0.5 then
			return self.idle
		end

		if self.sprint and (sprinting or (not isMe and speed > settings.SprintThreshold)) then
			return self.sprint
		end

		if self.run and speed > settings.RunThreshold then
			return self.run
		end

		return self.walk or self.run or self.idle
	end

	function Controller:update(dt)
		local character = self:resolve()
		if not character then return false end

		if character ~= self.char then
			self:attach(character)
		elseif self.dirty then
			self.joints = mapJoints(character)
			self.dirty = false
		end

		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health <= 0 then
			self:setSprint(nil, false)
			self:release(1)
			self.clip = nil
			return false
		end

		if self.toolName then
			self:watchTool()
		end

		local acting = self.action ~= nil and not self.done and (not self.toolName or self.held)
		local moving = self:movement(character, humanoid)
		local clip = if acting then self.action else moving

		if clip ~= self.clip or (acting and self.restart) then
			self.clip = clip
			self.time, self.age, self.restart = 0, 0, false
			self.from = table.clone(self.applied)
		elseif not self.paused then
			self.time += dt * self.speed
		end

		self.age += dt

		local weight = 1
		if self.smooth and settings.BlendTime > 0 then
			weight = math.min(self.age / settings.BlendTime, 1)
		end

		self:release(weight, clip and clip.tracks)

		if not clip then
			return self.done
				and not self.toolName
				and not self.hasMovement
				and next(self.applied) == nil
		end

		local time = self.time
		if time >= clip.length then
			if clip ~= self.action or self.loop then
				time %= clip.length
			else
				time = clip.length
				self.done = true
			end
		end

		for name, track in pairs(clip.tracks) do
			local joint = self.joints[name]
			if joint and joint.Parent then
				local cframe = sample(track, time, self.smooth)
				if weight < 1 then
					cframe = (self.from[name] or joint.Transform):Lerp(cframe, weight)
				end
				joint.Transform = cframe
				self.applied[name] = joint.Transform
			end
		end

		return false
	end

	function Controller:Pause()
		self.paused = true
	end

	function Controller:Resume()
		self.paused = false
	end

	function Controller:SetSpeed(speed)
		self.speed = math.max(tonumber(speed) or 1, 0)
	end

	function Controller:Stop()
		disconnect(self.toolEvents)
		disconnect(self.characterEvents)
		self:setSprint(nil, false)
		self:release(1)

		local index = table.find(controllers, self)
		if index then
			table.remove(controllers, index)
		end
	end

	env.Key = function(anim, speed, mode, loop, tool, target, idle, walk, run, sprint)
		if type(anim) == "table" then
			local options = anim
			anim, speed, mode, loop = options.anim, options.speed, options.mode, options.loop
			tool, target = options.tool, options.target
			idle, walk, run, sprint = options.idle, options.walk, options.run, options.sprint
		end

		local self = setmetatable({
			action = loadClip(anim),
			idle = loadClip(idle),
			walk = loadClip(walk),
			run = loadClip(run),
			sprint = loadClip(sprint),
			smooth = string.lower(tostring(mode)) == "smooth",
			loop = loop == true or loop == "true",
			toolName = if blank(tool) then nil else tool,
			target = if blank(target) then nil else target,
			joints = {},
			applied = {},
			from = {},
			toolEvents = {},
			characterEvents = {},
			time = 0,
			age = 0,
			nextSearch = 0,
			done = false,
			held = false,
		}, Controller)

		self:SetSpeed(speed)
		self.hasMovement = (self.idle or self.walk or self.run or self.sprint) ~= nil

		if not self.action and not self.hasMovement then
			warn("[Key] Nothing to play")
			return nil
		end

		for index = #controllers, 1, -1 do
			local other = controllers[index]
			if other.target == self.target and other.toolName == self.toolName then
				other:Stop()
			end
		end

		if self.toolName then
			table.insert(controllers, self)
		else
			table.insert(controllers, 1, self)
		end

		return self
	end

	env.StopKeys = function()
		for index = #controllers, 1, -1 do
			controllers[index]:Stop()
		end
	end

	local function parseId(value)
		local text = tostring(value)
		return text:match("^%s*(%d+)%s*$")
			or text:match("^rbxassetid://(%d+)")
			or text:match("[?&]id=(%d+)")
	end

	local function findInside(object, className)
		if object:IsA(className) then return object end
		return object:FindFirstChildWhichIsA(className, true)
	end

	local function fetchClip(id, depth)
		local url = "rbxassetid://" .. id

		local loaded, objects = pcall(function()
			return game:GetObjects(url)
		end)

		if loaded then
			for _, object in ipairs(objects) do
				local clip = findInside(object, "AnimationClip")
				if clip then return clip end

				local animation = findInside(object, "Animation")
				local nextId = animation and parseId(animation.AnimationId)

				if nextId and nextId ~= id and depth < 2 then
					return fetchClip(nextId, depth + 1)
				end
			end
		end

		local worked, clip = pcall(function()
			return game:GetService("AnimationClipProvider"):GetAnimationClipAsync(url)
		end)

		return if worked then clip else nil
	end

	local function readData(sequence)
		local data = {
			name = sequence.Name,
			loop = sequence.Loop,
			priority = sequence.Priority.Name,
			length = 0,
			frames = {},
		}

		local frames = sequence:GetKeyframes()
		table.sort(frames, function(a, b)
			return a.Time < b.Time
		end)

		for _, frame in ipairs(frames) do
			local poses = {}

			local function read(pose)
				if not pose:IsA("Pose") then return end

				if pose.Weight > 0 then
					poses[pose.Name] = {
						cframe = pose.CFrame,
						weight = pose.Weight,
						style = pose.EasingStyle.Name,
						direction = pose.EasingDirection.Name,
					}
				end

				for _, child in ipairs(pose:GetSubPoses()) do
					read(child)
				end
			end

			for _, pose in ipairs(frame:GetPoses()) do
				read(pose)
			end

			table.insert(data.frames, { time = frame.Time, name = frame.Name, poses = poses })
			data.length = frame.Time
		end

		return data
	end

	local function grab(source)
		local id = parseId(source)
		if not id then
			warn("[Key] That isn't a valid asset id: " .. tostring(source))
			return nil
		end

		local clip = fetchClip(id, 0)
		if not clip then
			warn("[Key] Couldn't grab " .. id .. " (wrong id, private, or not an animation)")
			return nil
		end

		for _, object in ipairs(clip:GetDescendants()) do
			if object:IsA("LuaSourceContainer") then
				object:Destroy()
			end
		end

		local data = if clip:IsA("KeyframeSequence") then readData(clip) else nil

		local folder = workspace:FindFirstChild("KeyGrabs")
		if not folder then
			folder = Instance.new("Folder")
			folder.Name = "KeyGrabs"
			folder.Parent = workspace
		end

		local name = "Anim_" .. id
		local old = folder:FindFirstChild(name)
		if old and old ~= clip then
			old:Destroy()
		end

		clip.Name = name
		clip.Parent = folder

		if data then
			print(string.format("[Key] Grabbed %s: %d keyframes, %.2fs", name, #data.frames, data.length))
		else
			warn("[Key] Grabbed " .. name .. " but it's a " .. clip.ClassName .. ", which this player can't read")
		end

		return clip, data
	end

	env.Grab = "Grab"

	env.Keys = function(action, source)
		if string.lower(tostring(action)) == "grab" then
			return grab(source)
		end

		warn("[Key] Unknown action: " .. tostring(action))
		return nil
	end

	env.KeyLoop = RunService.PreSimulation:Connect(function(dt)
		local finished = {}

		for _, controller in ipairs(controllers) do
			local ok, result = pcall(controller.update, controller, dt)

			if not ok then
				if controller.lastError ~= result then
					controller.lastError = result
					warn("[Key] " .. tostring(result))
				end
			elseif result then
				table.insert(finished, controller)
			end
		end

		for _, controller in ipairs(finished) do
			controller:Stop()
		end
	end)

	print("[Key] Keyframe player loaded")
end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local Debris = game:GetService("Debris")
local Lighting = game:GetService("Lighting")

local LocalPlayer = Players.LocalPlayer
local Camera = workspace.CurrentCamera
local RNG = Random.new()

local Thrown = workspace:FindFirstChild("Thrown")
if not Thrown then
	Thrown = Instance.new("Folder")
	Thrown.Name = "Thrown"
	Thrown.Parent = workspace
end

local BASE = "https://github.com/normalguy-v1/Ufwxd/raw/refs/heads/main/"
local Holder = Instance.new("Folder")
Holder.Name = "UFWAssets"

local function load(file, expected)
	local path = "ufw_" .. file

	local function try(source)
		local ok, objects = pcall(function()
			return game:GetObjects(getcustomasset(source))
		end)
		if not ok then
			warn("[UFW] could not open " .. source .. ": " .. tostring(objects))
			return false
		end

		local found = false
		for _, object in objects do
			if object.Name == expected or object:FindFirstChild(expected, true) then
				found = true
			end
		end
		if not found then
			warn("[UFW] " .. source .. " opened with " .. #objects .. " objects but no " .. expected)
			return false
		end

		for _, object in objects do
			object.Parent = Holder
		end
		return true
	end

	if isfile(path) and try(path) then return end

	local body = game:HttpGet(BASE .. file)
	local fresh = "ufw_" .. os.time() .. "_" .. file
	writefile(fresh, body)
	if try(fresh) then
		writefile(path, body)
		if delfile then pcall(delfile, fresh) end
		return
	end

	error("[UFW] " .. file .. " would not load (downloaded " .. #body .. " bytes)")
end
load("res2.rbxm", "UFW")
load("lib.rbxm", "library")

local ANIM_FILE = "ufw_Flexworks.rbxm"
if not isfile(ANIM_FILE) then
	writefile(ANIM_FILE, game:HttpGet("https://github.com/normalguy-v1/Unlimiteds/raw/refs/heads/main/Flexworks.rbxm"))
end

for _, d in Holder:GetDescendants() do
	if d:IsA("BasePart") and not d.Anchored then
		d.Anchored = true
		d:SetAttribute("Loose", true)
	end
end
Holder.Parent = game:GetService("ReplicatedStorage")

local function release(list)
	for _, joint in list do
		if joint:IsA("JointInstance") or joint:IsA("WeldConstraint") then
			local part = joint.Part1
			if part and joint.Part0 and part:GetAttribute("Loose") then
				part.Anchored = false
			end
		end
	end
end

local themes = {
	flex = { anim = "ufw_Flexworks.rbxm", delay = 0.2, animDelay = 0, domain = Color3.new(0, 0, 0) },
	jk = { anim = "ufw_jk_JK.rbxm", delay = 0, animDelay = 0.1, hue = 0.6, domain = Color3.fromRGB(0, 15, 70) },
	jm = { anim = "ufw_jm_anim.rbxm", delay = 0, animDelay = 0, hue = 0.09, domain = Color3.fromRGB(70, 35, 0), glow = Color3.fromRGB(255, 185, 40) },
	wj = { anim = "ufw_wj_anim_v2.rbxm", delay = 0, animDelay = 0.1, hue = 0, gray = true, domain = Color3.fromRGB(110, 110, 110) },
	v = { anim = "ufw_v_anim.rbxm", delay = 0, animDelay = 0, hue = 0.33, full = true, screen = Color3.fromRGB(90, 255, 110), domain = Color3.fromRGB(0, 70, 15), glow = Color3.fromRGB(60, 255, 90) },
}
local theme = themes.flex

local function recolorNormal(color)
	local _, saturation, value = color:ToHSV()
	if value < 0.15 then return color end
	if theme.gray then
		local light = 0.4 + 0.6 * (color.R * 0.299 + color.G * 0.587 + color.B * 0.114)
		return Color3.new(light, light, light)
	end
	if theme.full then saturation = 0.85 end
	return Color3.fromHSV(theme.hue, math.max(saturation, 0.55), value)
end

local function recolor(color)
	local peak = math.max(color.R, color.G, color.B, 1)
	local result = recolorNormal(Color3.new(color.R / peak, color.G / peak, color.B / peak))
	return Color3.new(result.R * peak, result.G * peak, result.B * peak)
end

local function recolorSequence(sequence)
	local points = {}
	for _, point in sequence.Keypoints do
		table.insert(points, ColorSequenceKeypoint.new(point.Time, recolor(point.Value)))
	end
	return ColorSequence.new(points)
end

local function tint(list)
	for _, object in list do
		pcall(function()
			if object:IsA("ParticleEmitter") or object:IsA("Beam") or object:IsA("Trail") then
				object.Color = recolorSequence(object.Color)
			elseif object:IsA("Light") then
				object.Color = recolor(object.Color)
			elseif object:IsA("Decal") then
				object.Color3 = recolor(object.Color3)
			elseif object:IsA("ImageLabel") then
				object.ImageColor3 = recolor(object.ImageColor3)
			elseif object:IsA("ColorCorrectionEffect") then
				object.TintColor = recolor(object.TintColor)
			elseif object:IsA("BasePart") then
				local model = object:FindFirstAncestorOfClass("Model")
				local _, saturation = object.Color:ToHSV()
				if (theme.full or saturation > 0.2) and not (model and model:FindFirstChildOfClass("Humanoid")) then
					object.Color = recolor(object.Color)
				end
			end
		end)
	end
end

local function C(template)
	local c = template:Clone()
	local list = c:GetDescendants()
	table.insert(list, c)
	release(list)
	if theme.hue then tint(list) end
	return c
end

local function find(name)
	return Holder:FindFirstChild(name, true) or error("[UFW] '" .. name .. "' not found in the rbxm files")
end

local setid = setthreadidentity or setidentity or setthreadcontext
local getid = getthreadidentity or getidentity or getthreadcontext
local cache = {}

local function withIdentity(id, fn)
	local old = getid and getid() or 8
	if setid then setid(id) end
	local ok, result = pcall(fn)
	if setid then setid(old) end
	return ok, result
end

local function req(module)
	if typeof(module) ~= "Instance" then return require(module) end
	if cache[module] ~= nil then return cache[module] end

	local ok, result = pcall(require, module)
	local firstError = result
	if not ok then
		ok, result = withIdentity(2, function() return require(module) end)
	end

	if not ok then
		local source
		for _, read in {
			function() return getscriptsource(module) end,
			function() return (gethiddenproperty(module, "Source")) end,
			function() return module.Source end,
		} do
			local got, text = withIdentity(8, read)
			if got and type(text) == "string" and #text > 0 then
				source = text
				break
			end
		end
		if not source then
			error("[UFW] can't load " .. module.Name .. ": " .. tostring(firstError))
		end
		local fn = assert(loadstring(source, module.Name))
		setfenv(fn, setmetatable({ script = module, require = req }, { __index = getfenv() }))
		for attempt = 1, 20 do
			local ran, value = pcall(fn)
			if ran then
				result = value
				break
			end
			local name, parent = tostring(value):match("([%w_ ]+) is not a valid member of (%a+)")
			name = name and name:match("([%w_]+)$")
			local root = (parent == "Workspace" and workspace)
				or (parent == "ReplicatedStorage" and game:GetService("ReplicatedStorage"))
			if not (name and root) or attempt == 20 then
				error(value, 0)
			end
			local folder = Instance.new("Folder")
			folder.Name = name
			folder.Parent = root
		end
	end

	cache[module] = result
	return result
end

if not workspace:FindFirstChild("Built") then
	local built = Instance.new("Folder")
	built.Name = "Built"
	built.Parent = workspace
end

shared.vfxrate = shared.vfxrate or function() end
shared.smartEmit = shared.smartEmit or function(emitter, count)
	emitter:Emit(math.max(1, math.floor(count)))
end

if not workspace:FindFirstChild("Map") then
	local map = Instance.new("Folder")
	map.Name = "Map"
	map.Parent = workspace
end

local UFW = find("UFW")

local LOCAL_ANIMS = {
	Camera = "ufw_camera.rbxm",
	User = "ufw_user.rbxm",
	Mirror = "ufw_mirror.rbxm",
	MainRig = "ufw_mainrig.rbxm",
	EachRig = "ufw_eachrig.rbxm",
	GlassBreak = "ufw_glassbreak.rbxm",
	lastthing = "ufw_lastthing.rbxm",
}

function ufwAudio(sound, path, yield)
	local function run()
		local ok, body = pcall(readfile, path)
		if ok and type(body) == "string" then
			local a, b = string.byte(body, 1, 2)
			if not (string.sub(body, 1, 3) == "ID3" or string.sub(body, 1, 4) == "OggS" or (a == 255 and b and b >= 224)) then
				warn("[UFW] " .. path .. " is not an audio file, deleted it. Run the script again to redownload")
				pcall(delfile, path)
				return
			end
		end
		for attempt = 1, 3 do
			local use = path
			if attempt > 1 then
				if not (ok and body) then break end
				use = "ufw_snd" .. os.time() .. "_" .. attempt .. "_" .. path
				writefile(use, body)
				task.wait(0.5)
			end
			sound.SoundId = getcustomasset(use)
			pcall(function() game:GetService("ContentProvider"):PreloadAsync({ sound }) end)
			local deadline = os.clock() + 2
			while not sound.IsLoaded and os.clock() < deadline do task.wait() end
			if sound.IsLoaded then return end
		end
		warn("[UFW] sound would not load: " .. path .. " (" .. tostring(body and #body) .. " bytes)")
	end
	local function guarded()
		local ok, err = pcall(run)
		if not ok then warn("[UFW] sound " .. path .. ": " .. tostring(err)) end
	end
	if yield then guarded() else task.spawn(guarded) end
end

local BETA = "https://github.com/normalguy-v1/Flexworks-Beta/raw/refs/heads/main/"
local function fetch(file)
	local path = "ufw_beta_" .. file
	if not isfile(path) then
		local body = game:HttpGet(BETA .. file)
		assert(#body > 1000, "bad download: " .. file)
		writefile(path, body)
	end
	return path
end

local music
do
	local ok, err = pcall(function()
		music = Instance.new("Sound")
		music.Name = "UFWMusic"
		ufwAudio(music, fetch("ufw.mp3"))
		music.Volume = 1
		music.Parent = game:GetService("SoundService")
	end)
	if not ok then warn("[UFW] music: " .. tostring(err)) end
end

local jkMusic
do
	local ok, err = pcall(function()
		local base = "https://github.com/normalguy-v1/Unlimiteds/raw/refs/heads/main/"
		local function get(name)
			local path = "ufw_jk_" .. name
			if not isfile(path) then
				local body = game:HttpGet(base .. name)
				assert(#body > 1000, "bad download: " .. name)
				writefile(path, body)
			end
			return path
		end
		get("JK.rbxm")
		jkMusic = Instance.new("Sound")
		jkMusic.Name = "UFWJKMusic"
		ufwAudio(jkMusic, get("Jknew.mp3"))
		jkMusic.Volume = 1
		jkMusic.Parent = game:GetService("SoundService")
	end)
	if not ok then warn("[UFW] JK files: " .. tostring(err)) end
end

themes.flex.song, themes.jk.song = music, jkMusic
do
	local ok, err = pcall(function()
		local function get(url, path)
			if not isfile(path) then
				local body = game:HttpGet(url)
				assert(#body > 1000, "bad download: " .. path)
				writefile(path, body)
			end
			return path
		end
		get("https://github.com/normalguy-v1/Flexworks-Beta/raw/refs/heads/main/ahh%20jm.rbxm", themes.jm.anim)
		local sound = Instance.new("Sound")
		sound.Name = "UFWJMMusic"
		ufwAudio(sound, get("https://github.com/normalguy-v1/Unlimiteds/raw/refs/heads/main/JM.mp3", "ufw_jm_JM.mp3"))
		sound.Volume = 1
		sound.Parent = game:GetService("SoundService")
		themes.jm.song = sound
	end)
	if not ok then warn("[UFW] JM files: " .. tostring(err)) end
end

do
	local ok, err = pcall(function()
		local base = BETA
		local function get(name, path)
			if not isfile(path) then
				local body = game:HttpGet(base .. name)
				assert(#body > 1000, "bad download: " .. path)
				writefile(path, body)
			end
			return path
		end
		get("HAHAHAHA%20WJ%20LLOOOL.rbxm", themes.wj.anim)
		local sound = Instance.new("Sound")
		sound.Name = "UFWWJMusic"
		ufwAudio(sound, get("WJ.mp3", "ufw_wj_WJ_v2.mp3"))
		sound.Volume = 1
		sound.Parent = game:GetService("SoundService")
		themes.wj.song = sound
	end)
	if not ok then warn("[UFW] WJ files: " .. tostring(err)) end
end

do
	local ok, err = pcall(function()
		local base = "https://github.com/normalguy-v1/Unlimiteds/raw/refs/heads/main/"
		local function get(name, path)
			if not isfile(path) then
				local body = game:HttpGet(base .. name)
				assert(#body > 1000, "bad download: " .. path)
				writefile(path, body)
			end
			return path
		end
		get("V.rbxm", themes.v.anim)
		local sound = Instance.new("Sound")
		sound.Name = "UFWVMusic"
		ufwAudio(sound, get("V.mp3", "ufw_v_V.mp3"))
		sound.Volume = 1
		sound.Parent = game:GetService("SoundService")
		themes.v.song = sound
	end)
	if not ok then warn("[UFW] V files: " .. tostring(err)) end
end

local clips = {}
for name, file in LOCAL_ANIMS do
	local ok, err = pcall(function()
		local root = game:GetObjects(getcustomasset(fetch(file)))[1]
		local sequence = root:IsA("KeyframeSequence") and root or root:FindFirstChildWhichIsA("KeyframeSequence", true)
		local frames = sequence:GetKeyframes()
		table.sort(frames, function(x, y) return x.Time < y.Time end)
		local clip = { joints = {}, length = frames[#frames].Time, loop = sequence.Loop }
		for _, frame in frames do
			for _, pose in frame:GetDescendants() do
				if pose:IsA("Pose") and pose.Weight > 0 then
					local key = pose.Name
					if key == "HumanoidRootPart" and pose.Parent:IsA("Pose") then key = pose.Parent.Name .. "/" .. key end
					clip.joints[key] = clip.joints[key] or {}
					table.insert(clip.joints[key], { time = frame.Time, cframe = pose.CFrame })
				end
			end
		end
		clips[name] = clip
	end)
	if not ok then warn("[UFW] " .. file .. ": " .. tostring(err)) end
end

local function sampleKeys(keys, time)
	local low, high = 1, #keys
	while low < high do
		local middle = math.ceil((low + high) / 2)
		if keys[middle].time <= time then low = middle else high = middle - 1 end
	end
	local a, b = keys[low], keys[low + 1]
	if not b or time <= a.time then return a.cframe end
	return a.cframe:Lerp(b.cframe, (time - a.time) / (b.time - a.time))
end

local function loadTrack(animator, name)
	local clip = clips[name]
	if not clip then return animator:LoadAnimation(UFW[name]) end

	local rig = animator:FindFirstAncestorOfClass("Model")
	local track = { TimePosition = 0 }
	local connection

	function track:Stop()
		if connection then connection:Disconnect() end
		connection = nil
	end

	function track:Play()
		self:Stop()
		self.TimePosition = 0
		local joints = {}
		for _, object in rig:GetDescendants() do
			if object:IsA("Motor6D") and object.Part1 then
				joints[object.Part1.Name] = object
			elseif object:IsA("Bone") then
				joints[object.Name] = object
			end
		end
		connection = RunService.PreAnimation:Connect(function(dt)
			if not rig:IsDescendantOf(game) then
				self:Stop()
				return
			end
			local time = self.TimePosition
			for jointName, keys in clip.joints do
				local joint = joints[jointName]
				if joint then joint.Transform = sampleKeys(keys, time) end
			end
			time += dt
			self.TimePosition = if clip.loop then time % clip.length else math.min(time, clip.length)
		end)
	end

	return track
end
do
	local ok, err = pcall(function()
		local path = "ufw_new_folder.rbxm"
		if not isfile(path) then
			local body = game:HttpGet("https://github.com/normalguy-v1/Flexworks-Beta/raw/refs/heads/main/ufw%20fixed.rbxm")
			assert(#body > 1000, "bad download: " .. path)
			writefile(path, body)
		end

		local temp = Instance.new("Folder")
		for _, object in game:GetObjects(getcustomasset(path)) do
			object.Parent = temp
		end
		for _, object in temp:GetDescendants() do
			if object:IsA("BasePart") and not object.Anchored then
				object.Anchored = true
				object:SetAttribute("Loose", true)
			end
		end

		local function merge(from, into)
			for _, child in from:GetChildren() do
				local existing = nil
				for _, other in into:GetChildren() do
					if other.Name == child.Name and other.ClassName == child.ClassName then
						existing = other
						break
					end
				end
				if not existing then
					child.Parent = into
				elseif child.Name == "CloneArms" and child:FindFirstChild("Right Arm", true) and not existing:FindFirstChild("Right Arm", true) then
					existing:Destroy()
					child.Parent = into
				elseif child:IsA("Folder") then
					merge(child, existing)
				end
			end
		end

		local source = temp:FindFirstChild("UFW", true)
		if not source then
			source = if temp:FindFirstChild("vfx") then temp else temp:FindFirstChildWhichIsA("Folder") or temp
		end
		merge(source, UFW)
		temp:Destroy()
	end)
	if not ok then warn("[UFW] new UFW folder: " .. tostring(err)) end
end

local VFX = UFW:FindFirstChild("vfx")

local function effect(name)
	local found = VFX:FindFirstChild(name)
	if found then return found end
	warn("[UFW] effect not in asset files: " .. name)
	return Instance.new("Model")
end
local Library = req(find("library"))

local PlayAttachment = Library.PlayAttachment
local Maid = {}
Maid.__index = Maid

function Maid.new()
	return setmetatable({ tasks = {} }, Maid)
end

function Maid:give(item)
	table.insert(self.tasks, item)
	return item
end

function Maid:doCleaning()
	local tasks = self.tasks
	self.tasks = {}
	for _, item in tasks do
		local ok, err = pcall(function()
			if typeof(item) == "RBXScriptConnection" then
				item:Disconnect()
			elseif typeof(item) == "Instance" then
				item:Destroy()
			elseif type(item) == "function" then
				item()
			elseif type(item) == "thread" then
				task.cancel(item)
			end
		end)
		if not ok then warn("[UFW] cleanup: " .. tostring(err)) end
	end
end
local PlayTween = Library.PlayTween
local dtwait = Library.dtwait
local EFP = Library.EFP or Thrown
local PlayMesh = Library.PlayMesh
local RaiseZIndex = Library.RaiseZIndex
local Able = Library.Able
local function LifeScale(info)
	pcall(Library.LifeScale, info)
end
local liveFX = {}
local function clearFX()
	for _, fx in liveFX do
		pcall(fx.Destroy, fx)
	end
	table.clear(liveFX)
end
local basePlayMesh = PlayMesh
PlayMesh = function(info)
if #info.Model:GetChildren() == 0 then return end
	table.insert(liveFX, info.Model)
	local ok, result = pcall(basePlayMesh, info)
	if not ok then warn("[UFW] mesh effect: " .. tostring(result)) end
	return result
end
local function QuickFX(info)
if info.FX:IsA("Model") and #info.FX:GetChildren() == 0 then return info.FX end
	local fx = Library.QuickFX(info)
	if fx then table.insert(liveFX, fx) end
	if fx then
		local list = fx:GetDescendants()
		table.insert(list, fx)
		release(list)
		if theme.hue then tint(list) end
	end
	return fx
end

local function CamShake(intensity: number, duration: number)
	local startTime = os.clock()
	local conn
	conn = RunService.RenderStepped:Connect(function()
		local elapsed = os.clock() - startTime
		if elapsed >= duration then
			conn:Disconnect()
			return
		end
		local alpha = 1 - (elapsed / duration)
		local offset = Vector3.new(
			RNG:NextNumber(-1, 1),
			RNG:NextNumber(-1, 1),
			RNG:NextNumber(-1, 1)
		) * (intensity * 0.02 * alpha)
		Camera.CFrame = Camera.CFrame * CFrame.new(offset)
	end)
end

local function SetCoreVisible(visible: boolean)
	if shared.SetCore then
		shared.SetCore(visible)
	end
end

local function SetBackpackVisible(visible: boolean)
	if shared.BackpackVisibility then
		shared.BackpackVisibility(visible, visible)
	end
end

local function RunAtRate(callback: () -> boolean, fps: number): () -> ()
	local interval = 1 / fps
	local acc = 0
	local active = true
	local conn
	conn = RunService.Heartbeat:Connect(function(dt)
		if not active then return end
		acc += dt
		if acc >= interval then
			acc -= interval
			local shouldStop = callback()
			if shouldStop then
				active = false
				conn:Disconnect()
			end
		end
	end)
	return function()
		active = false
		if conn then
			conn:Disconnect()
		end
	end
end

local function SetDarkness(enable: boolean)
	if enable then
		TweenService:Create(Lighting, TweenInfo.new(1.827, Enum.EasingStyle.Quad), {
			Brightness = 0,
			Ambient = Color3.fromRGB(0, 0, 0),
			OutdoorAmbient = Color3.fromRGB(25, 25, 25),
		}):Play()
		TweenService:Create(Lighting, TweenInfo.new(0.65, Enum.EasingStyle.Quad), {
			ClockTime = 0,
		}):Play()
	else
		TweenService:Create(Lighting, TweenInfo.new(1.827, Enum.EasingStyle.Quad), {
			Brightness = 2,
			Ambient = Color3.fromRGB(138, 138, 138),
			OutdoorAmbient = Color3.fromRGB(70, 70, 70),
		}):Play()
		TweenService:Create(Lighting, TweenInfo.new(0.65, Enum.EasingStyle.Quad), {
			ClockTime = 13,
		}):Play()
	end
end

local function PlayImpactSequence(gui: Instance, startFrame: number, endFrame: number, fps: number)
	local current = startFrame
	local prev = startFrame - 1
	local stopLoop
	stopLoop = RunAtRate(function()
		if current > endFrame then
			local last = gui:FindFirstChild(tostring(endFrame))
			if last then last.ImageTransparency = 1 end
			return true
		end
		local prevObj = gui:FindFirstChild(tostring(prev))
		if prevObj then prevObj.ImageTransparency = 1 end

		local curObj = gui:FindFirstChild(tostring(current))
		if curObj then
			curObj.ImageTransparency = 0
			curObj.Size = UDim2.fromScale(1, 1)
		end

		prev = current
		current += 1
		return false
	end, fps)

	task.delay(5, function()
		stopLoop()
	end)
end

local function PlayTempImpactFrames(maid, impactModelName: string)
	local source = nil
	for _, object in UFW.Parent:GetDescendants() do
		if object.Name == impactModelName and object:IsA("ScreenGui") then
			source = object
			break
		end
	end
	if not source then return end
	local impactGui = maid:give(C(source))
	impactGui.Enabled = true
	local frames = impactGui:FindFirstChild("Frames") or impactGui
	for _, image in frames:GetChildren() do
		if image:IsA("ImageLabel") then image.Visible = false end
	end
	impactGui.Parent = LocalPlayer.PlayerGui

	local idx = 1
	local lastFrame = nil
	local stopLoop
	stopLoop = RunAtRate(function()
		local frame = frames:FindFirstChild(tostring(idx))
		if not frame then
			if impactGui.Parent then impactGui:Destroy() end
			if lastFrame and lastFrame.Parent then lastFrame:Destroy() end
			return true
		end
		idx += 1
		frame.Size = UDim2.fromScale(1, 1)
		frame.Visible = true
		if lastFrame then lastFrame:Destroy() end
		lastFrame = frame
		return false
	end, 34)

	task.delay(5, function()
		stopLoop()
	end)
end

local function FadeBeams(container: Instance, tweenTime: number)
	for _, desc in container:GetDescendants() do
		if desc:IsA("Beam") then
			TweenService:Create(desc, TweenInfo.new(3, Enum.EasingStyle.Sine), { TextureSpeed = 0 }):Play()
			PlayTween(desc, {
				Time = tweenTime,
				EasingStyle = "Sine",
				Goal = {
					Transparency = NumberSequence.new({
						NumberSequenceKeypoint.new(0, 1),
						NumberSequenceKeypoint.new(1, 1),
					}),
				},
			})
			Debris:AddItem(desc, tweenTime)
		end
	end
end

local function CreateFinalPunchEffect(rootPart, maid, isLocalCaster: boolean)
	local fullFX = QuickFX
	local function QuickFX(info)
		local fx = fullFX(info)
		for _, object in fx:GetDescendants() do
			if object:IsA("ParticleEmitter") then
				object.Rate *= 0.35
				local count = object:GetAttribute("EmitCount")
				if count then object:SetAttribute("EmitCount", math.ceil(count * 0.35)) end
			elseif object:IsA("Light") then
				object.Shadows = false
			end
		end
		return fx
	end

	local punchFX = VFX.PunchFX
	local scrollingTextures = {}

	local scrollStart = os.clock()
	local scrollConn
	scrollConn = RunService.Heartbeat:Connect(function(dt)
		if os.clock() - scrollStart >= 5 then
			scrollConn:Disconnect()
			return
		end
		local step = 0.3 * (dt / 0.016)
		for i = #scrollingTextures, 1, -1 do
			local tex = scrollingTextures[i]
			if tex.Parent then
				tex.OffsetStudsU += step
				tex.OffsetStudsV += step
			else
				table.remove(scrollingTextures, i)
			end
		end
	end)
	maid:give(scrollConn)

	local function playTextures(model: Instance, duration: number)
		for _, desc in model:GetDescendants() do
			if desc:IsA("Texture") then
				table.insert(scrollingTextures, desc)
				TweenService:Create(desc, TweenInfo.new(duration, Enum.EasingStyle.Sine), { Transparency = 1 }):Play()
			end
		end
	end

	local charge = QuickFX({ FX = punchFX.Charge, Maid = maid, Anchor = rootPart.CFrame * CFrame.new(0, 0, -3) })
	charge:ScaleTo(3)
	Able({ FX = charge, On = true })
	for _, desc in charge:GetDescendants() do
		if desc:IsA("ParticleEmitter") then
			desc.Rate *= 5
		end
	end
	Debris:AddItem(charge, 0.15)

	local enabledPunch = QuickFX({ FX = punchFX.EnabledPunch, Maid = maid, Anchor = rootPart.CFrame * CFrame.new(0, 0, -60) })
	enabledPunch:ScaleTo(4)
	Able({ FX = enabledPunch, On = true })
	task.delay(0.25, function()
		Able({ FX = enabledPunch, On = false })
	end)

	local flash = C(punchFX.Flash)
	flash:ScaleTo(4)
	PlayMesh({
		Model = flash,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, 40),
		Info = TweenInfo.new(0.5, Enum.EasingStyle.Exponential),
	})
	playTextures(flash, 0.5)
	Debris:AddItem(flash, 0.15)

	if isLocalCaster and RNG:NextInteger(1, 100) == 40 then
		local gui = LocalPlayer.PlayerGui:FindFirstChild("ScreenGui")
		if gui then
			local img = Instance.new("ImageLabel")
			img.Image = "rbxassetid://133672115348464"
			img.Size = UDim2.new(0, 0, 0, 1)
			img.Parent = gui
			task.delay(0.2, function()
				if img.Parent then
					img.Size = UDim2.fromScale(1, 1)
					Debris:AddItem(img, 0.035)
				end
			end)
		end
	end

	dtwait(0.15)

	task.wait()
	local shard = maid:give(C(punchFX.Shard))
	shard:ScaleTo(2)
	PlayMesh({
		Model = shard,
		T = 0,
		EndT = 0,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, -66) * CFrame.Angles(0, math.pi / 2, 0),
		Info = TweenInfo.new(0.1, Enum.EasingStyle.Exponential),
	})

	local pivotCF = rootPart.CFrame * CFrame.new(0, 0, -10) * CFrame.Angles(math.pi / 2, 0, 0)
	local startThing = maid:give(C(punchFX.StartThing))
	startThing:PivotTo(pivotCF)
	startThing.Parent = Thrown
	Debris:AddItem(startThing, 0.05)

	local endThing = maid:give(C(punchFX.EndThing))
	endThing:PivotTo(pivotCF)
	endThing.Parent = Thrown
	Debris:AddItem(endThing, 2)

	for _, child in startThing:GetChildren() do
		local target = endThing:FindFirstChild(child.Name)
		if target then
			TweenService:Create(child, TweenInfo.new(0.1, Enum.EasingStyle.Sine), {
				Size = target.Size,
				CFrame = target.CFrame,
			}):Play()
		end
	end

	task.spawn(function()
		local imp1 = maid:give(C(UFW:FindFirstChild("1")))
		imp1.Parent = Lighting
		dtwait(0.07)
		imp1:Destroy()
		local imp2 = maid:give(C(UFW:FindFirstChild("2")))
		imp2.Parent = Lighting
		dtwait(0.07)
		imp2:Destroy()
	end)

	task.wait()
	local smoke = QuickFX({
		FX = punchFX.groundsmoke,
		Anchor = rootPart.CFrame * CFrame.new(0, -rootPart.Size.Y * 1.5, 0) * CFrame.Angles(0, math.pi, 0),
		Maid = maid,
	})
	PlayAttachment(smoke)
	smoke:ScaleTo(2)
	LifeScale({ FX = smoke, Scale = 2 })
	LifeScale({ FX = smoke.PrimaryPart.emitLeft, Scale = 0.2 })
	LifeScale({ FX = smoke.PrimaryPart.emitRight, Scale = 0.2 })

	task.spawn(function()
		for i = 2, 2 do
			local wind = QuickFX({
				FX = punchFX.Wind,
				Anchor = rootPart.CFrame * CFrame.new(0, -rootPart.Size.Y * 1.5, 10),
				Maid = maid,
			})
			wind:ScaleTo(i * 2)
			LifeScale({ FX = wind, Scale = 0.5 * (i * 0.8) })
			PlayAttachment(wind)
			dtwait(0.05)
		end
	end)

	task.wait()
	local ohyea = maid:give(C(punchFX.ohyea))
	ohyea:ScaleTo(8)
	PlayMesh({
		Model = ohyea,
		T = 0,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, -20) * CFrame.Angles(0, -math.pi / 2, 0),
		Info = TweenInfo.new(3, Enum.EasingStyle.Exponential),
	})

	task.wait()
	local nextMesh = C(punchFX.Next)
	nextMesh:ScaleTo(4)
	PlayMesh({
		Model = nextMesh,
		T = 0,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, -20) * CFrame.Angles(0, math.pi / 2, 0),
		Info = TweenInfo.new(4, Enum.EasingStyle.Exponential),
	})

	task.wait()
	local ballThing = C(punchFX.BallThing)
	ballThing:ScaleTo(4)
	PlayMesh({
		Model = ballThing,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, -20),
		Info = TweenInfo.new(3, Enum.EasingStyle.Exponential),
	})
	playTextures(ballThing, 1)

	task.spawn(function()
		for i = 2, 2 do
			local test = C(punchFX.Test)
			test:ScaleTo(8 - i * 0.7)
			PlayMesh({
				Model = test,
				T = 0.3,
				Anchor = rootPart.CFrame * CFrame.new(0, 0, -10 * i * 2) * CFrame.Angles(-math.pi / 2, -math.pi / 2, 0),
				Info = TweenInfo.new(0.4 * i, Enum.EasingStyle.Exponential),
			})
			dtwait(0.05)
		end
	end)

	task.wait()
	local punchBig = QuickFX({ FX = punchFX.PunchBig, Maid = maid, Anchor = rootPart.CFrame * CFrame.new(0, 0, -100) })
	punchBig:ScaleTo(1.4)
	LifeScale({ FX = punchBig, Scale = 0.4 })
	PlayAttachment(punchBig)

	task.wait()
	local particlesEnd = QuickFX({ FX = punchFX.ParticlesEnd, Anchor = rootPart.CFrame * CFrame.new(0, 5, 30), Maid = maid })
	particlesEnd:ScaleTo(2)
	LifeScale({ FX = particlesEnd, Scale = 2 })
	PlayAttachment(particlesEnd)

	task.wait()
	local emitFX = QuickFX({ FX = punchFX.Emit, Anchor = rootPart.CFrame * CFrame.new(0, 0, -100), Maid = maid })
	emitFX:ScaleTo(1.4)
	LifeScale({ FX = emitFX, Scale = 2 })
	for _, desc in emitFX:GetDescendants() do
		if desc:IsA("ParticleEmitter") then
			local count = desc:GetAttribute("EmitCount")
			if count then desc:SetAttribute("EmitCount", count * 0.5) end
		end
	end
	PlayAttachment(emitFX)

	task.wait()
	local beam = QuickFX({ FX = punchFX.Beam, Maid = maid, Anchor = rootPart.CFrame * CFrame.new(0, 0, -240) })
	beam:ScaleTo(1.4)
	FadeBeams(beam, 2)

	local newBeams = QuickFX({
		FX = punchFX.NewBeams,
		Maid = maid,
		Anchor = rootPart.CFrame * CFrame.new(0, 0, -44) * CFrame.Angles(0, 0, -math.pi / 6),
	})
	newBeams:ScaleTo(4)
	dtwait(0.5)
	FadeBeams(newBeams, 2)
	dtwait(1)
end

local function fovAt(frame)
	local source = UFW.Camera:FindFirstChild("FOV") or find("FOV")
	if source:IsA("ModuleScript") then
		return req(source)[frame]
	end
	local value = source:FindFirstChild(tostring(frame))
	return value and value.Value
end

local Handlers = {}
local busy = false

function Handlers.UfwFinalPunch(data)
	local char = data.Char or LocalPlayer.Character
	local primary = char and char.PrimaryPart
	if not primary then return end
	local look = primary.CFrame.LookVector * Vector3.new(1, 0, 1)
	if look.Magnitude < 0.01 then look = Vector3.new(0, 0, -1) end
	local level = { CFrame = CFrame.lookAlong(primary.Position, look.Unit), Size = primary.Size }

	if not data.Already or not table.find(data.Already, LocalPlayer.Character) then
		CamShake(40, 5)
	end

	local maid = Maid.new()
	local cleaned = false
	task.delay(10, function()
		if not cleaned then
			cleaned = true
			maid:doCleaning()
		end
	end)

	task.spawn(CreateFinalPunchEffect, level, maid, char == LocalPlayer.Character)

	local rb = data.rb or C(UFW.RB)
	rb:SetPrimaryPartCFrame(level.CFrame * CFrame.new(0, 0, -4))
	rb.Parent = Thrown
	rb:ScaleTo(7)

	local anim = loadTrack(rb.AnimationController, "lastthing")
	anim:Play()
	anim.TimePosition = 1.4
	Debris:AddItem(rb, 3)

	task.delay(1, function()
		for _, child in rb:GetChildren() do
			if child:IsA("BasePart") then
				TweenService:Create(child, TweenInfo.new(0.5, Enum.EasingStyle.Sine), { Transparency = 1 }):Play()
			end
		end
	end)
end

function Handlers.DomainUFW(data)
	if data.Blacklist and table.find(data.Blacklist, LocalPlayer.Character) then
		return
	end

	local origin = data.Position
	local radius = data.Radius
	local count = data.TotalParts

	local basePart = Instance.new("Part")
	basePart.Transparency = 1
	basePart.BrickColor = BrickColor.new("Really black")
	basePart.CastShadow = false
	basePart.Size = Vector3.new(6, 6, 0.01)
	basePart.CanCollide = false
	basePart.Anchored = true
	basePart.Material = Enum.Material.Neon
	basePart.Position = origin
	basePart.Parent = Thrown
	Debris:AddItem(basePart, 10)

	local goldenStep = 9.79559267269995
	for i = 0, count do
		local phi = math.acos(1 - 2 * (i / count))
		local theta = goldenStep * i
		local offset = Vector3.new(
			math.sin(phi) * math.cos(theta) * radius,
			math.sin(phi) * math.sin(theta) * radius,
			math.cos(phi) * radius
		)

		local p = basePart:Clone()
		p.Transparency = 0.9
		p.Color = theme.domain
		p.CFrame = CFrame.lookAt(origin + offset, origin)
		p.Parent = Thrown
		Debris:AddItem(p, 10)

		TweenService:Create(p, TweenInfo.new(0.15), {
			Size = Vector3.new(p.Size.X + 18, p.Size.Y + 18, 0.2),
			Transparency = 0,
		}):Play()

		local life = RNG:NextNumber(1.15, 1.35) * 3
		task.delay(life, function()
			TweenService:Create(p, TweenInfo.new(RNG:NextNumber(0.15, 0.35)), { Transparency = 1 }):Play()
			Debris:AddItem(p, 0.5)
		end)

		if i % 6 == 0 then task.wait() end
	end
end

local function safe(label, fn)
	local ok, err = xpcall(fn, debug.traceback)
	if not ok then warn("[UFW] " .. label .. " failed: " .. tostring(err)) end
end

function Handlers.UnlimitedFlexWorks(data)
	local char = data.char or LocalPlayer.Character
	local humanoid = char and char:FindFirstChildOfClass("Humanoid")
	local rootPart = humanoid and humanoid.RootPart
	if not rootPart then return end

	local preloadRB = C(UFW.RB)
	preloadRB:SetPrimaryPartCFrame(CFrame.new(1000000, 1000000, 1000000))
	preloadRB.Parent = Thrown
	preloadRB:ScaleTo(7)
	local preloadTrack = loadTrack(preloadRB.AnimationController, "lastthing")
	preloadTrack:Play()
	preloadTrack.TimePosition = 1.4
	Debris:AddItem(preloadRB, 3)

	task.spawn(function()
		local holder = Instance.new("Part")
		holder.Anchored = true
		holder.Transparency = 1
		holder.CanCollide = false
		holder.CanQuery = false
		holder.CanTouch = false
		holder.CFrame = CFrame.new(40000, 40000, 40000)
		holder.Parent = Thrown
		Debris:AddItem(holder, 10)

		local seen = {}
		for _, desc in VFX.Pillar.Preload:GetDescendants() do
			if desc:IsA("Decal") and desc.Texture ~= "" and not seen[desc.Texture] then
				seen[desc.Texture] = true
				local d = Instance.new("Decal")
				d.Texture = desc.Texture
				d.Parent = holder
				Debris:AddItem(d, 3)
				task.wait(0.0065)
			end
		end
	end)

	local hideUlt = Instance.new("Accessory")
	hideUlt.Name = "HideUlt"
	hideUlt:SetAttribute("Force", true)
	hideUlt.Parent = LocalPlayer.Character
	Debris:AddItem(hideUlt, 28)

	local dialogueLines = {
		[1] = {
			{
				Text = "Because with this... ",
				Color = ColorSequence.new({
					ColorSequenceKeypoint.new(0, Color3.fromRGB(0, 0, 0)),
					ColorSequenceKeypoint.new(0.5, Color3.fromRGB(255, 17, 17)),
					ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 255, 255)),
				}),
				TextStrokeColor = Color3.new(0, 0, 0),
				Bold = false, Italic = false,
				Shake = { Enabled = false, Intensity = 1, Lifetime = 2 },
				TypeSpeed = 0.06,
			},
			{
				Text = "IT'S OVER!",
				Color = ColorSequence.new({
					ColorSequenceKeypoint.new(0, Color3.fromRGB(0, 0, 0)),
					ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 17, 17)),
				}),
				TextStrokeColor = Color3.new(0, 0, 0),
				Bold = true, Italic = true,
				Shake = { Enabled = true, Intensity = 5, Lifetime = 1 },
				TypeSpeed = 0.06,
			},
		},
		[2] = {
			{
				Text = "KJ's... ",
				Color = ColorSequence.new({
					ColorSequenceKeypoint.new(0, Color3.fromRGB(0, 0, 0)),
					ColorSequenceKeypoint.new(0.5, Color3.fromRGB(255, 0, 0)),
					ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 255, 255)),
				}),
				TextStrokeColor = Color3.new(0, 0, 0),
				Bold = false, Italic = false,
				Shake = { Enabled = false, Intensity = 1, Lifetime = 2 },
				TypeSpeed = 0.07,
			},
			{
				Text = "21 SERIES.",
				Color = ColorSequence.new({
					ColorSequenceKeypoint.new(0, Color3.fromRGB(0, 0, 0)),
					ColorSequenceKeypoint.new(0.2, Color3.fromRGB(255, 17, 17)),
					ColorSequenceKeypoint.new(0.4, Color3.fromRGB(255, 255, 127)),
					ColorSequenceKeypoint.new(0.6, Color3.fromRGB(85, 170, 255)),
					ColorSequenceKeypoint.new(0.8, Color3.fromRGB(255, 0, 255)),
					ColorSequenceKeypoint.new(1, Color3.fromRGB(255, 255, 255)),
				}),
				TextStrokeColor = Color3.fromRGB(85, 0, 0),
				Bold = true, Italic = true,
				Shake = { Enabled = true, Intensity = 4, Lifetime = 1 },
				TypeSpeed = 0.08,
			},
		},
	}

	local cleanupList = {}
	local maid = Maid.new()
	local cleaned = false

	local function clearDialogue()
		local old = LocalPlayer.PlayerGui:FindFirstChild("UFWDialogue")
		if old then old:Destroy() end
	end

	local function cleanupAll()
		if cleaned then return end
		cleaned = true
		for _, item in cleanupList do
			safe("cleanup", function()
				if typeof(item) == "RBXScriptConnection" then
					item:Disconnect()
				elseif typeof(item) == "Instance" then
					item:Destroy()
				end
			end)
		end
		table.clear(cleanupList)
		safe("dialogue cleanup", clearDialogue)
		clearFX()
		Camera.CameraType = Enum.CameraType.Custom
		Camera.CameraSubject = humanoid
		Camera.FieldOfView = 70
		safe("maid cleanup", function() maid:doCleaning() end)
	end

	task.delay(30, function()
		if cleaned then return end
		warn("[UFW] Forced reset")
		cleanupAll()
		Camera.CameraType = Enum.CameraType.Custom
		Camera.FieldOfView = 70
		SetCoreVisible(true)
		busy = false
	end)

	local function speak(lines)
		clearDialogue()

		local gui = Instance.new("ScreenGui")
		gui.Name, gui.DisplayOrder, gui.ResetOnSpawn = "UFWDialogue", 1000, false

		local row = Instance.new("Frame")
		row.BackgroundTransparency = 1
		row.AnchorPoint, row.Position = Vector2.new(0.5, 0.5), UDim2.fromScale(0.5, 0.8)
		row.Size = UDim2.new(1, 0, 0, 50)
		row.Parent = gui

		local layout = Instance.new("UIListLayout")
		layout.FillDirection = Enum.FillDirection.Horizontal
		layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
		layout.SortOrder = Enum.SortOrder.LayoutOrder
		layout.Parent = row

		local labels = {}
		for index, line in lines do
			local label = Instance.new("TextLabel")
			label.BackgroundTransparency = 1
			label.AutomaticSize, label.Size = Enum.AutomaticSize.X, UDim2.fromScale(0, 1)
			label.LayoutOrder = index
			label.FontFace = Font.new(
				"rbxasset://fonts/families/SourceSansPro.json",
				line.Bold and Enum.FontWeight.Bold or Enum.FontWeight.Regular,
				line.Italic and Enum.FontStyle.Italic or Enum.FontStyle.Normal
			)
			label.TextSize = 34
			label.TextColor3 = Color3.new(1, 1, 1)
			label.TextStrokeColor3, label.TextStrokeTransparency = line.TextStrokeColor, 0
			label.Text = line.Text
			label.MaxVisibleGraphemes = 0
			local gradient = Instance.new("UIGradient")
			gradient.Color = if theme.hue then recolorSequence(line.Color) else line.Color
			gradient.Parent = label
			label.Parent = row
			labels[index] = label
		end
		gui.Parent = LocalPlayer.PlayerGui

		task.spawn(function()
			for index, line in lines do
				local label = labels[index]
				for count = 1, utf8.len(line.Text) do
					if not gui.Parent then return end
					label.MaxVisibleGraphemes = count
					if line.Shake.Enabled then
						label.Rotation = RNG:NextNumber(-1, 1) * line.Shake.Intensity
					end
					task.wait(line.TypeSpeed)
				end
				label.Rotation = 0
			end
			task.wait(2)
			gui:Destroy()
		end)
	end

	local existing = {}
	for _, folder in { Thrown, EFP, Lighting } do
		for _, object in folder:GetChildren() do
			existing[object] = true
		end
	end
	local function sweep()
		for _, folder in { Thrown, EFP, Lighting } do
			for _, object in folder:GetChildren() do
				if not existing[object] and (folder ~= Lighting or object:IsA("PostEffect")) then
					object:Destroy()
				end
			end
		end
	end

	local camRig = C(UFW.CamRigWithLetterBox)
	table.insert(cleanupList, camRig)
	camRig.RootPart.CFrame *= CFrame.new(0, 0, 1000000)
	camRig.Parent = workspace

	local camTrack = loadTrack(camRig.AnimationController.Animator, "Camera")
	camTrack:Play()

	local charTrack = nil
	if data.id then
		for _, track in humanoid:GetPlayingAnimationTracks() do
			if track.Animation.AnimationId == "rbxassetid://" .. data.id then
				charTrack = track
				break
			end
		end
	end

	if charTrack then
		table.insert(cleanupList, charTrack.Stopped:Connect(function()
			camTrack:Stop()
			Camera.CameraType = Enum.CameraType.Custom
		end))
	end

	local impactFrames = C(UFW.ImpactFrames)
	impactFrames.Parent = LocalPlayer.PlayerGui
	for _, child in impactFrames:GetChildren() do
		child.Size = UDim2.new(0, 0, 0, 1)
		child.ImageTransparency = 0
	end
	table.insert(cleanupList, impactFrames)

	for _, child in UFW.Flexworks:GetChildren() do
		local c = child:Clone()
		c.Size = UDim2.new(0, 0, 0, 1)
		c.Position = UDim2.fromScale(0, 0)
		c.Parent = impactFrames
		Debris:AddItem(c, 2)
	end

	local charClone = nil
	local cloneTrack = nil

	task.spawn(function()
		local flashGui = C(UFW.Flash)
		table.insert(cleanupList, flashGui)
		local viewport = flashGui.Flashup.Viewport.Viewport
		local vpCam = Instance.new("Camera", viewport)
		viewport.CurrentCamera = vpCam
		flashGui.Parent = LocalPlayer.PlayerGui
		local song = theme.song
		if theme.glow then
			local glow = Instance.new("Frame")
			glow.Size, glow.BorderSizePixel, glow.ZIndex = UDim2.fromScale(1, 1), 0, 50
			glow.BackgroundColor3, glow.BackgroundTransparency = theme.glow, 0.75
			glow.Parent = flashGui
			local shine = Instance.new("UIGradient")
			shine.Rotation = 90
			shine.Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 0), NumberSequenceKeypoint.new(0.5, 0.7), NumberSequenceKeypoint.new(1, 0) })
			shine.Parent = glow
			TweenService:Create(glow, TweenInfo.new(0.35, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true), { BackgroundTransparency = 0.35 }):Play()
		end

		char.Archivable = true
		charClone = char:Clone()
		charClone.PrimaryPart.Anchored = true

		for _, desc in charClone:GetDescendants() do
			if desc.ClassName:find("Script") or desc:IsA("Highlight") then
				desc:Destroy()
			end
		end
		for _, child in charClone:GetChildren() do
			if child:IsA("BasePart") then child.Anchored = true end
		end
		charClone.Parent = viewport.Body
		cloneTrack = loadTrack(charClone.Humanoid, "User")
		if song then
			task.delay(theme.delay, function()
				song.TimePosition = 0
				song:Play()
			end)
		end
		task.spawn(safe, "animation", function()
			task.wait(theme.animDelay)
			local key = assert(getgenv().Key, "run the keyframe player first")
			key(theme.anim, 1, "smooth", false, "", char)
			key(theme.anim, 1, "smooth", false, "", charClone)
		end)

		local vpConn = RunService.RenderStepped:Connect(function()
			camRig.RootPart.CFrame = rootPart.CFrame * CFrame.new(0, -3, 0) * CFrame.Angles(0, math.pi, 0)
			vpCam.CFrame = camRig.camera.CFrame
			for _, child in charClone:GetChildren() do
				if child:IsA("BasePart") then
					local real = char:FindFirstChild(child.Name)
					if real then child.CFrame = real.CFrame end
				end
			end
			local headPos = vpCam:WorldToScreenPoint((charClone.Head.CFrame * CFrame.new(0.2, 0.2, -0.5)).Position)
			flashGui.EyeFlash.Position = UDim2.fromScale(
				(headPos.X - 0.5) * viewport.AbsoluteSize.Y / viewport.AbsoluteSize.X + 0.5,
				(headPos.Y - 0.5) * viewport.AbsoluteSize.X / viewport.AbsoluteSize.Y + 0.5
			)
		end)

		task.delay(0.2, function()
			flashGui.Flashup.Viewport.BackgroundColor3 = Color3.new(0, 0, 0)
			viewport.ImageColor3 = Color3.fromRGB(20, 20, 20)
			TweenService:Create(flashGui.Flashup.Viewport, TweenInfo.new(1, Enum.EasingStyle.Quad), { BackgroundColor3 = theme.glow or Color3.new(1, 1, 1) }):Play()
			TweenService:Create(viewport, TweenInfo.new(0.8, Enum.EasingStyle.Quad), { ImageColor3 = if theme.glow then theme.glow:Lerp(Color3.new(1, 1, 1), 0.5) else Color3.new(1, 1, 1) }):Play()

			flashGui.EyeFlash.Visible = true
			TweenService:Create(flashGui.EyeFlash, TweenInfo.new(0.5, Enum.EasingStyle.Quad), { Rotation = 90 }):Play()
			local blink = { { 0.2, false }, { 0.025, true, 0.2 }, { 0.025, false }, { 0.025, true, 0.25 }, { 0.05, false }, { 0.05, true, 0.1 }, { 0.05, false } }
			for _, step in blink do
				task.wait(step[1])
				if step[3] then flashGui.EyeFlash.Size = UDim2.fromScale(step[3], step[3]) end
				flashGui.EyeFlash.Visible = step[2]
			end
		end)

		TweenService:Create(flashGui.Flashup, TweenInfo.new(2.5, Enum.EasingStyle.Elastic, Enum.EasingDirection.Out), { Size = UDim2.fromScale(1, 0.3) }):Play()
		TweenService:Create(vpCam, TweenInfo.new(2, Enum.EasingStyle.Exponential, Enum.EasingDirection.Out), { FieldOfView = 120 }):Play()
		task.wait(2)
		TweenService:Create(vpCam, TweenInfo.new(1.7, Enum.EasingStyle.Exponential, Enum.EasingDirection.InOut), { FieldOfView = 70 }):Play()
		TweenService:Create(flashGui.Flashup, TweenInfo.new(1, Enum.EasingStyle.Exponential, Enum.EasingDirection.In), { Size = UDim2.fromScale(1, 1) }):Play()
		task.wait(1)

		vpConn:Disconnect()
		task.delay(0.05, function()
			SetCoreVisible(false)
			PlayImpactSequence(impactFrames, 1, 2, 34)
			impactFrames.Frame.Visible = true
			task.wait(0.05)
			impactFrames.Frame.Visible = false
		end)

		charClone.Parent = workspace
		flashGui:Destroy()
		for _, child in charClone:GetChildren() do
			if child:IsA("BasePart") and child.Name ~= "HumanoidRootPart" then
				child.Anchored = false
			end
		end
	end)

	speak(dialogueLines[1])
	task.wait(3)

	if charTrack then charTrack.TimePosition = 3 end
	camTrack.TimePosition = 3
	if cloneTrack then
		cloneTrack:Play(0)
		cloneTrack.TimePosition = 3
	end

	local cloneRoot = charClone.HumanoidRootPart
	local stageCF = CFrame.new(math.random(4000, 100000), 0, 0)
	table.insert(cleanupList, charClone)
	Camera.CameraType = Enum.CameraType.Scriptable

	table.insert(cleanupList, RunService.RenderStepped:Connect(function()
		cloneRoot.CFrame = stageCF
		if camRig.Parent then
			camRig.RootPart.CFrame = stageCF * CFrame.new(0, -3, 0) * CFrame.Angles(0, math.pi, 0)
			local frame = math.ceil(camTrack.TimePosition * 60)
			Camera.CFrame = camRig.camera.CFrame
			local fov = fovAt(frame)
			if fov then Camera.FieldOfView = fov end
		end
	end))

	local activeImpacts = C(UFW.ImpactFrames)
	activeImpacts.Parent = LocalPlayer.PlayerGui
	local flexGui = C(UFW.Flexworks)
	flexGui.Vignette.Visible = true
	flexGui.Parent = LocalPlayer.PlayerGui
	table.insert(cleanupList, activeImpacts)
	table.insert(cleanupList, flexGui)

	local cloneArms
	safe("arms", function()
		cloneArms = C(UFW.CloneArms)
		local shirt = charClone:FindFirstChildWhichIsA("Shirt")
		if shirt then shirt:Clone().Parent = cloneArms end
		cloneArms.Parent = charClone

		for _, side in { "Right Arm", "Left Arm" } do
			local real = charClone:FindFirstChild(side)
			local extra = cloneArms:FindFirstChild(side, true)
			if not (real and extra and extra:IsA("BasePart")) then
				warn("[UFW] Missing arm: " .. side)
				continue
			end

			real.Transparency, real.LocalTransparencyModifier = 0, 0
			extra.Transparency, extra.LocalTransparencyModifier = 0, 0
			extra.Color = real.Color
			extra.Anchored, extra.CanCollide, extra.Massless = false, false, true

			local weld = extra:FindFirstChild(side)
			if not (weld and weld:IsA("JointInstance")) then
				weld = Instance.new("Weld")
			end
			weld.Part0, weld.Part1 = real, extra
			weld.Parent = extra
			extra.Name = "Extra " .. side
		end
		table.insert(cleanupList, cloneArms)
	end)

	local bgModel, cc, bgPart
	safe("stage", function()
		bgModel = C(UFW.BG)
		bgModel:PivotTo(stageCF * CFrame.Angles(0, math.pi / 2, 0))
		bgModel.light2.SpotLight.Brightness = 20
		bgModel.Floor.Decal.Transparency = 0.99
		bgModel.Wall2.Decal.Transparency = 0.99
		bgModel.Parent = workspace
		Lighting.ClockTime = 22
		table.insert(cleanupList, bgModel)

		cc = Instance.new("ColorCorrectionEffect")
		cc.Brightness = -0.15
		cc.Parent = Lighting
		table.insert(cleanupList, cc)

		bgPart = bgModel.BG
	end)

	local readyRB = nil
	local timeline = {
		[0.9] = function()
			if cloneArms then cloneArms:Destroy() end
			cc:Destroy()
			flexGui.Vignette.Visible = false
			bgModel.Floor.Decal.Transparency = 0
			bgModel.Wall2.Decal.Transparency = 0
			bgModel.light.SpotLight.Enabled = true
			bgModel.light.SurfaceLight.Enabled = true
			bgModel.light2.SpotLight.Enabled = false
			for _, b in bgModel["beams on floor"]:GetDescendants() do
				if b:IsA("Beam") then b.Enabled = true end
			end
			speak(dialogueLines[2])
		end,

		[2.483] = function()
			bgModel.Floor.Decal.Transparency = 1
			bgModel.Wall2:Destroy()
			bgModel["beams on floor"]:Destroy()
			bgModel.light:Destroy()
			bgModel.light2:Destroy()
			bgPart.Transparency = 1
			Lighting.ClockTime = 14.5
			Lighting.EnvironmentDiffuseScale = 1
			bgModel.Floor2.floorspeed.runrunrun.Enabled = true
			bgModel.Floor2.floorspeed.runrunrun2.Enabled = true
			bgModel.Floor2.Lines["12"].Enabled = true
			bgModel.UFWSkyroom.Transparency = 0
			bgModel.UFWSkyroom.Size = Vector3.one * 400

			local skyConn
			skyConn = RunService.Stepped:Connect(function()
				if not bgModel.Parent or not bgModel:FindFirstChild("UFWSkyroom") then
					skyConn:Disconnect()
					return
				end
				bgModel.UFWSkyroom.Position = Camera.CFrame.Position
			end)
			table.insert(cleanupList, skyConn)

			for _, b in bgModel.Bem.beams:GetChildren() do b.Enabled = true end
			for _, desc in bgModel.UFWSkyroom:GetChildren() do
				if desc:IsA("ParticleEmitter") then
					desc.Enabled = true
				else
					desc.Transparency = 0
				end
			end

			PlayImpactSequence(activeImpacts, 3, 10, 34)
			local bloom = Instance.new("BloomEffect")
			bloom.Intensity = 0.5
			bloom.Size = 56
			bloom.Threshold = 0.75
			bloom.Parent = Lighting
			table.insert(cleanupList, bloom)
		end,

		[4.033] = function()
			bgModel.Bem:Destroy()
			for _, l in bgModel.Floor2.Lines2:GetChildren() do l.Enabled = true end
			task.delay(0.167, function()
				bgModel.Floor.Foot1.ToonLightning1:Emit(1)
				task.wait(0.367)
				bgModel.Floor.Foot2.ToonLightning1:Emit(1)
			end)
			for _, part in charClone:GetChildren() do
				if part:IsA("BasePart") then
					C(UFW.Aura).Parent = part
				end
			end
		end,

		[5.55] = function()
			PlayImpactSequence(activeImpacts, 11, 23, 34)
		end,

		[7.15] = function()
			bgModel.Floor2.floorspeed.runrunrun.Enabled = false
			bgModel.Floor2.floorspeed.runrunrun2.Enabled = false
			bgModel.Floor2.Lines["12"].Enabled = false
			for _, l in bgModel.Floor2.Lines2:GetChildren() do l.Enabled = false end
		end,

		[8.2] = function()
			task.spawn(function()
				local armFX = maid:give(C(effect("Right Arm")))
				for _, child in armFX:GetChildren() do
					maid:give(child)
					child.Parent = charClone["Right Arm"]
					Debris:AddItem(child, 0.6)
				end

				local hl = Instance.new("Highlight")
				hl.FillTransparency = 1
				hl.OutlineTransparency = 0.5
				hl.OutlineColor = Color3.new(0, 0, 0)
				hl.Parent = charClone["Right Arm"]
				Debris:AddItem(hl, 0.6)

				if not VFX:FindFirstChild("ArmThing") then return end
				local armThing = maid:give(C(VFX.ArmThing))
				local w = Instance.new("Weld")
				w.Part0 = armThing.PrimaryPart
				w.Part1 = charClone["Right Arm"]
				w.C0 = CFrame.new(0.8, 0, 0) * CFrame.Angles(0, 0, -math.pi / 2)
				w.Parent = armThing
				armThing.PrimaryPart.Anchored = false
				armThing.Parent = EFP

				TweenService:Create(armThing.PrimaryPart.Mesh, TweenInfo.new(0.5, Enum.EasingStyle.Sine), { Scale = armThing.End.Mesh.Scale }):Play()
				TweenService:Create(w, TweenInfo.new(0.5, Enum.EasingStyle.Sine), { C0 = w.C0 * CFrame.new(0, -0.4, 0) * CFrame.Angles(0, math.pi, 0) }):Play()
				for _, d in armThing.PrimaryPart:GetChildren() do
					if d:IsA("Decal") then
						d.Transparency = 0
						TweenService:Create(d, TweenInfo.new(1, Enum.EasingStyle.Sine), { Transparency = 1 }):Play()
					end
				end

				task.delay(0.3, function()
					local upwave = C(effect("Upwave"))
					upwave:ScaleTo(0.1)
					PlayMesh({
						Model = upwave,
						Anchor = charClone["Right Arm"].CFrame * CFrame.Angles(0, 0, math.pi / 2),
						Info = TweenInfo.new(0.3, Enum.EasingStyle.Quad),
					})
				end)
				dtwait(0.5)
				armThing:Destroy()
			end)

			for _, smear in UFW.FistSmear:GetChildren() do
				local s = C(smear)
				s.Parent = charClone["Right Arm"]
				Debris:AddItem(s, 1)
			end
			task.wait(0.1)
			bgModel.Floor2.wave.ToonLightning1:Emit(1)
			bgModel.Floor2.wave.ToonLightning12:Emit(1)
		end,

		[8.85] = function()
			local nextArm = maid:give(C(effect("NextArm")))
			for _, child in nextArm:GetChildren() do
				maid:give(child)
				child.Parent = charClone["Right Arm"]
				Debris:AddItem(child, 0.6)
			end
			for _, desc in charClone["Right Arm"]:GetDescendants() do
				if desc:IsA("Beam") then
					TweenService:Create(desc, TweenInfo.new(0.3, Enum.EasingStyle.Sine), { TextureSpeed = 0 }):Play()
				end
			end
			PlayTempImpactFrames(maid, "Impact")
			local brk = QuickFX({ FX = VFX.Break, Anchor = charClone["Right Arm"].CFrame * CFrame.new(0, -2, 0), Maid = maid })
			LifeScale({ FX = brk, Scale = 0.5 })
			PlayAttachment(brk)
		end,

		[9.2] = function()
			bgPart.Transparency = 0
			bgPart.Color = Color3.new(0, 0, 0)
			bgModel.UFWSkyroom:Destroy()
			bgModel.KJWallBreak["1"].Transparency = 0
			Lighting.EnvironmentDiffuseScale = 0

			local mirror = charClone:Clone()
			mirror.HumanoidRootPart.Anchored = true
			mirror.PrimaryPart = mirror.HumanoidRootPart
			mirror:SetPrimaryPartCFrame(cloneRoot.CFrame * CFrame.new(0, 0, -5) * CFrame.Angles(0, math.pi, 0))
			mirror.Parent = workspace
			for _, desc in mirror:GetDescendants() do
				if desc:IsA("BasePart") then desc.Transparency = 0.55 end
			end
			local mt = loadTrack(mirror.Humanoid, "Mirror")
			mt:Play()
			mt.TimePosition = 12.25
			Debris:AddItem(mirror, 2)
		end,

		[9.5] = function()
			task.spawn(function()
				local crack = QuickFX({
					FX = VFX.FinalCrack,
					Anchor = bgModel.KJWallBreak.PrimaryPart.CFrame * CFrame.Angles(math.pi / 2, 0, 0),
					Maid = maid,
				})
				for _, desc in crack:GetDescendants() do
					if desc:IsA("Beam") then
						TweenService:Create(desc, TweenInfo.new(0.4, Enum.EasingStyle.Sine), { TextureSpeed = 0 }):Play()
					end
				end
				dtwait(0.1)
				PlayTempImpactFrames(maid, "Impact3")

				local imp1 = maid:give(C(UFW:FindFirstChild("1")))
				imp1.Parent = Lighting
				dtwait(0.05)
				imp1:Destroy()
				local imp2 = maid:give(C(UFW:FindFirstChild("2")))
				imp2.Parent = Lighting
				dtwait(0.05)
				imp2:Destroy()
				dtwait(0.1)

				for _, desc in crack:GetDescendants() do
					if desc:IsA("Beam") then
						PlayTween(desc, {
							Time = 0.1,
							EasingStyle = "Sine",
							Goal = { Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(1, 1) }) },
						})
						Debris:AddItem(desc, 0.1)
					end
				end
			end)
		end,

		[9.867] = function()
			for _, p in bgModel.Gura.Slamy:GetChildren() do
				p:Emit(p:GetAttribute("EmitCount"))
			end
			task.spawn(function()
				flexGui.Flexworks.Visible = true
				TweenService:Create(flexGui.Flexworks, TweenInfo.new(0.1, Enum.EasingStyle.Exponential), { Size = UDim2.fromScale(1.4, 0.8) }):Play()
				TweenService:Create(flexGui.Flexworks, TweenInfo.new(0.6, Enum.EasingStyle.Elastic), { Position = UDim2.fromScale(0.5, 0.5) }):Play()
				PlayImpactSequence(activeImpacts, 24, 25, 34)
			end)
			bgModel.KJWallBreak["3"].Transparency = 0
			local flashCC = Instance.new("ColorCorrectionEffect")
			flashCC.Brightness = 0.75
			flashCC.TintColor = Color3.fromRGB(5, 240, 255)
			flashCC.Parent = Lighting
			TweenService:Create(flashCC, TweenInfo.new(1), { Brightness = 0, TintColor = Color3.new(1, 1, 1) }):Play()
			Debris:AddItem(flashCC, 1)
		end,

		[11] = function()
			SetDarkness(false)
			bgModel.KJWallBreak:Destroy()

			local rb = maid:give(C(UFW.RB))
			rb:SetPrimaryPartCFrame(cloneRoot.CFrame * CFrame.new(0.2122, -0.0417, -4.2462))
			rb.Parent = EFP
			local gTrack = loadTrack(rb.AnimationController, "GlassBreak")
			gTrack:Play(0)
			Debris:AddItem(rb, 3)

			flexGui.Flexworks.Visible = false
			task.spawn(function()
				local offsetCF = CFrame.new(0, 0, -20) * CFrame.Angles(0, math.pi, 0)
				local beamCam = QuickFX({ FX = VFX.BeamCam, Anchor = Camera.CFrame * offsetCF, Maid = maid })
				for _, desc in beamCam:GetDescendants() do
					if desc:IsA("Beam") then
						local origTrans = desc.Transparency
						desc.Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(1, 1) })
						PlayTween(desc, { Time = 2, EasingStyle = "Sine", Goal = { Transparency = origTrans } })
						desc.TextureSpeed = 0
						TweenService:Create(desc, TweenInfo.new(3, Enum.EasingStyle.Exponential), { TextureSpeed = 8 }):Play()
					end
				end
				local start = os.clock()
				while os.clock() - start < 1 do
					beamCam:SetPrimaryPartCFrame(Camera.CFrame * offsetCF)
					dtwait(0.02)
				end
				for _, desc in beamCam:GetDescendants() do
					if desc:IsA("Beam") then
						PlayTween(desc, {
							Time = 0.15, EasingStyle = "Sine",
							Goal = { Transparency = NumberSequence.new({ NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(1, 1) }) },
						})
						Debris:AddItem(desc, 0.15)
					end
				end
			end)

			task.spawn(function()
				for _ = 1, 8 do
					local _, ry = cloneRoot.CFrame:ToOrientation()
					local tp = QuickFX({
						FX = VFX.TP,
						Maid = maid,
						Anchor = CFrame.new(charClone.Torso.Position) * CFrame.Angles(0, ry, 0) * CFrame.Angles(0, 0, math.pi / 2),
					})
					LifeScale({ FX = tp, Scale = 0.4 })
					RaiseZIndex({ FX = tp, Count = 1 })
					PlayAttachment(tp)
					dtwait(0.04)
				end
			end)

			TweenService:Create(flexGui.Black, TweenInfo.new(2, Enum.EasingStyle.Quad), { Size = UDim2.fromScale(1.35, 1.35) }):Play()
			dtwait(0.4)
			local glint = QuickFX({ FX = VFX.Glint, Anchor = Camera.CFrame * CFrame.new(0, 0, -10), Maid = maid })
			PlayAttachment(glint)
		end,

		[11.9] = function()
			task.spawn(function()
				local upTime = C(effect("UpTime"))
				upTime:ScaleTo(0.2)
				PlayMesh({
					Model = upTime, T = 0,
					Anchor = Camera.CFrame * CFrame.new(0, 0, -10) * CFrame.Angles(0, math.pi / 2, 0),
					Info = TweenInfo.new(0.2, Enum.EasingStyle.Exponential),
				})
				for i = 1, 5 do
					local w = C(effect("Upwave"))
					w:ScaleTo(0.2 * (i * 0.4))
					PlayMesh({ Model = w, T = 0, Anchor = Camera.CFrame * CFrame.new(0, 0, -10) * CFrame.Angles(0, math.pi / 2, 0), Info = TweenInfo.new(0.3 + i / 10, Enum.EasingStyle.Exponential) })

					local wr = C(effect("UpTimeReverse"))
					wr:ScaleTo(0.2 * (i * 0.4))
					PlayMesh({ Model = wr, T = 0, EndT = 0, Anchor = Camera.CFrame * CFrame.new(0, 0, -10) * CFrame.Angles(0, math.pi / 2, 0), Info = TweenInfo.new(0.5 + i / 10, Enum.EasingStyle.Exponential) })
					dtwait(0.04)
				end

				bgPart.Size *= 6
				dtwait(0.1)

				local targetCF = Camera.CFrame * CFrame.new(0, -7, -150) * CFrame.Angles(0, math.pi, 0)
				local tStart = maid:give(C(VFX.ThingStart))
				existing[tStart] = true
				tStart:PivotTo(targetCF)
				tStart.Parent = EFP
				local starParts = {}
				local function pin(model)
					for _, part in model:GetDescendants() do
						if part:IsA("BasePart") then starParts[part] = targetCF:ToObjectSpace(part.CFrame) end
					end
				end
				pin(tStart)
				local follow
				follow = RunService.RenderStepped:Connect(function()
					if not tStart.Parent then
						follow:Disconnect()
						return
					end
					local base = Camera.CFrame * CFrame.new(0, -7, -150) * CFrame.Angles(0, math.pi, 0)
					for part, offset in starParts do
						local spin = if part.Name == "star" then CFrame.Angles(0, 0, os.clock() * 8) else CFrame.identity
						part.CFrame = base * offset * spin
					end
				end)
				table.insert(cleanupList, follow)
				bgPart.Color = Color3.new(0.1176, 0.1176, 0.1176)

				local tMid = maid:give(C(VFX.ThingMiddle))
				existing[tMid] = true
				tMid:PivotTo(targetCF)
				tMid.Parent = EFP
				pin(tMid)
				for _, child in tStart:GetChildren() do
					local m = tMid:FindFirstChild(child.Name)
					if m then
						TweenService:Create(child, TweenInfo.new(0.7, Enum.EasingStyle.Sine), { Size = m.Size }):Play()
					end
				end
				dtwait(0.7)

				local tEnd = maid:give(C(VFX.ThingEnd))
				existing[tEnd] = true
				tEnd:PivotTo(targetCF)
				tEnd.Parent = EFP
				pin(tEnd)
				for _, child in tStart:GetChildren() do
					local e = tEnd:FindFirstChild(child.Name)
					if e and not child.Name:lower():find("sh") then
						TweenService:Create(child, TweenInfo.new(3, Enum.EasingStyle.Sine), { Size = e.Size }):Play()
					end
				end

				dtwait(0.4)
				local particles = QuickFX({ FX = effect("Particles"), Maid = maid, Anchor = Camera.CFrame * CFrame.new(0, 0, -20) })
				Able({ FX = particles, On = true })
				task.spawn(function()
					local s = os.clock()
					while os.clock() - s < 1.5 and particles.Parent do
						particles:PivotTo(Camera.CFrame * CFrame.new(0, 0, -20))
						dtwait(0.02)
					end
					particles:Destroy()
				end)

				dtwait(0.3)
				local starCC = maid:give(Instance.new("ColorCorrectionEffect"))
				starCC.Parent = Lighting
				TweenService:Create(starCC, TweenInfo.new(0.3, Enum.EasingStyle.Sine), { Brightness = 1 }):Play()
				SetDarkness(true)
				dtwait(0.3)
				tStart:Destroy()
				tMid:Destroy()
				tEnd:Destroy()
				Able({ FX = particles, On = false })
				TweenService:Create(starCC, TweenInfo.new(0.1, Enum.EasingStyle.Sine), { Brightness = 0 }):Play()
			end)
		end,

		[12.3] = function()
			local fade = maid:give(C(UFW.Fade))
			fade.Parent = LocalPlayer.PlayerGui
			dtwait(0.05)
			TweenService:Create(fade.Fade, TweenInfo.new(0.3, Enum.EasingStyle.Sine), { BackgroundTransparency = 1 }):Play()
		end,

		[12.83] = function()
			clearFX()
			sweep()
			flexGui.Black.Visible = false
			flexGui.Flexworks.Visible = false
			for _, image in activeImpacts:GetDescendants() do
				if image:IsA("ImageLabel") then image.ImageTransparency = 1 end
			end
			task.spawn(function()
				SetDarkness(true)
				bgModel:Destroy()
				local space1 = QuickFX({ FX = VFX.Space1, Anchor = Camera.CFrame * CFrame.new(0, 0, -100) * CFrame.Angles(0, math.pi / 2, 0), Maid = maid })
				task.spawn(function()
					for _, desc in space1:GetDescendants() do
						if desc.Name:find("smoke") then
							TweenService:Create(desc, TweenInfo.new(0.6, Enum.EasingStyle.Sine), { TimeScale = 0.05 }):Play()
							desc:Emit(10)
						elseif desc:IsA("ParticleEmitter") then
							desc:Emit(5)
						end
					end
					for _ = 1, 10 do
						for _, star in space1.Attachment:GetChildren() do
							if star.Name == "star" then star:Emit(1) end
						end
						dtwait(0.2)
					end
				end)
				LifeScale({ FX = space1, Scale = 0.5 })
				LifeScale({ FX = space1.Attachment, Scale = 2 })
				RaiseZIndex({ FX = space1.Attachment, Count = 5 })

				task.spawn(function()
					local s = os.clock()
					while os.clock() - s < 1.5 and space1.Parent do
						space1.CFrame = Camera.CFrame * CFrame.new(0, 0, (os.clock() - s < 1) and -222500 or -100)
						dtwait(0.01)
					end
				end)

				dtwait(2.5)
				space1:Destroy()

				local spaceOffset = CFrame.new(0, -3.5, -80)
				local spaceFX = QuickFX({ FX = VFX.Space, Maid = maid, Anchor = Camera.CFrame * spaceOffset })
				Able({ FX = spaceFX, On = false })
				for _, desc in spaceFX:GetDescendants() do
					if desc.Name == "A1" then
						local orig = desc.CFrame
						desc.CFrame *= CFrame.new(-orig.Position.Y * -50, 0, -orig.Position.Z)
						TweenService:Create(desc, TweenInfo.new(1, Enum.EasingStyle.Sine), { CFrame = orig }):Play()
					elseif desc.Name == "Glint" then
						local orig = desc.CFrame
						desc.CFrame *= CFrame.new(0, 0, -orig.Position.Z)
						TweenService:Create(desc, TweenInfo.new(5, Enum.EasingStyle.Sine), { CFrame = orig }):Play()
					elseif desc:IsA("Beam") then
						local w0, w1, spd = desc.Width0, desc.Width1, desc.TextureSpeed
						desc.Width0, desc.Width1, desc.TextureSpeed = w0 * 0.001, w1 * 0.001, -spd * 0.5
						TweenService:Create(desc, TweenInfo.new(3, Enum.EasingStyle.Sine), { Width0 = w0, Width1 = w1 }):Play()
						task.delay(0.4, function()
							TweenService:Create(desc, TweenInfo.new(4, Enum.EasingStyle.Sine), { TextureSpeed = spd * 2 }):Play()
							Able({ FX = spaceFX, On = true })
						end)
					end
				end
				task.spawn(function()
					local s = os.clock()
					while os.clock() - s < 2.5 and spaceFX.Parent do
						spaceFX:PivotTo(Camera.CFrame * spaceOffset)
						dtwait(0.02)
					end
					spaceFX:Destroy()
				end)

				local scene = QuickFX({ FX = VFX.Scene, Anchor = Camera.CFrame * CFrame.new(0, 0, -10000) * CFrame.Angles(0, math.pi / 2, 0), Maid = maid })
				dtwait(2.15)
				spaceFX:Destroy()
				local s2 = os.clock()
				task.spawn(function()
					while os.clock() - s2 < 1.5 and scene.Parent do
						scene:PivotTo(Camera.CFrame * CFrame.new(0, -10, -450) * CFrame.Angles(math.rad(35), math.pi / 2, 0))
						dtwait(0.01)
					end
				end)
				Debris:AddItem(scene, 3)
			end)
		end,

		[18.1] = function()
			clearFX()
			sweep()
			local savedTrans = {}
			for _, desc in charClone:GetDescendants() do
				if desc:IsA("BasePart") or desc:IsA("Decal") then
					savedTrans[desc] = desc.Transparency
					desc.Transparency = 1
				elseif desc:IsA("ParticleEmitter") and desc.Name == "Aura" then
					desc.Enabled = false
				end
			end

			task.spawn(function()
				SetDarkness(false)
				local pillar = QuickFX({ FX = VFX.Pillar, Maid = maid, Anchor = Camera.CFrame * CFrame.new(0, 0, -100) * CFrame.Angles(math.pi / 2, 0, 0) })
				Debris:AddItem(pillar, 4.6)
				local cloneGot = char:FindFirstChild("CloneGot")
				local rig = cloneGot and cloneGot.Value
				if not rig then
					rig = Instance.new("Model")
					local root = Instance.new("Part")
					root.Name, root.Size, root.Transparency = "Root", Vector3.one, 1
					root.Anchored, root.CanCollide = true, false
					root.Parent = rig
					rig.PrimaryPart = root
					Instance.new("Humanoid").Parent = rig
					local function link(part0, part1)
						local motor = Instance.new("Motor6D")
						motor.Name = part1.Name
						motor.Part0, motor.Part1 = part0, part1
						motor.Parent = part0
					end
					for index, name in { "ControlMain", "Two", "Three", "Four", "Five", "SiX", "Seven", "Eight" } do
						local anchor = Instance.new("Part")
						anchor.Name, anchor.Size, anchor.Transparency = name, Vector3.one, 1
						anchor.CanCollide, anchor.Massless = false, true
						anchor.CFrame = root.CFrame
						anchor.Parent = rig
						link(root, anchor)

						local fighter = charClone:Clone()
						fighter.Name = tostring(index)
						for part, transparency in savedTrans do
							local names = {}
							local object = part
							while object ~= charClone do
								table.insert(names, 1, object.Name)
								object = object.Parent
							end
							local copy = fighter
							for _, childName in names do
								copy = copy and copy:FindFirstChild(childName)
							end
							if copy then copy.Transparency = transparency end
						end
						fighter:PivotTo(root.CFrame)
						for _, object in fighter:GetDescendants() do
							if object:IsA("BasePart") then
								object.Anchored, object.CanCollide, object.Massless = false, false, true
							end
						end
						fighter.Parent = rig
						link(anchor, fighter.HumanoidRootPart)
					end
					maid:give(rig)
				end
				rig.Name = LocalPlayer.Name .. "Rig"
				Debris:AddItem(rig, 10)

				local rigCF = cloneRoot.CFrame * CFrame.new(0.2656, -4.9259, -57.6065)
				local zOffset = maid:give(Instance.new("NumberValue"))
				zOffset.Value = -208
				TweenService:Create(zOffset, TweenInfo.new(3, Enum.EasingStyle.Sine), { Value = 0 }):Play()
				rig:SetPrimaryPartCFrame(rigCF)
				rig.Parent = EFP
				maid:give(zOffset.Changed:Connect(function()
					rig:SetPrimaryPartCFrame(rigCF * CFrame.new(0, 0, zOffset.Value))
				end))

				local mainRigTrack = loadTrack(rig.Humanoid, "MainRig")
				mainRigTrack:Play()
				mainRigTrack.TimePosition = 21.13

				for _, m in rig:GetChildren() do
					if m:IsA("Model") and m:FindFirstChild("Humanoid") then
						local t = loadTrack(m.Humanoid, "EachRig")
						t:Play()
						t.TimePosition = 21.13
					end
				end

				local everything = QuickFX({ FX = C(VFX.Everything), Maid = maid, Anchor = pillar.PrimaryPart.CFrame * CFrame.new(0, 500, 0) })
				Debris:AddItem(everything, 5)
				task.spawn(safe, "clone flurry", function()
					local spread = maid:give(Instance.new("NumberValue"))
					spread.Value = 1
					TweenService:Create(spread, TweenInfo.new(3, Enum.EasingStyle.Sine), { Value = 4 }):Play()
					local base = CFrame.Angles(math.pi / 2, -math.pi, 0)
					local spins = {}
					local started = os.clock()
					while os.clock() - started < 5 and rig.Parent do
						for _, folder in everything:GetChildren() do
							if folder.Name == "Clouds" then
								for _, cloud in folder:GetChildren() do
									spins[cloud] = spins[cloud] or RNG:NextNumber(-2, -0.5)
									cloud.CFrame *= CFrame.Angles(0, math.rad(spins[cloud]), 0)
								end
							end
						end
						local flurry = os.clock() - started < 3
						for _, fighter in rig:GetChildren() do
							local root = fighter:IsA("Model") and fighter:FindFirstChild("HumanoidRootPart")
							local joint = root and root:FindFirstChild("RootJoint")
							if joint and not (flurry and fighter.Name == "1") then
								joint.C0 = if flurry then base * CFrame.new(RNG:NextNumber(-spread.Value, spread.Value), 0, 0) else base
							end
						end
						dtwait(0.01)
					end
				end)

				task.spawn(safe, "pillar", function()
					local layers = {}
					for _, name in { "Inner", "Outer" } do
						local part = pillar[name]
						layers[part] = { scale = part.Mesh.Scale, cframe = part.CFrame }
						part.Decal.Transparency = 1
						TweenService:Create(part.Decal, TweenInfo.new(0.5, Enum.EasingStyle.Sine), { Transparency = 0 }):Play()
						task.spawn(function()
							local frames = part:FindFirstChild("Folder")
							if not frames then return end
							for _ = 1, 10 do
								for index = 1, #frames:GetChildren() do
									if not part:IsDescendantOf(workspace) then return end
									local frame = frames:FindFirstChild(tostring(index))
									if frame then part.Decal.Texture = frame.Texture end
									dtwait(0.01)
								end
							end
						end)
					end
					local height = maid:give(Instance.new("NumberValue"))
					height.Value = 1
					maid:give(height.Changed:Connect(function()
						for part, start in layers do
							if part.Parent then
								part.Mesh.Scale = Vector3.new(start.scale.X, start.scale.Y * height.Value, start.scale.Z)
								part.CFrame = start.cframe * CFrame.new(0, part.Size.Y * 0.5, 0)
							end
						end
					end))
					height.Value = 0.1
					TweenService:Create(height, TweenInfo.new(9, Enum.EasingStyle.Sine), { Value = 22 }):Play()
				end)
				Debris:AddItem(pillar, 4.6)

				task.delay(2, function()
					SetDarkness(true)
					local pt = maid:give(Instance.new("PointLight"))
					pt.Range, pt.Brightness, pt.Color = 5, 5, Color3.new(1, 0.4117, 0.3059)
					pt.Parent = rig["1"].Torso

					local _, ry = cloneRoot.CFrame:ToOrientation()
					local p2 = QuickFX({ FX = effect("Particles2"), Maid = maid, Anchor = CFrame.new(charClone.Torso.Position) * CFrame.Angles(0, ry, 0) })
					Able({ FX = p2, On = true })
					TweenService:Create(pillar.PrimaryPart.Decal, TweenInfo.new(0.3, Enum.EasingStyle.Sine), { Transparency = 1 }):Play()
					dtwait(0.3)
					pillar:Destroy()
					LifeScale({ FX = p2, Scale = 0.5 })
					for _, desc in p2:GetDescendants() do
						if desc:IsA("ParticleEmitter") then desc.Rate *= 0.5 end
					end
					dtwait(2.3)
					Able({ FX = p2, On = false })
					pt:Destroy()
				end)
			end)

			task.wait(5)
			for obj, t in savedTrans do
				if obj.Parent then obj.Transparency = t end
			end
		end,

		[21] = function()
			readyRB = C(UFW.RB)
			readyRB:ScaleTo(7)
		end,

		[23] = function()
			SetDarkness(false)
			cleanupAll()
			Camera.CFrame = rootPart.CFrame * CFrame.new(0, 3, 15)
			Camera.FieldOfView = 70
		end,

		[23.035] = function()
			Camera.CameraType = Enum.CameraType.Custom
			Camera.FieldOfView = 70
			CamShake(40, 5)
			if getgenv().StopKeys then getgenv().StopKeys() end
			task.delay(0.1, Handlers.UfwFinalPunch, { Char = char, rb = readyRB })
			busy = false
			task.delay(1.4, function()
				SetCoreVisible(true)
				SetBackpackVisible(true)
			end)
		end,
	}

	for delayTime, fn in timeline do
		task.delay(delayTime, safe, "step " .. delayTime, fn)
	end
end

local function makeR6(char, place)
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	local realRoot = char.HumanoidRootPart

	local rig = Instance.new("Model")
	rig.Name = char.Name .. "_R6"

	local function part(name, size, source)
		local p = Instance.new("Part")
		p.Name, p.Size, p.CanCollide, p.Massless = name, size, false, true
		p.TopSurface, p.BottomSurface = Enum.SurfaceType.Smooth, Enum.SurfaceType.Smooth
		local from = source and (char:FindFirstChild(source) or char:FindFirstChild(name))
		if from then p.Color = from.Color end
		p.Parent = rig
		return p
	end

	local root = part("HumanoidRootPart", Vector3.new(2, 2, 1))
	root.Transparency, root.Anchored = 1, true
	local torso = part("Torso", Vector3.new(2, 2, 1), "UpperTorso")
	local head = part("Head", Vector3.new(2, 1, 1), "Head")
	local rightArm = part("Right Arm", Vector3.new(1, 2, 1), "RightUpperArm")
	local leftArm = part("Left Arm", Vector3.new(1, 2, 1), "LeftUpperArm")
	local rightLeg = part("Right Leg", Vector3.new(1, 2, 1), "RightUpperLeg")
	local leftLeg = part("Left Leg", Vector3.new(1, 2, 1), "LeftUpperLeg")

	local mesh = Instance.new("SpecialMesh")
	mesh.MeshType, mesh.Scale = Enum.MeshType.Head, Vector3.one * 1.25
	mesh.Parent = head
	local realFace = char.Head:FindFirstChildOfClass("Decal")
	local face = if realFace then realFace:Clone() else Instance.new("Decal")
	if not realFace then face.Texture = "rbxasset://textures/face.png" end
	face.Name, face.Transparency = "face", 0
	face.Parent = head

	local function joint(name, p0, p1, c0, c1)
		local m = Instance.new("Motor6D")
		m.Name, m.Part0, m.Part1, m.C0, m.C1 = name, p0, p1, c0, c1
		m.Parent = p0
	end
	local back = CFrame.new(0, 0, 0, -1, 0, 0, 0, 0, 1, 0, 1, 0)
	local right = CFrame.new(0, 0, 0, 0, 0, 1, 0, 1, 0, -1, 0, 0)
	local left = CFrame.new(0, 0, 0, 0, 0, -1, 0, 1, 0, 1, 0, 0)
	joint("RootJoint", root, torso, back, back)
	joint("Neck", torso, head, CFrame.new(0, 1, 0) * back, CFrame.new(0, -0.5, 0) * back)
	joint("Right Shoulder", torso, rightArm, CFrame.new(1, 0.5, 0) * right, CFrame.new(-0.5, 0.5, 0) * right)
	joint("Left Shoulder", torso, leftArm, CFrame.new(-1, 0.5, 0) * left, CFrame.new(0.5, 0.5, 0) * left)
	joint("Right Hip", torso, rightLeg, CFrame.new(1, -1, 0) * right, CFrame.new(0.5, 1, 0) * right)
	joint("Left Hip", torso, leftLeg, CFrame.new(-1, -1, 0) * left, CFrame.new(-0.5, 1, 0) * left)

	local r6 = Instance.new("Humanoid")
	r6.RigType = Enum.HumanoidRigType.R6
	r6.RequiresNeck = false
	r6.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
	Instance.new("Animator").Parent = r6
	r6.Parent = rig
	rig.PrimaryPart = root

	for _, item in char:GetChildren() do
		if item:IsA("Shirt") or item:IsA("Pants") or item:IsA("ShirtGraphic") then
			item:Clone().Parent = rig
		elseif item:IsA("Accessory") then
			local handle = item:FindFirstChild("Handle")
			local weld = handle and handle:FindFirstChildWhichIsA("JointInstance")
			local body = weld and (weld.Part0 == handle and weld.Part1 or weld.Part0)
			if body then
				local name = body.Name
				local target = name == "Head" and head
					or name:find("RightUpperArm") and rightArm
					or name:find("LeftUpperArm") and leftArm
					or torso
				local copy = handle:Clone()
				for _, old in copy:GetDescendants() do
					if old:IsA("JointInstance") or old:IsA("WeldConstraint") then old:Destroy() end
				end
				copy.Anchored, copy.CanCollide, copy.Massless = false, false, true
				local w = Instance.new("Weld")
				w.Part0, w.Part1 = target, copy
				w.C0 = body.CFrame:ToObjectSpace(handle.CFrame)
				w.Parent = copy
				copy.Parent = rig
			end
		end
	end

	local function follow()
		if place then
			root.CFrame = place()
			return
		end
		local lift = 3 - (humanoid.HipHeight + realRoot.Size.Y / 2)
		root.CFrame = realRoot.CFrame + Vector3.new(0, lift, 0)
	end
	follow()
	rig.Parent = workspace

	local hidden = {}
	for _, object in char:GetDescendants() do
		if object:IsA("BasePart") or object:IsA("Decal") then
			hidden[object] = object.Transparency
			object.Transparency = 1
		end
	end

	local connection = RunService.Stepped:Connect(function()
		if not realRoot.Parent then return end
		follow()
		for _, p in rig:GetDescendants() do
			if p:IsA("BasePart") then p.CanCollide = false end
		end
	end)

	local restored = false
	return rig, function()
		if restored then return end
		restored = true
		connection:Disconnect()
		rig:Destroy()
		for object, transparency in hidden do
			if object.Parent then object.Transparency = transparency end
		end
		if not place then Camera.CameraSubject = humanoid end
	end
end

local function giveTool(toolName, chosen)
	local tool = Instance.new("Tool")
	tool.Name = toolName
	tool.RequiresHandle = false
	tool.CanBeDropped = false
	tool.Parent = LocalPlayer:WaitForChild("Backpack")

	tool.Activated:Connect(function()
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if busy or not hum or hum.Health <= 0 then return end
		busy = true
		theme = chosen
		if theme.gray or theme.screen then
			local drain = Instance.new("ColorCorrectionEffect")
			drain.Saturation = -1
			drain.TintColor = theme.screen or Color3.new(1, 1, 1)
			drain.Parent = Lighting
			Debris:AddItem(drain, 28)
		end
		task.spawn(Handlers.DomainUFW, { Position = char.HumanoidRootPart.Position, Radius = 45, TotalParts = 150 })
		local rig, restore
		if hum.RigType ~= Enum.HumanoidRigType.R6 then
			local made, a, b = pcall(makeR6, char)
			if not made then
				warn("[UFW] R6 convert failed: " .. tostring(a))
				busy = false
				return
			end
			rig, restore = a, b
			task.delay(23.2, restore)
		end
		local ok, err = pcall(Handlers.UnlimitedFlexWorks, { char = rig or char })
		if not ok and restore then restore() end
		if not ok then
			warn("[UFW]", err)
			Camera.CameraType = Enum.CameraType.Custom
			busy = false
		end
	end)
end

local function setupAtomicSlash()
	local IMPACT_DELAY = 4.3

	local assets, rawAssets
	local function loadAssets()
		if assets then return assets end
		local root = game:GetObjects(getcustomasset(fetch("atomicslash.rbxm")))[1]
		assert(root and root:FindFirstChild("AtomicSlash"), "atomicslash.rbxm has no AtomicSlash folder")
		rawAssets = root:Clone()
		for _, d in root:GetDescendants() do
			if d:IsA("BasePart") then
				d.Anchored, d.CanCollide, d.CanQuery, d.CanTouch = true, false, false, false
			end
		end
		for _, d in root.FloorBlack:GetDescendants() do
			if d:IsA("JointInstance") then d:Destroy() end
		end
		assets = root
		task.spawn(pcall, function()
			game:GetService("ContentProvider"):PreloadAsync({ root })
		end)
		return root
	end

	local animPath
	local function prepare()
		loadAssets()
		animPath = animPath or fetch("katana.rbxm")
		fetch("Atoms.rbxm")
		fetch("Katanaweapon.rbxm")
	end
	task.spawn(function()
		local ok, err = pcall(prepare)
		if not ok then warn("[Atomic] download: " .. tostring(err)) end
	end)

	local function rnum(a, b)
		return RNG:NextNumber(a, b)
	end

	local function emitters(object, fn)
		for _, d in object:GetDescendants() do
			if d:IsA("ParticleEmitter") then fn(d) end
		end
	end

	local function lifetime(object, scale)
		emitters(object, function(d)
			d.Lifetime = NumberRange.new(d.Lifetime.Min * scale, d.Lifetime.Max * scale)
		end)
	end

	local function emit(emitter, count)
		if count then emitter:Emit(math.max(1, math.floor(count + 0.5))) end
	end

	local function playAttachment(object)
		emitters(object, function(d)
			local wait = d:GetAttribute("EmitDelay")
			if wait then
				task.delay(wait, function() emit(d, d:GetAttribute("EmitCount")) end)
			else
				emit(d, d:GetAttribute("EmitCount"))
			end
			local duration = d:GetAttribute("EmitDuration")
			if duration then
				d.Enabled = true
				task.delay(duration, function() d.Enabled = false end)
			end
		end)
	end

	local function playMesh(model, anchor, info, startT, endT)
		local a, b = model:FindFirstChild("Start"), model:FindFirstChild("End")
		if not (a and b) then return end
		model.PrimaryPart = a
		model:PivotTo(anchor)
		if startT then a.Transparency = startT end
		b.Transparency = 1
		local endDecal = b:FindFirstChildOfClass("Decal")
		if endDecal then endDecal.Transparency = 1 end
		model.Parent = Thrown

		endT = endT or 1
		local goal = { Size = b.Size, CFrame = b.CFrame }
		if a:FindFirstChildOfClass("Decal") then
			for _, decal in a:GetChildren() do
				if decal:IsA("Decal") then
					TweenService:Create(decal, info, { Transparency = endT }):Play()
				end
			end
		else
			goal.Transparency = endT
		end
		local mesh, endMesh = a:FindFirstChildOfClass("SpecialMesh"), b:FindFirstChildOfClass("SpecialMesh")
		if mesh and endMesh then
			TweenService:Create(mesh, info, { Scale = endMesh.Scale }):Play()
		end
		local tween = TweenService:Create(a, info, goal)
		tween.Completed:Connect(function() model:Destroy() end)
		tween:Play()
	end

	local function impactFrames(name)
		local gui = assets[name]:Clone()
		local images = {}
		for index = 1, #gui:GetChildren() do
			local image = gui:FindFirstChild(tostring(index))
			if image then
				image.Visible, image.ZIndex = false, index + 1
				table.insert(images, image)
			end
		end
		gui.Parent = LocalPlayer.PlayerGui
		Debris:AddItem(gui, 1)
		task.spawn(function()
			for _, image in images do
				image.Visible = true
				task.wait(0.046)
			end
			gui:Destroy()
		end)
	end

	local function spawner(list)
		return function(name, cframe, scale)
			local object = assets[name]:Clone()
			table.insert(list, object)
			Debris:AddItem(object, 14)
			if object:IsA("Model") then
				if scale then object:ScaleTo(scale) end
				if cframe then object:PivotTo(cframe) end
			elseif cframe then
				object.CFrame = cframe
			end
			if cframe then object.Parent = Thrown end
			return object
		end
	end

	local function groundBelow(root, ignore)
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { Thrown, ignore, LocalPlayer.Character, workspace:FindFirstChild("Live") }
		local hit = workspace:Raycast(root.Position, Vector3.new(0, -30, 0), params)
		return hit and hit.Position.Y
	end

	local function explode(root, char, list)
		local put = spawner(list)
		local function feet()
			return root.CFrame * CFrame.new(0, -root.Size.Y * 1.5, 0)
		end
		local center = root.CFrame * CFrame.new(0, 0, -12)

		impactFrames("ImpactFrame2")
		CamShake(15, 3)
		local burst = put("Explosion2", center)
		playAttachment(burst)

		local floor = put("FloorNew", feet())
		for index = 1, 2 do
			local slash = put("AtomicSlash", root.CFrame * CFrame.new(0, 0, index * -4), index * 6)
			lifetime(slash, if index == 2 then 1.4 else 2)
			playAttachment(slash)
			task.wait(0.1)
			lifetime(floor, 1.4)
			floor:ScaleTo(2.4)
			playAttachment(floor)
		end

		task.spawn(function()
			for _ = 1, 5 do
				local wind = put("ItsWindTime", nil, 2)
				playMesh(wind, feet() * CFrame.Angles(0, rnum(0, math.pi * 2), 0), TweenInfo.new(0.7, Enum.EasingStyle.Sine), 1, 1)
				task.wait(0.05)
			end
		end)

		playAttachment(put("SmokeRing", feet(), 3))

		local ground = groundBelow(root, char)
		if ground then
			local cracks = put("FloorBlack", root.CFrame * CFrame.new(0, 0, -15) * CFrame.Angles(0, math.pi / 2, 0), 0.5)
			for _, d in cracks:GetDescendants() do
				if d:IsA("BasePart") then
					local lift = if d.Parent.Name == "Orange" then 0.08 else 0.05
					d.CFrame += Vector3.new(0, ground + lift - d.Position.Y, 0)
				elseif d:IsA("Decal") then
					local black = d.Parent.Parent.Name == "Black"
					task.delay(if black then 3 else 1.5, function()
						TweenService:Create(d, TweenInfo.new(if black then 4 else 2, Enum.EasingStyle.Sine), { Transparency = 1 }):Play()
					end)
				end
			end
		end

		for _ = 1, 8 do
			local wind = put("WindTime", nil, rnum(1.5, 3))
			local anchor = root.CFrame * CFrame.new(0, rnum(0, 0.5), 0)
				* CFrame.Angles(math.rad(rnum(-25, 25)), rnum(0, math.pi * 2), math.rad(rnum(-25, 25)))
			playMesh(wind, anchor, TweenInfo.new(rnum(0.3, 0.5), Enum.EasingStyle.Sine), 0.9)
			task.wait(0.05)
		end
	end

	local function replicate(data)
		if not (shared.NRBench and shared.repfire) then return false end
		local resources = game:GetService("ReplicatedStorage"):FindFirstChild("Resources")
		if not resources then return false end
		if not resources:FindFirstChild("AtomicSlash") then
			local copy = rawAssets:Clone()
			copy.Name = "AtomicSlash"
			copy.Parent = resources
		end

		local real = shared.sfx
		if real then
			local muted = { ["rbxassetid://16054947177"] = true, ["rbxassetid://16056232769"] = true }
			local function quiet(info, ...)
				if type(info) == "table" and muted[info.SoundId] then
					info = table.clone(info)
					info.SoundId = ""
				end
				return real(info, ...)
			end
			shared.sfx = quiet
			task.delay(20, function()
				if shared.sfx == quiet then shared.sfx = real end
			end)
		end

		local ok, err = pcall(shared.repfire, data)
		if not ok then warn("[Atomic] newreplication: " .. tostring(err)) end
		return ok
	end

	local function cutsceneTarget(char, root)
		local params = OverlapParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { char, LocalPlayer.Character, Thrown }
		local best, bestDistance = nil, math.huge
		for _, part in workspace:GetPartBoundsInBox(root.CFrame * CFrame.new(0, 0, -10), Vector3.new(12, 10, 20), params) do
			local model = part:FindFirstAncestorOfClass("Model")
			local humanoid = model and model:FindFirstChildOfClass("Humanoid")
			local hrp = model and model:FindFirstChild("HumanoidRootPart")
			if humanoid and hrp and humanoid.Health > 0 then
				local distance = (hrp.Position - root.Position).Magnitude
				if distance < bestDistance then
					best, bestDistance = model, distance
				end
			end
		end
		return best
	end

	local EXPLOSION_OFFSET = CFrame.new(-20.0560303, 8.92892456, 7.9296875, 0.160172313, 0.374019504, -0.913484752,
		0.000177487731, 0.925421953, 0.378938258, 0.987089097, -0.0608575791, 0.148160577)

	local cameraFrames
	local function cameraData()
		if cameraFrames then return cameraFrames end
		cameraFrames = {}
		for entry in string.gmatch([[
119.869,-8.85254,6.76016,1.78125,-0.54561,0.38848,-0.74256,0.04146,0.89749,0.43907,0.83702,0.20878,-0.50578;
119.478,-15.89844,9.66568,5.64453,0.01371,0.53762,-0.84307,0.01561,0.84293,0.53779,0.99978,-0.02054,0.00316;
118.829,-15.02344,9.24055,4.48828,-0.07804,0.52035,-0.85038,0.02011,0.85363,0.52049,0.99675,0.02351,-0.07708;
117.928,-14.14844,8.81543,3.33203,-0.16919,0.49891,-0.84998,0.02273,0.86415,0.50271,0.98532,0.06574,-0.15755;
116.781,-13.27356,8.39030,2.17773,-0.25896,0.47350,-0.84186,0.02344,0.87442,0.48460,0.96560,0.10576,-0.23754;
115.400,-12.39856,7.96518,1.02148,-0.34654,0.44434,-0.82612,0.02223,0.88433,0.46633,0.93777,0.14323,-0.31634;
113.793,-11.53198,7.56096,0.05859,-0.42889,0.41502,-0.80238,0.01981,0.89233,0.45095,0.90314,0.17751,-0.39093;
111.975,-10.66541,7.15675,-0.90234,-0.50778,0.38263,-0.77185,0.01585,0.89995,0.43571,0.86134,0.20901,-0.46304;
109.960,-9.82397,6.81526,-1.28320,-0.57641,0.35780,-0.73466,0.01337,0.90305,0.42932,0.81705,0.23765,-0.52531;
107.763,-8.98242,6.47379,-1.66406,-0.64118,0.33069,-0.69248,0.01031,0.90601,0.42312,0.76732,0.26416,-0.58433;
105.404,-8.14099,6.13231,-2.04492,-0.70166,0.30150,-0.64558,0.00671,0.90882,0.41714,0.71248,0.28836,-0.63970;
102.901,-7.29956,5.79082,-2.42578,-0.75744,0.27040,-0.59427,0.00258,0.91144,0.41143,0.65290,0.31010,-0.69106;
100.273,-6.46655,5.47026,-2.61328,-0.80669,0.24115,-0.53954,-0.00054,0.91266,0.40873,0.59098,0.33000,-0.73610;
97.543,-5.63354,5.14969,-2.79883,-0.85087,0.21042,-0.48140,-0.00388,0.91376,0.40625,0.52536,0.34753,-0.77667;
94.732,-4.81738,4.87093,-2.59766,-0.88746,0.18537,-0.42196,-0.00395,0.91245,0.40916,0.46086,0.36478,-0.80904;
91.863,-4.00110,4.59218,-2.39844,-0.91917,0.15911,-0.36028,-0.00379,0.91114,0.41207,0.39383,0.38013,-0.83690;
88.958,-3.35010,4.33919,-2.03906,-0.94202,0.13608,-0.30673,-0.00387,0.90962,0.41542,0.33554,0.39252,-0.85635;
86.042,-2.69897,4.08621,-1.68164,-0.96117,0.11230,-0.25207,-0.00372,0.90809,0.41876,0.27593,0.40344,-0.87241;
83.137,-2.21313,3.85899,-1.16797,-0.97400,0.09234,-0.20686,-0.00382,0.90633,0.42256,0.22650,0.41236,-0.88241;
80.268,-1.72717,3.63179,-0.65234,-0.98430,0.07193,-0.16119,-0.00372,0.90455,0.42635,0.17648,0.42026,-0.89008;
77.457,-1.37976,3.49706,-0.28906,-0.99119,0.05336,-0.12119,-0.00390,0.90304,0.42954,0.13236,0.42623,-0.89488;
74.727,-1.03247,3.36230,0.07617,-0.99611,0.03454,-0.08101,-0.00393,0.90152,0.43272,0.08798,0.43136,-0.89788;
72.099,-0.68506,3.22755,0.44141,-0.99905,0.01551,-0.04074,-0.00381,0.89999,0.43590,0.04343,0.43564,-0.89907;
69.596,-0.33765,3.09282,0.80469,-0.99999,-0.00370,-0.00045,-0.00352,0.89845,0.43907,-0.00121,0.43906,-0.89846;
67.237,-0.09973,3.01674,1.04492,-0.99915,-0.02121,0.03539,-0.00344,0.89753,0.44094,-0.04111,0.44045,-0.89684;
65.040,0.13818,2.94067,1.28711,-0.99671,-0.03877,0.07113,-0.00327,0.89661,0.44282,-0.08094,0.44113,-0.89379;
63.025,0.37610,2.86459,1.52734,-0.99269,-0.05634,0.10673,-0.00302,0.89568,0.44468,-0.12065,0.44111,-0.88931;
61.207,0.58362,2.80801,1.72656,-0.98624,-0.07622,0.14670,-0.00291,0.89525,0.44555,-0.16529,0.43899,-0.88316;
59.600,0.79114,2.75145,1.92383,-0.97778,-0.09598,0.18635,-0.00276,0.89482,0.44641,-0.20960,0.43598,-0.87521;
58.219,0.99866,2.69487,2.12305,-0.96734,-0.11559,0.22560,-0.00257,0.89440,0.44727,-0.25347,0.43208,-0.86548;
57.072,1.20959,2.63579,2.34961,-0.95201,-0.13960,0.27239,-0.00271,0.89374,0.44858,-0.30607,0.42632,-0.85122;
56.171,1.42065,2.57671,2.57422,-0.93382,-0.16326,0.31833,-0.00277,0.89308,0.44990,-0.35774,0.41924,-0.83442;
55.522,1.63159,2.51762,2.80078,-0.91283,-0.18649,0.36328,-0.00275,0.89241,0.45122,-0.40834,0.41088,-0.81513;
55.131,1.81018,2.45979,3.03516,-0.88991,-0.20916,0.40536,-0.00296,0.89130,0.45341,-0.45613,0.40229,-0.79379;
55.000,1.98877,2.40198,3.26953,-0.86449,-0.23135,0.44624,-0.00304,0.89018,0.45560,-0.50264,0.39251,-0.77026;
55.000,2.16736,2.34416,3.50195,-0.83665,-0.25298,0.48582,-0.00299,0.88905,0.45780,-0.54774,0.38156,-0.74458;
55.000,2.34595,2.28633,3.73633,-0.80645,-0.27400,0.52398,-0.00282,0.88792,0.45998,-0.59130,0.36948,-0.71684;
55.000,2.46094,2.25121,3.92383,-0.78122,-0.29112,0.55221,-0.00290,0.88628,0.46314,-0.62425,0.36021,-0.69323;
55.000,2.57593,2.21608,4.11328,-0.75465,-0.30784,0.57943,-0.00284,0.88463,0.46629,-0.65613,0.35024,-0.66846;
55.000,2.69092,2.18097,4.30078,-0.72677,-0.32413,0.60559,-0.00263,0.88297,0.46943,-0.68687,0.33957,-0.64257;
55.000,2.80591,2.14584,4.48828,-0.69765,-0.33995,0.63065,-0.00227,0.88130,0.47255,-0.71644,0.32824,-0.61561;
55.000,2.89648,2.12766,4.64453,-0.67159,-0.35395,0.65091,-0.00197,0.87936,0.47615,-0.74092,0.31850,-0.59127;
55.000,2.98694,2.10947,4.79883,-0.64468,-0.36759,0.67027,-0.00152,0.87741,0.47973,-0.76445,0.30826,-0.56621;
55.000,3.03333,2.12511,4.88477,-0.62696,-0.37773,0.68135,-0.00152,0.87518,0.48379,-0.77905,0.30228,-0.54928;
55.000,3.07971,2.14076,4.96875,-0.60891,-0.38772,0.69203,-0.00142,0.87294,0.48783,-0.79324,0.29606,-0.53209;
55.000,3.12610,2.15640,5.05469,-0.59053,-0.39756,0.70230,-0.00121,0.87068,0.49186,-0.80701,0.28960,-0.51464;
55.000,3.17249,2.17204,5.14062,-0.57185,-0.40724,0.71214,-0.00090,0.86840,0.49587,-0.82036,0.28292,-0.49696;
55.000,3.22363,2.18767,5.22070,-0.55393,-0.41609,0.72113,-0.00071,0.86639,0.49936,-0.83256,0.27610,-0.48022;
55.000,3.27490,2.20329,5.30078,-0.53576,-0.42479,0.72974,-0.00044,0.86438,0.50284,-0.84437,0.26908,-0.46328;
55.000,3.32800,2.21446,5.36914,-0.51861,-0.43184,0.73794,-0.00055,0.86325,0.50478,-0.85501,0.26138,-0.44792;
55.000,3.38110,2.22563,5.43750,-0.50124,-0.43874,0.74583,-0.00061,0.86211,0.50673,-0.86531,0.25354,-0.43239;
55.000,3.43420,2.23680,5.50391,-0.48368,-0.44547,0.75340,-0.00063,0.86096,0.50867,-0.87525,0.24556,-0.41671;
55.000,3.48730,2.24797,5.57227,-0.46592,-0.45204,0.76065,-0.00060,0.85982,0.51060,-0.88483,0.23744,-0.40087;
55.000,3.52014,2.24956,5.63867,-0.44787,-0.45738,0.76826,-0.00052,0.85939,0.51133,-0.89410,0.22861,-0.38513;
55.000,3.55298,2.25116,5.70312,-0.42963,-0.46254,0.77555,-0.00042,0.85896,0.51205,-0.90301,0.21967,-0.36923;
55.000,3.58582,2.25276,5.76953,-0.41122,-0.46752,0.78252,-0.00030,0.85853,0.51277,-0.91154,0.21062,-0.35318;
55.000,3.61865,2.25435,5.83594,-0.39264,-0.47231,0.78915,-0.00017,0.85810,0.51349,-0.91969,0.20148,-0.33700;
55.000,3.63367,2.25116,5.88281,-0.37876,-0.47523,0.79416,-0.00008,0.85811,0.51346,-0.92550,0.19442,-0.32506;
55.000,3.64868,2.24797,5.92969,-0.36479,-0.47805,0.79899,0.00001,0.85813,0.51344,-0.93109,0.18731,-0.31304;
55.000,3.66382,2.24480,5.97852,-0.35075,-0.48077,0.80364,0.00009,0.85814,0.51341,-0.93647,0.18015,-0.30095;
55.000,3.67883,2.24161,6.02539,-0.33662,-0.48337,0.80811,0.00018,0.85816,0.51339,-0.94164,0.17296,-0.28879;
55.000,3.68848,2.23882,6.05859,-0.32648,-0.48511,0.81122,0.00024,0.85821,0.51330,-0.94521,0.16777,-0.28007;
55.000,3.69812,2.23602,6.09375,-0.31629,-0.48679,0.81424,0.00029,0.85826,0.51322,-0.94866,0.16257,-0.27132;
55.000,3.70776,2.23323,6.12695,-0.30607,-0.48841,0.81717,0.00035,0.85831,0.51313,-0.95201,0.15734,-0.26253;
55.000,3.71667,2.23000,6.16016,-0.29571,-0.48995,0.82007,0.00040,0.85839,0.51299,-0.95528,0.15202,-0.25364;
55.000,3.72559,2.22675,6.19531,-0.28531,-0.49142,0.82286,0.00045,0.85848,0.51285,-0.95844,0.14669,-0.24471;
55.000,3.73438,2.22350,6.23047,-0.27487,-0.49284,0.82556,0.00049,0.85856,0.51271,-0.96148,0.14134,-0.23575;
55.000,3.74329,2.22026,6.26367,-0.26441,-0.49420,0.82816,0.00054,0.85865,0.51257,-0.96441,0.13597,-0.22677;
55.000,3.75134,2.21655,6.29883,-0.25380,-0.49547,0.83072,0.00057,0.85877,0.51237,-0.96726,0.13051,-0.21767;
55.000,3.75671,2.21315,6.32617,-0.24538,-0.49637,0.83271,0.00059,0.85889,0.51215,-0.96943,0.12616,-0.21046;
55.000,3.76208,2.20973,6.35156,-0.23694,-0.49723,0.83464,0.00061,0.85902,0.51193,-0.97152,0.12181,-0.20323;
55.000,3.76746,2.20633,6.37891,-0.22848,-0.49806,0.83650,0.00063,0.85915,0.51172,-0.97355,0.11744,-0.19599;
55.000,3.77283,2.20293,6.40625,-0.22001,-0.49885,0.83830,0.00064,0.85928,0.51150,-0.97550,0.11307,-0.18873;
55.000,3.77551,2.19981,6.42578,-0.21376,-0.49933,0.83963,0.00064,0.85942,0.51126,-0.97689,0.10982,-0.18339;
55.000,3.77820,2.19670,6.44531,-0.20750,-0.49979,0.84092,0.00063,0.85956,0.51103,-0.97823,0.10657,-0.17804;
55.000,3.78076,2.19360,6.46484,-0.20123,-0.50024,0.84218,0.00063,0.85970,0.51079,-0.97954,0.10332,-0.17269;
55.000,3.78345,2.19049,6.48438,-0.19496,-0.50066,0.84341,0.00062,0.85984,0.51056,-0.98081,0.10006,-0.16732;
55.000,3.78613,2.18738,6.50391,-0.18867,-0.50106,0.84460,0.00061,0.85998,0.51032,-0.98204,0.09680,-0.16195;
55.000,3.78882,2.18427,6.52539,-0.18238,-0.50144,0.84575,0.00060,0.86012,0.51008,-0.98323,0.09354,-0.15657;
55.000,3.79150,2.18115,6.54492,-0.17608,-0.50179,0.84688,0.00059,0.86026,0.50985,-0.98438,0.09027,-0.15118;
55.000,3.79407,2.17805,6.56445,-0.16977,-0.50213,0.84796,0.00057,0.86040,0.50961,-0.98548,0.08700,-0.14578;
55.000,3.79675,2.17494,6.58398,-0.16346,-0.50245,0.84902,0.00056,0.86054,0.50938,-0.98655,0.08373,-0.14038;
55.000,3.79944,2.17183,6.60352,-0.15714,-0.50274,0.85003,0.00054,0.86068,0.50914,-0.98758,0.08046,-0.13497;
55.000,3.79761,2.17078,6.62891,-0.15001,-0.50323,0.85103,0.00048,0.86073,0.50906,-0.98868,0.07677,-0.12888;
55.000,3.79590,2.16972,6.65234,-0.14287,-0.50370,0.85198,0.00041,0.86078,0.50897,-0.98974,0.07307,-0.12277;
55.000,3.79407,2.16867,6.67773,-0.13573,-0.50413,0.85289,0.00035,0.86084,0.50888,-0.99075,0.06937,-0.11666;
55.000,3.79224,2.16762,6.70312,-0.12858,-0.50454,0.85376,0.00028,0.86089,0.50880,-0.99170,0.06566,-0.11055;
55.000,3.78589,2.16862,6.73242,-0.12062,-0.50513,0.85457,0.00018,0.86085,0.50886,-0.99270,0.06153,-0.10374;
55.000,3.77966,2.16963,6.76367,-0.11265,-0.50568,0.85533,0.00007,0.86081,0.50893,-0.99364,0.05739,-0.09693;
55.000,3.77332,2.17065,6.79297,-0.10467,-0.50620,0.85604,-0.00003,0.86077,0.50900,-0.99451,0.05325,-0.09011;
55.000,3.76709,2.17166,6.82422,-0.09668,-0.50669,0.85669,-0.00014,0.86073,0.50906,-0.99532,0.04910,-0.08329;
55.000,3.76074,2.17267,6.85352,-0.08869,-0.50714,0.85729,-0.00024,0.86069,0.50913,-0.99606,0.04495,-0.07646;
55.000,3.74939,2.17546,6.89648,-0.07767,-0.50782,0.85796,-0.00040,0.86057,0.50933,-0.99698,0.03922,-0.06704;
55.000,3.73804,2.17827,6.94141,-0.06664,-0.50843,0.85852,-0.00056,0.86045,0.50953,-0.99778,0.03347,-0.05762;
55.000,3.72668,2.18106,6.98438,-0.05560,-0.50898,0.85898,-0.00071,0.86033,0.50973,-0.99845,0.02773,-0.04819;
55.000,3.71533,2.18385,7.02734,-0.04455,-0.50947,0.85934,-0.00087,0.86021,0.50994,-0.99901,0.02197,-0.03876;
55.000,3.69897,2.18845,7.08398,-0.03046,-0.51007,0.85959,-0.00107,0.86001,0.51028,-0.99954,0.01462,-0.02674;
55.000,3.68262,2.19304,7.14062,-0.01636,-0.51057,0.85968,-0.00126,0.85981,0.51062,-0.99987,0.00727,-0.01471;
55.000,3.66626,2.19763,7.19727,-0.00226,-0.51096,0.85960,-0.00145,0.85960,0.51096,-1.00000,-0.00009,-0.00269;
55.000,3.64575,2.20338,7.26758,0.01535,-0.51131,0.85926,-0.00168,0.85935,0.51139,-0.99988,-0.00930,0.01233;
55.000,3.62524,2.20914,7.33984,0.03296,-0.51150,0.85865,-0.00190,0.85909,0.51183,-0.99945,-0.01850,0.02734;
55.000,3.60474,2.21489,7.41016,0.05056,-0.51152,0.85778,-0.00212,0.85882,0.51227,-0.99872,-0.02771,0.04234;
55.000,3.58423,2.22064,7.48047,0.06814,-0.51138,0.85665,-0.00232,0.85856,0.51271,-0.99767,-0.03692,0.05732;
55.000,3.55957,2.22755,7.56445,0.08920,-0.51101,0.85494,-0.00255,0.85824,0.51325,-0.99601,-0.04796,0.07525;
55.000,3.53491,2.23447,7.65039,0.11022,-0.51040,0.85285,-0.00277,0.85791,0.51379,-0.99390,-0.05899,0.09315;
55.000,3.51025,2.24138,7.73438,0.13120,-0.50955,0.85038,-0.00297,0.85759,0.51433,-0.99135,-0.07001,0.11100;
55.000,3.48572,2.24831,7.81836,0.15211,-0.50847,0.84754,-0.00316,0.85726,0.51487,-0.98836,-0.08100,0.12879;
55.000,3.46106,2.25522,7.90430,0.17296,-0.50716,0.84432,-0.00334,0.85693,0.51542,-0.98492,-0.09197,0.14652;
55.000,3.43640,2.26213,7.98828,0.19373,-0.50562,0.84072,-0.00350,0.85660,0.51598,-0.98105,-0.10291,0.16418;
55.000,3.40479,2.27103,8.09766,0.22025,-0.50331,0.83557,-0.00370,0.85616,0.51669,-0.97544,-0.11689,0.18671;
55.000,3.37329,2.27992,8.20703,0.24660,-0.50062,0.82980,-0.00386,0.85573,0.51741,-0.96911,-0.13080,0.20909;
55.000,3.34167,2.28880,8.31445,0.27277,-0.49755,0.82343,-0.00401,0.85529,0.51813,-0.96207,-0.14463,0.23131;
55.000,3.31006,2.29770,8.42383,0.29875,-0.49411,0.81646,-0.00413,0.85485,0.51885,-0.95432,-0.15838,0.25335;
55.000,3.27148,2.30856,8.55664,0.33015,-0.48940,0.80715,-0.00425,0.85431,0.51974,-0.94392,-0.17502,0.27997;
55.000,3.23279,2.31944,8.68945,0.36119,-0.48415,0.79696,-0.00433,0.85377,0.52063,-0.93248,-0.19150,0.30628;
55.000,3.19409,2.33031,8.82227,0.39183,-0.47836,0.78590,-0.00438,0.85323,0.52152,-0.92003,-0.20779,0.33223;
55.000,3.15552,2.34117,8.95508,0.42205,-0.47203,0.77399,-0.00439,0.85268,0.52241,-0.90656,-0.22388,0.35780;
55.000,3.07812,2.35695,9.10156,0.45783,-0.46338,0.75873,-0.00437,0.85224,0.52313,-0.88903,-0.24282,0.38816;
55.000,3.00085,2.37273,9.24609,0.49289,-0.45398,0.74227,-0.00432,0.85181,0.52384,-0.87008,-0.26140,0.41788;
55.000,2.92358,2.38850,9.39062,0.52716,-0.44385,0.72464,-0.00424,0.85137,0.52455,-0.84976,-0.27959,0.44693;
55.000,2.84619,2.40428,9.53711,0.56060,-0.43300,0.70587,-0.00412,0.85093,0.52526,-0.82808,-0.29736,0.47525;
55.000,2.73010,2.42497,9.69531,0.59858,-0.41916,0.68265,-0.00398,0.85061,0.52578,-0.80105,-0.31743,0.50749;
55.000,2.61401,2.44566,9.85156,0.63526,-0.40440,0.65795,-0.00381,0.85029,0.52630,-0.77229,-0.33684,0.53862;
55.000,2.49780,2.46635,10.00977,0.67056,-0.38876,0.63184,-0.00361,0.84998,0.52681,-0.74185,-0.35553,0.56856;
55.000,2.38171,2.48705,10.16797,0.70440,-0.37226,0.60435,-0.00338,0.84967,0.52731,-0.70979,-0.37348,0.59725;
55.000,2.26562,2.50774,10.32422,0.73671,-0.35494,0.57556,-0.00313,0.84936,0.52780,-0.67620,-0.39064,0.62463;
55.000,2.14954,2.52843,10.48242,0.76743,-0.33684,0.54552,-0.00284,0.84907,0.52828,-0.64113,-0.40697,0.65064;
55.000,2.03174,2.54462,10.61328,0.79397,-0.31961,0.51717,-0.00258,0.84888,0.52857,-0.60795,-0.42101,0.67316;
55.000,1.91382,2.56081,10.74609,0.81908,-0.30179,0.48788,-0.00230,0.84871,0.52886,-0.57368,-0.43430,0.69446;
55.000,1.79602,2.57701,10.87891,0.84271,-0.28343,0.45772,-0.00201,0.84854,0.52913,-0.53836,-0.44683,0.71450;
55.000,1.67822,2.59320,11.00977,0.86482,-0.26455,0.42673,-0.00170,0.84837,0.52940,-0.50208,-0.45856,0.73324;
55.000,1.55859,2.60489,11.11523,0.88344,-0.24700,0.39815,-0.00145,0.84832,0.52948,-0.46854,-0.46834,0.74908;
55.000,1.43896,2.61659,11.22070,0.90077,-0.22908,0.36897,-0.00119,0.84827,0.52956,-0.43430,-0.47745,0.76382;
55.000,1.31934,2.62828,11.32617,0.91676,-0.21083,0.33926,-0.00092,0.84823,0.52963,-0.39943,-0.48586,0.77743;
55.000,1.19971,2.63997,11.43164,0.93141,-0.19227,0.30904,-0.00065,0.84819,0.52969,-0.36397,-0.49356,0.78989;
55.000,1.07837,2.64717,11.51172,0.94333,-0.17538,0.28174,-0.00046,0.84826,0.52958,-0.33187,-0.49970,0.80011;
55.000,0.95703,2.65437,11.58984,0.95414,-0.15829,0.25411,-0.00027,0.84833,0.52946,-0.29937,-0.50525,0.80938;
55.000,0.83569,2.66156,11.66797,0.96383,-0.14101,0.22617,-0.00009,0.84841,0.52934,-0.26653,-0.51021,0.81771;
55.000,0.71436,2.66876,11.74805,0.97239,-0.12358,0.19797,0.00009,0.84849,0.52922,-0.23338,-0.51458,0.82507;
55.000,0.59131,2.67146,11.80078,0.97897,-0.10804,0.17302,0.00018,0.84867,0.52893,-0.20398,-0.51778,0.83084;
55.000,0.46826,2.67415,11.85352,0.98467,-0.09241,0.14791,0.00026,0.84885,0.52864,-0.17441,-0.52050,0.83586;
55.000,0.34509,2.67685,11.90820,0.98948,-0.07671,0.12266,0.00032,0.84903,0.52835,-0.14468,-0.52275,0.84012;
55.000,0.22205,2.67953,11.96094,0.99339,-0.06095,0.09730,0.00038,0.84921,0.52806,-0.11481,-0.52453,0.84362;
55.000,0.09900,2.68224,12.01367,0.99639,-0.04513,0.07184,0.00042,0.84939,0.52776,-0.08484,-0.52583,0.84635;
55.000,-0.00146,2.68298,12.04883,0.99809,-0.03295,0.05226,0.00042,0.84957,0.52747,-0.06178,-0.52644,0.84796;
55.000,-0.10205,2.68373,12.08203,0.99925,-0.02075,0.03265,0.00041,0.84975,0.52719,-0.03868,-0.52678,0.84912;
55.000,-0.20251,2.68446,12.11719,0.99988,-0.00854,0.01302,0.00040,0.84993,0.52690,-0.01557,-0.52683,0.84983;
55.000,-0.30298,2.68521,12.15234,0.99997,0.00366,-0.00662,0.00037,0.85011,0.52661,0.00755,-0.52660,0.85008;
55.000,-0.38086,2.68401,12.16797,0.99972,0.01220,-0.02030,0.00031,0.85028,0.52634,0.02368,-0.52619,0.85003;
55.000,-0.45862,2.68279,12.18359,0.99921,0.02073,-0.03397,0.00024,0.85045,0.52606,0.03980,-0.52565,0.84977;
55.000,-0.53650,2.68158,12.19922,0.99844,0.02926,-0.04764,0.00016,0.85062,0.52578,0.05591,-0.52497,0.84928;
55.000,-0.62500,2.64043,12.11328,0.99670,0.04160,-0.06965,0.00088,0.85293,0.52203,0.08112,-0.52037,0.85008;
55.000,-0.71362,2.59926,12.02734,0.99433,0.05382,-0.09167,0.00149,0.85523,0.51825,0.10629,-0.51545,0.85030;
55.000,-0.80225,2.55811,11.94141,0.99133,0.06591,-0.11368,0.00198,0.85752,0.51445,0.13139,-0.51022,0.84995;
55.000,-0.89075,2.51695,11.85547,0.98769,0.07786,-0.13567,0.00237,0.85980,0.51063,0.15640,-0.50467,0.84903;
55.000,-0.98999,2.43584,11.66797,0.98172,0.09314,-0.16600,0.00311,0.86415,0.50323,0.19032,-0.49454,0.84806;
55.000,-1.08936,2.35474,11.48047,0.97458,0.10806,-0.19627,0.00355,0.86845,0.49577,0.22402,-0.48387,0.84598;
55.000,-1.18164,2.27867,11.30078,0.96662,0.12221,-0.22517,0.00379,0.87198,0.48953,0.25617,-0.47405,0.84241;
54.720,-1.27380,2.20262,11.11914,0.95761,0.13602,-0.25393,0.00380,0.87546,0.48327,0.28805,-0.46375,0.83784;
54.440,-1.36597,2.12656,10.93750,0.94754,0.14948,-0.28251,0.00356,0.87891,0.47698,0.31960,-0.45297,0.83227;
54.160,-1.45825,2.05049,10.75781,0.93644,0.16257,-0.31088,0.00309,0.88230,0.47068,0.35081,-0.44173,0.82572;
53.880,-1.52551,1.99428,10.62109,0.92724,0.17259,-0.33233,0.00274,0.88430,0.46691,0.37446,-0.43385,0.81948;
53.600,-1.59277,1.93806,10.48438,0.91744,0.18241,-0.35360,0.00229,0.88628,0.46314,0.39787,-0.42571,0.81269;
53.320,-1.66003,1.88185,10.34570,0.90705,0.19202,-0.37469,0.00173,0.88824,0.45937,0.42102,-0.41732,0.80535;
53.040,-1.72729,1.82564,10.20898,0.89607,0.20140,-0.39559,0.00105,0.89018,0.45561,0.44390,-0.40867,0.79745;
52.760,-1.77661,1.78423,10.10547,0.88750,0.20836,-0.41102,0.00055,0.89145,0.45311,0.46081,-0.40236,0.79105;
52.480,-1.82581,1.74283,10.00391,0.87860,0.21520,-0.42632,-0.00001,0.89272,0.45062,0.47756,-0.39591,0.78434;
52.200,-1.84729,1.73146,9.96484,0.87425,0.21887,-0.43334,-0.00003,0.89263,0.45079,0.48548,-0.39409,0.78039;
51.920,-1.86865,1.72011,9.92578,0.86983,0.22253,-0.44032,-0.00005,0.89254,0.45097,0.49336,-0.39224,0.77637;
51.640,-1.89014,1.70874,9.88867,0.86533,0.22617,-0.44727,-0.00007,0.89245,0.45114,0.50120,-0.39036,0.77228;
51.360,-1.91162,1.69737,9.84961,0.86077,0.22979,-0.45418,-0.00009,0.89236,0.45132,0.50900,-0.38844,0.76814;
51.080,-1.94946,1.68683,9.79883,0.85312,0.23582,-0.46537,-0.00014,0.89211,0.45181,0.52171,-0.38539,0.76111;
50.800,-1.98730,1.67628,9.74609,0.84528,0.24181,-0.47647,-0.00018,0.89186,0.45230,0.53432,-0.38224,0.75392;
50.520,-2.02502,1.66574,9.69531,0.83726,0.24775,-0.48745,-0.00022,0.89161,0.45279,0.54680,-0.37900,0.74657;
50.240,-2.06287,1.65520,9.64453,0.82906,0.25364,-0.49833,-0.00024,0.89136,0.45329,0.55917,-0.37568,0.73905;
49.960,-2.10059,1.64983,9.60352,0.82102,0.25932,-0.50861,-0.00028,0.89107,0.45388,0.57091,-0.37250,0.73165;
49.680,-2.13843,1.64445,9.56250,0.81281,0.26495,-0.51879,-0.00030,0.89076,0.45447,0.58253,-0.36924,0.72410;
49.400,-2.17627,1.63910,9.51953,0.80444,0.27054,-0.52886,-0.00031,0.89046,0.45505,0.59404,-0.36590,0.71641;
49.120,-2.21399,1.63373,9.47852,0.79590,0.27608,-0.53881,-0.00031,0.89016,0.45564,0.60542,-0.36248,0.70857;
48.840,-2.24365,1.63313,9.45312,0.78937,0.28027,-0.54621,-0.00031,0.88989,0.45617,0.61392,-0.35992,0.70254;
48.560,-2.27319,1.63252,9.42773,0.78274,0.28444,-0.55354,-0.00031,0.88962,0.45670,0.62234,-0.35731,0.69643;
48.280,-2.30493,1.63141,9.39648,0.77522,0.28886,-0.56179,-0.00026,0.88947,0.45699,0.63170,-0.35412,0.68961;
48.000,-2.33655,1.63029,9.36523,0.76757,0.29324,-0.56995,-0.00021,0.88932,0.45728,0.64096,-0.35088,0.68268;
48.187,-2.36816,1.62918,9.33398,0.75982,0.29758,-0.57803,-0.00015,0.88918,0.45756,0.65013,-0.34758,0.67566;
48.374,-2.39990,1.62807,9.30273,0.75196,0.30188,-0.58602,-0.00009,0.88903,0.45785,0.65921,-0.34423,0.66854;
48.560,-2.43579,1.62593,9.26172,0.74227,0.30665,-0.59582,0.00003,0.88913,0.45765,0.67011,-0.33972,0.65996;
48.747,-2.47168,1.62379,9.21875,0.73241,0.31136,-0.60550,0.00015,0.88924,0.45745,0.68086,-0.33513,0.65124;
48.934,-2.50745,1.62164,9.17578,0.72240,0.31600,-0.61504,0.00027,0.88934,0.45725,0.69147,-0.33048,0.64237;
49.121,-2.54333,1.61951,9.13477,0.71224,0.32057,-0.62446,0.00038,0.88944,0.45704,0.70194,-0.32576,0.63337;
49.307,-2.58130,1.61684,9.08789,0.70100,0.32531,-0.63464,0.00051,0.88967,0.45660,0.71316,-0.32040,0.62350;
49.494,-2.61938,1.61418,9.04102,0.68959,0.32995,-0.64467,0.00064,0.88990,0.45615,0.72420,-0.31496,0.61346;
49.681,-2.69043,1.62051,8.98242,0.67317,0.33592,-0.65879,0.00087,0.89051,0.45496,0.73949,-0.30684,0.59917;
49.868,-2.76147,1.62685,8.92383,0.65640,0.34171,-0.67259,0.00107,0.89112,0.45377,0.75441,-0.29858,0.58456;
50.055,-2.83264,1.63316,8.86523,0.63931,0.34730,-0.68605,0.00124,0.89172,0.45258,0.76895,-0.29019,0.56965;
50.241,-2.90369,1.63950,8.80664,0.62189,0.35271,-0.69918,0.00139,0.89233,0.45139,0.78310,-0.28168,0.55444;
50.428,-3.00793,1.65482,8.73828,0.59891,0.35909,-0.71579,0.00156,0.89331,0.44945,0.80081,-0.27029,0.53445;
50.615,-3.13818,1.68231,8.66016,0.57348,0.36538,-0.73322,0.00182,0.89446,0.44715,0.81921,-0.25777,0.51229;
50.802,-3.26831,1.70979,8.58008,0.54749,0.37128,-0.74994,0.00199,0.89560,0.44485,0.83681,-0.24504,0.48959;
50.989,-3.39856,1.73729,8.50000,0.52095,0.37677,-0.76593,0.00209,0.89675,0.44253,0.85358,-0.23214,0.46638;
51.175,-3.52881,1.76479,8.42188,0.49391,0.38184,-0.78119,0.00210,0.89789,0.44022,0.86951,-0.21907,0.44267;
51.362,-3.69312,1.81035,8.32422,0.46446,0.38660,-0.79675,0.00229,0.89915,0.43763,0.88559,-0.20508,0.41674;
51.549,-3.85742,1.85590,8.22852,0.43450,0.39089,-0.81143,0.00237,0.90042,0.43502,0.90067,-0.19094,0.39030;
51.736,-4.02185,1.90144,8.13281,0.40404,0.39469,-0.82521,0.00236,0.90167,0.43242,0.91474,-0.17666,0.36338;
51.922,-4.18616,1.94701,8.03516,0.37313,0.39801,-0.83807,0.00225,0.90292,0.42981,0.92778,-0.16226,0.33601;
52.109,-4.35095,1.99858,7.93359,0.34457,0.40064,-0.84898,0.00229,0.90400,0.42753,0.93876,-0.14926,0.31057;
52.296,-4.51587,2.05016,7.83203,0.31569,0.40286,-0.85910,0.00226,0.90507,0.42525,0.94886,-0.13618,0.28481;
52.483,-4.68066,2.10173,7.73047,0.28651,0.40468,-0.86842,0.00214,0.90614,0.42296,0.95808,-0.12304,0.25875;
52.712,-4.84546,2.15331,7.62891,0.25706,0.40609,-0.87693,0.00196,0.90721,0.42068,0.96639,-0.10986,0.23241;
52.940,-4.99512,2.20512,7.53320,0.23266,0.40698,-0.88331,0.00196,0.90804,0.41889,0.97256,-0.09919,0.21047;
53.169,-5.14465,2.25693,7.43750,0.20812,0.40760,-0.88913,0.00192,0.90886,0.41709,0.97810,-0.08851,0.18837;
53.398,-5.29419,2.30873,7.33984,0.18345,0.40794,-0.89439,0.00182,0.90968,0.41530,0.98303,-0.07782,0.16614;
53.627,-5.44385,2.36055,7.24414,0.15866,0.40802,-0.89908,0.00168,0.91050,0.41350,0.98733,-0.06712,0.14378;
53.855,-5.60120,2.41939,7.15430,0.13946,0.40778,-0.90237,0.00169,0.91117,0.41202,0.99023,-0.05898,0.12638;
54.084,-5.75854,2.47823,7.06250,0.12020,0.40739,-0.90531,0.00167,0.91184,0.41055,0.99275,-0.05086,0.10892;
54.313,-5.91589,2.53705,6.97266,0.10090,0.40683,-0.90791,0.00161,0.91250,0.40907,0.99490,-0.04274,0.09141;
54.542,-6.07324,2.59589,6.88281,0.08156,0.40612,-0.91017,0.00153,0.91316,0.40759,0.99667,-0.03463,0.07385;
54.771,-6.26135,2.66852,6.79883,0.06821,0.40523,-0.91167,0.00152,0.91375,0.40627,0.99767,-0.02910,0.06171;
55.125,-6.44946,2.74115,6.71484,0.05485,0.40427,-0.91299,0.00149,0.91434,0.40495,0.99849,-0.02357,0.04955;
55.479,-6.63745,2.81378,6.63086,0.04148,0.40323,-0.91416,0.00144,0.91492,0.40363,0.99914,-0.01806,0.03737;
55.833,-6.82556,2.88641,6.54688,0.02810,0.40212,-0.91516,0.00138,0.91550,0.40231,0.99960,-0.01257,0.02518;
56.187,-7.02905,2.96594,6.46680,0.01774,0.40098,-0.91591,0.00136,0.91605,0.40107,0.99984,-0.00836,0.01571;
56.541,-7.23254,3.04549,6.38477,0.00738,0.39980,-0.91657,0.00133,0.91659,0.39982,0.99997,-0.00417,0.00623;
56.895,-7.43616,3.12502,6.30469,-0.00299,0.39858,-0.91713,0.00128,0.91713,0.39858,0.99999,0.00002,-0.00325;
57.249,-7.63965,3.20456,6.22266,-0.01336,0.39731,-0.91759,0.00122,0.91767,0.39733,0.99991,0.00419,-0.01274;
57.604,-7.84314,3.28409,6.14258,-0.02372,0.39600,-0.91794,0.00114,0.91821,0.39609,0.99972,0.00834,-0.02223;
57.958,-8.06445,3.37117,6.06055,-0.03255,0.39467,-0.91825,0.00110,0.91875,0.39484,0.99947,0.01184,-0.03034;
58.312,-8.28589,3.45827,5.98047,-0.04137,0.39330,-0.91848,0.00105,0.91928,0.39360,0.99914,0.01532,-0.03845;
58.666,-8.50732,3.54536,5.89844,-0.05020,0.39190,-0.91864,0.00098,0.91981,0.39235,0.99874,0.01880,-0.04655;
59.020,-8.72864,3.63245,5.81641,-0.05902,0.39047,-0.91872,0.00090,0.92035,0.39111,0.99826,0.02225,-0.05467;
59.727,-8.96802,3.72710,5.73438,-0.06630,0.38905,-0.91883,0.00086,0.92087,0.38986,0.99780,0.02506,-0.06139;
60.434,-9.20728,3.82176,5.65039,-0.07358,0.38761,-0.91888,0.00081,0.92140,0.38861,0.99729,0.02785,-0.06811;
61.141,-9.46436,3.92397,5.56641,-0.07933,0.38620,-0.91900,0.00080,0.92193,0.38736,0.99685,0.02999,-0.07345;
61.848,-9.72156,4.02618,5.48242,-0.08508,0.38477,-0.91908,0.00078,0.92245,0.38611,0.99637,0.03213,-0.07878;
62.555,-9.97876,4.12840,5.39844,-0.09082,0.38333,-0.91913,0.00076,0.92297,0.38486,0.99587,0.03425,-0.08412;
63.262,-10.23584,4.23061,5.31445,-0.09656,0.38188,-0.91915,0.00073,0.92350,0.38361,0.99533,0.03637,-0.08945;
63.969,-10.51086,4.34038,5.23047,-0.10077,0.38048,-0.91928,0.00075,0.92402,0.38235,0.99491,0.03784,-0.09340;
64.675,-10.78589,4.45015,5.14453,-0.10499,0.37907,-0.91939,0.00076,0.92453,0.38110,0.99447,0.03931,-0.09735;
65.382,-11.06104,4.55994,5.05859,-0.10920,0.37765,-0.91949,0.00077,0.92505,0.37984,0.99402,0.04077,-0.10130;
66.089,-11.33606,4.66971,4.97461,-0.11340,0.37622,-0.91956,0.00077,0.92557,0.37859,0.99355,0.04223,-0.10525;
67.149,-11.59888,4.77806,4.91797,-0.11563,0.37511,-0.91974,0.00076,0.92598,0.37756,0.99329,0.04296,-0.10736;
68.209,-11.86182,4.88640,4.86328,-0.11786,0.37399,-0.91991,0.00075,0.92640,0.37654,0.99303,0.04369,-0.10947;
69.268,-12.12476,4.99475,4.80664,-0.12009,0.37288,-0.92008,0.00074,0.92682,0.37551,0.99276,0.04441,-0.11158;
70.328,-12.38757,5.10310,4.75000,-0.12232,0.37175,-0.92024,0.00073,0.92723,0.37448,0.99249,0.04514,-0.11369;
71.388,-12.63831,5.21004,4.72266,-0.12258,0.37095,-0.92053,0.00072,0.92755,0.37369,0.99246,0.04515,-0.11397;
72.448,-12.88904,5.31697,4.69336,-0.12283,0.37015,-0.92081,0.00071,0.92787,0.37290,0.99243,0.04515,-0.11424;
73.507,-13.12756,5.42247,4.69531,-0.12112,0.36967,-0.92123,0.00070,0.92810,0.37234,0.99264,0.04445,-0.11267;
74.567,-13.36621,5.52797,4.69531,-0.11940,0.36919,-0.92165,0.00070,0.92832,0.37178,0.99285,0.04375,-0.11110;
75.627,-13.60474,5.63348,4.69531,-0.11768,0.36871,-0.92206,0.00070,0.92855,0.37121,0.99305,0.04304,-0.10953;
76.686,-13.84326,5.73898,4.69727,-0.11596,0.36823,-0.92248,0.00070,0.92877,0.37065,0.99325,0.04234,-0.10796;
77.746,-14.06970,5.84306,4.72656,-0.11227,0.36806,-0.92300,0.00070,0.92890,0.37032,0.99368,0.04093,-0.10455;
78.806,-14.29614,5.94716,4.75781,-0.10857,0.36788,-0.92351,0.00071,0.92903,0.37000,0.99409,0.03952,-0.10113;
79.865,-14.52246,6.05124,4.78711,-0.10488,0.36770,-0.92401,0.00072,0.92916,0.36967,0.99448,0.03811,-0.09771;
80.925,-14.74890,6.15533,4.81836,-0.10118,0.36751,-0.92450,0.00073,0.92929,0.36934,0.99487,0.03669,-0.09429;
81.985,-14.97534,6.25941,4.84766,-0.09748,0.36732,-0.92497,0.00074,0.92942,0.36901,0.99524,0.03528,-0.09087;
83.045,-15.18994,6.36063,4.89453,-0.09265,0.36731,-0.92547,0.00076,0.92950,0.36883,0.99570,0.03347,-0.08640;
84.104,-15.40466,6.46184,4.94141,-0.08782,0.36729,-0.92595,0.00078,0.92957,0.36865,0.99614,0.03166,-0.08192;
85.164,-15.61938,6.56306,4.98633,-0.08299,0.36726,-0.92641,0.00079,0.92964,0.36847,0.99655,0.02984,-0.07745;
86.224,-15.83398,6.66428,5.03320,-0.07816,0.36722,-0.92684,0.00081,0.92971,0.36829,0.99694,0.02803,-0.07297;
87.283,-16.03687,6.76262,5.09570,-0.07220,0.36735,-0.92728,0.00084,0.92972,0.36826,0.99739,0.02581,-0.06743;
88.343,-16.23987,6.86096,5.15820,-0.06623,0.36747,-0.92767,0.00086,0.92974,0.36823,0.99780,0.02359,-0.06189;
89.403,-16.43115,6.95644,5.23828,-0.05914,0.36775,-0.92804,0.00088,0.92969,0.36834,0.99825,0.02096,-0.05530;
90.463,-16.62231,7.05193,5.31836,-0.05204,0.36800,-0.92837,0.00091,0.92964,0.36846,0.99864,0.01833,-0.04871;
91.522,-16.81348,7.14742,5.39844,-0.04494,0.36824,-0.92864,0.00093,0.92960,0.36857,0.99899,0.01570,-0.04212;
92.582,-17.00476,7.24289,5.47852,-0.03783,0.36846,-0.92887,0.00095,0.92955,0.36869,0.99928,0.01306,-0.03552;
93.642,-17.18420,7.33549,5.57422,-0.02960,0.36882,-0.92903,0.00097,0.92945,0.36895,0.99956,0.01002,-0.02787;
94.701,-17.36377,7.42812,5.67188,-0.02136,0.36915,-0.92912,0.00099,0.92934,0.36922,0.99977,0.00697,-0.02021;
95.761,-17.54321,7.52072,5.76758,-0.01312,0.36946,-0.92915,0.00100,0.92924,0.36948,0.99991,0.00392,-0.01256;
96.821,-17.72278,7.61334,5.86523,-0.00488,0.36975,-0.92912,0.00101,0.92913,0.36975,0.99999,0.00086,-0.00491;
97.881,-17.90222,7.70595,5.96094,0.00336,0.37001,-0.92902,0.00102,0.92903,0.37001,0.99999,-0.00220,0.00275;
98.940,-18.10547,7.81792,6.12109,0.01641,0.37061,-0.92864,0.00102,0.92876,0.37068,0.99986,-0.00703,0.01486;
100.000,-18.30884,7.92989,6.28125,0.02944,0.37116,-0.92810,0.00101,0.92849,0.37135,0.99957,-0.01187,0.02697;
102.222,-18.51221,8.04184,6.44336,0.04248,0.37164,-0.92741,0.00098,0.92823,0.37201,0.99910,-0.01671,0.03906;
104.444,-18.71545,8.15381,6.60352,0.05550,0.37205,-0.92655,0.00095,0.92796,0.37268,0.99846,-0.02157,0.05115;
106.667,-18.94250,8.28513,6.82812,0.07331,0.37268,-0.92506,0.00088,0.92753,0.37374,0.99731,-0.02821,0.06767;
108.889,-19.16968,8.41644,7.05273,0.09109,0.37318,-0.92327,0.00078,0.92710,0.37481,0.99584,-0.03486,0.08416;
111.111,-19.39673,8.54774,7.27734,0.10885,0.37357,-0.92119,0.00067,0.92667,0.37587,0.99406,-0.04153,0.10062;
113.333,-19.62390,8.67906,7.50195,0.12657,0.37383,-0.91882,0.00053,0.92624,0.37693,0.99196,-0.04820,0.11704;
115.556,-19.85095,8.81038,7.72656,0.14425,0.37398,-0.91615,0.00037,0.92581,0.37798,0.98954,-0.05487,0.13341;
117.778,-19.92188,8.85143,7.79688,0.14977,0.37400,-0.91526,0.00032,0.92568,0.37831,0.98872,-0.05695,0.13852;
120.000,-19.99292,8.89246,7.86719,0.15528,0.37401,-0.91433,0.00027,0.92554,0.37864,0.98787,-0.05904,0.14362;
120.000,-20.06396,8.93349,7.93750,0.16078,0.37401,-0.91338,0.00021,0.92541,0.37897,0.98699,-0.06112,0.14871;
120.000,-20.13489,8.97453,8.00781,0.16628,0.37399,-0.91240,0.00015,0.92527,0.37930,0.98608,-0.06321,0.15380]], "[^;]+") do
			local n = {}
			for value in string.gmatch(entry, "[^,%s]+") do
				table.insert(n, tonumber(value))
			end
			table.insert(cameraFrames, { fov = n[1], cframe = CFrame.new(table.unpack(n, 2, 13)) })
		end
		return cameraFrames
	end

	local atomsTemplate
	local function loadAtoms()
		if not atomsTemplate then
			atomsTemplate = game:GetObjects(getcustomasset(fetch("Atoms.rbxm")))[1]
			assert(atomsTemplate and atomsTemplate:FindFirstChild("sphere"), "Atoms.rbxm has no sphere")
		end
		return atomsTemplate
	end

	local function burstAt(cframe, scale, halve)
		local burst = assets.Explosion2:Clone()
		burst:PivotTo(cframe)
		burst:ScaleTo(scale)
		burst.Parent = Thrown
		Debris:AddItem(burst, 4)
		emitters(burst, function(d)
			local count = d:GetAttribute("EmitCount") or 1
			emit(d, if halve and count > 2 then count / 2 else count)
		end)
	end

	local function playCutscene(target, alive)
		local data = cameraData()
		local atoms = loadAtoms():Clone()
		local sphere, swords = atoms.sphere, atoms.blade
		if sphere.Position.Y < 2000 then
			atoms:PivotTo(atoms:GetPivot() + Vector3.new(0, 5000, 0))
		end
		atoms.Parent = Thrown

		local model = sphere.Model
		local atom = model.atom
		local core = atom.root

		local camera = workspace.CurrentCamera
		local oldType, oldSubject, oldFov = camera.CameraType, camera.CameraSubject, camera.FieldOfView
		local connection

		local function glows(fn)
			for _, d in atom:GetDescendants() do
				if d.Name == "glow" or d.Name == "glowtwo" or d.Name == "glowthree" then fn(d) end
			end
		end
		local function core_color(color)
			for _, d in atom:GetDescendants() do
				if d:IsA("Decal") and d.Parent.Name == "hollow" and d.Name == "color" then d.Color3 = color end
			end
		end

		local function run()
			camera.CameraType = Enum.CameraType.Scriptable

			local torso = target:FindFirstChild("Torso") or target:FindFirstChild("UpperTorso") or target:FindFirstChild("HumanoidRootPart")
			local from, to = camera.CFrame, torso.Position
			local goal = CFrame.new(to, to + CFrame.new(from.Position, to).LookVector * ((to - from.Position).Magnitude + 15))
			TweenService:Create(camera, TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.InOut), { FieldOfView = 15, CFrame = goal }):Play()

			core.PointLight.Range = 0
			core_color(Color3.fromRGB(165, 74, 74))
			glows(function(d)
				d.Transparency = 1
				d.Color3 = Color3.fromRGB(750, 200, 0)
				if d.Name ~= "glow" then d.Color3 = d.Parent.color.Color3 end
			end)
			for _, d in model:GetChildren() do
				if d:IsA("Part") then d.Transparency = 0 end
			end
			task.wait(0.43)
			if not alive() then return end

			local function animate(controller, id)
				local animation = Instance.new("Animation")
				animation.AnimationId = "rbxassetid://" .. id
				local loaded, err = pcall(function()
					controller:LoadAnimation(animation):Play()
				end)
				if not loaded then warn("[Atomic] atom animation " .. id .. ": " .. tostring(err)) end
			end
			animate(swords.AnimationController, "16050032822")
			animate(atom.AnimationController, "16050052625")
			camera.FieldOfView = 120

			local frame, elapsed, finished = 0, 0, false
			local done = {}
			local function at(moment, fn)
				if not done[moment] and elapsed >= moment then
					done[moment] = true
					task.spawn(safe, "atomic cutscene " .. moment, fn)
				end
			end

			local function shatter()
				for _, part in { core, atom.Top, atom.Bottom } do
					burstAt(part.CFrame, 0.25)
					task.wait(0.05)
				end
				task.wait(0.2)
				local origin = (sphere.CFrame * EXPLOSION_OFFSET).Position
				local all, some, count = {}, {}, 1
				for _, part in model:GetChildren() do
					if not part:IsA("Part") then continue end
					if (part.Position - origin).Magnitude <= (core.Position - origin).Magnitude then
						if count % 3 == 0 then table.insert(some, part) end
						count += 1
					end
					table.insert(all, part)
				end
				table.sort(all, function(x, y) return (x.Position - origin).Magnitude < (y.Position - origin).Magnitude end)
				table.sort(some, function(x, y) return (x.Position - core.Position).Magnitude < (y.Position - core.Position).Magnitude end)
				local stop = false
				task.spawn(function()
					for _, part in all do
						if stop or not alive() then break end
						part.Transparency = 1
						task.wait()
					end
				end)
				for _, part in some do
					if not alive() then break end
					burstAt(part.CFrame, rnum(0.5, 0.9), true)
					part.Transparency = 1
					task.wait(rnum(0.02, 0.05))
				end
				stop = true
			end

			connection = RunService.RenderStepped:Connect(function(dt)
				frame += dt * 60
				elapsed += dt
				local key = data[math.ceil(frame)]
				if not key or not alive() or elapsed > 15 then
					finished = true
					connection:Disconnect()
					return
				end

				at(0.7, function()
					TweenService:Create(core.PointLight, TweenInfo.new(2, Enum.EasingStyle.Quad), { Range = 30 }):Play()
				end)
				at(1.65, function() impactFrames("ImpactFrame") end)
				at(2.61, function()
					emit(core.Attachment.Shards, 14)
					emit(core.Attachment.specs, 10)
					core_color(Color3.fromRGB(98, 43, 43))
					glows(function(d)
						d.Transparency = if d.Name == "glow" then 0 else 0.99
						d.Color3 = Color3.fromRGB(750, 200, 0)
					end)
				end)
				at(2.86, function()
					for _, d in atom:GetDescendants() do
						if d:IsA("Decal") and d.Parent.Name == "hollow" and d.Name == "glowthree" then
							d.Color3, d.Transparency = d.Parent.color.Color3, 0
							TweenService:Create(d, TweenInfo.new(1.15, Enum.EasingStyle.Quad), { Color3 = Color3.fromRGB(750, 200, 0) }):Play()
						end
					end
					task.wait(0.7)
					shatter()
				end)
				at(3.574, function() impactFrames("ImpactFrame2") end)
				at(4.2, function() burstAt(sphere.CFrame * EXPLOSION_OFFSET * CFrame.new(0, 0, -8), 1) end)

				camera.CameraType = Enum.CameraType.Scriptable
				if key.fov then camera.FieldOfView = key.fov end
				local shot = sphere.CFrame * key.cframe
				if elapsed < 0.3 then
					camera.CFrame = shot
				else
					camera.CFrame = camera.CFrame:Lerp(shot, if elapsed > 1.8 then 0.9 else 0.25)
				end
			end)
			while not finished do
				task.wait()
			end
		end

		local ok, err = xpcall(run, debug.traceback)

		if connection then connection:Disconnect() end
		camera.CameraType, camera.FieldOfView = oldType, oldFov
		if oldSubject and oldSubject.Parent then
			camera.CameraSubject = oldSubject
		else
			local now = LocalPlayer.Character
			camera.CameraSubject = now and now:FindFirstChildOfClass("Humanoid")
		end
		Debris:AddItem(atoms, 3)
		if not ok then warn("[Atomic] cutscene: " .. tostring(err)) end
	end

	local function equipKatana(char, list)
		local torso, arm = char:FindFirstChild("Torso"), char:FindFirstChild("Right Arm")
		assert(torso and arm, "needs an R6 rig")
		local old = char:FindFirstChild("#KATANAWEAPON")
		if old and old:FindFirstChild("Cube.001") then
			local blade = old:FindFirstChild("Cube.001")
			return blade, old:FindFirstChild("WeaponHold") or blade, old:FindFirstChild("Main") or blade, old
		end

		local resources = game:GetService("ReplicatedStorage"):FindFirstChild("Resources")
		local gameSheath = resources and resources:FindFirstChild("BladeSheathe")
		local katana, sheathModel

		local function piece(model, name, size, color, material, offset, base)
			local p = Instance.new("Part")
			p.Name, p.Size, p.Color, p.Material = name, size, color, material
			p.CFrame = if base then base.CFrame * offset else arm.CFrame
			p.Parent = model
			if base then
				local weld = Instance.new("Weld")
				weld.Part0, weld.Part1, weld.C0 = base, p, offset
				weld.Parent = p
			end
			return p
		end

		local loaded, realBlade = pcall(function()
			return game:GetObjects(getcustomasset(fetch("Katanaweapon.rbxm")))[1]
		end)
		if not (loaded and realBlade and realBlade:FindFirstChild("WeaponHold", true)) then
			warn("[Atomic] Katanaweapon.rbxm: " .. tostring(realBlade))
			realBlade = nil
		end

		do
			local black, steel = Color3.fromRGB(20, 20, 22), Color3.fromRGB(205, 210, 220)
			katana, sheathModel = realBlade or Instance.new("Model"), Instance.new("Model")
			if not realBlade then
			local handle = piece(katana, "WeaponHold", Vector3.new(0.18, 1.1, 0.22), black, Enum.Material.Fabric)
			piece(katana, "Guard", Vector3.new(0.45, 0.1, 0.55), Color3.fromRGB(170, 135, 60), Enum.Material.Metal, CFrame.new(0, 0.6, 0), handle)
			piece(katana, "Cube.001", Vector3.new(0.08, 3.4, 0.24), steel, Enum.Material.Metal, CFrame.new(0, 2.35, 0), handle)
			end
			local main = piece(sheathModel, "Main", Vector3.new(0.2, 0.3, 0.34), Color3.fromRGB(150, 25, 30), Enum.Material.SmoothPlastic)
			piece(sheathModel, "Sheath", Vector3.new(0.16, 3.5, 0.3), black, Enum.Material.SmoothPlastic, CFrame.new(0, 1.7, 0), main)
			if gameSheath then
				sheathModel:Destroy()
				sheathModel = gameSheath:Clone()
			end
		end
		katana.Name, sheathModel.Name = "#KATANAWEAPON", "#KATANASHEATH"

		for _, model in { katana, sheathModel } do
			table.insert(list, model)
			for _, d in model:GetDescendants() do
				if d:IsA("BasePart") then
					d.Anchored, d.CanCollide, d.CanQuery, d.CanTouch, d.Massless = false, false, false, false, true
				end
			end
		end

		local handle = katana:FindFirstChild("WeaponHold", true)
		local main = sheathModel:FindFirstChild("Main", true)

		local sheathMotor = Instance.new("Motor6D")
		sheathMotor.Name = "Main"
		sheathMotor.Part0, sheathMotor.Part1 = torso, main
		sheathMotor.C0 = CFrame.new(-1.0186, -1.3852, 1.179, 0, 0, 1, 1, 0, 0, 0, 1, 0)
		sheathMotor.Parent = torso
		table.insert(list, sheathMotor)

		local handMotor = Instance.new("Motor6D")
		handMotor.Name = "WeaponHold"
		handMotor.Part0, handMotor.Part1 = arm, handle
		handMotor.C0 = CFrame.new(0.0029, -1.0268, -0.0127, 0, 0, 1, -1, 0, 0, 0, -1, 0)
		handMotor.Parent = arm
		table.insert(list, handMotor)

		katana.Parent, sheathModel.Parent = char, char
		return katana:FindFirstChild("Cube.001", true), handle, main, katana
	end

	local function windup(char, root, list, alive)
		local put = spawner(list)
		local blade, handle, sheath, katana = equipKatana(char, list)
		local function feet()
			return root.CFrame * CFrame.new(0, -root.Size.Y * 1.5, 0)
		end
		local function later(seconds, fn)
			task.delay(seconds, function()
				if alive() then safe("atomic windup", fn) end
			end)
		end
		local function windRing(scale, gap, count)
			for _ = 1, count do
				if not alive() then return end
				local wind = put("ItsWindTime", nil, scale)
				playMesh(wind, feet() * CFrame.Angles(0, rnum(0, math.pi * 2), 0), TweenInfo.new(0.7, Enum.EasingStyle.Sine), 1, 1)
				task.wait(gap)
			end
		end
		local function weldOn(object, target, c0)
			if not (object and target) then return end
			local part = if object:IsA("Model") then object.PrimaryPart else object
			for _, d in object:GetDescendants() do
				if d:IsA("BasePart") then d.Anchored, d.Massless = false, true end
			end
			if object:IsA("BasePart") then object.Anchored, object.Massless = false, true end
			local weld = Instance.new("Weld")
			weld.Part0, weld.Part1, weld.C0 = part, target, c0
			part.CFrame = target.CFrame * c0:Inverse()
			weld.Parent = part
			object.Parent = Thrown
			object:SetAttribute("Worn", true)
		end

		later(0.7, function()
			local ignition = put("IgnitionV2", sheath.CFrame * CFrame.new(0, -0.5, 0))
			task.spawn(function()
				local start = os.clock()
				while ignition.Parent and alive() and os.clock() - start < 10 do
					ignition:PivotTo(sheath.CFrame * CFrame.new(0, -0.5, 0))
					RunService.RenderStepped:Wait()
				end
			end)
			emitters(ignition, function(d)
				if d.Parent.Name == "On" then d:SetAttribute("EmitDuration", 3) end
			end)
			playAttachment(ignition)

			local size = Instance.new("NumberValue")
			table.insert(list, size)
			size.Changed:Connect(function(value)
				if ignition.Parent then ignition:ScaleTo(value) end
			end)
			size.Value = 0.5
			later(0.1, function() windRing(0.6, 0.2, 5) end)

			for index = 1, 3 do
				if not alive() then return end
				CamShake(index * 2, 0.4)
				local floor = put("FloorNew", feet(), index * 0.3)
				lifetime(floor, 0.9)
				size.Value += 0.9
				playAttachment(floor)
				local ring = put("SmokeRing", feet(), index * 0.3)
				playAttachment(ring)
				lifetime(ring, 0.3)
				task.wait(0.4)
			end

			later(0.3, function()
				emitters(ignition, function(d)
					if d.Name == "Blacker" and d.Parent.Name == "WW" then d:Destroy() else d.Enabled = false end
				end)
				task.wait(0.2)
				if not alive() then return end
				local begin = put("Begin3", nil, 2)
				weldOn(begin, blade, CFrame.new(0, 1.3, 0))
				playAttachment(begin)
			end)

			later(0.5, function()
				playMesh(put("Wind2", nil, 1.2), root.CFrame * CFrame.Angles(0, rnum(0, math.pi * 2), 0), TweenInfo.new(0.2, Enum.EasingStyle.Sine), 0.7)
				playMesh(put("BigWind", nil, 0.3), root.CFrame * CFrame.Angles(math.pi, rnum(0, math.pi * 2), 0), TweenInfo.new(0.35, Enum.EasingStyle.Sine), 0.7)
				task.spawn(function()
					for index = 1, 3 do
						if not alive() then return end
						local up = root.CFrame * CFrame.new(0, index, 0)
						playAttachment(put("NewSmokey", up, index * 0.7))
						playAttachment(put("NewSmokey", up * CFrame.Angles(math.pi / 2, 0, 0), index * 0.7))
						task.wait(0.05)
					end
					playAttachment(put("SmokeArea", feet(), 4))
				end)
				local floor = put("Floor", feet(), 3)
				playAttachment(floor)
				emitters(floor, function(d) d.Enabled = true end)
				task.wait(0.1)
				for _ = 1, 3 do
					if not alive() then return end
					local anchor = root.CFrame * CFrame.new(0, rnum(0, 0.5), 0)
						* CFrame.Angles(rnum(0, math.pi * 2), rnum(0, math.pi * 2), rnum(0, math.pi * 2))
					playMesh(put("WindTime", nil, rnum(0.5, 0.8)), anchor, TweenInfo.new(rnum(0.3, 0.5), Enum.EasingStyle.Sine), 0.9)
				end
				task.wait(0.1)
				emitters(floor, function(d) d.Enabled = false end)
			end)

			task.wait(0.8)
			if not alive() then return end

			later(0.1, function()
				local turn = CFrame.Angles(0, 0, math.pi / 2)
				local glint, ray, rayey = put("SwordWeld2"), put("Ray2"), put("Rayey")
				weldOn(glint, blade, turn)
				weldOn(ray, blade, turn)
				weldOn(rayey, blade, turn)
				task.wait(0.65)
				emitters(glint, function(d) d.Enabled = false end)
				emitters(rayey, function(d) d.Enabled = false end)
				playAttachment(glint)
			end)

			task.spawn(safe, "atomic red blade", function()
				local hidden = {}
				for _, d in katana:GetDescendants() do
					if d:IsA("BasePart") then
						hidden[d] = d.Transparency
						d.Transparency = 1
					end
				end
				local red = put("Red")
				weldOn(red, handle, CFrame.new(0.08, -2.27, 0))
				local decal, frames = red:FindFirstChild("Decal"), red:FindFirstChild("Folder")
				if decal and frames then
					local start = os.clock()
					while os.clock() - start < 1.2 and red.Parent do
						local frame = frames:FindFirstChild(tostring(math.floor((os.clock() - start) * 100 / 3) % 16 * 3 + 1))
						if frame then decal.Texture = frame.Texture end
						task.wait()
					end
				end
				red:Destroy()
				for part, transparency in hidden do
					part.Transparency = transparency
				end
			end)

			TweenService:Create(size, TweenInfo.new(0.3, Enum.EasingStyle.Sine), { Value = 3.5 }):Play()
		end)

		later(3.7, function()
			impactFrames("ImpactFrame")
			playAttachment(put("PreSlash", root.CFrame * CFrame.new(0, 0, -8)))
			task.spawn(windRing, 2, 0.05, 5)
			playAttachment(put("FloorNew", feet(), 1.5))
		end)
	end

	local function cast()
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if busy or not hum or hum.Health <= 0 or not hum.RootPart then return end
		busy = true

		local restore, controller, speed, jump, jumpHeight
		local list = {}
		local finished = false

		local function alive()
			return not finished and LocalPlayer.Character == char and char.Parent ~= nil and hum.Health > 0
		end
		local function unlock()
			if speed then
				hum.WalkSpeed, hum.JumpPower, hum.JumpHeight = speed, jump, jumpHeight
				speed = nil
			end
		end
		local function finish()
			if finished then return end
			finished = true
			unlock()
			if controller then controller:Stop() end
			for _, object in list do
				if typeof(object) == "Instance" and (object:IsA("Motor6D") or object.Name:find("#KATANA") or object:GetAttribute("Worn")) then
					object:Destroy()
				end
			end
			if restore then restore() end
			busy = false
		end

		local ok, err = pcall(function()
			prepare()
			local key = assert(getgenv().Key, "run the keyframe player first")

			local rig = char
			if hum.RigType ~= Enum.HumanoidRigType.R6 then
				rig, restore = makeR6(char)
			end
			local root = rig:FindFirstChild("HumanoidRootPart")

			speed, jump, jumpHeight = hum.WalkSpeed, hum.JumpPower, hum.JumpHeight
			hum.WalkSpeed, hum.JumpPower, hum.JumpHeight = 0, 0, 0

			windup(rig, root, list, alive)
			controller = key(animPath, 1, "smooth", false, "", rig)
			assert(controller, "katana animation did not load")

			task.delay(IMPACT_DELAY, function()
				if not alive() then return end
				safe("atomic finisher", function()
					local target = cutsceneTarget(char, root)
					if target then
						safe("atomic cutscene", function() playCutscene(target, alive) end)
						if not alive() then return end
					end
					if not replicate({ Effect = "AtomicSlash Effects", Character = rig, Explode = true }) then
						explode(root, rig, list)
					end
					task.delay(1.5, finish)
				end)
				task.delay(10, finish)
			end)

			task.spawn(function()
				while alive() do
					task.wait(0.2)
				end
				finish()
			end)
		end)

		if not ok then
			warn("[Atomic] " .. tostring(err))
			finish()
		end
	end

	return function()
		local tool = Instance.new("Tool")
		tool.Name = "Atomic Slash"
		tool.RequiresHandle = false
		tool.CanBeDropped = false
		tool.Parent = LocalPlayer:WaitForChild("Backpack")
		tool.Activated:Connect(cast)
	end
end
local giveAtomicTool = setupAtomicSlash()

local function setupIronOnslaught()
	local folder, hooks, anims, effects
	local SNAP_DISTANCE = 20
	local CREEP_TIME = 0.5
	local CREEP_SPEED = 10
	local DASH_RANGE = 45
	local DASH_WIDTH = 10
	local loaded = {}
	local camTrack

	local PATCHES = {
		FX = {
			{ "local v_u_214 = v207:LoadAnimation(v213)", "local v_u_214 = __camTrack(v194) or v207:LoadAnimation(v213)" },
			{ "local v217 = v211:LoadAnimation(v216)", "local v217 = __camTrack(v195) or v211:LoadAnimation(v216)" },
			{ "local v235 = v226 * v_u_206.C0", "if type(v_u_214) == \"table\" then v_u_214:apply(v_u_206) end\n\t\tif type(v_u_215) == \"table\" then v_u_215:apply(v_u_210) end\n\t\tlocal v235 = v226 * v_u_206.C0" },
		},
		TimeUtils = {
			{ "\t\t\t\t\tcontinue\n\t\t\t\tend\n\t\t\t\treturn false", "\t\t\t\t\treturn nil\n\t\t\t\tend\n\t\t\t\treturn false" },
		},
		LoopService = {
			{ "\t\tv_u_6 = v_u_6 + 1\n", "\t\trepeat\n\t\tv_u_6 = v_u_6 + 1\n" },
			{ "\t\tif not v_u_9.LoopDone then\n\t\t\tbreak\n\t\tend\n", "\t\tuntil v_u_9.LoopDone\n" },
		},
		Highlight = {
			{ "local v55 = 0\n", "local v55 = 0\n\t\t\twhile true do\n" },
			{ "\t\t\t\t\t\tv_u_52:Destroy()\n\t\t\t\t\t\treturn\n\t\t\t\t\tend\n\t\t\t\tend\n\t\t\tend\n", "\t\t\t\t\t\tv_u_52:Destroy()\n\t\t\t\t\t\treturn\n\t\t\t\t\tend\n\t\t\t\tend\n\t\t\tend\n\t\t\tbreak\n\t\t\tend\n" },
			{ "\t\t\tif v_u_69.Parent ~= nil and v_u_66", "\t\t\twhile true do\n\t\t\tif v_u_69.Parent ~= nil and v_u_66" },
			{ "\t\t\tif v_u_69.Parent ~= nil then\n\t\t\t\tv_u_69:Destroy()", "\t\t\tbreak\n\t\t\tend\n\t\t\tif v_u_69.Parent ~= nil then\n\t\t\t\tv_u_69:Destroy()" },
		},
	}

	local function load(module)
		if typeof(module) ~= "Instance" or not module:IsDescendantOf(folder.Parent) then
			return require(module)
		end
		if loaded[module] ~= nil then return loaded[module] end
		local source
		for _, read in {
			function() return module.Source end,
			function() return getscriptsource(module) end,
		} do
			local ok, text = withIdentity(8, read)
			if ok and type(text) == "string" and #text > 0 then
				source = text
				break
			end
		end
		if not source then
			local result = req(module)
			loaded[module] = result
			return result
		end
		source = source:gsub("(%-%- name: [%w_%.:]+) end%f[^%w_]", "%1\nend")
		for _, patch in PATCHES[module.Name] or {} do
			local first, last = source:find(patch[1], 1, true)
			if first then
				source = source:sub(1, first - 1) .. patch[2] .. source:sub(last + 1)
			end
		end
		pcall(writefile, "ufw_src_" .. module.Name .. ".lua", source)
		local chunk, err = loadstring(source, "=" .. module.Name)
		assert(chunk, err)
		setfenv(chunk, setmetatable({ script = module, require = load, __camTrack = function(id) return camTrack(id) end }, { __index = getfenv() }))
		local result = chunk()
		loaded[module] = result
		return result
	end

	local function ensure(parent, name)
		local child = parent:FindFirstChild(name)
		if not child then
			child = Instance.new("Folder")
			child.Name, child.Parent = name, parent
		end
		return child
	end

	local function prepare()
		if effects then return end
		for _, name in { "Map", "Live", "Thrown", "Cutscenes" } do
			ensure(workspace, name)
		end
		if not folder then
			local resources = ensure(game:GetService("ReplicatedStorage"), "Resources")
			folder = resources:FindFirstChild("Shinji")
			if not folder then
				folder = game:GetObjects(getcustomasset(fetch("shinji.rbxm")))[1]
				assert(folder and folder:FindFirstChild("Effects"), "shinji.rbxm has no Effects folder")
				folder.Parent = resources
			end
		end
		hooks = load(folder.ClientHooks)
		anims = load(folder.Animations)
		effects = load(folder.Effects.IronOnslaught)
	end

	local function fire(name, data)
		local handler = effects[name]
		if handler then
			task.spawn(safe, "iron " .. name, function() handler(data) end)
		else
			warn("[Iron] no effect called " .. name)
		end
	end

	local clipFiles = {}
	local function clipSource(name)
		if clipFiles[name] then return clipFiles[name] end
		local ok, result = pcall(function()
			local path = "ufw_beta_Shinji_" .. name .. ".rbxm"
			if not isfile(path) then
				local body = game:HttpGet(BETA .. "Shinji/Shinji%20" .. name .. ".rbxm")
				assert(#body > 1000, "bad download")
				writefile(path, body)
			end
			return game:GetObjects(getcustomasset(path))[1]
		end)
		if ok and result then
			clipFiles[name] = result
			return result
		end
		warn("[Iron] no file for " .. name .. ", trying the asset id: " .. tostring(result))
		return "rbxassetid://" .. anims[name]
	end

	local CAMERA_FILES = { "IronOnslaughStartupCamera", "IronOnslaughtCam", "IronOnslaughtFOV" }

	function camTrack(id)
		local name
		for _, candidate in CAMERA_FILES do
			if anims[candidate] == tonumber(id) then name = candidate end
		end
		local sequence = name and clipSource(name)
		if typeof(sequence) ~= "Instance" then return nil end
		if not sequence:IsA("KeyframeSequence") then
			sequence = sequence:FindFirstChildWhichIsA("KeyframeSequence", true)
		end
		if not sequence then return nil end

		local keys, markers, length = {}, {}, 0
		local frames = sequence:GetKeyframes()
		table.sort(frames, function(a, b) return a.Time < b.Time end)
		for _, frame in frames do
			length = math.max(length, frame.Time)
			for _, marker in frame:GetMarkers() do
				table.insert(markers, { time = frame.Time, name = marker.Name })
			end
			for _, pose in frame:GetDescendants() do
				if pose:IsA("Pose") and pose.Name == "Camera" and pose.Weight > 0 then
					table.insert(keys, { time = frame.Time, cframe = pose.CFrame, constant = pose.EasingStyle.Name == "Constant" })
				end
			end
		end
		if #keys == 0 then return nil end

		local start, stopped, events, index = nil, false, {}, 1
		local track = {}
		local done, finished = Instance.new("BindableEvent"), false
		local function finish()
			if finished then return end
			finished = true
			done:Fire()
		end
		local function elapsed()
			return start and math.min(os.clock() - start, length) or 0
		end
		function track:Play()
			start = os.clock()
			task.delay(length, finish)
			for _, marker in markers do
				task.delay(marker.time, function()
					if not stopped and events[marker.name] then events[marker.name]:Fire() end
				end)
			end
		end
		function track:Stop()
			stopped = true
			finish()
		end
		function track:GetMarkerReachedSignal(marker)
			events[marker] = events[marker] or Instance.new("BindableEvent")
			return events[marker].Event
		end
		function track:apply(joint)
			if not joint then return end
			local now = elapsed()
			while keys[index + 1] and keys[index + 1].time <= now do index += 1 end
			local current, upcoming = keys[index], keys[index + 1]
			local cframe = current.cframe
			if upcoming and not current.constant and now > current.time then
				cframe = cframe:Lerp(upcoming.cframe, (now - current.time) / (upcoming.time - current.time))
			end
			joint.Transform = cframe
		end
		return setmetatable(track, { __index = function(_, key)
			if key == "Stopped" or key == "Ended" then return done.Event end
			if key == "Length" then return length end
			if key == "TimePosition" then return elapsed() end
			if key == "IsPlaying" then return start ~= nil and not stopped and os.clock() - start < length end
			return nil
		end })
	end

	local MARKERS = {
		IronOnslaughtStartup1 = { Walk = "IronOnslaughtWalk", Effect = "IronOnslaughtEffect", TP = "IronOnslaughtTP1" },
		IronOnslaughtStartup4 = { Move = "IronOnslaughtM", TP = "IronOnslaughtTP" },
		IronOnslaughtUser1 = {
			FirstRelease = "IOU1FR", Contact2 = "IOU1C2", RunStart = "IOU1RS",
			Kick2 = { "IOU1K2", "IOU1K2S" }, Twitch = "IOU1T",
		},
		IronOnslaughtUser2 = {
			Contact = "IOContact", AuraFarm = "IOAuraFarm", Visible = "IOVis", Invisible = "IOInvis",
			Hit1 = "IOHit", Hit2 = "IOHit2", Block = "IOBlock", Release = "IORelease",
			Contact2 = "IOContact2", Launch = "IOLaunch",
			Kick1 = "IOKick", Kick2 = "IOKick", Kick3 = "IOKick", Kick4 = "IOKick", Kick5 = "IOKick",
			Kick6 = "IOKick", Kick7 = "IOKick", Kick8 = "IOKick", Kick9 = "IOKick", Kick10 = "IOKick",
		},
	}

	local function schedule(name, data)
		local threads = {}
		local map, sequence = MARKERS[name], clipSource(name)
		if not map or typeof(sequence) ~= "Instance" then return threads end
		if not sequence:IsA("KeyframeSequence") then
			sequence = sequence:FindFirstChildWhichIsA("KeyframeSequence", true)
		end
		local frames = sequence and sequence:GetKeyframes() or {}
		table.sort(frames, function(x, y) return x.Time < y.Time end)
		local counts = {}
		for _, frame in frames do
			for _, marker in frame:GetMarkers() do
				local wanted = map[marker.Name]
				for _, effectName in type(wanted) == "table" and wanted or { wanted } do
					local info = data
					if effectName == "IOVis" or effectName == "IOInvis" then
						counts[effectName] = (counts[effectName] or 0) + 1
						info = table.clone(data)
						info.N = tonumber(marker.Value) or counts[effectName]
						info.T = LocalPlayer.Character
					end
					if effectName == "IOInvis" and info.N > 12 then continue end
					table.insert(threads, task.delay(frame.Time, fire, effectName, info))
					if effectName == "IronOnslaughtTP1" and data.Snap then
						table.insert(threads, task.delay(frame.Time, data.Snap))
					end
				end
			end
		end
		return threads
	end

	local function animate(rig, name)
		local ok, controller = pcall(getgenv().Key, clipSource(name), 1, "smooth", false, "", rig)
		if not ok or not controller or not controller.action then
			warn("[Iron] animation " .. name .. " would not load")
			return nil, 1
		end
		return controller, controller.action.length
	end

	local function targetInPath(char, from, length)
		local params = OverlapParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { char, LocalPlayer.Character, Thrown }
		local best, nearest = nil, math.huge
		local box = from * CFrame.new(0, 0, -(length - 2) / 2)
		for _, part in workspace:GetPartBoundsInBox(box, Vector3.new(DASH_WIDTH, 10, length + 2), params) do
			local model = part:FindFirstAncestorOfClass("Model")
			local hum = model and model:FindFirstChildOfClass("Humanoid")
			local other = model and model:FindFirstChild("HumanoidRootPart")
			if hum and hum.Health > 0 and other and model:FindFirstChild("Torso") then
				local distance = (other.Position - from.Position).Magnitude
				if distance < nearest then best, nearest = model, distance end
			end
		end
		return best
	end

	local function stopMoving()
		local char = LocalPlayer.Character
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if not root then return end
		for _, mover in root:GetChildren() do
			if mover:IsA("BodyVelocity") then mover:Destroy() end
		end
		root.AssemblyLinearVelocity = Vector3.zero
	end

	local function cast()
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if busy or not hum or hum.Health <= 0 or not hum.RootPart then return end
		busy = true

		local restore, victim, speed, jump, jumpHeight
		local unpin
		local controllers = {}
		local pending = {}
		local camera = workspace.CurrentCamera
		local cameraType, fov = camera.CameraType, camera.FieldOfView
		local rig = char

		local function alive()
			return LocalPlayer.Character == char and char.Parent ~= nil and hum.Health > 0
		end

		local ok, err = xpcall(function()
			assert(getgenv().Key, "run the keyframe player first")
			prepare()
			if hum.RigType ~= Enum.HumanoidRigType.R6 then
				rig, restore = makeR6(char)
			end
			local root = rig:FindFirstChild("HumanoidRootPart")
			speed, jump, jumpHeight = hum.WalkSpeed, hum.JumpPower, hum.JumpHeight
			hum.WalkSpeed, hum.JumpPower, hum.JumpHeight = 0, 0, 0

			local function play(who, name, data)
				clipSource(name)
				local controller, length = animate(who, name)
				if controller then table.insert(controllers, controller) end
				local threads = {}
				if data then
					threads = schedule(name, data)
					for _, thread in threads do table.insert(pending, thread) end
				end
				return length, threads
			end
			local function wait(seconds)
				local stop = os.clock() + seconds
				while os.clock() < stop and alive() do task.wait() end
				assert(alive(), "cancelled")
			end

			for _, name in CAMERA_FILES do clipSource(name) end

			fire("IOStartS", { U = rig })
			fire("IronOnslaughtStartCam", { U = rig })

			local function clear(start, distance)
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				params.FilterDescendantsInstances = { char, rig, Thrown }
				params.RespectCanCollide = true
				local wall
				for _ = 1, 10 do
					wall = workspace:Raycast(start.Position, start.LookVector * distance, params)
					local model = wall and wall.Instance:FindFirstAncestorOfClass("Model")
					if not (model and model:FindFirstChildOfClass("Humanoid")) then break end
					params:AddToFilter(model)
					wall = nil
				end
				return if wall then math.max(wall.Distance - 3, 0) else distance
			end

			local snapped = false
			local function snap()
				if snapped or not alive() then return end
				snapped = true
				local mainRoot = hum.RootPart
				local offset = if rig == char then 0 else 3 - (hum.HipHeight + mainRoot.Size.Y / 2)
				local look = (root.CFrame.LookVector * Vector3.new(1, 0, 1)).Unit
				local from = CFrame.lookAlong(root.Position, look)
				local distance = clear(from, SNAP_DISTANCE)
				victim = targetInPath(rig, from, distance)
				if victim then
					local gap = (victim.HumanoidRootPart.Position - from.Position):Dot(look)
					distance = math.clamp(gap - 3, 0, distance)
				end
				local to = from + look * distance
				mainRoot.CFrame = to - Vector3.new(0, offset, 0)
				if rig ~= char then root.CFrame = to end
			end

			local length = play(rig, "IronOnslaughtStartup1", { U = rig, C = root.CFrame, Snap = snap })
			wait(length)
			snap()

			if not victim then
				play(rig, "IronOnslaughtStartup4")
				fire("IronOnslaughtM", { U = rig, C = root.CFrame })

				local mainRoot = hum.RootPart
				local offset = if rig == char then 0 else 3 - (hum.HipHeight + mainRoot.Size.Y / 2)
				local look = root.CFrame.LookVector * Vector3.new(1, 0, 1)
				local from = CFrame.lookAlong(root.Position, look.Unit)
				local at, anchored = from, mainRoot.Anchored
				local function place()
					mainRoot.CFrame = at - Vector3.new(0, offset, 0)
					if rig ~= char then root.CFrame = at end
				end
				mainRoot.Anchored = true
				local travelled, began = 0, os.clock()
				local mover = RunService.RenderStepped:Connect(function(dt)
					local step = clear(at, math.min(CREEP_SPEED * dt, CREEP_SPEED * CREEP_TIME - travelled))
					travelled += step
					at += from.LookVector * step
					place()
					for _, child in mainRoot:GetChildren() do
						if child:IsA("BodyVelocity") then child:Destroy() end
					end
				end)
				unpin = function()
					mover:Disconnect()
					mainRoot.Anchored = anchored
				end
				repeat
					wait(0.02)
					victim = targetInPath(rig, at, clear(at, 8))
				until victim or os.clock() - began >= CREEP_TIME
				mover:Disconnect()

				victim = victim or targetInPath(rig, at, clear(at, DASH_RANGE))
				fire("IronOnslaughtTP", { U = rig, C = at })
				fire("EIronOnslaughtM", { U = rig })
				if not victim then
					at += from.LookVector * clear(at, DASH_RANGE)
					place()
				end
				unpin()
				unpin = nil
				stopMoving()
				if not victim then
					fire("IronOnslaughtR", { U = rig })
					wait(0.6)
					return
				end
			end

			local victimRoot = victim.HumanoidRootPart
			local toward = (victimRoot.Position - root.Position) * Vector3.new(1, 0, 1)
			if toward.Magnitude < 0.1 then toward = root.CFrame.LookVector * Vector3.new(1, 0, 1) end
			local origin = CFrame.lookAlong(
				Vector3.new(victimRoot.Position.X, root.Position.Y, victimRoot.Position.Z), toward.Unit)
			local data = { U = rig, V = victim, C = origin }

			local realRoot = hum.RootPart
			local drop = if rig == char then 0 else 3 - (hum.HipHeight + realRoot.Size.Y / 2)
			local ownAnchored, wasAnchored = realRoot.Anchored, victimRoot.Anchored
			local victimStart, collided = victimRoot.CFrame, {}
			realRoot.Anchored, victimRoot.Anchored = true, true
			local function hold()
				if not victimRoot.Parent or not root.Parent then return end
				realRoot.CFrame = origin - Vector3.new(0, drop, 0)
				if rig ~= char then root.CFrame = origin end
				victimRoot.CFrame = origin * CFrame.Angles(0, math.pi, 0)
				for _, p in victim:GetDescendants() do
					if p:IsA("BasePart") and p.CanCollide then
						collided[p] = true
						p.CanCollide = false
					end
				end
			end
			hold()
			local pins = { RunService.Stepped:Connect(hold), RunService.RenderStepped:Connect(hold) }
			unpin = function()
				for _, pin in pins do pin:Disconnect() end
				realRoot.Anchored = ownAnchored
				if victimRoot.Parent then
					victimRoot.CFrame, victimRoot.Anchored = victimStart, wasAnchored
				end
				for p in collided do
					if p.Parent then p.CanCollide = true end
				end
			end
			fire("IOU1FC", data)
			fire("IOH1S", data)
			play(victim, "IronOnslaughtVictim")
			wait((play(rig, "IronOnslaughtUser1", data)))

			play(victim, "IronOnslaughtVictim2")
			fire("IronOnslaughtCam", data)
			wait((play(rig, "IronOnslaughtUser2", data)))

			fire("IronOnslaughtCut", data)
			fire("IOOut", data)
			wait(1.5)
		end, debug.traceback)

		if not ok and not string.find(tostring(err), "cancelled") then
			warn("[Iron] " .. tostring(err))
		end
		for _, thread in pending do
			pcall(task.cancel, thread)
		end
		if effects then
			safe("iron camera", function() load(folder.FX).EndCutscene() end)
			fire("IronOnslaughtCut", { U = rig, V = victim })
		end
		for _, controller in controllers do
			controller:Stop()
		end
		if unpin then unpin() end
		task.delay(0.1, stopMoving)
		stopMoving()
		if speed then
			hum.WalkSpeed, hum.JumpPower, hum.JumpHeight = speed, jump, jumpHeight
		end
		camera.CameraType, camera.FieldOfView = cameraType, fov
		if restore then restore() end
		busy = false
	end

	return function()
		local tool = Instance.new("Tool")
		tool.Name = "Iron Onslaught"
		tool.RequiresHandle = false
		tool.CanBeDropped = false
		tool.Parent = LocalPlayer:WaitForChild("Backpack")
		tool.Activated:Connect(cast)
	end
end
local giveIronTool = setupIronOnslaught()

local function setupFangs()
	local LIFT = 24.5
	local RISE = 0.5
	local CLAW_AHEAD = 18
	local CLAW_TURN = math.rad(60)
	local FLASHES = true
	local VOLUME = 1

	local SKIP = 0.37
	local CLAW_1, CLAW_2, TELEPORT = SKIP + 0.6, SKIP + 0.97, SKIP + 1.73
	local CUT = 2.82
	local MOVED, END_Z = 18.383, 60
	local VICTIM_GAP = 3
	local CAMERA_OFFSET = CFrame.new(-0.0150756836, -2.9598279, -0.117063522)
	local TURN = CFrame.Angles(0, math.pi, 0)

	local FRAMES_1 = { 86333625784074, 139182739282261, 106432490014258, 109248750293465, 133485015811474, 88102631190971, 72858750673416, 83406734986939, 137544061462505, 137899323302857, 73493976449131, 79439851235155, 78539334088416, 133501899498273, 74552856922659, 111060314305224, 100335623274441, 135135211068497, 118760425063674, 103685271702361, 110140421632982, 114265511384783, 117638327379125, 89914097991465, 100347012466900 }
	local FRAMES_2 = { 88543895609719, 111417915391707, 84449126452913, 95421611548040, 99375269144136, 82202007344603, 71312793387751, 118219089263509, 89448209667340 }
	local CONTACTS = {
		CFrame.new(-0.360778809, 0.669301987, 20.8292236, 0.661586702, -0.339725614, 0.668498158, -0.315802962, -0.934805691, -0.16252321, 0.680128932, -0.103590466, -0.725741088),
		CFrame.new(0, -2.97658348, 21.5480957, 1, 0, 0, 0, 1.00000334, 0, 0, 0, 1.00000334),
		CFrame.new(-0.0288085938, 0.855768204, 21.0855713, -0.330559224, -0.903576374, 0.272544652, 0.456822723, -0.405881256, -0.79156822, 0.825863063, -0.137155548, 0.546941936),
		CFrame.new(-0.554199219, 0.644006729, 22.7807617, -0.235727489, 0.260855317, -0.936155558, 0.97068882, 0.0166855063, -0.23977378, -0.0469261445, -0.965236962, -0.257142544),
		CFrame.new(-1.2121582, 0.521738052, 21.0405273, -0.889101446, -0.455005914, 0.0496848226, 0.290918946, -0.645573854, -0.706121206, 0.353364527, -0.613359034, 0.706350505),
	}
	local DODGE = CFrame.new(-0.366210938, -0.377147675, 20.6118164, 1, 0, 0, 0, 1.00000167, 0, 0, 0, 1.00000167)
	local BODY_HITS = {
		{ CFrame.new(-0.0969238281, -0.320796967, 27.460083, 0.970686972, 0.150183365, -0.187647879, -0.043274641, 0.877187312, 0.478197813, 0.236419678, -0.456059992, 0.857973456),
			CFrame.new(0, -2.95629311, 27.4869385, -1, 0, 0, 0, 1.00000167, 0, 0, 0, -1.00000167) },
		{ CFrame.new(-0.227539062, -0.267347336, 27.8597412, 0.999589145, -0.0281409733, -0.00544476416, 0.0286621377, 0.982757509, 0.182673857, 0.00021026269, -0.182754859, 0.983160317),
			CFrame.new(0, -2.95629311, 27.7869385, -1, 0, 0, 0, 1.00000167, 0, 0, 0, -1.00000167) },
		{ CFrame.new(-0.141784668, -0.27664566, 29.2755127, 0.981861234, -0.0626335889, -0.178956911, 0.132401869, 0.902106643, 0.410702616, 0.135714442, -0.426947176, 0.894036412),
			CFrame.new(0, -2.95629311, 28.4869385, -1, 0, 0, 0, 1.00000167, 0, 0, 0, -1.00000167) },
	}
	local RELEASE_1 = CFrame.new(-0.060546875, -0.0891113281, 52.9338379, -1, 0, -0, -0, 1.00000167, -0, -0, 0, -1.00000167)
	local REPLAY_2 = CFrame.new(0.283874512, -0.0667278767, 56.5217438, 0, 0, 1, -1, 0, 0, 0, -1, 0)
	local RELEASE_2 = CFrame.new(-0.104309082, -0.167158127, 57.6486816, -1, 0, -0, -0, 1.00000167, -0, -0, 0, -1.00000167)
	local REPLAY_3 = CFrame.new(0.16192627, -0.207170963, 63.15, 1, 0, 0, 0, 1, 0, 0, 0, 1)
	local RELEASE_3 = CFrame.new(0.00775146484, -0.160217285, 65.0280762, -1, 0, -0, -0, 1.00000167, -0, -0, 0, -1.00000167)
	local TEXT_AT = CFrame.new(0.060962677, 1.18269944, 54.59729, 1, 0, 0, 0, 1, 0, 0, 0, 1)
	local TEXT_BACK = CFrame.new(0.026260376, 4.11506844, 54.3320885, -1, 0, 0, 0, 1, 0, 0, 0, -1)
	local CLAWS = {
		CFrame.new(0.71049118, -0.819227457, 28.009634, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(0.0880661011, -0.042126894, 32.0998764, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.777580261, 0.27737546, 27.037487, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(-0.106033325, -0.785628557, 30.8452282, 0, 1, 0, 0, 0, 1, 1, 0, 0),
		CFrame.new(-3.91207504, -2.30182791, 29.5179348, -1, 0, -8.74227766e-8, 0, 1, 0, 8.74227766e-8, 0, -1),
		CFrame.new(0.574459076, 0.684072018, 33.115921, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.777580261, -0.318288565, 28.0834866, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(0.0880661011, 1.84627271, 30.4341278, 0, 1, 0, 0, 0, -1, -1, 0, 0),
		CFrame.new(-3.91207504, -2.30182791, 31.3254356, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.06085205, 0.779309511, 32.7960625, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.777580261, -0.727227926, 29.1030865, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(-2.24403381, 2.23440194, 31.9885387, 0, 1, 0, -0.586089611, 0, 0.810246229, 0.810246229, 0, 0.586089611),
		CFrame.new(-3.91207504, -2.30182791, 34.1896362, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.54692459, 0.759572268, 35.5098343, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.721382141, -0.535927773, 32.0230865, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(-2.04561996, -0.00390076637, 34.5606804, 0, 1, 0, 0.0431137085, 0, 0.999070168, 0.999070168, 0, -0.0431137085),
		CFrame.new(-3.91207504, -2.30182791, 35.3154335, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.54724503, 1.40524268, 38.9238052, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.721382141, -1.56603026, 36.4297867, -0.208854645, 0.400972664, 0.891964674, -0.488084346, 0.747622788, -0.450371027, -0.847439349, -0.529416025, 0.0395639911),
		CFrame.new(-1.84720612, 0.379056692, 36.9565582, 0, 1, 0, 0.427484035, 0, 0.904022813, 0.904022813, 0, -0.427484035),
		CFrame.new(-3.91207504, -2.30182791, 37.7417336, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.54692459, 1.40517211, 39.7390366, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.921867371, 1.39408422, 37.4130783, 0.0365658887, 0.998001516, -0.0515369773, 0.577498615, -0.0631911755, -0.813942432, -0.815572381, 0, -0.578655064),
		CFrame.new(-1.08403397, 2.16676688, 40.6197586, 0, 1, 0, -0.588871956, 0, 0.808226347, 0.808226347, 0, 0.588871956),
		CFrame.new(0.710926056, -0.818827868, 41.5255737, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(3.66992569, 0.885247946, 42.9402618, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.777580261, 0.308982849, 41.8755608, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(-0.696075439, -0.398999691, 41.5106544, 0, 1, 0, -0.290402174, 0, 0.956904709, 0.956904709, 0, 0.290402174),
		CFrame.new(-3.91207504, -2.30182791, 43.6224365, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.54692459, 1.40517211, 44.7205353, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(1.42086792, 2.15895963, 40.0685806, 0.875162661, -0.482495815, 0.0358928107, 0.457657397, 0.849610031, 0.262130976, -0.156971991, -0.212980628, 0.964364588),
		CFrame.new(-0.88993454, -1.13969016, 43.6196899, 0, 1, 0, -0.532152474, 0, 0.846648872, 0.846648872, 0, 0.532152474),
		CFrame.new(-3.91207504, -2.30182791, 50.0821342, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(1.54692459, 1.40517211, 48.6041336, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.777580261, 0.0510718822, 47.0561867, 0.0466357097, 0, 0.998911977, 0, 1, 0, -0.998911977, 0, 0.0466357097),
		CFrame.new(-0.695835114, -0.0266363621, 50.59729, 0, 1, 0, -0.776178539, 0, -0.630513251, -0.630513251, 0, 0.776178539),
		CFrame.new(-3.92607498, -0.375827789, 49.6901398, -1, 0, 0, 0, 1, 0, 0, 0, -1),
		CFrame.new(0.940616608, -0.0218617916, 51.6155777, 0.231713966, 0.972783983, 0, 0, 0, 1, 0.972783983, -0.231713966, 0),
		CFrame.new(0.921867371, -0.730280638, 51.7416077, 1, 0, 0, 0, 0.986816168, -0.161844969, 0, 0.161844969, 0.986816168),
		CFrame.new(0.921867371, -0.582880735, 51.7658005, 1, 0, 0, 0, 0.986817896, -0.161845312, 0, 0.161845312, 0.986817896),
		CFrame.new(-0.695835114, -0.901750326, 45.6719093, 0, 1, 0, 0.0891725421, 0, 0.996016264, 0.996016264, 0, -0.0891725421),
	}

	local loaded = {}
	local function load(file)
		if loaded[file] then return loaded[file] end
		local path = "ufw_beta_Jun_" .. file:gsub("%%20", "_")
		if not isfile(path) then
			local body = game:HttpGet(BETA .. "Jun/" .. file)
			assert(#body > 1000, "bad download: " .. file)
			writefile(path, body)
		end
		local object = game:GetObjects(getcustomasset(path))[1]
		assert(object, "could not open " .. file)
		loaded[file] = object
		return object
	end

	local function loadSound(file)
		if loaded[file] then return loaded[file] end
		local path = "ufw_beta_Jun_" .. file
		if not isfile(path) then
			local body = game:HttpGet(BETA .. "Jun/" .. file)
			assert(#body > 1000, "bad download: " .. file)
			writefile(path, body)
		end
		local sound = Instance.new("Sound")
		sound.Name, sound.Volume = "UFW" .. file, VOLUME
		sound.Parent = game:GetService("SoundService")
		ufwAudio(sound, path, true)
		loaded[file] = sound
		return sound
	end

	local function track(sequence, joint)
		local keys = {}
		for _, frame in sequence:GetKeyframes() do
			for _, pose in frame:GetDescendants() do
				if pose:IsA("Pose") and pose.Name == joint then
					table.insert(keys, { frame.Time, pose.CFrame })
				end
			end
		end
		table.sort(keys, function(a, b) return a[1] < b[1] end)
		assert(#keys > 0, "no " .. joint .. " poses in " .. sequence.Name)
		return keys
	end

	local function sampleTrack(keys, t)
		local low, high = 1, #keys
		while low < high do
			local middle = math.ceil((low + high) / 2)
			if keys[middle][1] <= t then low = middle else high = middle - 1 end
		end
		local a, b = keys[low], keys[low + 1]
		if not b or t <= a[1] then return a[2] end
		return a[2]:Lerp(b[2], (t - a[1]) / (b[1] - a[1]))
	end

	local function markerTimes(sequence)
		local times = {}
		for _, frame in sequence:GetKeyframes() do
			for _, marker in frame:GetMarkers() do
				times[marker.Name] = frame.Time
			end
		end
		return times
	end

	local function prepare(thing)
		local parts = thing:IsA("BasePart") and { thing } or {}
		for _, d in thing:GetDescendants() do
			if d:IsA("BasePart") then table.insert(parts, d) end
		end
		for _, part in parts do
			part.Anchored, part.CanCollide, part.CanQuery, part.CanTouch = true, false, false, false
		end
	end

	local function burst(thing)
		local all = thing:GetDescendants()
		table.insert(all, thing)
		for _, d in all do
			if d:IsA("ParticleEmitter") then
				local count, duration = d:GetAttribute("EmitCount"), d:GetAttribute("EmitDuration")
				local delayed = d:GetAttribute("EmitDelay") or 0
				if duration then
					d.Enabled = false
					task.delay(delayed, function()
						d.Enabled = true
						task.delay(duration, function() d.Enabled = false end)
					end)
				elseif count or not d.Enabled then
					task.delay(delayed, d.Emit, d, count or 1)
				end
			elseif d:IsA("Beam") then
				local stop = d:GetAttribute("EndDelay")
				if stop then
					local begin = d:GetAttribute("StartDelay") or 0
					d.Enabled = begin <= 0
					if begin > 0 then task.delay(begin, function() d.Enabled = true end) end
					task.delay(stop, function() d.Enabled = false end)
				end
			end
		end
	end

	local function flat(cframe)
		local look = cframe.LookVector * Vector3.new(1, 0, 1)
		if look.Magnitude < 0.01 then look = Vector3.new(0, 0, -1) end
		return CFrame.lookAlong(cframe.Position, look.Unit)
	end

	local function findTarget(exclude, from)
		local params = OverlapParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = exclude
		local best, bestDistance = nil, math.huge
		for _, part in workspace:GetPartBoundsInBox(from * CFrame.new(0, 0, -14), Vector3.new(12, 10, 28), params) do
			local model = part:FindFirstAncestorOfClass("Model")
			local hum = model and model:FindFirstChildOfClass("Humanoid")
			local root = model and model:FindFirstChild("HumanoidRootPart")
			if hum and hum.Health > 0 and root then
				local distance = (root.Position - from.Position).Magnitude
				if distance < bestDistance then best, bestDistance = model, distance end
			end
		end
		return best
	end

	local shakes = 0
	local function shake(fadeIn, fadeOut, power, x, y, z)
		shakes += 1
		local name, begun, clock = "UFWFangsShake" .. shakes, os.clock(), math.random() * 100
		RunService:BindToRenderStep(name, Enum.RenderPriority.Camera.Value + 2, function(dt)
			local age = os.clock() - begun
			local strength = if age < fadeIn then age / fadeIn else 1 - (age - fadeIn) / fadeOut
			if strength <= 0 then
				RunService:UnbindFromRenderStep(name)
				return
			end
			clock += dt * power * strength
			local offset = Vector3.new(
				math.noise(clock, 0.5) * 0.5 * x,
				math.noise(0.5, clock) * 0.5 * y,
				math.noise(clock, clock) * 0.5 * z
			) * power * strength
			local camera = workspace.CurrentCamera
			camera.CFrame *= CFrame.new(offset)
		end)
	end

	local function rock(origin, direction, size, params)
		local under = workspace:Raycast(origin, Vector3.new(0, -12, 0), params)
		local part = Instance.new("Part")
		part.Size = Vector3.one * size
		part.Anchored, part.CanCollide, part.CanQuery, part.CanTouch = true, false, false, false
		if under then
			part.Material, part.Color = under.Instance.Material, under.Instance.Color
		else
			part.Material, part.Color = Enum.Material.Slate, Color3.fromRGB(90, 85, 80)
		end
		local aim = CFrame.lookAlong(origin, direction.Unit)
			* CFrame.Angles(math.rad(math.random() * 20 - 10), math.rad(math.random() * 20 - 10), 0)
		local velocity = aim.LookVector * (115 + math.random() * 20)
		local position, spin = origin, CFrame.identity
		part.CFrame = CFrame.new(position)
		part.Parent = Thrown
		Debris:AddItem(part, 5)
		local connection
		connection = RunService.Heartbeat:Connect(function(dt)
			if not part.Parent then
				connection:Disconnect()
				return
			end
			velocity += Vector3.new(0, -workspace.Gravity * dt, 0)
			local step = velocity * dt
			local result = workspace:Raycast(position, step, params)
			if result then
				position = result.Position + result.Normal * size / 2
				local into = result.Normal * velocity:Dot(result.Normal)
				velocity = (velocity - into) * 0.8 - into * 0.3
				if velocity.Magnitude < 4 then
					part.CFrame = CFrame.new(position) * spin
					connection:Disconnect()
					return
				end
			else
				position += step
			end
			spin *= CFrame.Angles(dt * 6, dt * 4, 0)
			part.CFrame = CFrame.new(position) * spin
		end)
	end

	local function cast()
		local char = LocalPlayer.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local realRoot = hum and hum.RootPart
		if busy or not realRoot or hum.Health <= 0 then return end
		busy = true

		local camera = workspace.CurrentCamera
		local undo, spawned = {}, {}
		local function later(fn) table.insert(undo, fn) end

		local function alive()
			return LocalPlayer.Character == char and char.Parent ~= nil and hum.Health > 0
		end

		local ok, err = xpcall(function()
			assert(getgenv().Key, "run the keyframe player first")
			local assets = load("lb%20asset.rbxm")
			local particles = assets.Particles.Jun.RagingFangs
			local models = assets.Parts.Jun.RagingFangs
			local fovs = assets.Cutscenes.RagingFangs.FOV
			local missClip, hitClip = load("FangsMiss.rbxmx"), load("FangsHit.rbxmx")
			local victimClip = load("RagingFangsVictim.rbxm")
			local cameraClip = load("RagingFangsCamera.rbxm")
			local cameraPath = track(cameraClip, "Camera")
			local marks = markerTimes(cameraClip)
			local hitTorso = track(hitClip, "Torso")
			local outTorso = track(load("RagingFangsOutUser.rbxm"), "Torso")
			local playerGui = LocalPlayer:WaitForChild("PlayerGui")
			local sounds = {}
			safe("fangs sound", function() sounds.miss = loadSound("FangsMiss.mp3") end)
			safe("fangs sound", function() sounds.hit = loadSound("FangsHit.mp3") end)

			if FLASHES then
				task.spawn(function()
					local images = {}
					for _, list in { FRAMES_1, FRAMES_2 } do
						for _, id in list do table.insert(images, "rbxassetid://" .. id) end
					end
					pcall(function() game:GetService("ContentProvider"):PreloadAsync(images) end)
				end)
			end

			local rig = char
			if hum.RigType ~= Enum.HumanoidRigType.R6 then
				local made, restore = makeR6(char)
				rig = made
				later(restore)
			end

			local victim, victimRig, origin
			local started = os.clock() - SKIP
			local function now() return os.clock() - started end

			local function ground(position)
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				local ignore = { char, rig, Thrown }
				if victim then table.insert(ignore, victim) end
				if victimRig then table.insert(ignore, victimRig) end
				params.FilterDescendantsInstances = ignore
				local result = workspace:Raycast(position + Vector3.new(0, 4, 0), Vector3.new(0, -60, 0), params)
				if result then return result.Position, true end
				return position - Vector3.new(0, 3, 0), false
			end

			local drop = if rig == char then 0 else 3 - (hum.HipHeight + realRoot.Size.Y / 2)
			local function rigCFrame()
				return realRoot.CFrame + Vector3.new(0, drop, 0)
			end
			local takeoff = flat(rigCFrame())
			local floor, solid = ground(takeoff.Position)
			local start = takeoff
			if solid then
				start = takeoff + Vector3.new(0, floor.Y + 3 - takeoff.Position.Y, 0)
			end
			local top = start + Vector3.new(0, LIFT, 0)
			local current = takeoff

			local function place(cframe)
				current = cframe
				realRoot.CFrame = cframe - Vector3.new(0, drop, 0)
				if rig ~= char then rig.HumanoidRootPart.CFrame = cframe end
			end

			local speed, jump, jumpHeight, turns = hum.WalkSpeed, hum.JumpPower, hum.JumpHeight, hum.AutoRotate
			hum.WalkSpeed, hum.JumpPower, hum.JumpHeight, hum.AutoRotate = 0, 0, 0, false
			later(function()
				hum.WalkSpeed, hum.JumpPower, hum.JumpHeight, hum.AutoRotate = speed, jump, jumpHeight, turns
			end)

			local wasAnchored = realRoot.Anchored
			later(function()
				realRoot.Anchored = wasAnchored
				realRoot.AssemblyLinearVelocity = Vector3.zero
			end)
			later(function()
				if not alive() then return end
				local _, solid = ground(current.Position)
				if not solid or current.Position.Y - start.Position.Y > LIFT / 2 then
					place(origin or start)
				end
			end)

			local function held(t)
				if origin then
					if t >= MOVED then
						return origin * CFrame.new(0, 0, END_Z) * TURN
					end
					return origin
				end
				if t >= TELEPORT then return start end
				local risen = TweenService:GetValue(math.clamp((t - SKIP) / RISE, 0, 1),
					Enum.EasingStyle.Cubic, Enum.EasingDirection.Out)
				return takeoff:Lerp(top, risen)
			end
			realRoot.Anchored = true
			local mover = RunService.Stepped:Connect(function()
				if alive() then place(held(now())) end
			end)
			later(function() mover:Disconnect() end)

			local function play(clip, target)
				local good, controller = pcall(getgenv().Key, clip, 1, "smooth", false, "", target)
				assert(good and controller and controller.action, "animation would not load")
				later(function() controller:Stop() end)
				return controller
			end

			local function waitUntil(t)
				while now() < t do
					assert(alive(), "cancelled")
					RunService.Heartbeat:Wait()
				end
			end

			local function keep(thing, life)
				table.insert(spawned, thing)
				if life then Debris:AddItem(thing, life) end
				return thing
			end

			local function playSound(template, at)
				if not template then return end
				local sound = keep(template:Clone())
				sound.Parent = template.Parent
				sound.Ended:Once(function() sound:Destroy() end)
				sound:Play()
				sound.TimePosition = math.max(at, 0)
			end

			local function find(name)
				local template = particles
				for piece in string.gmatch(name, "[^%.]+") do
					template = template:FindFirstChild(piece)
					if not template then error("missing effect " .. name) end
				end
				return template
			end

			local function move(thing, cframe)
				if thing:IsA("Model") then thing:PivotTo(cframe) else thing.CFrame = cframe end
			end

			local function world(name, cframe, life)
				local thing = keep(find(name):Clone(), life)
				prepare(thing)
				move(thing, cframe)
				thing.Parent = Thrown
				burst(thing)
				return thing
			end

			local function attach(name, host, life, silent)
				local thing = keep(find(name):Clone(), life)
				thing.Parent = host
				if not silent then burst(thing) end
				return thing
			end

			local function screenGui(name)
				local gui = Instance.new("ScreenGui")
				gui.Name, gui.IgnoreGuiInset, gui.ResetOnSpawn, gui.DisplayOrder = name, true, false, 50
				keep(gui)
				later(function() gui:Destroy() end)
				return gui
			end

			local function flash(color, from, seconds)
				if not FLASHES then return end
				local gui = screenGui("UFWFlash")
				local frame = Instance.new("Frame")
				frame.Size, frame.BorderSizePixel = UDim2.fromScale(1, 1), 0
				frame.BackgroundColor3 = color or Color3.new(1, 1, 1)
				frame.BackgroundTransparency = from or 0
				frame.Parent = gui
				gui.Parent = playerGui
				TweenService:Create(frame, TweenInfo.new(seconds or 0.35, Enum.EasingStyle.Exponential),
					{ BackgroundTransparency = 1 }):Play()
				Debris:AddItem(gui, seconds or 0.35)
			end

			local function impactFrames(ids)
				local gui = screenGui("UFWImpact")
				local labels = {}
				for index, id in ids do
					local label = Instance.new("ImageLabel")
					label.BackgroundTransparency, label.ZIndex = 1, index
					label.Image = "rbxassetid://" .. id
					label.Size = if index == 1 then UDim2.fromScale(1, 1) else UDim2.fromScale(0.00001, 0.00001)
					label.Parent = gui
					labels[index] = label
				end
				gui.Parent = playerGui
				local begun = os.clock()
				local connection = RunService.RenderStepped:Connect(function()
					local shown = math.min(#labels, math.floor((os.clock() - begun) * 24) + 1)
					for index = 1, shown do labels[index].Size = UDim2.fromScale(1, 1) end
				end)
				later(function() connection:Disconnect() end)
				return function()
					connection:Disconnect()
					gui:Destroy()
				end
			end

			local function highlight(model, color, list)
				if not model then return end
				local h = keep(Instance.new("Highlight"))
				h.Adornee, h.OutlineTransparency, h.FillTransparency, h.FillColor = model, 1, 0, color
				h.Parent = Thrown
				table.insert(list, h)
			end

			local function hideWorld(seconds)
				local params = OverlapParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				local ignore = { char, rig, Thrown }
				if victim then table.insert(ignore, victim) end
				if victimRig then table.insert(ignore, victimRig) end
				params.FilterDescendantsInstances = ignore
				local hidden, decals = {}, {}
				for _, part in workspace:GetPartBoundsInRadius(camera.CFrame.Position, 30, params) do
					hidden[part] = part.LocalTransparencyModifier
					part.LocalTransparencyModifier = 1
					for _, d in part:GetChildren() do
						if d:IsA("Decal") then
							decals[d] = d.Transparency
							d.Transparency = 1
						end
					end
				end
				local done = false
				local function show()
					if done then return end
					done = true
					for part, value in hidden do part.LocalTransparencyModifier = value end
					for d, value in decals do d.Transparency = value end
				end
				later(show)
				task.delay(seconds, show)
			end

			local function set(list, template, index)
				local thing = keep(template:Clone())
				prepare(thing)
				move(thing, origin * CLAWS[index])
				thing.Parent = Thrown
				table.insert(list, thing)
				return thing
			end

			local function clear(list)
				for _, thing in list do thing:Destroy() end
				table.clear(list)
			end

			local function claw(n)
				if not FLASHES then return end
				local list, i = {}, (n - 1) * 4
				hideWorld(1 / 12)
				set(list, models.RedBackground, i + 1)
				burst(set(list, particles["Emit" .. n], i + 2))
				burst(set(list, particles["Claw" .. n], i + 3))
				set(list, models["ClawDecal" .. n], i + 4)
				highlight(rig, Color3.new(), list)
				highlight(victimRig, Color3.new(), list)
				task.delay(1 / 12, clear, list)
			end

			local function lastClaw()
				if not FLASHES then return end
				local red = {}
				hideWorld(5 / 12)
				set(red, models.RedBackground, 37)
				burst(set(red, particles.Emit10, 38))
				local slashes = { set(red, particles.Claw10, 39), set(red, particles.Claw10Extra, 40) }
				for _, slash in slashes do
					burst(slash)
					for _, d in slash:GetDescendants() do
						if d:IsA("Beam") then
							d.Enabled = true
							TweenService:Create(d, TweenInfo.new(1 / 3, Enum.EasingStyle.Sine), { Width1 = 0 }):Play()
						end
					end
				end
				set(red, models.ClawDecal10, 41)
				highlight(rig, Color3.new(), red)
				highlight(victimRig, Color3.new(), red)
				local blur = keep(Instance.new("BlurEffect"))
				blur.Size, blur.Parent = 2.4, Lighting
				local color = keep(Instance.new("ColorCorrectionEffect"))
				color.Brightness, color.Contrast, color.Saturation, color.Parent = 0.24, 0.12, 0.08, Lighting
				table.insert(red, blur)
				table.insert(red, color)
				later(function() blur:Destroy() color:Destroy() end)
				local info = TweenInfo.new(1 / 3, Enum.EasingStyle.Sine)
				TweenService:Create(blur, info, { Size = 0 }):Play()
				TweenService:Create(color, info, { Brightness = 0, Contrast = 0, Saturation = 0 }):Play()

				task.delay(1 / 3, function()
					clear(red)
					if not alive() then return end
					local black = {}
					set(black, models.BlackBackground, 37)
					burst(set(black, particles.Emit11, 38))
					set(black, models.ClawDecal11, 41)
					highlight(rig, Color3.new(1, 1, 1), black)
					highlight(victimRig, Color3.new(1, 1, 1), black)
					task.delay(1 / 12, clear, black)
				end)
			end

			local function hitRing(target)
				local root = target.HumanoidRootPart
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				params.FilterDescendantsInstances = { char, rig, target, Thrown }
				local result = workspace:Raycast(root.Position + Vector3.new(0, 1.5, 0), Vector3.new(0, -5, 0), params)
				local at = if result then result.Position else root.Position
				local ring = keep(assets.Parts.Ring:Clone(), 0.45)
				prepare(ring)
				ring.Size, ring.CFrame = Vector3.new(0.01, 3.5, 0.01), CFrame.new(at)
				ring.Parent = Thrown
				TweenService:Create(ring, TweenInfo.new(0.35, Enum.EasingStyle.Sine, Enum.EasingDirection.Out),
					{ Size = Vector3.new(16, 0, 16), Position = at + Vector3.new(0, 2, 0), Transparency = 1 }):Play()
				if not result then return end
				local puff = keep(Instance.new("Part"), 4)
				puff.Size, puff.Transparency = Vector3.zero, 1
				prepare(puff)
				puff.CFrame = CFrame.new(at)
				puff.Parent = Thrown
				for _, template in assets.Particles.ImpactSmokeSmall:GetChildren() do
					local emitter = template:Clone()
					emitter.Color = ColorSequence.new(result.Instance.Color)
					emitter.Parent = puff
					emitter:Emit(13)
				end
				for i = 1, 9 do
					local angle = i / 9 * math.pi * 2
					local size = ({ 0.8, 1.1, 0.55 })[(i % 3) + 1]
					local out = Vector3.new(math.cos(angle), 2.3, math.sin(angle))
					local pebble = keep(Instance.new("Part"), 3)
					pebble.Size, pebble.Material, pebble.Color = Vector3.one * size, result.Instance.Material, result.Instance.Color
					prepare(pebble)
					pebble.CFrame = CFrame.new(at)
					pebble.Parent = Thrown
					local velocity, position = out.Unit * 62, at + Vector3.new(0, 0.5, 0)
					local connection
					connection = RunService.Heartbeat:Connect(function(dt)
						velocity += Vector3.new(0, -workspace.Gravity * dt, 0)
						position += velocity * dt
						if not pebble.Parent or (velocity.Y < 0 and position.Y <= at.Y) then
							connection:Disconnect()
							return
						end
						pebble.CFrame = CFrame.new(position) * CFrame.Angles(position.Y, angle, 0)
					end)
				end
			end

			local function strike(turn)
				local ahead = start.Position + start.LookVector * CLAW_AHEAD
				local under, found = ground(ahead)
				if not found then under = Vector3.new(ahead.X, start.Position.Y - 3, ahead.Z) end
				local at = CFrame.new(under) * start.Rotation * CFrame.Angles(0, turn, 0)
				local claws = world("GroundClaw", at * CFrame.Angles(math.pi / 2, 0, math.pi / 2) + Vector3.new(0, 0.01, 0), 5.7)
				shake(0, 0.46, 25, 0.55, 0.55, 0.55)
				local params = RaycastParams.new()
				params.FilterType = Enum.RaycastFilterType.Exclude
				params.FilterDescendantsInstances = { char, rig, Thrown }
				local direction = at.LookVector + Vector3.new(0, 0.5, 0)
				for _, node in claws:GetDescendants() do
					if node:IsA("Attachment") and node.Name == "FlyingRocksNode" then
						local from = node.WorldPosition + Vector3.new(0, 2, 0)
						local pick = math.random(1, 3)
						if pick ~= 2 then rock(from, direction, 1.3, params) end
						if pick ~= 3 then rock(from, direction, 2, params) end
					end
				end
				task.delay(3, function()
					local beams = {}
					for _, d in claws:GetDescendants() do
						if d:IsA("Beam") then beams[d] = d.Transparency.Keypoints end
					end
					local begun = os.clock()
					while claws.Parent and os.clock() - begun < 1 do
						local a = os.clock() - begun
						for beam, points in beams do
							local faded = {}
							for i, point in points do
								faded[i] = NumberSequenceKeypoint.new(point.Time, point.Value + (1 - point.Value) * a)
							end
							beam.Transparency = NumberSequence.new(faded)
						end
						RunService.Heartbeat:Wait()
					end
					for beam in beams do beam.Enabled = false end
				end)
			end

			local function catch()
				if victim then return end
				victim = findTarget({ char, rig, Thrown }, start)
				if victim then
					safe("fangs hit ring", function() hitRing(victim) end)
				end
			end

			local miss = play(missClip, rig)
			playSound(sounds.miss, now())
			safe("fangs jump", function()
				local under = ground(start.Position)
				world("Jump", CFrame.new(under) * start.Rotation * CFrame.Angles(0.291452532, 0, 0), 5.5)
				shake(0, 0.35, 19, 0.3, 0.3, 0.3)
			end)
			task.wait()
			miss.time = now()

			waitUntil(CLAW_1)
			safe("fangs ground claw", function() strike(-CLAW_TURN) end)
			catch()
			waitUntil(CLAW_2)
			safe("fangs ground claw", function() strike(CLAW_TURN) end)
			catch()

			waitUntil(TELEPORT)
			place(start)
			safe("fangs teleport", function()
				world("ForwardTeleport", top * CFrame.Angles(-math.pi / 2, 0, 0), 5.3)
				world("LandTeleport", CFrame.new((ground(start.Position))), 4)
			end)

			if not victim then
				waitUntil(miss.action.length)
				return
			end

			miss:Stop()
			local hit = play(hitClip, rig)
			task.wait()
			hit.time = now()
			waitUntil(CUT)

			do
				local victimRoot = victim:FindFirstChild("HumanoidRootPart")
				assert(victim.Parent and victimRoot, "cancelled")
				local toward = (victimRoot.Position - start.Position) * Vector3.new(1, 0, 1)
				toward = if toward.Magnitude > 0.1 then toward.Unit else start.LookVector
				local under = ground(victimRoot.Position)
				local spot = Vector3.new(victimRoot.Position.X, under.Y + 3, victimRoot.Position.Z)
				origin = CFrame.lookAlong(spot - toward * VICTIM_GAP, toward)
				place(origin)
				playSound(sounds.hit, now() - CUT)
			end

			local function lag(t)
				return sampleTrack(hitTorso, t + CUT).Position.Y - sampleTrack(outTorso, t).Position.Y
			end
			local function victimSpot()
				local t = now() - CUT
				local shift = 0
				if t <= 11.5 then
					shift = lag(t)
				elseif t < 13.27 then
					shift = lag(11.5) * (13.27 - t) / 1.77
				end
				return origin * CFrame.new(0, 0, -VICTIM_GAP + shift) * TURN
			end
			local copied, copy, restoreVictim = pcall(makeR6, victim, victimSpot)
			if copied then
				victimRig = copy
				later(restoreVictim)
				local reaction = play(victimClip, victimRig)
				task.wait()
				reaction.time = now() - CUT
			else
				warn("[Fangs] could not copy the victim: " .. tostring(copy))
			end

			local oldType, oldFov, from = camera.CameraType, camera.FieldOfView, camera.CFrame
			local bind = "UFWFangsCamera"
			local filming = true
			local function stopFilming()
				if not filming then return end
				filming = false
				RunService:UnbindFromRenderStep(bind)
				camera.CameraType, camera.FieldOfView = oldType, oldFov
			end
			later(stopFilming)
			camera.CameraType = Enum.CameraType.Scriptable
			RunService:BindToRenderStep(bind, Enum.RenderPriority.Camera.Value + 1, function()
				local t = math.max(now() - CUT, 0)
				local blend = TweenService:GetValue(math.min(t / 0.45, 1), Enum.EasingStyle.Exponential, Enum.EasingDirection.Out)
				camera.CameraType = Enum.CameraType.Scriptable
				camera.CFrame = from:Lerp(origin * CAMERA_OFFSET * sampleTrack(cameraPath, t), blend)
				local value = fovs:FindFirstChild(tostring(math.floor(t * 60 + 0.5)))
				if value then camera.FieldOfView = oldFov + (value.Value - oldFov) * blend end
			end)

			local timeline = {}
			local function on(marker, fn)
				local t = assert(marks[marker], "marker missing: " .. marker)
				table.insert(timeline, { t, marker, fn })
			end
			local root = rig.HumanoidRootPart
			local arm, head = rig["Right Arm"], rig.Head
			local aura, stopFrames = {}, nil

			on("VictimSlam", function() attach("GroundSlam.Slam1", root, 6.5) end)
			on("KneeContact", function() attach("KneeContact.Knee", root, 6.5) end)
			on("Sequence", function()
				if FLASHES then stopFrames = impactFrames(FRAMES_1) end
			end)
			on("EndSequence1", function()
				if stopFrames then stopFrames() end
				flash()
				attach("Knee.Knockback1", root, 6.5)
			end)
			on("VictimGround", function() attach("VictimFall.Fall", root, 6.5) end)
			on("NoMoreGames", function()
				if FLASHES then
					local color = keep(Instance.new("ColorCorrectionEffect"), 0.23)
					color.Brightness, color.Contrast, color.Saturation, color.Parent = 0.3, 0.2, 0.7, Lighting
					later(function() color:Destroy() end)
					TweenService:Create(color, TweenInfo.new(0.23, Enum.EasingStyle.Sine),
						{ Brightness = 0, Contrast = 0, Saturation = 0 }):Play()
				end
				table.insert(aura, attach("HandAura.Attachment", arm, nil, true))
				table.insert(aura, attach("EyeFlash.Attachment1", head))
				table.insert(aura, attach("EyeFlash.Attachment2", head))
				attach("Glare.Glare", arm, 5)
			end)
			on("Stance", function()
				for _, thing in aura do
					for _, d in thing:GetDescendants() do
						if d:IsA("ParticleEmitter") then d.Enabled = false end
					end
					Debris:AddItem(thing, 2.75)
				end
				attach("Stance.Stance", root, 6.5)
			end)
			for i, offset in CONTACTS do
				on("FightSequence" .. i, function() world("FightSequenceContact", origin * offset, 2.5) end)
			end
			on("Dodge", function() world("Dodge", origin * DODGE, 2.9) end)
			on("EnableTrail", function()
				local trail = keep(find("ClawHandTrail"):Clone(), 1.3)
				trail.CFrame, trail.Anchored, trail.CanCollide, trail.Massless = arm.CFrame, false, false, true
				local weld = Instance.new("WeldConstraint")
				weld.Part0, weld.Part1, weld.Parent = arm, trail, trail
				trail.Parent = Thrown
				task.delay(0.3, function()
					for _, d in trail:GetDescendants() do
						if d:IsA("Trail") then d.Enabled = false end
					end
				end)
			end)
			on("HitVictim", function()
				if victimRig then attach("VictimSlap.Hit1", victimRig.Torso, 6.5) end
				attach("VictimSlap.Dust", root, 6.5)
				flash()
			end)
			for i, hitAt in BODY_HITS do
				on("BodyHit" .. i, function()
					world("BodyHit", origin * hitAt[1], 3.5)
					world("BodyHitDust", origin * hitAt[2], 5.5)
				end)
			end
			for n = 1, 9 do
				on("Claw" .. n, function() claw(n) end)
			end
			on("Claw10", lastClaw)
			on("Release", function() world("Release", origin * RELEASE_1, 5.5) end)
			on("SecondReplay", function() world("Replay2", origin * REPLAY_2, 2) end)
			on("Release2", function() world("Release", origin * RELEASE_2, 5.5) end)
			on("Text", function()
				local backdrop = keep(models.BlackBackground2:Clone(), 0.8)
				prepare(backdrop)
				backdrop.CFrame = origin * TEXT_BACK
				backdrop.Parent = Thrown
				TweenService:Create(backdrop, TweenInfo.new(0.4, Enum.EasingStyle.Sine, Enum.EasingDirection.Out, 0, true),
					{ Transparency = 0.3 }):Play()
				world("Text", origin * TEXT_AT, 2)
			end)
			on("ThirdReplay", function() world("Replay3", origin * REPLAY_3, 2) end)
			on("Sequence2", function()
				if FLASHES then stopFrames = impactFrames(FRAMES_2) end
			end)
			on("EndSequence2", function()
				if stopFrames then stopFrames() end
				flash()
				world("Release", origin * RELEASE_3, 5.5)
			end)
			local function burstMesh(at)
				local group = keep(models.MeshGroup:Clone(), 3)
				prepare(group)
				group:PivotTo(at * CFrame.new(1, 0, 0))
				local bean, spike, circle = group.BeanWind, group["3"], group.Circle
				local swirls, wind, ring = group.Swirls, group.Wind2, group.Circle2
				local out, quad = Enum.EasingDirection.Out, Enum.EasingStyle.Quad
				local cubic, expo, sine = Enum.EasingStyle.Cubic, Enum.EasingStyle.Exponential, Enum.EasingStyle.Sine
				group.Parent = Thrown
				local function tween(object, seconds, style, goal)
					local t = TweenService:Create(object, TweenInfo.new(seconds, style, out), goal)
					t:Play()
					return t
				end
				tween(spike, 0.5, cubic, { Size = spike.Size + Vector3.new(spike.Size.X, spike.Size.Y * 2, spike.Size.Z), Transparency = 1 })
				tween(spike, 0.8, cubic, { CFrame = spike.CFrame * CFrame.new(0, -100, 0) * CFrame.Angles(0, math.pi / 2, 0) })
				tween(circle, 0.4, cubic, { Transparency = 1, Size = circle.Size * 2, CFrame = circle.CFrame * CFrame.new(0, -50, 0) })
				local grown = tween(swirls, 1, expo, {
					Size = swirls.Size + Vector3.new(swirls.Size.X / 2, swirls.Size.Y * 3, swirls.Size.Z / 2),
					CFrame = swirls.CFrame * CFrame.new(0, 70, 0) * TURN,
				})
				grown.Completed:Once(function() group:Destroy() end)
				tween(swirls, 1, quad, { Transparency = 1 })
				tween(bean.Mesh, 0.8, expo, { Scale = bean.Mesh.Scale * 1.35 })
				tween(bean, 0.8, sine, { CFrame = bean.CFrame * CFrame.new(0, 50, 0) * CFrame.Angles(0, -math.pi / 2, 0) })
				tween(wind, 0.5, quad, { CFrame = wind.CFrame * CFrame.new(65, 0, 0), Transparency = 1 })
				tween(wind.Mesh, 0.5, quad, { Scale = wind.Mesh.Scale * 2 + Vector3.new(3, 0, 0) })
				local shrunk = tween(ring, 0.1, cubic, {
					Size = Vector3.new(ring.Size.X, 0, ring.Size.Z),
					CFrame = ring.CFrame * CFrame.new(0, ring.Size.Y / 2, 0),
				})
				shrunk.Completed:Once(function() ring:Destroy() end)
				task.spawn(function()
					for i = 1, 11 do
						local frame = bean.Parent and bean.Flip:FindFirstChild(tostring(i))
						if not frame then break end
						bean.Mesh.TextureId = frame.Texture
						task.wait(0.05)
					end
				end)
			end

			local function winds(at)
				local beams = world("BeamWinds", at * TURN, 5.45)
				local out, sine = Enum.EasingDirection.Out, Enum.EasingStyle.Sine
				local list = {}
				for _, d in beams:GetDescendants() do
					if not d:IsA("Beam") then continue end
					table.insert(list, d)
					local light, bright = d.LightEmission - 0.8, d.Brightness
					d.LightEmission, d.Brightness, d.TextureSpeed = 0, 0, 0
					TweenService:Create(d, TweenInfo.new(0.2, sine, out),
						{ LightEmission = light, Brightness = bright, TextureSpeed = 6 }):Play()
				end
				task.delay(0.25, function()
					if not beams.Parent then return end
					local points = {}
					for _, d in list do
						points[d] = d.Transparency.Keypoints
						TweenService:Create(d, TweenInfo.new(2.2, sine, out), { TextureSpeed = 1.75 }):Play()
					end
					local begun = os.clock()
					while beams.Parent and os.clock() - begun < 2.5 do
						local a = (os.clock() - begun) / 2.5
						for d, keys in points do
							local faded = {}
							for i, point in keys do
								faded[i] = NumberSequenceKeypoint.new(point.Time, point.Value + (1 - point.Value) * a)
							end
							d.Transparency = NumberSequence.new(faded)
						end
						RunService.Heartbeat:Wait()
					end
				end)
			end

			on("Kanji", function()
				local at = current
				world("FinalImpact", at, 9)
				world("Extra", at * TURN, 3)
				winds(at)
				local lines = world("Lines", at + Vector3.new(0, find("Lines").Size.Y / 2, 0), 9)
				task.delay(1.75, function()
					for _, d in lines:GetDescendants() do
						if d:IsA("ParticleEmitter") then d.Enabled = false end
					end
				end)
				flash()
				burstMesh(at)
				local above = at * CFrame.new(0, 16, -16)
				local shown = {
					{ 0.625, Color3.fromRGB(150, 0, 0), 0.75, 0.3, 29 },
					{ 0.807, Color3.fromRGB(0, 150, 0), 0.75, 0.3, 29 },
					{ 0.989, Color3.fromRGB(150, 0, 150), 0.75, 0.3, 29 },
					{ 1.171, Color3.fromRGB(255, 90, 0), 1.85, 1, 33 },
				}
				for i, kanji in shown do
					task.delay(kanji[1], function()
						if not alive() then return end
						safe("fangs kanji", function()
							world("Kanji" .. i, above, 2.25)
							flash(kanji[2], 0.2, kanji[3])
							shake(0, kanji[4], kanji[5], 0.725, 0.75, 0.725)
						end)
					end)
				end
			end)
			table.sort(timeline, function(a, b) return a[1] < b[1] end)

			local finish = cameraPath[#cameraPath][1]
			local index = 1
			while now() - CUT < finish do
				assert(alive(), "cancelled")
				while timeline[index] and timeline[index][1] <= now() - CUT do
					local entry = timeline[index]
					safe("fangs " .. entry[2], entry[3])
					index += 1
				end
				RunService.Heartbeat:Wait()
			end

			stopFilming()
			local nearest, farthest = LocalPlayer.CameraMinZoomDistance, LocalPlayer.CameraMaxZoomDistance
			LocalPlayer.CameraMaxZoomDistance = 78
			LocalPlayer.CameraMinZoomDistance = 78
			camera.CFrame = current * CFrame.Angles(-math.pi / 8, 0, 0)
			flash()
			shake(0, 0.8, 29, 0.725, 0.75, 0.725)
			RunService.RenderStepped:Wait()
			RunService.RenderStepped:Wait()
			LocalPlayer.CameraMinZoomDistance = nearest
			LocalPlayer.CameraMaxZoomDistance = farthest

			waitUntil(hit.action.length)
		end, debug.traceback)

		if not ok and not string.find(tostring(err), "cancelled") then
			warn("[Fangs] " .. tostring(err))
		end
		for i = #undo, 1, -1 do
			safe("fangs cleanup", undo[i])
		end
		if not ok then
			for _, thing in spawned do thing:Destroy() end
		end
		busy = false
	end

	return function()
		local tool = Instance.new("Tool")
		tool.Name = "Fangs"
		tool.RequiresHandle = false
		tool.CanBeDropped = false
		tool.Parent = LocalPlayer:WaitForChild("Backpack")
		tool.Activated:Connect(cast)
	end
end
local giveFangsTool = setupFangs()

local function giveTools()
	giveTool("Flex Works", themes.flex)
	giveTool("JK'S FLEXWORKS", themes.jk)
	giveTool("JM'S SUS WORK", themes.jm)
	giveTool("WJ'S FLEXWORKS", themes.wj)
	giveTool("V'S FLEXWORKS", themes.v)
	giveAtomicTool()
	giveIronTool()
	giveFangsTool()
end

giveTools()
LocalPlayer.CharacterAdded:Connect(function()
	busy = false
	giveTools()
end)
