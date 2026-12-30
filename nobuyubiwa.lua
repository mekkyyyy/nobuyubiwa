local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local VirtualInputManager = game:GetService("VirtualInputManager")
local Workspace = game:GetService("Workspace")

local player = Players.LocalPlayer

-- ▼ 攻撃設定（無制限・確認でき次第即撃ち）
local AIM_Y_OFFSET = 0.0
local FIRE_INTERVAL = 0.25
local FIRE_DETECT_RANGE = math.huge
local DEFAULT_FIRE_ENABLED = true

-- ▼ ターゲット除外設定（Yubiwa2 を開始から30秒間スキップ）
local YUBIWA2_IGNORE_DURATION = 30.0

-- ▼ 近距離・自分座標撃ち設定（ファーム開始50秒後に有効化）
local SELF_FIRE_ENABLE_DELAY = 50.0 -- 有効になるまでの秒数
local SELF_FIRE_DISTANCE = 15.0     -- この距離以内に敵がいるときに自分の足元(真下)へ撃つ

-- ▼ 武器連携設定（GravityGun -> XShotgun -> GravityGun：約1秒サイクル）
local PRIMARY_WEAPON_NAME = "GravityGun"
local SECONDARY_WEAPON_NAME = "XShotgun"
local SECONDARY_EQUIP_DELAY = 0.45 -- XShotgun に持ち替えてから撃つまでの待機（秒）
local RETURN_PRIMARY_DELAY = 0.35  -- XShotgun 発射後に GravityGun へ戻すまでの待機（秒）
local EQUIP_RETRY_INTERVAL = 1.2

-- ▼ 移動・浮遊・一定距離キープ設定（Anchorなし・壁抜け・YubiwaUnit優先）
local MOVE_ENABLED_DEFAULT = true
local MOVE_DETECT_RANGE = math.huge
local MOVE_SPEED = 18.8
local FLOAT_HEIGHT = 7.0
local MIN_FLOAT_HEIGHT = 0.0
local MAX_FLOAT_HEIGHT = 40.0
local FLOAT_HEIGHT_STEP = 1.0

local KEEP_DISTANCE = 15.0          -- Yubiwa と保つ目標水平距離
local MIN_KEEP_DISTANCE = 0.0
local MAX_KEEP_DISTANCE = 140.0
local KEEP_DISTANCE_STEP = 5.0
local KEEP_DISTANCE_TOLERANCE = 2.0 -- この誤差範囲内なら停止してホバー維持
local USE_VELOCITY_PUSH = true

-- ▼ 勝敗再戦・敗北チケット購入設定
local BOSS_DIFFICULTY = "Yubiwa:Normal"
local BUY_RESET_GUARD_DELAY = 7.0
local BOSS_SELECT_DELAY = 2.0
local ALTERNATE_INTERVAL = 0.7
local ALTERNATE_MAX_TRIES = 20
local READY_AFTER_SUCCESS = 1.0
local GO_AFTER_READY = 14.0
local RESUME_AFTER_GO = 5.0
local QUEUE_TRIGGER_DEBOUNCE = 3.0
local QUEUE_RETRY_INTERVAL = 1.0
local MAX_QUEUE_RETRIES = 5

local fireEnabled = DEFAULT_FIRE_ENABLED
local moveEnabled = MOVE_ENABLED_DEFAULT
local isGlobalPaused = false
local destroyed = false

local pausedForQueue = false
local isQueueSequenceRunning = false
local lastQueueTriggerTime = 0
local lastEquipTime = 0
local isComboFiring = false -- 持ち替え〜XShotgun発射中にHeartbeatが装備を奪わないためのロック
local farmStartTime = os.clock() -- ファーム開始時刻

local isNoclipActive = false
local savedCanCollide = {}
local hoverForce = nil
local hoverAttachment = nil
local moveLinearVelocity = nil

local function getRemotesFolder()
	return ReplicatedStorage:FindFirstChild("Remotes")
end

local function waitIfActive(seconds)
	local elapsed = 0
	while elapsed < seconds do
		if destroyed or isGlobalPaused then
			return false
		end
		elapsed += task.wait(0.05)
	end
	return not (destroyed or isGlobalPaused)
end

-- ▼ 武器装備ヘルパー（キー指定フォールバック付き）
local function pressKeyCode(keyCode)
	pcall(function()
		VirtualInputManager:SendKeyEvent(true, keyCode, false, game)
		task.delay(0.05, function()
			pcall(function()
				VirtualInputManager:SendKeyEvent(false, keyCode, false, game)
			end)
		end)
	end)
end

