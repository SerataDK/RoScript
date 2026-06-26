-- Discord: dukalune | Roblox: gui007duktn

--[[
	AggressiveNPC - ModuleScript

	A complete NPC system with pathfinding, FOV-based detection, and combat.
	Built with metatables for OOP instantiation: the module is both the class definition
	and the prototype that each instance delegates to via __index.

	Each NPC instance is fully independent, it owns its own janitor, path object,
	loop, and combat state. Spawning multiple NPCs never shares state.

	Entry point: this module self-initializes on require via CollectionService.
	Place NPC models in the world tagged "AggressiveNPC", with templates in ServerStorage/NPCTemplates.
]]

-- Services
local Players            = game:GetService("Players")
local PathfindingService = game:GetService("PathfindingService")
local CollectionService  = game:GetService("CollectionService")
local RunService         = game:GetService("RunService")
local ServerStorage      = game:GetService("ServerStorage")

-- Constants
local FLAT      = Vector3.new(1, 0, 1) -- when multiplied by another vector3, it removes the Y axis
local Templates = ServerStorage:WaitForChild("NPCTemplates")

--  JANITOR
--  A small cleanup tracker.
local Janitor = {}
Janitor.__index = Janitor

function Janitor.new()
	local self = setmetatable({}, {__index = Janitor})
	self.Chores = {}
	return self
end

-- Accepts RBXScriptConnections, Instances, or plain functions.
-- Storing them all as callables keeps the cleanup loop uniform.
function Janitor:Add(_chore, ...)
	local chore = _chore
	if typeof(_chore) == "function" then
		local args = {...}
		chore = function() _chore(table.unpack(args)) end
	end
	table.insert(self.Chores, chore)
end

function Janitor:Clean()
	local i, chore = next(self.Chores)
	while #self.Chores > 0 do
		self.Chores[i] = nil
		if typeof(chore) == "RBXScriptConnection" then
			chore:Disconnect()
		elseif typeof(chore) == "function" then
			chore()
		elseif typeof(chore) == "Instance" and chore.ClassName == "AnimationTrack" then
			chore:Stop()
		else
			local success, result = pcall(function()
				chore:Destroy()
			end)
			if not success then
				warn("Janitor was not able to do chore: " .. result)
			end
		end
		i, chore = next(self.Chores)
	end
end

--  AGGRESSIVENPC CLASS
local AggressiveNPC = {}
AggressiveNPC.__index = AggressiveNPC

AggressiveNPC.NPCID   = "AggressiveNPC"
AggressiveNPC.AllNPCs = {}

AggressiveNPC.PathConfiguration = { AgentRadius = 2 } -- Pathfinding
AggressiveNPC.FollowDistance    = 3  -- studs behind the target where the NPC stops
AggressiveNPC.FollowMargin      = 1  -- minimum distance before re-issuing a MoveTo

-- Detection
AggressiveNPC.AlwaysDetectRadius = 10 -- Bypasses FOV so close-range threats are never missed,
AggressiveNPC.MaxDetectRadius    = 70
AggressiveNPC.DetectionFOV       = 80   -- half-angle in degrees from forward look vector
AggressiveNPC.DetectionCooldown  = 0.5  -- seconds between full detection sweeps

-- Combat
AggressiveNPC.InRangeDistance = 4   -- studs at which damage is applied
AggressiveNPC.AttackCooldown  = 1   -- seconds between swings
AggressiveNPC.AttackDamage    = 5

-- Respawn
AggressiveNPC.RespawnEnabled = true
AggressiveNPC.RespawnTime    = 3

-- Animation
AggressiveNPC.AttackAnimationId = "rbxassetid://114711119720121"


--  INIT  (called once at server start)
function AggressiveNPC:__init()
	
	-- Looping npcs
	for _, model in CollectionService:GetTagged(self.NPCID) do
		if model:IsDescendantOf(workspace) then
			self:new(model)
		end
	end
end

-- Post simulation loop
function AggressiveNPC:__PostSimulation(dt: number)
	for char, npc in self.AllNPCs do
		npc:OnPostSimulationLoop(dt)
	end
