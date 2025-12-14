-- needed references
local Players = game:GetService("Players")
local DataStoreService = game:GetService("DataStoreService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

-- DataStores and RemoteEvent
local PlayerStore = DataStoreService:GetDataStore("PlayerData_v2")
local event = ReplicatedStorage:WaitForChild("core")

-- Configuration
local AUTO_SAVE_INTERVAL = 60
local COOLDOWN_TIME = 3
local MAX_MONEY_PER_TRANSACTION = 1000
local MAX_LOADOUT_SLOTS = 3
local DEFAULT_TOOL = "Sword"
local DAILY_REWARD = 150
local CONSUMABLE_DEFAULT_DURATION = 20
local DATA_SAVE_RETRIES = 3

-- Shop definition: name -> {price = n, type = "tool"/"consumable", args = {...}}
local Shop = {
	["Sword"] = {price = 200, type = "tool"},
	["Pistol"] = {price = 450, type = "tool"},
	["MedKit"] = {price = 100, type = "consumable", heal = 50},
	["XPBoost"] = {price = 300, type = "consumable", multiplier = 2, duration = 30}
}

-- Whitelist for allowed tool names (anti-exploit)
local AllowedTools = {["Sword"] = true, ["Pistol"] = true}

-- Server state tables
local PlayerDataCache = {}
local Cooldowns = {}
local ActiveBuffs = {}
local Analytics = {TotalPurchases = 0, TotalDailyClaims = 0, TotalMoneyGiven = 0}

-- Utility: shallow copy table
local function shallowCopy(t)
	local r = {}
	for k,v in pairs(t) do r[k] = v end
	return r
end

-- Create a default player data structure
local function defaultPlayerData(userId)
	return {
		Money = 0,
		Inventory = {},
		Loadouts = {},
		Quests = {},
		Achievements = {},
		LastDaily = 0,
		Analytics = {Purchases = 0, MoneyEarned = 0}
	}
end

-- Single save function that saves the entire PlayerData table
local function savePlayerData(userId)
	local data = PlayerDataCache[userId]
	if not data then return false, "no data" end
	for i = 1, DATA_SAVE_RETRIES do
		local ok, err = pcall(function() PlayerStore:SetAsync(tostring(userId), data) end)
		if ok then return true end
		if i == DATA_SAVE_RETRIES then return false, err end
		task.wait(0.25)
	end
	return false, "unknown"
end

-- Single load function that returns whole table; cache is populated in PlayerAdded
local function loadPlayerData(userId)
	local ok, data = pcall(function() return PlayerStore:GetAsync(tostring(userId)) end)
	if ok and type(data) == "table" then return data end
	return nil
end

-- Ensure PlayerData exists for a player
local function ensurePlayerData(player)
	local id = player.UserId
	local existing = loadPlayerData(id)
	if existing then
		PlayerDataCache[id] = existing
	else
		PlayerDataCache[id] = defaultPlayerData(id)
	end
	return PlayerDataCache[id]
end

-- Add item to inventory if not present or if consumable allow multiples
local function addToInventory(player, itemName)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	local shopItem = Shop[itemName]
	if not shopItem then return false end
	if shopItem.type == "tool" then
		if not table.find(data.Inventory, itemName) then
			table.insert(data.Inventory, itemName)
			return true
		end
		return false
	else
		table.insert(data.Inventory, itemName)
		return true
	end
end

-- Remove item from inventory
local function removeFromInventory(player, itemName)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	for i = #data.Inventory, 1, -1 do
		if data.Inventory[i] == itemName then
			table.remove(data.Inventory, i)
			return true
		end
	end
	return false
end

-- Check ownership
local function ownsItem(player, itemName)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	return table.find(data.Inventory, itemName) ~= nil
end

-- Give tool physically to player's backpack/character
local function giveToolInstance(player, toolName)
	local backpack = player:FindFirstChild("Backpack")
	if not backpack then return false end
	local template = ReplicatedStorage:FindFirstChild(toolName)
	if not template then return false end
	local clone = template:Clone()
	clone.Parent = backpack
	return true
end

-- Equip loadout: move owned tools into character/backpack
local function equipLoadout(player, slot)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false, "no data" end
	local loadout = data.Loadouts[slot]
	if not loadout then return false, "no loadout" end
	for _, toolName in ipairs(loadout) do
		if ownsItem(player, toolName) and AllowedTools[toolName] then
			giveToolInstance(player, toolName)
		end
	end
	return true
end

-- Save a loadout from a list of tool names (up to allowed slots)
local function saveLoadout(player, slot, toolList)
	if slot < 1 or slot > MAX_LOADOUT_SLOTS then return false end
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	local sanitized = {}
	for _, tname in ipairs(toolList) do
		if AllowedTools[tname] and ownsItem(player, tname) then table.insert(sanitized, tname) end
	end
	data.Loadouts[slot] = sanitized
	return true
end

-- Validate transaction limits and sanitize amounts
local function sanitizeAmount(amount)
	amount = tonumber(amount) or 0
	if amount < 0 then amount = 0 end
	if amount > MAX_MONEY_PER_TRANSACTION then amount = MAX_MONEY_PER_TRANSACTION end
	return math.floor(amount)
end

-- Add money to player (centralized and validated)
local function grantMoney(player, amount, reason)
	amount = sanitizeAmount(amount)
	if amount <= 0 then return false end
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	data.Money = (data.Money or 0) + amount
	data.Analytics.MoneyEarned = (data.Analytics.MoneyEarned or 0) + amount
	Analytics.TotalMoneyGiven = (Analytics.TotalMoneyGiven or 0) + amount
	return true
end

-- Remove money in a validated way
local function deductMoney(player, amount)
	amount = sanitizeAmount(amount)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	if data.Money < amount then return false end
	data.Money = data.Money - amount
	return true
end

-- Buy an item from shop (server-side validation)
local function buyItem(player, itemName)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false, "no data" end
	local shopItem = Shop[itemName]
	if not shopItem then return false, "invalid item" end
	local price = shopItem.price
	if price > 10000 then return false, "price invalid" end
	if data.Money < price then return false, "insufficient funds" end
	if shopItem.type == "tool" and ownsItem(player, itemName) then return false, "already owns" end
	local ok = deductMoney(player, price)
	if not ok then return false, "deduct failed" end
	addToInventory(player, itemName)
	data.Analytics.Purchases = (data.Analytics.Purchases or 0) + 1
	Analytics.TotalPurchases = Analytics.TotalPurchases + 1
	if shopItem.type == "tool" then giveToolInstance(player, itemName) end
	return true
end

-- Consumable activation with basic effects handled server-side
local function useConsumable(player, itemName)
	if not ownsItem(player, itemName) then return false, "not owned" end
	local shopItem = Shop[itemName]
	if not shopItem or shopItem.type ~= "consumable" then return false, "not consumable" end
	if shopItem.heal then
		if player.Character and player.Character:FindFirstChild("Humanoid") then
			local hum = player.Character.Humanoid
			local newHealth = math.min(hum.MaxHealth, hum.Health + shopItem.heal)
			hum.Health = newHealth
		end
	end
	if shopItem.multiplier then
		local dur = shopItem.duration or CONSUMABLE_DEFAULT_DURATION
		ActiveBuffs[player.UserId] = ActiveBuffs[player.UserId] or {}
		table.insert(ActiveBuffs[player.UserId], {mult = shopItem.multiplier, until = os.time() + dur})
		multipliers[player.UserId] = (multipliers[player.UserId] or 1) * shopItem.multiplier
		task.delay(dur, function()
			local buffs = ActiveBuffs[player.UserId] or {}
			for i = #buffs, 1, -1 do
				if buffs[i].until <= os.time() then
					table.remove(buffs, i)
				end
			end
			ActiveBuffs[player.UserId] = buffs
			local newMult = 1
			for _, b in ipairs(buffs) do newMult = newMult * b.mult end
			multipliers[player.UserId] = newMult
		end)
	end
	if shopItem.type == "consumable" then removeFromInventory(player, itemName) end
	return true
end

-- Quest engine simple implementation: register and update progress
local Quests = {}
local function registerQuest(id, desc, goalType, goalAmount, reward)
	Quests[id] = {desc = desc, type = goalType, goal = goalAmount, reward = reward}
end

registerQuest("earn_500", "Earn a total of 500 money", "earn", 500, {money = 200})
registerQuest("buy_sword", "Purchase the Sword", "buy", 1, {item = "Sword"})
registerQuest("use_medkit", "Use a MedKit consumable", "use_item", 1, {money = 50})

local function initializePlayerQuests(player)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return end
	for qid, q in pairs(Quests) do
		if not data.Quests[qid] then
			data.Quests[qid] = {progress = 0, completed = false}
		end
	end
end

local function progressQuest(player, qid, amount)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data or not data.Quests[qid] then return false end
	if data.Quests[qid].completed then return false end
	data.Quests[qid].progress = (data.Quests[qid].progress or 0) + (amount or 1)
	local qdef = Quests[qid]
	if data.Quests[qid].progress >= qdef.goal then
		data.Quests[qid].completed = true
		local reward = qdef.reward
		if reward.money then grantMoney(player, reward.money, "quest") end
		if reward.item then addToInventory(player, reward.item) end
		return true
	end
	return false
end

local function claimQuestReward(player, qid)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data or not data.Quests[qid] then return false, "no quest" end
	if not data.Quests[qid].completed then return false, "not completed" end
	-- reward was already applied on completion for simplicity
	data.Quests[qid].completed = nil
	data.Quests[qid].progress = nil
	return true
end

-- Achievement awarding and checks
local function awardAchievement(player, key)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	if data.Achievements[key] then return false end
	data.Achievements[key] = true
	return true
end

local function checkAchievements(player)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return end
	if data.Analytics.MoneyEarned >= 1000 and not data.Achievements["wealthy"] then awardAchievement(player, "wealthy") end
	if data.Analytics.Purchases >= 5 and not data.Achievements["shopper"] then awardAchievement(player, "shopper") end
end

-- Leaderboard helper: returns top N players
local function getTopN(n)
	local list = {}
	for _, pl in ipairs(Players:GetPlayers()) do
		local d = PlayerDataCache[pl.UserId]
		if d then table.insert(list, {player = pl, money = d.Money or 0}) end
	end
	table.sort(list, function(a,b) return a.money > b.money end)
	local out = {}
	for i = 1, math.min(n, #list) do table.insert(out, {name = list[i].player.Name, money = list[i].money}) end
	return out
end

-- Admin command handler (server only)
local Admins = {}
local function isAdmin(player)
	return Admins[player.UserId] == true
end

local function adminGrantMoney(adminPlayer, targetUserId, amount)
	if not isAdmin(adminPlayer) then return false end
	local target = Players:GetPlayerByUserId(targetUserId)
	if target then
		grantMoney(target, amount, "admin")
		return true
	end
	return false
end

-- Daily claim function
local function claimDaily(player)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return false end
	local now = os.time()
	if now - (data.LastDaily or 0) >= 86400 then
		grantMoney(player, DAILY_REWARD, "daily")
		data.LastDaily = now
		Analytics.TotalDailyClaims = (Analytics.TotalDailyClaims or 0) + 1
		return true
	end
	return false
end

-- Auto-save coroutine
task.spawn(function()
	while true do
		task.wait(AUTO_SAVE_INTERVAL)
		for _, pl in ipairs(Players:GetPlayers()) do
			local id = pl.UserId
			if PlayerDataCache[id] then savePlayerData(id) end
		end
	end
end)

-- Clean save on player leave
Players.PlayerRemoving:Connect(function(player)
	local id = player.UserId
	if PlayerDataCache[id] then savePlayerData(id) end
	PlayerDataCache[id] = nil
	Cooldowns[id] = nil
	ActiveBuffs[id] = nil
end)

-- Populate PlayerDataCache on join and give initial tools
Players.PlayerAdded:Connect(function(player)
	local id = player.UserId
	local data = ensurePlayerData(player)
	if not data.Loadouts then data.Loadouts = {} end
	for i = 1, MAX_LOADOUT_SLOTS do
		if not data.Loadouts[i] then data.Loadouts[i] = {} end
	end
	PlayerDataCache[id] = data
	Cooldowns[id] = 0
	multipliers[id] = 1
	initializePlayerQuests(player)
	local backpack = player:WaitForChild("Backpack")
	if #data.Inventory == 0 then
		addToInventory(player, DEFAULT_TOOL)
		giveToolInstance(player, DEFAULT_TOOL)
	end
	for _, itemName in ipairs(data.Inventory) do
		if Shop[itemName] and Shop[itemName].type == "tool" then
			giveToolInstance(player, itemName)
		end
	end
end)

-- Centralized server event dispatcher
event.OnServerEvent:Connect(function(player, action, payload)
	if not player or not action then return end
	if action == "BuyItem" and type(payload) == "string" then
		local ok, err = buyItem(player, payload)
		if not ok then return end
		local id = player.UserId
		local data = PlayerDataCache[id]
		data.Analytics.Purchases = (data.Analytics.Purchases or 0) + 1
		checkAchievements(player)
		return
	end
	if action == "UseConsumable" and type(payload) == "string" then
		useConsumable(player, payload)
		progressQuest(player, "use_medkit", 1)
		return
	end
	if action == "EquipLoadout" and type(payload) == "number" then
		equipLoadout(player, payload)
		return
	end
	if action == "SaveLoadout" and type(payload) == "table" then
		local slot = payload.slot
		local tools = payload.tools
		saveLoadout(player, slot, tools)
		return
	end
	if action == "ClaimDaily" then
		claimDaily(player)
		return
	end
	if action == "GrantMoney" and type(payload) == "number" then
		if isAdmin(player) then grantMoney(player, payload, "admin") end
		return
	end
	if action == "TradeForTool" and type(payload) == "table" then
		local price = payload.price
		local item = payload.item
		tradeMoneyForTool(player, price, item)
		if item == "Sword" then progressQuest(player, "buy_sword", 1) end
		return
	end
	if action == "GetTopPlayers" then
		local top = getTopN(10)
		return
	end
end)

-- Helper: progress earn-type quests when money is added externally
local function onMoneyGiven(player, amount)
	local id = player.UserId
	local data = PlayerDataCache[id]
	if not data then return end
	data.Analytics.MoneyEarned = (data.Analytics.MoneyEarned or 0) + amount
	progressQuest(player, "earn_500", amount)
	checkAchievements(player)
end

-- Wrapper grantMoney to call quest progression
local function grantMoneyAndTrack(player, amount, reason)
	local ok = grantMoney(player, amount, reason)
	if ok then onMoneyGiven(player, amount) end
	return ok
end

-- Periodic cleanup of expired buffs and recalculation of multipliers
task.spawn(function()
	while true do
		task.wait(1)
		for userId, buffs in pairs(ActiveBuffs) do
			local changed = false
			for i = #buffs, 1, -1 do
				if buffs[i].until <= os.time() then
					table.remove(buffs, i)
					changed = true
				end
			end
			if changed then
				local newMult = 1
				for _, b in ipairs(buffs) do newMult = newMult * b.mult end
				multipliers[userId] = newMult
			end
		end
	end
end)

-- Analytics save (optional persistent store can be added if desired)
local function getAnalytics()
	return shallowCopy(Analytics)
end

-- Admin function to reset player data (server-side only)
local function adminResetPlayer(admin, targetUserId)
	if not isAdmin(admin) then return false end
	PlayerDataCache[targetUserId] = defaultPlayerData(targetUserId)
	savePlayerData(targetUserId)
	return true
end

-- Expose some server API through bindable table (for other server scripts)
local ServerAPI = {}
ServerAPI.GrantMoney = grantMoneyAndTrack
ServerAPI.BuyItem = buyItem
ServerAPI.GiveItem = addToInventory
ServerAPI.EquipLoadout = equipLoadout
ServerAPI.SaveLoadout = saveLoadout
ServerAPI.UseConsumable = useConsumable
ServerAPI.ClaimDaily = claimDaily
ServerAPI.GetTopN = getTopN
ServerAPI.GetAnalytics = getAnalytics

-- Minimal in-script admin list (you can modify)
Admins[12345678] = true

-- Heartbeat sanity check for leaderstats
RunService.Heartbeat:Connect(function()
	for _, pl in ipairs(Players:GetPlayers()) do
		if not pl:FindFirstChild("leaderstats") then
			local folder = Instance.new("Folder")
			folder.Name = "leaderstats"
			folder.Parent = pl
			local money = Instance.new("IntValue")
			money.Name = "Money"
			money.Parent = folder
			local cached = PlayerDataCache[pl.UserId]
			if cached and cached.Money then money.Value = cached.Money end
		end
	end
end)

return ServerAPI