local function findWeaponTool(container, targetName)
	if not container then
		return nil
	end
	local lowerTarget = string.lower(targetName)
	for _, item in ipairs(container:GetChildren()) do
		if item:IsA("Tool") then
			local lowerName = string.lower(item.Name)
			if lowerName == lowerTarget or string.find(lowerName, lowerTarget, 1, true) then
				return item
			end
		end
	end
	return nil
end

local function isWeaponEquipped(char, targetName)
	if not char then
		return false
	end
	return findWeaponTool(char, targetName) ~= nil
end

local function equipWeapon(char, hum, targetName, fallbackKeyCode)
	if not char then
		return false
	end
	if isWeaponEquipped(char, targetName) then
		return true
	end
	local backpack = player:FindFirstChildOfClass("Backpack")
	local weapon = findWeaponTool(backpack, targetName) or findWeaponTool(char, targetName)
	if weapon and hum then
		local ok = pcall(function()
			hum:EquipTool(weapon)
		end)
		if ok and isWeaponEquipped(char, targetName) then
			return true
		end
	end
	if fallbackKeyCode then
		pressKeyCode(fallbackKeyCode)
	end
	return isWeaponEquipped(char, targetName)
end

local function ensurePrimaryWeaponEquipped(char, hum, now)
	if not char or isGlobalPaused or isComboFiring then
		return
	end
	if not isWeaponEquipped(char, PRIMARY_WEAPON_NAME) and (now - lastEquipTime >= EQUIP_RETRY_INTERVAL) then
		lastEquipTime = now
		equipWeapon(char, hum, PRIMARY_WEAPON_NAME, Enum.KeyCode.One)
	end
end

local function getRiderPart(enemy)
	if not enemy or not enemy.Parent then
		return nil
	end
	if enemy.Name == "Yubiwa_Rider" and enemy:IsA("BasePart") then
		return enemy
	end
	local rider = enemy:FindFirstChild("Yubiwa_Rider", true)
	if rider and rider:IsA("BasePart") then
		return rider
	end
	return nil
end

local function getBodyPartForShotgun(enemy)
	if not enemy or not enemy.Parent then
		return nil
	end
	local body = enemy:FindFirstChild("Yubiwa_Body", true)
	if body and body:IsA("BasePart") then
		return body
	end
	local rider = getRiderPart(enemy)
	if rider then
		return rider
	end
	if enemy:IsA("BasePart") then
		return enemy
	end
	return enemy:FindFirstChildWhichIsA("BasePart", true)
end

local function getUnitMovePos(unit)
	if not unit or not unit.Parent then
		return nil
	end
	if unit:IsA("BasePart") then
		return unit.Position
	end
	if unit:IsA("Model") then
		local ok, pivot = pcall(function()
			return unit:GetPivot()
		end)
		if ok and pivot then
			return pivot.Position
		end
		local primary = unit.PrimaryPart or unit:FindFirstChildWhichIsA("BasePart", true)
		if primary then
			return primary.Position
		end
	end
	local rider = getRiderPart(unit)
	return rider and rider.Position or nil
end

local function isEnemyAlive(enemy)
	if not enemy or not enemy.Parent then
		return false
	end

	-- ▼ 確定した死亡判定（BossHP <= 0 または Action == "Down"）
	local bossHP = enemy:GetAttribute("BossHP")
	if typeof(bossHP) == "number" and bossHP <= 0 then
		return false
	end
	if enemy:GetAttribute("Action") == "Down" then
		return false
	end

	local hum = enemy:FindFirstChildOfClass("Humanoid")
	if hum and hum.Health <= 0 then
		return false
	end
	local hpAttr = enemy:GetAttribute("Health") or enemy:GetAttribute("HP") or enemy:GetAttribute("CurrentHP")
	if typeof(hpAttr) == "number" and hpAttr <= 0 then
		return false
	end
	if enemy:GetAttribute("Dead") == true or enemy:GetAttribute("IsDead") == true then
		return false
	end
	return getUnitMovePos(enemy) ~= nil
end

local function isYubiwa2Ignored(unit, now)
	if not unit then
		return false
	end
	if (now - farmStartTime) >= YUBIWA2_IGNORE_DURATION then
		return false
	end
	local lowerName = string.lower(unit.Name)
	return lowerName == "yubiwa2"
end

local function isUnitTargetable(unit, now)
	if not isEnemyAlive(unit) then
		return false
	end
	if isYubiwa2Ignored(unit, now) then
		return false
	end
	return true
end

local function flatDistXZ(a, b)
	return Vector3.new(a.X - b.X, 0, a.Z - b.Z).Magnitude
end