end

--  INSTANTIATION

-- Constructs a new NPC from an existing character model.
function AggressiveNPC:new(char: Model)

	-- Creating object
	local npc = setmetatable({}, { __index = self })
	npc.Janitor       = Janitor.new()
	npc.MoveToJanitor = Janitor.new(); npc.Janitor:Add(npc.MoveToJanitor)
	npc.Character     = char
	npc.Path          = PathfindingService:CreatePath(self.PathConfiguration)

	-- Memory properties
	npc.OriginCFrame = char:GetPivot() -- saved so the NPC can return home after losing a target
	npc.Loops = {}; npc.Janitor:Add(function() table.clear(npc.Loops) end)

	-- Movement properties
	npc.CurrentPathWaypoints = nil
	npc.CurrentDestination   = nil
	
	-- Combat state
	npc.CurrentTarget  = nil
	npc.AttackDebounce = false
	npc.AttackTrack = nil  -- cached so we never load the same animation twice

	-- Server takes network ownership of all parts
	for _, part in char:GetDescendants() do
		if part:IsA("BasePart") then
			part:SetNetworkOwner(nil)
		end
	end

	-- Respawn - clone from template so the new instance starts from a clean slate
	local hum: Humanoid = char.Humanoid
	if hum then
		npc.Janitor:Add(hum.Died:Connect(function()
			if not npc.RespawnEnabled then return end

			task.wait(npc.RespawnTime)

			local template = Templates and Templates:FindFirstChild(char.Name)
			if template then
				local clone = template:Clone()
				clone.Parent = workspace
				clone:PivotTo(npc.OriginCFrame)
				self:new(clone)
			else
				warn(`No template was found for {char.Name}`)
			end

			npc:Destroy()
			char:Destroy()
		end))
	end
	
	-- Starting detection loop
	npc:DetectionLoop(function(...)
		npc:EnemiesDetected(...)
	end, function(...)
		npc:EnemiesNotDetected(...)
	end)
	
	self.AllNPCs[char] = npc
	npc.Janitor:Add(function() self.AllNPCs[char] = nil end)
	return npc
end

--  LOOP SYSTEM
function AggressiveNPC:OnPostSimulationLoop(dt: number)
	for _, loop in self.Loops do
		loop.Callback(dt, loop.Properties) -- runs the callback function for the loop
	end
end

-- Registers a named per-frame callback with its own state table and optional teardown.
function AggressiveNPC:ConfigureLoop(name: string, properties: {}, callback: (number, {}) -> (), removeCallback: (({})) -> ()?)
	self.Loops[name] = {
		Properties     = properties,
		Callback       = callback,
		RemoveCallback = removeCallback,
	}
end

-- Stops a named loop and runs its cleanup function if provided.
function AggressiveNPC:RemoveLoop(name: string)
	local loop = self.Loops[name]
	if not loop then return end

	if loop.RemoveCallback then
		loop.RemoveCallback(loop.Properties)
	end
	self.Loops[name] = nil
end

--  DETECTION
function AggressiveNPC:DetectionLoop(detecedCallback: ({Model}) -> (), notDetecedCallback: () -> (), params: RaycastParams?)
	
	-- Creating new loop
	self:ConfigureLoop("DetectionLoop", {
		DetectedCallback    = detecedCallback,
		NotDetectedCallback = notDetecedCallback,
		RaycastParams       = params,
		Debounce            = false,
	}, function(_, properties)
		if properties.Debounce then return end
		properties.Debounce = true

		-- Finding all characters
		local allCharacters: { Model } = {}
		for _, player in Players:GetPlayers() do
			if player.Character then
				table.insert(allCharacters, player.Character)
			end
		end

		-- Checking detected characters
		local detected: { Model } = {}
		for _, eChar in allCharacters do
			
			-- Character variables
			local eRoot = eChar:FindFirstChild("HumanoidRootPart")
			local eHum  = eChar:FindFirstChildOfClass("Humanoid")
			if not eRoot or not eHum or eHum.Health <= 0 then continue end

			-- Checking if part in sight
			if self:IsPartInSight(eRoot, properties.RaycastParams or self:BuildRayParams({eRoot}), true) then
				table.insert(detected, eChar)
			end
		end

		-- Running callback
		if #detected > 0 then
			self:EnemiesDetected(detected)
		else
			self:EnemiesNotDetected()
		end
		
		-- Debounce
		task.delay(self.DetectionCooldown, function()
			properties.Debounce = false
		end)
	end)
