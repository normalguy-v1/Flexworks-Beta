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
		music.SoundId = getcustomasset(fetch("ufw.mp3"))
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
		jkMusic.SoundId = getcustomasset(get("Jknew.mp3"))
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
		sound.SoundId = getcustomasset(get("https://github.com/normalguy-v1/Unlimiteds/raw/refs/heads/main/JM.mp3", "ufw_jm_JM.mp3"))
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
		sound.SoundId = getcustomasset(get("WJ.mp3", "ufw_wj_WJ_v2.mp3"))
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
		sound.SoundId = getcustomasset(get("V.mp3", "ufw_v_V.mp3"))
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

local function makeR6(char)
	local humanoid = char:FindFirstChildOfClass("Humanoid")
	local realRoot = char.HumanoidRootPart

	local rig = Instance.new("Model")
	rig.Name = char.Name .. "_R6"

	local function part(name, size, source)
		local p = Instance.new("Part")
		p.Name, p.Size, p.CanCollide, p.Massless = name, size, false, true
		p.TopSurface, p.BottomSurface = Enum.SurfaceType.Smooth, Enum.SurfaceType.Smooth
		local from = source and char:FindFirstChild(source)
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
		Camera.CameraSubject = humanoid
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

local function giveTools()
	giveTool("Flex Works", themes.flex)
	giveTool("JK'S FLEXWORKS", themes.jk)
	giveTool("JM'S SUS WORK", themes.jm)
	giveTool("WJ'S FLEXWORKS", themes.wj)
	giveTool("V'S FLEXWORKS", themes.v)
end

giveTools()
LocalPlayer.CharacterAdded:Connect(function()
	busy = false
	giveTools()
end)