local function collectUnits(now)
	local results = {}
	local arenas = Workspace:FindFirstChild("Arenas")
	if arenas then
		for _, arena in ipairs(arenas:GetChildren()) do
			local units = arena:FindFirstChild("YubiwaUnits")
			if units then
				for _, unit in ipairs(units:GetChildren()) do
					if isUnitTargetable(unit, now) then
						table.insert(results, unit)
					end
				end
			end
		end
	end

	if #results == 0 then
		for _, desc in ipairs(Workspace:GetDescendants()) do
			if desc.Name == "Yubiwa_Rider" and desc:IsA("BasePart") then
				local unit = desc.Parent
				if unit and isUnitTargetable(unit, now) then
					table.insert(results, unit)
				end
			end
		end
	end

	return results
end

local function findNearestUnitForMove(fromPos, maxRange, now)
	local candidates = collectUnits(now)
	local bestUnit, bestPos = nil, nil
	local bestDist = maxRange or math.huge

	for _, unit in ipairs(candidates) do
		local pos = getUnitMovePos(unit)
		if pos then
			local d = flatDistXZ(fromPos, pos)
			if d <= bestDist then
				bestDist = d
				bestUnit = unit
				bestPos = pos
			end
		end
	end

	return bestUnit, bestPos
end

local function findRiderForImmediateFire(fromPos, maxRange, now)
	local candidates = collectUnits(now)
	local bestUnit, bestPos = nil, nil
	local bestDist = maxRange or math.huge

	for _, unit in ipairs(candidates) do
		local rider = getRiderPart(unit)
		if rider then
			local d = flatDistXZ(fromPos, rider.Position)
			if d <= bestDist then
				bestDist = d
				bestUnit = unit
				bestPos = rider.Position
			end
		end
	end

	return bestUnit, bestPos
end

local function fireGravityGunAtDir(dir)
	local remotes = getRemotesFolder()
	local weaponFire = remotes and remotes:FindFirstChild("WeaponFire")
	if not weaponFire or not weaponFire:IsA("RemoteEvent") then
		return false
	end

	return pcall(function()
		weaponFire:FireServer({
			[1] = dir,
		})
	end)
end

local function fireGravityGunAtPos(root, targetPos)
	local aimPos = targetPos + Vector3.new(0, AIM_Y_OFFSET, 0)
	local diff = aimPos - root.Position
	if diff.Magnitude < 1e-4 then
		return false
	end
	return fireGravityGunAtDir(diff.Unit)
end

-- ▼ XShotgun 射撃（提示された outgoing 形式に準拠）
local function fireXShotgunAtUnit(root, unit)
	local remotes = getRemotesFolder()
	local weaponFire = remotes and remotes:FindFirstChild("WeaponFire")
	if not weaponFire or not weaponFire:IsA("RemoteEvent") then
		return false
	end

	local hitPart = getBodyPartForShotgun(unit)
	if not hitPart or not hitPart.Parent then
		return false
	end

	local hitPos = hitPart.Position + Vector3.new(0, AIM_Y_OFFSET, 0)
	local diff = hitPos - root.Position
	if diff.Magnitude < 1e-4 then
		return false
	end

	local dir = diff.Unit
	local normal = -dir
	local localPos = hitPart.CFrame:PointToObjectSpace(hitPos)

	return pcall(function()
		weaponFire:FireServer(
			{
				[1] = dir,
			},
			{
				["part"] = hitPart,
				["n"] = normal,
				["lp"] = localPos,
				["pos"] = hitPos,
			}
		)
	end)
end

local function clearHoverConstraints()
	if moveLinearVelocity then
		moveLinearVelocity:Destroy()
		moveLinearVelocity = nil
	end
	if hoverForce then
		hoverForce:Destroy()
		hoverForce = nil
	end
	if hoverAttachment then
		hoverAttachment:Destroy()
		hoverAttachment = nil
	end
end

local function ensureHoverConstraints(char, root)
	if not char or not root then
		return
	end
	if hoverForce and hoverForce.Parent == root and hoverAttachment and hoverAttachment.Parent == root then
		return
	end
	clearHoverConstraints()

	local att = Instance.new("Attachment")
	att.Name = "AutoHoverAttachment"
	att.Parent = root

	local vf = Instance.new("VectorForce")
	vf.Name = "AutoHoverForce"
	vf.Attachment0 = att
	vf.ApplyAtCenterOfMass = true
	vf.RelativeTo = Enum.ActuatorRelativeTo.World
	vf.Parent = root

	local lv = Instance.new("LinearVelocity")
	lv.Name = "AutoHoverVelocity"
	lv.Attachment0 = att
	lv.RelativeTo = Enum.ActuatorRelativeTo.World
	lv.VelocityConstraintMode = Enum.VelocityConstraintMode.Vector
	lv.MaxForce = 1e5
	lv.VectorVelocity = Vector3.zero
	lv.Enabled = USE_VELOCITY_PUSH
	lv.Parent = root

	hoverAttachment = att
	hoverForce = vf
	moveLinearVelocity = lv

	local totalMass = 0
	for _, desc in ipairs(char:GetDescendants()) do
		if desc:IsA("BasePart") and not desc.Massless then
			totalMass += desc:GetMass()
		end
	end
	vf.Force = Vector3.new(0, totalMass * Workspace.Gravity, 0)