end

-- Combines distance check, FOV angle check, and a raycast into one visibility test.
function AggressiveNPC:IsPartInSight(part: BasePart, params: RaycastParams?, siblings: boolean?): boolean
	
	-- Character variables
	local root = self.Character:FindFirstChild("HumanoidRootPart")
	if not root then return false end
	
	-- Checking distance/radius
	local distance: number  = (part.Position - root.Position).Magnitude
	local inMinDistance: boolean = distance <= self.AlwaysDetectRadius
	local inDistance: boolean    = distance <= self.MaxDetectRadius
	if not inDistance then return false end
	
	-- Checking field of view angles
	local rootLook: Vector3 = root.CFrame.LookVector
	local toPart: Vector3   = (part.Position - root.Position).Unit
	local dot: number       = rootLook:Dot(toPart)
	local angle: number     = math.deg(math.acos(math.clamp(dot, -1, 1)))
	local inFOV: boolean    = angle <= self.DetectionFOV
	if not inFOV and not inMinDistance then return false end

	-- Checking raycast
	if not params then
		params = self:BuildRayParams({part})
	end

	local result: RaycastResult = workspace:Raycast(root.Position, toPart * (distance + 5), params)
	if not result then return false end
	local rayHit: boolean = result.Instance == part or (siblings and result.Instance:IsDescendantOf(part.Parent))
	if not rayHit then return false end
	
	-- Part is in sight
	return true
end

-- Builds RaycastParams that exclude all NPC characters except the ones in include.
-- Without this, NPC hitboxes would occlude each other and break detection.
function AggressiveNPC:BuildRayParams(include: { Instance }): RaycastParams
	include = include or {} -- default to empty table if not provided
	
	-- Getting all NPC characters for ignore list
	local allNPCChars = {}
	for npcChar, npc in self.AllNPCs do
		
		-- Looping include list
		local shouldInclude = false
		for _, includeObj in include do
			if npcChar:IsAncestorOf(includeObj) then
				shouldInclude = true
				break
			end
		end
		
		-- Adding to list
		if not shouldInclude then
			table.insert(allNPCChars, npcChar)
		end
	end
	
	-- Creating exclude list
	local exclude = {self.Character}
	for _, npcChar in allNPCChars do
		table.insert(exclude, npcChar)
	end
	
	-- Creating parameters
	local params = RaycastParams.new()
	params.FilterDescendantsInstances = exclude
	params.FilterType = Enum.RaycastFilterType.Exclude
	
	-- Returning
	return params
end

--  COMBAT LOGIC

-- Selects the closest visible enemy as the new target.
function AggressiveNPC:EnemiesDetected(enemies: { Model })
	
	-- Character variables
	local char: Model   = self.Character
	local root: BasePart = char:FindFirstChild("HumanoidRootPart"); if not root then return end
	
	-- Finding closest enemy
	local enemy: Model      = nil
	local enemyDist: number = nil
	for _, eChar: Model in enemies do
		
		-- Enemy character variables
		local eRoot: BasePart = eChar:FindFirstChild("HumanoidRootPart"); if not eRoot then continue end
		local dist: number    = (root.Position - eRoot.Position).Magnitude
		
		-- Checking distance
		if enemy == nil or dist < enemyDist then
			enemy     = eChar
			enemyDist = dist
		end
	end
	
	-- Setting as target
	self:SetAsTarget(enemy)
end