end

local function applyNoclip(char, active)
	if not char then
		return
	end
	if active then
		for _, desc in ipairs(char:GetDescendants()) do
			if desc:IsA("BasePart") then
				if savedCanCollide[desc] == nil then
					savedCanCollide[desc] = desc.CanCollide
				end
				if desc.CanCollide then
					desc.CanCollide = false
				end
			end
		end
	else
		for part, orig in pairs(savedCanCollide) do
			if part and part.Parent and part:IsA("BasePart") then
				part.CanCollide = orig
			end
		end
		table.clear(savedCanCollide)
	end
end

local function setMoveState(char, hum, root, active)
	if active then
		isNoclipActive = true
		if root then
			root.Anchored = false
			ensureHoverConstraints(char, root)
		end
		if hum then
			hum.PlatformStand = true
		end
		applyNoclip(char, true)
	else
		isNoclipActive = false
		clearHoverConstraints()
		if root then
			root.Anchored = false
			root.AssemblyAngularVelocity = Vector3.zero
		end
		if hum and hum.PlatformStand then
			hum.PlatformStand = false
		end
		if next(savedCanCollide) ~= nil then
			applyNoclip(char, false)
		end
	end
end

-- ▼ 勝敗再戦・敗北チケット購入
local function isSuccessResponse(ok, res)
	if not ok then
		return false
	end
	if res == false or res == nil then
		return false
	end
	return true
end

local function invokeQueueOnce(argsList)
	if destroyed or isGlobalPaused then
		return false, "paused"
	end
	local remotes = getRemotesFolder()
	local queueRequest = remotes and remotes:FindFirstChild("QueueRequest")
	if not queueRequest then
		warn("[Queue] QueueRequest が見つからないよ")
		return false, "missing_remote"
	end
	if queueRequest:IsA("RemoteFunction") then
		return pcall(function()
			return queueRequest:InvokeServer(table.unpack(argsList))
		end)
	elseif queueRequest:IsA("RemoteEvent") then
		local ok, err = pcall(function()
			queueRequest:FireServer(table.unpack(argsList))
		end)
		return ok, err
	end
	return false, "invalid_class"
end

local function invokeBossOrRematchAlternating()
	for i = 1, ALTERNATE_MAX_TRIES do
		if destroyed or isGlobalPaused then
			return false
		end
		local isBossTurn = (i % 2 == 1)
		local label = isBossTurn and ("boss, " .. BOSS_DIFFICULTY) or "rematch"
		local args = isBossTurn and { "boss", BOSS_DIFFICULTY } or { "rematch" }

		local ok, res = invokeQueueOnce(args)
		print(string.format("[Queue] 交互送信 %s (試行 %d/%d) -> ok=%s, res=%s", label, i, ALTERNATE_MAX_TRIES, tostring(ok), tostring(res)))

		if isSuccessResponse(ok, res) then
			print(string.format("[Queue] %s が成功！ready へ進みます", label))
			return true
		end

		if i < ALTERNATE_MAX_TRIES then
			if not waitIfActive(ALTERNATE_INTERVAL) then
				return false
			end
		end
	end

	warn("[Queue] 交互送信が上限まで成功しなかったよ")
	return false
end

local function invokeQueueUntilSuccess(label, argsList)
	for attempt = 1, MAX_QUEUE_RETRIES do
		if destroyed or isGlobalPaused then
			return false
		end
		local ok, res = invokeQueueOnce(argsList)
		print(string.format("[Queue] %s (試行 %d/%d) -> ok=%s, res=%s", label, attempt, MAX_QUEUE_RETRIES, tostring(ok), tostring(res)))

		if isSuccessResponse(ok, res) then
			return true
		end

		if attempt < MAX_QUEUE_RETRIES then
			if not waitIfActive(QUEUE_RETRY_INTERVAL) then
				return false
			end
		end
	end

	warn(string.format("[Queue] %s が上限（%d回）まで成功しなかったよ", label, MAX_QUEUE_RETRIES))
	return false
end

local function buyResetGuard()
	if destroyed or isGlobalPaused then
		return
	end
	local remotes = getRemotesFolder()
	local shopRequest = remotes and remotes:FindFirstChild("ShopRequest")
	if not shopRequest or not shopRequest:IsA("RemoteFunction") then
		warn("[Shop] ShopRequest が見つからないよ")
		return
	end
	local ok, res = pcall(function()
		return shopRequest:InvokeServer("buyResetGuard")
	end)
	print(string.format("[Shop] buyResetGuard -> ok=%s, res=%s", tostring(ok), tostring(res)))
end

local function startPostMatchQueueSequence(sourceName, reasonData)
	if destroyed or isGlobalPaused then
		return
	end
	local now = os.clock()
	if isQueueSequenceRunning or (now - lastQueueTriggerTime < QUEUE_TRIGGER_DEBOUNCE) then
		return
	end
	lastQueueTriggerTime = now
	isQueueSequenceRunning = true
	pausedForQueue = true

	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")
	setMoveState(char, hum, root, false)

	local reasonText = ""
	if typeof(reasonData) == "table" and reasonData.Reason then
		reasonText = tostring(reasonData.Reason)
	elseif typeof(reasonData) == "string" then
		reasonText = reasonData
	end

	if sourceName == "WeaponDropFx" then
		print(string.format("[Shop] 敗北検知 → %.0f秒後に buyResetGuard を送信します", BUY_RESET_GUARD_DELAY))
		task.spawn(function()
			if waitIfActive(BUY_RESET_GUARD_DELAY) then
				buyResetGuard()
			end
		end)
	end

	print(string.format("[Queue] %s 受信 (%s)：一時停止 → %.0f秒後に %s / rematch 交互送信開始", sourceName, reasonText, BOSS_SELECT_DELAY, BOSS_DIFFICULTY))

	task.spawn(function()
		local completed = false
		repeat
			if not waitIfActive(BOSS_SELECT_DELAY) then
				break
			end
			invokeBossOrRematchAlternating()
			if not waitIfActive(READY_AFTER_SUCCESS) then
				break
			end
			invokeQueueUntilSuccess("ready", { "ready", true })
			if not waitIfActive(GO_AFTER_READY) then
				break
			end
			invokeQueueUntilSuccess("go", { "go", true })
			print(string.format("[Queue] go 送信完了 → %.0f秒後に再開", RESUME_AFTER_GO))
			if not waitIfActive(RESUME_AFTER_GO) then
				break
			end
			completed = true
		until true

		pausedForQueue = false
		isQueueSequenceRunning = false
		if completed then
			farmStartTime = os.clock() -- 再開時にタイマーをリセット
			print("[Queue] ゆびわファーム再開！（30秒間 Yubiwa2 スキップ／50秒後に近距離・自分座標撃ちを有効化）")
		else
			print("[Queue] 一時停止／終了のため再戦シーケンスを中断しました")
		end
	end)
end

-- LevelEvent / WeaponDropFx 監視
task.spawn(function()
	local remotes = ReplicatedStorage:WaitForChild("Remotes", 15)
	if not remotes then
		warn("[Queue] Remotes が見つからなかったよ")
		return
	end

	local levelEvent = remotes:WaitForChild("LevelEvent", 15)
	if levelEvent and levelEvent:IsA("RemoteEvent") then
		levelEvent.OnClientEvent:Connect(function(data)
			startPostMatchQueueSequence("LevelEvent", data)
		end)
		print("[Queue] LevelEvent 監視開始")
	end

	local weaponDropFx = remotes:WaitForChild("WeaponDropFx", 15)
	if weaponDropFx and weaponDropFx:IsA("RemoteEvent") then
		weaponDropFx.OnClientEvent:Connect(function(action)
			if action == "drop" then
				startPostMatchQueueSequence("WeaponDropFx", "defeat_drop")
			end
		end)
		print("[Queue] WeaponDropFx 監視開始（敗北ドロップ検知）")
	end
end)