-- Decides whether to abandon the chase or keep following.
function AggressiveNPC:EnemiesNotDetected()
	if not self.CurrentTarget then return end
	
	-- Character variables
	local eChar: Model    = self.CurrentTarget
	local eHum: Humanoid  = eChar:FindFirstChild("Humanoid")
	
	-- Checking distance
	local distance: number = self:CalculateWalkDistance()
	
	-- Ending chase
	if distance > self.MaxDetectRadius or eHum == nil or eHum.Health <= 0 then
		self:RemoveLoop("FollowPart")
		self.CurrentTarget = nil
		
		-- Returning to original location
		self:MoveToLocation(self.OriginCFrame.Position)
	end
end

-- Starts following the target if it changed, then checks melee range.
function AggressiveNPC:SetAsTarget(eChar: Model)
	
	-- Character variables
	local char: Model   = self.Character
	local root: BasePart = char:FindFirstChild("HumanoidRootPart"); if not root then return end
	local eRoot: BasePart = eChar:FindFirstChild("HumanoidRootPart"); if not eRoot then return end
	
	-- Setting target if not already
	if self.CurrentTarget ~= eChar then
		self:FollowPart(eRoot)
		self.CurrentTarget = eChar
	end
	
	-- Checking distance
	local dist: number = (eRoot.Position - root.Position).Magnitude
	if dist <= self.InRangeDistance then
		self:AttemptAttack(eChar)
	end
end

--  Attempting attack. Applies damage once per cooldown window.
function AggressiveNPC:AttemptAttack(eChar: Model)
	if self.AttackDebounce then return end
	self.AttackDebounce = true
	
	-- Play animation
	local humanoid = self.Character:FindFirstChild("Humanoid")
	if humanoid then
		local animator = humanoid:FindFirstChild("Animator")
		if animator then
			-- Load once and reuse
			if not self.AttackTrack then
				local animation = Instance.new("Animation")
				animation.AnimationId = self.AttackAnimationId
				self.AttackTrack = animator:LoadAnimation(animation)
				animation:Destroy()

				self.AttackTrack:GetMarkerReachedSignal("Damage"):Connect(function()
					local target = self.CurrentTarget  -- reads current target at hit time, not at attack start
					if not target then return end
					local eHum = eChar:FindFirstChild("Humanoid")
					if eHum and eHum.Health > 0 then
						eHum:TakeDamage(self.AttackDamage)
					end
				end)
			end
			self.AttackTrack:Play()
		end
	end
	
	-- Attack cooldown
	task.delay(self.AttackCooldown, function()
		self.AttackDebounce = false
	end)
end

--  NAVIGATION

-- Follows a moving part each frame
function AggressiveNPC:FollowPart(part: BasePart, includeSiblings: boolean?, params: RaycastParams?)
	
	-- Starting follow loop
	self:ConfigureLoop("FollowPart", {
		Part           = part;
		IncludeSiblings = includeSiblings;
		Debounce       = false;
		RaycastParams  = params;
	}, function(dt: number, properties: {})
		if properties.Debounce then return end
		properties.Debounce = true
		
		-- Finding character variables
		local char = self.Character
		local hum  = char:FindFirstChild("Humanoid"); if not hum then return end
		local root = char:FindFirstChild("HumanoidRootPart"); if not root then return end
		
		-- Calculating goal position
		local goalPos = properties.Part.Position + (root.Position - properties.Part.Position).Unit * self.FollowDistance
		self.CurrentDestination = goalPos

		-- Checking if the path is clear
		local rayParams = properties.RaycastParams or self:BuildRayParams({part})
		local goalDir   = (goalPos - root.Position).Unit
		local goalMag   = (goalPos - root.Position).Magnitude
		local result    = workspace:Raycast(root.Position, goalDir * (goalMag + 5), rayParams)

		self.MoveToJanitor:Clean()  -- end previous movetolocations
		if result and (result.Instance == part or (includeSiblings and result.Instance:IsDescendantOf(part.Parent))) then
			-- The NPC will stand up if they are sitting or lying down
			if hum.Sit or hum.PlatformStand then hum.Jump = true end
			
			-- Direct path
			hum:MoveTo(goalPos)

		else -- straight path is obstructed, use pathfinding
			
			-- Calculating path
			local success, err = pcall(function()
				self.Path:ComputeAsync(root.Position, goalPos)
			end)
			if not success then
				warn("An error ocurred while pathfinding: " .. err)
				properties.Debounce = false
				return
			end
			
			-- Finding first location
			local waypoints = self.Path:GetWaypoints(); self.CurrentPathWaypoints = waypoints
			local firstPoint: PathWaypoint = nil

			for i, waypoint in waypoints do
				if i ~= 1 and ((waypoint.Position - root.Position) * FLAT).Magnitude > self.FollowMargin then
					firstPoint = waypoint
					break
				end
			end
			
			-- Moving to first point
			if firstPoint then
				
				-- Moving to waypoint
				if firstPoint.Action == Enum.PathWaypointAction.Jump then
					hum:MoveTo(firstPoint.Position)
					hum.Jump = true
					hum.MoveToFinished:Wait()
				elseif firstPoint.Action == Enum.PathWaypointAction.Walk then
					hum:MoveTo(firstPoint.Position)
				end
			end
		end
		
		-- Debounce
		properties.Debounce = false

	end, function(properties: {})
		while properties.Debounce do task.wait() end
		self.CurrentPathWaypoints = nil
		self.CurrentDestination   = nil
	end)