local function buildUI()
	local parentGui = player:FindFirstChildOfClass("PlayerGui")
	if not parentGui then
		return
	end
	local old = parentGui:FindFirstChild("YubiwaRiderFloatUI")
	if old then
		old:Destroy()
	end

	local gui = Instance.new("ScreenGui")
	gui.Name = "YubiwaRiderFloatUI"
	gui.ResetOnSpawn = false
	gui.Parent = parentGui

	local frame = Instance.new("Frame")
	frame.Size = UDim2.new(0, 260, 0, 164)
	frame.Position = UDim2.new(0, 20, 0.5, -82)
	frame.BackgroundColor3 = Color3.fromRGB(22, 25, 32)
	frame.BorderSizePixel = 0
	frame.Parent = gui
	Instance.new("UICorner", frame).CornerRadius = UDim.new(0, 10)

	local fireBtn = Instance.new("TextButton")
	fireBtn.Size = UDim2.new(0, 103, 0, 34)
	fireBtn.Position = UDim2.new(0, 6, 0, 6)
	fireBtn.BorderSizePixel = 0
	fireBtn.Font = Enum.Font.GothamBold
	fireBtn.TextSize = 11
	fireBtn.Parent = frame
	Instance.new("UICorner", fireBtn).CornerRadius = UDim.new(0, 7)

	local moveBtn = Instance.new("TextButton")
	moveBtn.Size = UDim2.new(0, 109, 0, 34)
	moveBtn.Position = UDim2.new(0, 114, 0, 6)
	moveBtn.BorderSizePixel = 0
	moveBtn.Font = Enum.Font.GothamBold
	moveBtn.TextSize = 11
	moveBtn.Parent = frame
	Instance.new("UICorner", moveBtn).CornerRadius = UDim.new(0, 7)

	local closeBtn = Instance.new("TextButton")
	closeBtn.Size = UDim2.new(0, 26, 0, 34)
	closeBtn.Position = UDim2.new(1, -32, 0, 6)
	closeBtn.BackgroundColor3 = Color3.fromRGB(145, 48, 56)
	closeBtn.Text = "X"
	closeBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	closeBtn.Font = Enum.Font.GothamBold
	closeBtn.TextSize = 13
	closeBtn.Parent = frame
	Instance.new("UICorner", closeBtn).CornerRadius = UDim.new(0, 7)

	local pauseBtn = Instance.new("TextButton")
	pauseBtn.Size = UDim2.new(1, -12, 0, 34)
	pauseBtn.Position = UDim2.new(0, 6, 0, 46)
	pauseBtn.BorderSizePixel = 0
	pauseBtn.Font = Enum.Font.GothamBold
	pauseBtn.TextSize = 12
	pauseBtn.Parent = frame
	Instance.new("UICorner", pauseBtn).CornerRadius = UDim.new(0, 7)

	local heightLabel = Instance.new("TextLabel")
	heightLabel.Size = UDim2.new(0, 148, 0, 32)
	heightLabel.Position = UDim2.new(0, 56, 0, 86)
	heightLabel.BackgroundColor3 = Color3.fromRGB(34, 38, 48)
	heightLabel.BorderSizePixel = 0
	heightLabel.TextColor3 = Color3.fromRGB(230, 236, 245)
	heightLabel.Font = Enum.Font.GothamBold
	heightLabel.TextSize = 12
	heightLabel.Parent = frame
	Instance.new("UICorner", heightLabel).CornerRadius = UDim.new(0, 7)

	local downBtn = Instance.new("TextButton")
	downBtn.Size = UDim2.new(0, 44, 0, 32)
	downBtn.Position = UDim2.new(0, 6, 0, 86)
	downBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	downBtn.BorderSizePixel = 0
	downBtn.Text = "-"
	downBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	downBtn.Font = Enum.Font.GothamBold
	downBtn.TextSize = 16
	downBtn.Parent = frame
	Instance.new("UICorner", downBtn).CornerRadius = UDim.new(0, 7)

	local upBtn = Instance.new("TextButton")
	upBtn.Size = UDim2.new(0, 44, 0, 32)
	upBtn.Position = UDim2.new(1, -50, 0, 86)
	upBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	upBtn.BorderSizePixel = 0
	upBtn.Text = "+"
	upBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	upBtn.Font = Enum.Font.GothamBold
	upBtn.TextSize = 16
	upBtn.Parent = frame
	Instance.new("UICorner", upBtn).CornerRadius = UDim.new(0, 7)

	local distDownBtn = Instance.new("TextButton")
	distDownBtn.Size = UDim2.new(0, 44, 0, 32)
	distDownBtn.Position = UDim2.new(0, 6, 0, 124)
	distDownBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	distDownBtn.BorderSizePixel = 0
	distDownBtn.Text = "-"
	distDownBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	distDownBtn.Font = Enum.Font.GothamBold
	distDownBtn.TextSize = 16
	distDownBtn.Parent = frame
	Instance.new("UICorner", distDownBtn).CornerRadius = UDim.new(0, 7)

	local distLabel = Instance.new("TextLabel")
	distLabel.Size = UDim2.new(0, 148, 0, 32)
	distLabel.Position = UDim2.new(0, 56, 0, 124)
	distLabel.BackgroundColor3 = Color3.fromRGB(34, 38, 48)
	distLabel.BorderSizePixel = 0
	distLabel.TextColor3 = Color3.fromRGB(230, 236, 245)
	distLabel.Font = Enum.Font.GothamBold
	distLabel.TextSize = 12
	distLabel.Parent = frame
	Instance.new("UICorner", distLabel).CornerRadius = UDim.new(0, 7)

	local distUpBtn = Instance.new("TextButton")
	distUpBtn.Size = UDim2.new(0, 44, 0, 32)
	distUpBtn.Position = UDim2.new(1, -50, 0, 124)
	distUpBtn.BackgroundColor3 = Color3.fromRGB(58, 64, 78)
	distUpBtn.BorderSizePixel = 0
	distUpBtn.Text = "+"
	distUpBtn.TextColor3 = Color3.fromRGB(255, 255, 255)
	distUpBtn.Font = Enum.Font.GothamBold
	distUpBtn.TextSize = 16
	distUpBtn.Parent = frame
	Instance.new("UICorner", distUpBtn).CornerRadius = UDim.new(0, 7)

	local function refresh()
		fireBtn.Text = fireEnabled and "FIRE : ON" or "FIRE : OFF"
		fireBtn.BackgroundColor3 = fireEnabled and Color3.fromRGB(36, 118, 84) or Color3.fromRGB(62, 66, 78)
		fireBtn.TextColor3 = fireEnabled and Color3.fromRGB(235, 255, 245) or Color3.fromRGB(190, 195, 205)

		moveBtn.Text = moveEnabled and "FLOAT : ON" or "FLOAT : OFF"
		moveBtn.BackgroundColor3 = moveEnabled and Color3.fromRGB(42, 96, 156) or Color3.fromRGB(62, 66, 78)
		moveBtn.TextColor3 = moveEnabled and Color3.fromRGB(235, 246, 255) or Color3.fromRGB(190, 195, 205)

		pauseBtn.Text = isGlobalPaused and "ALL PAUSE : ON (停止中)" or "ALL PAUSE : OFF (稼働中)"
		pauseBtn.BackgroundColor3 = isGlobalPaused and Color3.fromRGB(184, 108, 32) or Color3.fromRGB(52, 58, 70)
		pauseBtn.TextColor3 = isGlobalPaused and Color3.fromRGB(255, 248, 232) or Color3.fromRGB(210, 216, 228)

		heightLabel.Text = string.format("HEIGHT : %.1f", FLOAT_HEIGHT)
		distLabel.Text = string.format("DIST : %.1f", KEEP_DISTANCE)
	end
	refresh()

	fireBtn.MouseButton1Click:Connect(function()
		fireEnabled = not fireEnabled
		refresh()
	end)

	moveBtn.MouseButton1Click:Connect(function()
		moveEnabled = not moveEnabled
		if not moveEnabled then
			local char = player.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local root = char and char:FindFirstChild("HumanoidRootPart")
			setMoveState(char, hum, root, false)
		end
		refresh()
	end)

	pauseBtn.MouseButton1Click:Connect(function()
		isGlobalPaused = not isGlobalPaused
		if isGlobalPaused then
			pausedForQueue = false
			isQueueSequenceRunning = false
			isComboFiring = false
			local char = player.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local root = char and char:FindFirstChild("HumanoidRootPart")
			setMoveState(char, hum, root, false)
		end
		refresh()
	end)

	downBtn.MouseButton1Click:Connect(function()
		FLOAT_HEIGHT = math.max(MIN_FLOAT_HEIGHT, FLOAT_HEIGHT - FLOAT_HEIGHT_STEP)
		refresh()
	end)

	upBtn.MouseButton1Click:Connect(function()
		FLOAT_HEIGHT = math.min(MAX_FLOAT_HEIGHT, FLOAT_HEIGHT + FLOAT_HEIGHT_STEP)
		refresh()
	end)

	distDownBtn.MouseButton1Click:Connect(function()
		KEEP_DISTANCE = math.max(MIN_KEEP_DISTANCE, KEEP_DISTANCE - KEEP_DISTANCE_STEP)
		refresh()
	end)

	distUpBtn.MouseButton1Click:Connect(function()
		KEEP_DISTANCE = math.min(MAX_KEEP_DISTANCE, KEEP_DISTANCE + KEEP_DISTANCE_STEP)
		refresh()
	end)

	closeBtn.MouseButton1Click:Connect(function()
		destroyed = true
		isGlobalPaused = true
		fireEnabled = false
		moveEnabled = false
		pausedForQueue = false
		isQueueSequenceRunning = false
		isComboFiring = false
		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local root = char and char:FindFirstChild("HumanoidRootPart")
		setMoveState(char, hum, root, false)
		gui:Destroy()
	end)

	local dragging, dragStart, startPos
	frame.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = true
			dragStart = input.Position
			startPos = frame.Position
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and input.UserInputType == Enum.UserInputType.MouseMovement then
			local delta = input.Position - dragStart
			frame.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 then
			dragging = false
		end
	end)