end

-- Moving to a fixed world position, processing each waypoint in sequence.
function AggressiveNPC:MoveToLocation(location: Vector3)
	
	-- resets moveto stuf
	self.MoveToJanitor:Clean()
	
	-- sets canceled to true if janitor is cleaned
	local pathCanceled = false; self.MoveToJanitor:Add(function() pathCanceled = true end)
	
	-- Character variables
	local char = self.Character
	local hum  = char:FindFirstChild("Humanoid"); if not hum then return end
	local root = char:FindFirstChild("HumanoidRootPart"); if not root then return end
	
	-- Calculating path
	local success, err = pcall(function()
		self.Path:ComputeAsync(root.Position, location) -- find path to lcoation
	end)
	if not success then
		warn("An error ocurred while pathfinding: " .. err)
		return
	end
	
	-- Moving along path
	local waypoints = self.Path:GetWaypoints()
	self.CurrentPathWaypoints = waypoints  -- these two properties will be usedt o calculate the distance that the NPC is currently walking
	self.CurrentDestination   = location

	for _, waypoint: PathWaypoint in waypoints do
		if pathCanceled then return end -- cancel path when janitor cleaned
		if waypoint.Action == Enum.PathWaypointAction.Jump then
			-- Moving
			hum:MoveTo(waypoint.Position)
			hum.Jump = true
			hum.MoveToFinished:Wait()
			
		elseif waypoint.Action == Enum.PathWaypointAction.Walk then
			hum:MoveTo(waypoint.Position)
			hum.MoveToFinished:Wait()
		end
	end
	
	-- Updating direction
	if not pathCanceled then -- if path was canceled, that means another move was started
		self.CurrentPathWaypoints = nil
		self.CurrentDestination   = nil
	end
end

-- Calculating walk distance
function AggressiveNPC:CalculateWalkDistance(): number
	
	-- Character variables
	local char: Model    = self.Character
	local root: BasePart = char.HumanoidRootPart
	
	-- Checking current path
	if self.CurrentPathWaypoints ~= nil then -- NPC is using pathfinding
		
		-- Calculating total distance
		local distance  = 0
		local lastPos: Vector3 = root.Position

		for _, waypoint: PathWaypoint in self.CurrentPathWaypoints do
			distance += (lastPos - waypoint.Position).Magnitude
			lastPos = waypoint.Position
		end
		
		-- Returning
		return distance

	elseif self.CurrentDestination ~= nil then -- NPC is walking in a straight path
		return (self.CurrentDestination - root.Position).Magnitude
	else
		warn("NPC has no current destination or path.")
		return 0
	end
end

--  CLEANUP
function AggressiveNPC:Destroy()
	self.MoveToJanitor:Clean()
	self.Janitor:Clean()
end

--  RUNTIME
RunService.PostSimulation:Connect(function(dt)
	AggressiveNPC:__PostSimulation(dt)
end)

-- Self-initializes
AggressiveNPC:__init()

-- Returning
return AggressiveNPC