end

buildUI()

-- 物理ステップ直前に壁抜け維持
RunService.Stepped:Connect(function()
	if destroyed or isGlobalPaused or pausedForQueue or not moveEnabled or not isNoclipActive then
		return
	end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not char or not hum or hum.Health <= 0 then
		return
	end
	applyNoclip(char, true)
end)

-- 浮遊移動ループ（一定距離キープ）
RunService.Heartbeat:Connect(function(dt)
	if destroyed then
		return
	end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if isGlobalPaused or pausedForQueue or not char or not hum or not root or hum.Health <= 0 then
		setMoveState(char, hum, root, false)
		return
	end

	local now = os.clock()
	ensurePrimaryWeaponEquipped(char, hum, now)

	if not moveEnabled then
		setMoveState(char, hum, root, false)
		return
	end

	local _, targetPos = findNearestUnitForMove(root.Position, MOVE_DETECT_RANGE, now)
	if not targetPos then
		setMoveState(char, hum, root, false)
		return
	end

	setMoveState(char, hum, root, true)
	ensureHoverConstraints(char, root)

	local flatVec = Vector3.new(root.Position.X - targetPos.X, 0, root.Position.Z - targetPos.Z)
	local flatDist = flatVec.Magnitude
	local dirXZ = flatDist > 1e-4 and flatVec.Unit or Vector3.new(0, 0, 1)

	local desiredFlatDist = flatDist
	if math.abs(flatDist - KEEP_DISTANCE) > KEEP_DISTANCE_TOLERANCE then
		desiredFlatDist = KEEP_DISTANCE
	end

	local ringPosXZ = Vector3.new(targetPos.X, 0, targetPos.Z) + dirXZ * desiredFlatDist
	local goalPos = Vector3.new(ringPosXZ.X, targetPos.Y + FLOAT_HEIGHT, ringPosXZ.Z)
	local delta = goalPos - root.Position
	local dist = delta.Magnitude

	local lookAtPos = Vector3.new(targetPos.X, root.Position.Y, targetPos.Z)
	if dist > 0.25 then
		local step = math.min(dist, MOVE_SPEED * dt)
		local nextPos = root.Position + delta.Unit * step
		root.CFrame = CFrame.lookAt(nextPos, Vector3.new(targetPos.X, nextPos.Y, targetPos.Z))
		local pushVel = delta.Unit * math.min(dist * 3, MOVE_SPEED)
		root.AssemblyLinearVelocity = pushVel
		if moveLinearVelocity then
			moveLinearVelocity.Enabled = true
			moveLinearVelocity.VectorVelocity = pushVel
		end
	else
		root.CFrame = CFrame.lookAt(root.Position, lookAtPos)
		if moveLinearVelocity then
			moveLinearVelocity.VectorVelocity = moveLinearVelocity.VectorVelocity * 0.5
		end
	end
end)

-- 射撃ループ（GravityGun -> XShotgun -> GravityGun：倒すまで近くの個体を優先）
task.spawn(function()
	while not destroyed do
		task.wait(FIRE_INTERVAL)
		if isGlobalPaused or pausedForQueue or not fireEnabled or isComboFiring then
			continue
		end

		local char = player.Character
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		local root = char and char:FindFirstChild("HumanoidRootPart")
		if not char or not hum or not root or hum.Health <= 0 then
			continue
		end

		local now = os.clock()
		local unit, riderPos = findRiderForImmediateFire(root.Position, FIRE_DETECT_RANGE, now)
		if unit and riderPos then
			isComboFiring = true

			-- 1. GravityGun を装備して発射（50秒経過後 ＆ 近距離なら自分の足元=真下へ撃つ）
			equipWeapon(char, hum, PRIMARY_WEAPON_NAME, Enum.KeyCode.One)
			local distToRider = (root.Position - riderPos).Magnitude
			local selfFireReady = (now - farmStartTime) >= SELF_FIRE_ENABLE_DELAY
			local firedPrimary

			if selfFireReady and distToRider <= SELF_FIRE_DISTANCE then
				firedPrimary = fireGravityGunAtDir(Vector3.new(0, -1, 0))
			else
				firedPrimary = fireGravityGunAtPos(root, riderPos)
			end

			-- 2. XShotgun (2キー) に切り替えて同じ Yubiwa を発射（直前に生存・除外再確認）
			if firedPrimary and waitIfActive(SECONDARY_EQUIP_DELAY) then
				if isUnitTargetable(unit, os.clock()) then
					char = player.Character
					hum = char and char:FindFirstChildOfClass("Humanoid")
					root = char and char:FindFirstChild("HumanoidRootPart")
					if char and hum and root and hum.Health > 0 then
						equipWeapon(char, hum, SECONDARY_WEAPON_NAME, Enum.KeyCode.Two)
						fireXShotgunAtUnit(root, unit)
					end
				end
			end

			-- 3. 撃ち終わったら GravityGun に戻す
			if waitIfActive(RETURN_PRIMARY_DELAY) then
				char = player.Character
				hum = char and char:FindFirstChildOfClass("Humanoid")
				if char and hum and hum.Health > 0 then
					equipWeapon(char, hum, PRIMARY_WEAPON_NAME, Enum.KeyCode.One)
				end
			end

			isComboFiring = false
		end
	end
end)

