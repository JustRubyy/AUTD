--[[
	Profile / Progression Manager

	Purpose:
	This module acts as a central state manager for player progression-related systems.
	It reads and writes to each player's loaded profile, updates replicated values for UI,
	and communicates with the client through the Network module.

	Main responsibilities:
	- Track player progression (XP, Level, Battlepass)
	- Manage units, slots, titles, animations, boosts, items, and gamepasses
	- Handle quests, banners, skills, codes, release crates, vending machine, and daily rewards
	- Push updates to the client whenever profile data changes

	High-level design:
	- Manager.Profiles stores all currently loaded profile objects
	- Most functions follow the pattern:
		1. Get the player's profile
		2. Safely return if profile is missing
		3. Change server-side data
		4. Replicate or notify the client through Network / ReplicatedStorage values

	Important dependency pattern:
	- "Profile.Data" is the main persistent state
	- "ReplicatedStorage.PlayerData" appears to be a mirrored live-value folder for UI/stat display
	- "Network:FireClient / InvokeClient" is used for client-side visuals and UI refreshes
]]

local Manager = {}

-- Stores loaded profile objects.
-- Expected keys:
--	Manager.Profiles[player] = profile
--	Manager.Profiles["Quest"] = special global/shared quest profile
Manager.Profiles = {}

--// Services ---------------------------------------------------------------

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local TweenService = game:GetService("TweenService")
local ServerScriptService = game:GetService("ServerScriptService")

--// Folders ----------------------------------------------------------------

local Modules = ReplicatedStorage:WaitForChild("Modules")
local VendingMachinePlaces = game.Workspace.Map["Vending Machine Places"]

--// Modules ----------------------------------------------------------------
-- These modules define static data or helper functions used by this manager.

local StringOperations = require(Modules.StringOperations)
local Network = require(Modules.Network)
local UnitModule = require(Modules.Units)
local QuestModule = require(Modules.Quests)
local VendingMachineModule = require(Modules.VendingMachine)
local SkillModule = require(Modules.Skills)
local ReleaseCrateModule = require(Modules.ReleaseCrate)
local ScrollsModule = require(Modules.Scrolls)
local CodesModule = require(Modules.Codes)
local ItemsModule = require(Modules.Items)
local DailyRewardModule = require(Modules.DailyReward)

--// Quest Variables --------------------------------------------------------
-- These are global quest reset timestamps loaded from a special quest profile.

local DailyQuestResetTime
local WeeklyQuestResetTime
local UpdateQuestResetTime

--// Other Variables --------------------------------------------------------
-- Shiny odds are keyed by rarity.
-- Value meaning: chance percentage, later converted into a "1 in X" roll.
local ShinyOdds = {Rare = 0, Epic = 0, Legendary = 2.5, Mythic = 1}

-- Pity thresholds:
-- If enough non-Legendary/Mythic rolls happen, the system forces one.
local LegendaryPity = 50
local MythicPity = 400

--// Functions --------------------------------------------------------------

function Manager.LoadQuestProfile()
	-- Loads the shared/global quest reset times from the quest profile.
	-- This is called when the "Quest" profile is loaded on server startup.
	DailyQuestResetTime = Manager.Profiles["Quest"].Data.DailyQuestResetTime
	WeeklyQuestResetTime = Manager.Profiles["Quest"].Data.WeeklyQuestResetTime
	UpdateQuestResetTime = Manager.Profiles["Quest"].Data.UpdateQuestResetTime
end

function Manager.UnlockSlot(Slot)
	-- Removes the "locked" visuals from a unit slot.
	-- This is purely a UI unlock, but it reflects a gameplay unlock condition.
	if Slot:FindFirstChild("LockedImage") then
		Slot.LockedImage:Destroy()
		Slot.LevelReq:Destroy()
		Slot.Rarity.Image.ImageColor3 = Color3.new(1, 1, 1)
	end
end

function Manager.UpdateLocks(Player)
	-- Updates which unit slots are unlocked based on player level
	-- or ownership of the "Display All Units" gamepass.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end

	local Slots = Player.PlayerGui:WaitForChild("Units").UnitsFrame.BottomPart.Units

	-- Slot 4 unlocks at level 10
	if Profile.Data.Level >= 10 then
		Manager.UnlockSlot(Slots["4"])
	end
	
	-- Slot 5 unlocks at level 25
	if Profile.Data.Level >= 25 then
		Manager.UnlockSlot(Slots["5"])
	end
	
	-- Slot 6 unlocks at level 50
	if Profile.Data.Level >= 50 then
		Manager.UnlockSlot(Slots["6"])
	end
	
	-- Gamepass bypasses all level requirements
	if Profile.Data.Gamepasses["Display All Units"] then
		Manager.UnlockSlot(Slots["4"])
		Manager.UnlockSlot(Slots["5"])
		Manager.UnlockSlot(Slots["6"])
	end
end

function Manager.IncrementShards(Player, Amount)
	-- Adds or removes shard currency from the player's profile and replicated values.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild(Player.UserId)
	
	Profile.Data.Shards += Amount
	PlayerDataFolder.Shards.Value = Profile.Data.Shards
	
	-- Old direct UI updates are commented out because replication/networking likely replaced them.
	--Player.PlayerGui.TowerDefenseUI.Summon.Currencies.Shards.Text = StringOperations.CommafyNumber(Profile.Data.Shards)
	--Player.PlayerGui.GameGui.UnitHotbar.Shards.Shards.Text = StringOperations.CommafyNumber(Profile.Data.Shards)
end

function Manager.IncrementXP(Player, Amount)
	-- Adds account XP, handles level ups, updates replicated values,
	-- and unlocks additional slots when level thresholds are reached.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild(Player.UserId)
	
	Profile.Data.XP += Amount
	PlayerDataFolder.XP.Value = Profile.Data.XP
	
	-- Previously this directly tweened UI progress bars on the server.
	-- That code is now disabled, likely because UI should be handled client-side.

	if Profile.Data.XP >= Profile.Data.XPRequired then
		repeat
			-- Consume the XP needed for the current level
			Profile.Data.XP -= Profile.Data.XPRequired
			
			-- Increase player level
			Profile.Data.Level += 1
			
			-- Increase next XP requirement using a scaling formula
			Profile.Data.XPRequired = math.floor(Profile.Data.XPRequired * 0.22) * 5
			
			-- Replicate updated values
			PlayerDataFolder.XP.Value = Profile.Data.XP
			PlayerDataFolder.Level.Value = Profile.Data.Level
			PlayerDataFolder.XPRequired.Value = Profile.Data.XPRequired
			
			-- Refresh slot unlocks because level may have crossed a threshold
			Manager.UpdateLocks()
		until Profile.Data.XPRequired > Profile.Data.XP
	end
end

function Manager.IncrementBattlepassXP(Player, Amount)
	-- Adds battlepass XP and handles level ups for the battlepass track.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild()
	
	Profile.Data.BattlepassXP += Amount
	PlayerDataFolder.BattlepassXP.Value = Profile.Data.BattlepassXP
	
	-- Direct server-driven UI updates for battlepass frame
	Player.PlayerGui.GameGui.Frames.Battlepass.Level.Progress.Size = UDim2.new(Profile.Data.BattlepassXP / Profile.Data.BattlepassXPRequired, 0, 1, 0)
	Player.PlayerGui.GameGui.Frames.Battlepass.Level.XP.Text = Profile.Data.BattlepassXP.. " / " ..Profile.Data.BattlepassXPRequired.. " XP"

	if Profile.Data.BattlepassXP >= Profile.Data.BattlepassXPRequired then
		repeat
			Profile.Data.BattlepassXP -= Profile.Data.BattlepassXPRequired
			Profile.Data.BattlepassLevel += 1
			
			-- Same scaling idea as account XP, but with a different growth factor
			Profile.Data.BattlepassXPRequired = math.floor(Profile.Data.BattlepassXPRequired * 0.25) * 5
			
			PlayerDataFolder.BattlepassXP.Value = Profile.Data.BattlepassXP
			PlayerDataFolder.BattlepassLevel.Value = Profile.Data.BattlepassLevel
			PlayerDataFolder.BattlepassXPRequired.Value = Profile.Data.BattlepassXPRequired
		until Profile.Data.BattlepassXPRequired > Profile.Data.BattlepassXP
	end
end

function Manager.IncrementUnitXP(Player : Player, UnitName : string, UnitIndex : number, Amount: number)
	-- Adds XP to an individual owned unit and levels it up until either:
	--	1. it no longer has enough XP, or
	--	2. it reaches MaxLevel
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild(Player.UserId)
	
	local UnitInformation = UnitModule[UnitName]
	local Unit = Profile.Data.Units[UnitName.. UnitIndex]
	
	Unit.XP += Amount
	
	if Unit.XP >= Unit.XPRequired then
		local CanLevel = true
		
		repeat
			if Unit.Level < Unit.MaxLevel then
				Unit.Level += 1
				Unit.XP -= Unit.XPRequired
				
				-- XP requirement scales based on unit data definition
				Unit.XPRequired = math.round(Unit.XPRequired * UnitInformation.XPIncreaseRate / 5) * 5
			else
				CanLevel = false
			end
		until Unit.XP < Unit.XPRequired or not CanLevel
	end
	
	-- Push updated unit values to the client
	Network:FireClient(Player, "ChangeUnitValue", UnitName, UnitIndex, "Level", Unit.Level)
	Network:FireClient(Player, "ChangeUnitValue", UnitName, UnitIndex, "XP", Unit.XP)
	Network:FireClient(Player, "ChangeUnitValue", UnitName, UnitIndex, "XPRequired", Unit.XPRequired)
end

function Manager.SetGamepassValue(Player : Player, Gamepass : string)
	-- Marks a gamepass as owned in the player's profile
	-- and informs the client immediately.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.Gamepasses[Gamepass] = true
	Network:FireClient(Player, "SetGamepassValue", Gamepass)
end

function Manager.IncrementUnitStorage(Player : Player, Amount : number)
	-- Adds extra unit inventory/storage capacity.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.UnitStorage += Amount
	Network:FireClient(Player, "UpdateUnitStorage", Profile.Data.UnitStorage)
end

function Manager.AddTitle(Player : Player, Title : string)
	-- Adds a title to the player's owned title list.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	table.insert(Profile.Data.Titles, Title)
	Network:FireClient(Player, "AddTitle", Title)
end

function Manager.EquipTitle(Player, Title)
	-- Sets the currently equipped title and updates the client.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.CurrentTitle = Title
	Network:FireClient(Player, "EquipTitle", Title)
end

function Manager.AddAnimation(Player : Player, Animation : string)
	-- Adds an animation to the player's owned animation list.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	table.insert(Profile.Data.Animations, Animation)
	Network:FireClient(Player, "AddAnimation", Animation)
end

function Manager.IncrementItem(Player : Player, Item : string, Amount : number)
	-- Adds or removes an item quantity from the player's inventory.
	-- Initializes the entry if it doesn't exist yet.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	if Profile.Data.Items[Item] == nil then
		Profile.Data.Items[Item] = 0
	end
	
	Profile.Data.Items[Item] += Amount
	Network:FireClient(Player, "IncrementItem", Item, Profile.Data.Items[Item])
end

function Manager.AddUnit(Player : Player, UnitName : string, Shiny : boolean, Presets)
	-- Creates a newly owned unit instance inside the player's profile.
	-- Each owned copy gets a unique numerical index, e.g. "Naruto1", "Naruto2", etc.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	if not Presets then Presets = {} end
	
	local UnitInformation = UnitModule[UnitName]
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild(Player.UserId)
	local UnitIndex = 1

	-- Find the first unused ownership slot for this unit name
	while true do
		if Profile.Data.Units[UnitName.. UnitIndex] == nil then
			break
		else
			UnitIndex += 1
		end
	end

	Profile.Data.Units[UnitName.. UnitIndex] = {}
	local Unit = Profile.Data.Units[UnitName.. UnitIndex]

	-- Presets allow the unit to be created with overridden values,
	-- useful for rewards, migrations, or special grants.
	Unit.Level = Presets.Level or 1
	Unit.XP = Presets.XP or 0
	Unit.XPRequired = Presets.XPRequired or 100
	Unit.Equipped = false
	Unit.Skill = Presets.Skill or ""
	Unit.Slot = 0
	Unit.Shiny = Presets.Shiny or Shiny
	Unit.MaxLevel = Presets.MaxLevel or 40
	Unit.Name = UnitName
	
	Network:FireClient(Player, "AddUnit", UnitName, UnitIndex, Unit)
end

function Manager.RemoveUnit(Player, UnitName, UnitIndex)
	-- Removes a unit from the player's collection.
	-- Before deleting it, any slot currently using that unit is cleared.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	for SlotName, Slot in ipairs(Profile.Data.Slots) do
		if Slot.Name == UnitName and Slot.Index == UnitIndex then
			Manager.UpdateSlotValue(Player, tonumber(string.sub(SlotName, 5)), true, UnitName, UnitIndex)
		end
	end
	
	Profile.Data.Units[UnitName.. UnitIndex] = nil
end

function Manager.UseBoost(Player : Player, BoostName : string)
	-- Activates a timed boost if it is not already active.
	-- Lucky Potion and Super Lucky Potion are mutually exclusive.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	if Profile.Data.Boosts[BoostName] == nil then
		if BoostName == "Lucky Potion" or BoostName == "Super Lucky Potion" then
			if Profile.Data.Boosts["Lucky Potion"] == nil and Profile.Data.Boosts["Super Lucky Potion"] == nil then
				Profile.Data.Boosts[BoostName] = {
					Activated = os.time();
					Duration = ItemsModule[BoostName].Duration;
				}
				
				Network:FireClient(Player, "AddBoost", BoostName, Profile.Data.Boosts[BoostName])
				
				-- Consume one potion item if the player owns one in inventory.
				if Profile.Data.Items[BoostName] ~= nil then
					Manager.IncrementItem(Player, BoostName, -1)
				end
			end
		end
	end
end

function Manager.ExpireBoost(Player : Player, BoostName : string)
	-- Checks whether a boost's duration has elapsed and removes it if expired.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Boost = Profile.Data.Boosts[BoostName]
	
	if Boost ~= nil then
		if os.time() - Boost.Activated >= Boost.Duration then
			Profile.Data.Boosts[BoostName] = nil
		end
	end
end

function Manager.UpdateQuestProgress(Player : Player, Action : string, Amount : number, QuestTypes : table)
	-- Advances all quests in the supplied quest categories that match a given action string.
	-- Example: if Action = "Reroll Skill", every active quest listening for that action progresses.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	for _, QuestType in pairs(QuestTypes) do
		for QuestName, QuestInformation in pairs(Profile.Data.Quests[QuestType]) do
			if QuestInformation.Action == Action then
				QuestInformation.Progress += Amount
				
				-- Clamp to the quest goal so progress does not overrun
				if QuestInformation.Progress > QuestInformation.Goal then
					QuestInformation.Progress = QuestInformation.Goal
				end
				
				Network:FireClient(Player, "UpdateQuestProgress", QuestName, QuestType, QuestInformation.Progress)
			end
		end
	end
end

function Manager.ResetQuests(Player : Player, QuestTypes : table)
	-- Regenerates a fresh set of quests for the specified quest categories.
	-- Supports Daily, Weekly, Infinite, and Seasonal quest pools.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Maps = {"Alien Planet"}
	local QuestQuantities = {Daily = 5, Weekly = 7, Infinite = 3, Seasonal = 5}
	
	for _, QuestType in pairs(QuestTypes) do
		local Quantity = QuestQuantities[QuestType]
		local QuestTable = {}
		
		-- Build a list of all quest names available in that quest pool
		for Name, _ in pairs(QuestModule[QuestType]) do
			table.insert(QuestTable, Name)
		end
		
		-- Clear current quests of this category before generating new ones
		Profile.Data.Quests[QuestType] = {}
		local Quests = {}
		
		for i = 1, Quantity do
			local QuestNumber
			local QuestName
			local QuestInformation
			local Quest
			local Sub
			
			repeat
				QuestNumber = math.random(1, #QuestTable)
				QuestName = QuestTable[QuestNumber]
				QuestInformation = QuestModule[QuestType][QuestName]
				
				-- Some quest names use "X" placeholders that get replaced dynamically.
				if QuestType == "Infinite" then
					Sub = Maps[math.random(1, #Maps)]
				elseif QuestType == "Seasonal" then
					if string.find(QuestName, "[^%a]Map[^%a]") then
						Sub = Maps[math.random(1, #Maps)]
					elseif string.find(QuestName, "[^%a]Update[^%a]") then
						Sub = "1"
					end
				else
					break
				end
			until Quests[string.gsub(QuestName, "X", Sub)] == nil
			
			if Sub then
				-- Clone-like substitution flow:
				-- store under a resolved name and adjust its action string accordingly
				local NewQuestName = string.gsub(QuestName, "X", Sub)
				Profile.Data.Quests[QuestType][NewQuestName] = QuestInformation
				Quest = Profile.Data.Quests[QuestType][NewQuestName]
				Quest.Action = string.gsub(QuestInformation.Action, "X", Sub)
				Quests[NewQuestName] = QuestInformation
			else
				Profile.Data.Quests[QuestType][QuestName] = QuestInformation
				Quest = Profile.Data.Quests[QuestType][QuestName]
				
				-- Remove it from the candidate table to prevent duplicates
				table.remove(QuestTable, QuestNumber)
				Quests[QuestName] = QuestInformation
			end
			
			Quest.Progress = 0
			Quest.Details = QuestInformation.Details
		end
		
		-- Add meta quests for completing all daily/weekly quests
		if QuestType == "Daily" then
			local Quest = QuestModule.Daily["Complete all Daily Quests."]
			Profile.Data.Quests.Daily["Complete all Daily Quests."] = Quest
			Profile.Data.Quests.Daily["Complete all Daily Quests."].Progress = 0
			Quests["Complete all Daily Quests."] = Quest
		elseif QuestType == "Weekly" then
			local Quest = QuestModule.Weekly["Complete all Weekly Quests."]
			Profile.Data.Quests.Weekly["Complete all Weekly Quests."] = Quest
			Profile.Data.Quests.Weekly["Complete all Weekly Quests."].Progress = 0
			Quests["Complete all Weekly Quests."] = Quest
		end
		
		Network:FireClient(Player, "ResetQuests", Quests, QuestType)
	end
	
	-- Logging in and getting new daily quests also contributes to a weekly login-style quest.
	if table.find(QuestTypes, "Daily") then
		Manager.UpdateQuestProgress(Player, "Login", 1, {"Weekly"})
	end
end

function Manager.RollBanner(Player : Player, Quantity : number, CurrentScroll : string)
	-- Performs a gacha/banner summon using the selected scroll.
	-- Handles:
	--	- price based on gamepass tier
	--	- lucky boosts
	--	- pity for Legendary / Mythic
	--	- shiny rolls
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData:FindFirstChild(Player.UserId)
	local Scroll = ScrollsModule[CurrentScroll]
	local Price

	-- Different user tiers get different summoning prices
	if Profile.Data.Gamepasses.MVP then
		Price = Scroll.Prices.MVP
	elseif Profile.Data.Gamepasses.VIP then
		Price = Scroll.Prices.VIP
	else
		Price = Scroll.Prices.Normal
	end

	-- Only continue if the player can afford the requested number of rolls
	if Profile.Data.Shards >= (Price * Quantity) then
		Manager.IncrementShards(Player, -1 * (Price * Quantity))

		local RarityLevel = "Normal"

		-- Lucky boosts modify which rarity table is used
		if Profile.Data.Boosts["Lucky Potion"] ~= nil then
			if os.time() - Profile.Data.Boosts["Lucky Potion"].Activated < Profile.Data.Boosts["Lucky Potion"].Duration then
				RarityLevel = "Lucky"
			else
				Manager.ExpireBoost(Player, "Lucky Potion")
			end
		elseif Profile.Data.Boosts["Super Lucky Potion"] ~= nil then
			if os.time() - Profile.Data.Boosts["Super Lucky Potion"].Activated < Profile.Data.Boosts["Super Lucky Potion"].Duration then
				RarityLevel = "Super Lucky"
			else
				Manager.ExpireBoost(Player, "Super Lucky Potion")
			end
		end

		local Rolls = {}
		local Shinies = {}

		for i = 1, Quantity do
			local Number = math.random(1, 10000) / 100
			local Rarity
			local Percent = 0

			-- Weighted rarity roll
			for RarityName, RarityValue in pairs(Scroll.Rarities[RarityLevel]) do
				if Number > Percent and Number <= (Percent + RarityValue) then
					Rarity = RarityName
				end

				Percent += RarityValue
			end
			
			-- Legendary pity guarantees a Legendary after enough misses
			if Rarity ~= "Legendary" then
				if Scroll.Rarities[RarityLevel]["Legendary"] ~= nil then
					if Profile.Data.LegendaryPity >= LegendaryPity then
						Rarity = "Legendary"
						Profile.Data.LegendaryPity = 0
					else
						Profile.Data.LegendaryPity += 1
					end
				end
			else
				Profile.Data.LegendaryPity = 0
			end
			
			-- Mythic pity guarantees a Mythic after enough misses
			if Rarity ~= "Mythic" then
				if Scroll.Rarities[RarityLevel]["Mythic"] ~= nil then
					if Profile.Data.MythicPity >= MythicPity then
						Rarity = "Mythic"
						Profile.Data.MythicPity = 0
					else
						Profile.Data.MythicPity += 1
					end
				end
			else
				Profile.Data.MythicPity = 0
			end
			
			PlayerDataFolder.MythicPity.Value = Profile.Data.MythicPity
			PlayerDataFolder.LegendaryPity.Value = Profile.Data.LegendaryPity

			local RarityUnits = Scroll.Units[Rarity]
			
			-- "All" means dynamically build the pool from UnitModule using matching rarity
			if RarityUnits[1] == "All" then
				RarityUnits = {}
				
				for UnitName, UnitInformation in pairs(UnitModule) do
					if UnitInformation.Rarity == Rarity then
						table.insert(RarityUnits, UnitName)
					end
				end
			end
			
			local UnitNumber = 1
			
			if #RarityUnits > 1 then
				UnitNumber = math.random(1, #RarityUnits)
			end

			table.insert(Rolls, RarityUnits[UnitNumber])

			-- Optional shiny roll by rarity
			if ShinyOdds[Rarity] ~= nil then
				local Odds = ShinyOdds[Rarity]

				if Profile.Data.Gamepasses.ShinyHunter then
					Odds *= 3
				end

				-- Converts percentage-like value into 1-in-X odds.
				-- Example: 1% -> 1 in 100
				Odds = math.floor(100 / Odds)

				if math.random(1, Odds) == Odds then
					table.insert(Shinies, i)
				end
			end
		end

		-- Client likely plays summon animation and resolves rewards visually from this payload
		Network:FireClient(Player, "RollBanner", Rolls, Shinies)
	end
end

function Manager.OpenReleaseCrate(Player)
	-- Opens a release crate, determines a weighted reward,
	-- and sends the result to the client for reward display.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end

	Manager.IncrementItem(Player, "Release Crate", -1)
	
	local Number = math.random(1, 10000) / 100
	local Percent = 0
	local Item
	local Shiny
	local Quantity

	for Name, Information in pairs(ReleaseCrateModule) do
		if Number > Percent and Number <= (Percent + Information.Chance) then
			Item = Name
		end

		Percent += Information.Chance
	end
	
	local Type = ReleaseCrateModule[Item].Type
	
	if Type == "Unit" then
		-- Units from release crates can also roll shiny
		local Odds = 2

		if Profile.Data.Gamepasses.ShinyHunter == true then
			Odds *= 3
		end

		Odds = math.floor(100 / Odds)

		if math.random(1, Odds) == Odds then
			Shiny = {1}
		end
	elseif Type == "Item" or Type == "Currency" then
		Quantity = ReleaseCrateModule[Item].Quantity
		
		-- Converts generic evo item reward into a random specific color variant
		if Item == "Random Legendary Evo Item" then
			local LegendaryEvoItemColors = {"Red", "Gold", "Green", "Blue", "Purple"}
			Item = LegendaryEvoItemColors[math.random(1, 5)].. " Evo Stone"
		end
	end
	
	Network:FireClient(Player, "OpenReleaseCrate", {Item}, {Type}, {Quantity}, Shiny)
end

function Manager.UpdateNameTag(Player)
	-- Updates the character's visible nametag title text.
	local Profile = Manager.Profiles[Player]
	local NameTag = Player.Character.Head:FindFirstChild("NameTag")

	NameTag.Title.Text = Profile.Data.CurrentTitle

	if Profile.Data.CurrentTitle ~= "" then
		-- Reserved code for richer title customization effects, currently disabled.
		--[[NameTag.Title:ClearAllChildren()

		local Customizations = ReplicatedStorage:WaitForChild("Titles"):FindFirstChild(Profile.Data.CurrentTitle)
		Customizations.UIGradient:Clone().Parent = NameTag.Title
		Customizations.UIStroke:Clone().Parent = NameTag.Title
		NameTag.Title.TextColor3 = Customizations.TextColor.Value]]
	end
end

function Manager.CheckQuestReset(Player)
	-- Checks if daily/weekly/update resets have passed since the player's last login.
	-- Also manages vending machine appearance based on day-of-week logic.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local QuestProfile = Manager.Profiles.Quest
	if not QuestProfile then return end

	-- Wait until shared reset times are loaded
	if not DailyQuestResetTime or not WeeklyQuestResetTime then
		repeat
			task.wait()
		until DailyQuestResetTime and WeeklyQuestResetTime
	end

	-- Advance the global daily reset time forward until it is current
	if os.time() - DailyQuestResetTime >= 86400 then
		repeat
			QuestProfile.Data.DailyQuestResetTime += 86400
			DailyQuestResetTime += 86400
		until os.time() - DailyQuestResetTime < 86400
	end

	-- Advance the global weekly reset time forward until it is current
	if os.time() - WeeklyQuestResetTime >= 604800 then
		repeat
			QuestProfile.Data.WeeklyQuestResetTime += 604800
			WeeklyQuestResetTime += 604800
		until os.time() - WeeklyQuestResetTime < 604800
	end
	
	-- If a reset has occurred since the player's last login, regenerate those quests
	if DailyQuestResetTime >= Profile.Data.LastLogin then
		Manager.ResetQuests(Player, {"Daily", "Infinite"})
	end

	if WeeklyQuestResetTime >= Profile.Data.LastLogin then
		Manager.ResetQuests(Player, {"Weekly"})
	end

	if UpdateQuestResetTime >= Profile.Data.LastLogin then
		Manager.ResetQuests(Player, {"Seasonal"})
	end
	
	-- Vending machine setup / teardown based on calendar day
	if next(Profile.Data.VendingMachine) == nil then
		local Offers = Profile.Data.VendingMachine
		
		if os.date("*t").wday >= 7 or os.date("*t").wday <= 2 then
			Offers = Manager.ResetVendingMachine(Player)
			Network:FireClient(Player, "SetupVendingMachine", Offers)
			ReplicatedStorage.VendingMachine.Parent = game.Workspace

			local VendingMachinePlace = VendingMachinePlaces:GetChildren()[math.random(1, #VendingMachinePlaces:GetChildren())]
			game.Workspace.VendingMachine:SetPrimaryPartCFrame(VendingMachinePlace.CFrame)

			VendingMachinePlace.Highlight.Enabled = true
			VendingMachinePlace.Material = Enum.Material.Glass
		end
	else
		if os.date("*t").wday < 2 and os.date("*t").wday > 7 then
			Profile.Data.VendingMachine = {}
			
			if game.Workspace:FindFirstChild("VendingMachine") then
				Network:FireClient(Player, "EmptyVendingMachine")
				game.Workspace.VendingMachine.Parent = ReplicatedStorage
			end
		elseif os.date("*t").wday >= 7 or os.date("*t").wday <= 2 then
			local Offers = Profile.Data.VendingMachine
			Network:FireClient(Player, "SetupVendingMachine", Offers)
			ReplicatedStorage.VendingMachine.Parent = game.Workspace

			local VendingMachinePlace = VendingMachinePlaces:GetChildren()[math.random(1, #VendingMachinePlaces:GetChildren())]
			game.Workspace.VendingMachine:SetPrimaryPartCFrame(VendingMachinePlace.CFrame)

			VendingMachinePlace.Highlight.Enabled = true
			VendingMachinePlace.Material = Enum.Material.Glass
		end
	end

	-- Update last login after all reset checks are complete
	Profile.Data.LastLogin = os.time()
end

function Manager.ResetVendingMachine(Player)
	-- Generates a new set of six vending machine offers for the player.
	-- One random slot gets a random discount.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local VendingMachine = Player.PlayerGui.TowerDefenseUI.VendingMachine
	local Discounted = math.random(1, 6)
	
	local UsedItems = {}
	
	for i = 1, 6 do
		local ItemName
		local OfferNumber = math.random(1, 10000) / 100
		local Percent = 0

		for Item, Information in pairs(VendingMachineModule) do
			if OfferNumber > Percent and OfferNumber <= (Percent + Information.Chance) then
				ItemName = Item
			end

			Percent += Information.Chance
		end
		
		Profile.Data.VendingMachine["Offer" ..i] = {
			Name = ItemName;
			ItemsLeft = VendingMachineModule[ItemName].Limit;
			Discount = 0;
		}
		
		if Discounted == i then
			Profile.Data.VendingMachine["Offer" ..i].Discount = math.random(1, 10) * 5
		end
	end
	
	return Profile.Data.VendingMachine
end

function Manager.VendingMachinePurchase(Player, Amount, OfferName)
	-- Buys one or all of a vending machine offer, if affordable and still in stock.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Offer = Profile.Data.VendingMachine[OfferName]
	local OfferInformation = VendingMachineModule[Offer.Name]
	
	local Quantity = 0
	
	if Amount == "One" then
		Quantity = 1
	elseif Amount == "All" then
		Quantity = Offer.ItemsLeft
	end
	
	local Price = Quantity * math.ceil(OfferInformation.Price * (100 - Offer.Discount) / 100)
	
	if Profile.Data.Shards >= Price and Offer.ItemsLeft >= Quantity then
		Manager.IncrementShards(Player, -1 * Price)
		Offer.ItemsLeft -= Quantity
		
		Network:FireClient(Player, "UpdateItemsLeft", OfferName, Offer.ItemsLeft)
		
		-- Combined offer grants both potion types
		if Offer.Name == "Lucky and Super Lucky Potion" then
			Manager.IncrementItem(Player, "Lucky Potion", Quantity)
			Manager.IncrementItem(Player, "Super Lucky Potion", Quantity)
		else
			Manager.IncrementItem(Player, Offer.Name, Quantity)
		end
		
		if Offer.ItemsLeft > 0 then
			Player.PlayerGui.TowerDefenseUI.VendingMachine.OfferFrame[OfferName].ItemsLeft.Text = Offer.ItemsLeft .." left!"
		else
			Player.PlayerGui.TowerDefenseUI.VendingMachine.OfferFrame[OfferName].Visible = false
		end
	end
end

function Manager.ChangeUnitValue(Player, UnitName, UnitIndex, ValueName, Value)
	-- Generic unit field setter.
	-- Centralizes replication so all unit-value changes go through one place.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.Units[UnitName.. UnitIndex][ValueName] = Value
	Network:FireClient(Player, "ChangeUnitValue", UnitName, UnitIndex, ValueName, Value)
	
	-- If max level changes, recalculate leveling constraints immediately
	if ValueName == "MaxLevel" then
		Manager.IncrementUnitXP(Player, UnitName, UnitIndex, 0)
	end
end

function Manager.UpdateSlotValue(Player, SlotNumber, Remove, UnitName, UnitIndex)
	-- Equips or unequips a unit in a given slot.
	-- Also marks the unit's Equipped flag to keep collection data consistent.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Slot = Profile.Data.Slots["Slot" ..SlotNumber]
	
	if Remove then
		Slot.Name = ""
		Slot.Index = 0
	else
		Slot.Name = UnitName
		Slot.Index = UnitIndex
	end
	
	Profile.Data.Units[UnitName.. UnitIndex].Equipped = not Remove
	Network:FireClient(Player, "UpdateSlotValue", SlotNumber, Remove, UnitName, UnitIndex)
end

function Manager.RollSkill(Player, UnitName, UnitIndex, Mythic, Pity)
	-- Rolls a new skill for a unit.
	-- Two paths:
	--	1. Regular token roll
	--	2. Mythic token roll
	--
	-- Also supports a pity-triggered mythic reroll path.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local PlayerDataFolder = ReplicatedStorage.PlayerData[Player.UserId]
	
	Manager.UpdateQuestProgress(Player, "Reroll Skill", 1, {"Daily"})
	
	local Percent = 0
	local Skill
	
	if Mythic then
		if not Pity then
			Manager.IncrementItem(Player, "Mythic Skill Token", -1)
		end
		
		local Number = math.random(1, 20)
		
		for Name, Chance in pairs(SkillModule.MythicRates) do
			if Number > Percent and Number <= (Percent + Chance / 5) then
				Skill = Name
				break
			end

			Percent += Chance / 5
		end
	else
		Manager.IncrementItem(Player, "Skill Token", -1)
		
		local Number = math.random(1, 100000) / 1000

		for Name, Information in pairs(SkillModule.RegularRates) do
			if Number > Percent and Number <= (Percent + Information.Reality) then
				Skill = Name
				break
			end

			Percent += Information.Reality
		end
		
		-- Regular rolls contribute to a mythic skill pity counter
		if SkillModule.RegularRates[Skill].Rarity == "Mythic" then
			PlayerDataFolder.MythicSkillPity.Value = 0
			Profile.Data.MythicSkillPity = 0
		else
			PlayerDataFolder.MythicSkillPity.Value += 1
			Profile.Data.MythicSkillPity += 1
			
			if PlayerDataFolder.MythicSkillPity.Value >= 500 then
				PlayerDataFolder.MythicSkillPity.Value = 0
				Profile.Data.MythicSkillPity = 0
				Manager.RollSkill(Player, UnitName, UnitIndex, true, true)
				return
			end
		end
	end

	Manager.ChangeUnitValue(Player, UnitName, UnitIndex, "Skill", Skill)
	Network:FireClient(Player, "DisplaySkill", Skill)
end

function Manager.RemoveItem(Player, Item)
	-- Removes the item entry entirely from inventory.
	-- This differs from decrementing quantity to zero.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.Items[Item] = nil
end

function Manager.FinishQuest(Player, QuestName, QuestType)
	-- Claims the rewards for a completed quest and removes the quest from active list.
	-- Also progresses meta-quests like "Complete Daily Quest".
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Quest = Profile.Data.Quests[QuestType][QuestName]
	
	local Rewards = {}
	local Types = {}
	local Quantities = {}
	
	for Name, Quantity in pairs(Quest.Prize) do
		if Name == "Shards" then
			Manager.IncrementShards(Player, Quantity)
			table.insert(Rewards, "Shards")
			table.insert(Types, "Currency")
		elseif Name == "Random Legendary Evo Item" then
			local LegendaryEvoItemColors = {"Red", "Gold", "Green", "Blue", "Purple"}
			local LegendaryEvoItem = LegendaryEvoItemColors[math.random(1, 5)].. " Evo Stone"
			
			Manager.IncrementItem(Player, LegendaryEvoItem, 1)
			table.insert(Rewards, LegendaryEvoItem)
			table.insert(Types, "Item")
		else
			Manager.IncrementItem(Player, Name, Quantity)
			table.insert(Rewards, Name)
			table.insert(Types, "Item")
		end
		
		table.insert(Quantities, Quantity)
	end
	
	Profile.Data.Quests[QuestType][QuestName] = nil
	
	if QuestType == "Daily" then
		Manager.UpdateQuestProgress(Player, "Complete Daily Quest", 1, {"Daily", "Weekly"})
	elseif QuestType == "Weekly" then
		Manager.UpdateQuestProgress(Player, "Complete Weekly Quest", 1, {"Weekly"})
	elseif QuestType == "Infinite" then
		Manager.UpdateQuestProgress(Player, "Complete Infinite Quest", 1, {"Weekly"})
	end
	
	Network:FireClient(Player, "FinishQuest", QuestName, QuestType, Rewards, Types, Quantities)
end

function Manager.ChangeSettingValue(Player, SettingName, Value)
	-- Updates a client setting preference in the profile and syncs it back to the client.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	Profile.Data.Settings[SettingName] = Value
	Network:FireClient(Player, "ChangeSettingValue", SettingName, Value)
end

function Manager.RedeemCode(Player, Code)
	-- Validates a redeem code, prevents duplicate use, grants reward,
	-- and temporarily displays the result message in the code textbox.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local Message
	
	if CodesModule.Valid[Code] then
		if table.find(Profile.Data.CodesUsed, Code) then
			Message = "Already Redeemed!"
		else
			Message = "Successfully Redeemed!"
			
			local CodeInfo = CodesModule.Valid[Code].Prize
			
			if CodeInfo.Type == "Shards" then
				Manager.IncrementShards(Player, CodesModule.Valid[Code].Prize.Amount)
			elseif CodeInfo.Type == "Unit" then
				Manager.AddUnit(Player, CodeInfo.Unit, CodeInfo.Shiny)
			elseif CodeInfo.Type == "Item" then
				Manager.IncrementItem(Player, CodeInfo.Item, CodeInfo.Amount)
			end
			
			table.insert(Profile.Data.CodesUsed, Code)
		end
	elseif table.find(CodesModule.Expired, Code) then
		Message = "Code Expired!"
	else
		Message = "Invalid Code!"
	end
	
	local CodeTextBox = Player.PlayerGui.TowerDefenseUI.CodesFrame.EnterCode.Code
	
	CodeTextBox.TextEditable = false
	CodeTextBox.Text = Message
	
	task.wait(2)
	
	CodeTextBox.Text = ""
	CodeTextBox.TextEditable = true
end

function Manager.RedeemGroupRewards(Player)
	-- One-time group reward claim for members of the specified Roblox group.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	if Player:IsInGroup(33956972) then
		if not Profile.Data.GroupRewardsClaimed then
			Network:InvokeClient(Player, "OpenItem", {"Shards", "Skill Token"}, "Reward", {}, {"Currency", "Item"}, {1500, 10})
			Profile.Data.GroupRewardsClaimed = true
		else
			Network:FireClient(Player, "QueueMessage", "Already Claimed!")
		end
	else
		Network:FireClient(Player, "QueueMessage", "Join the Group!")
	end
end

function Manager.CheckDailyReward(Player)
	-- Determines whether the player is eligible to claim a daily reward,
	-- resets the streak if too much time has passed,
	-- and prepares the reward UI accordingly.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	local DailyRewards = Player.PlayerGui:WaitForChild("TowerDefenseUI").DailyRewardsFrame
	local DailyReward = Profile.Data.LastDailyRewardClaimed
	local Time = DailyReward.Time
	local Multiplier = DailyReward.Multiplier
	
	local function SetupRewards()
		local Week = math.ceil((DailyReward.Day + 1) / 7)
		local CloseConnection
		
		for i = 1, 7 do
			local Reward = DailyRewards.Rewards["Day " ..i]
			local RewardInformation = DailyRewardModule[Reward.Name]
			local Amount = math.ceil(RewardInformation.Quantity * Multiplier)

			-- Larger quantities are rounded to nearest 5 for cleaner presentation
			if RewardInformation.Quantity * DailyReward.Multiplier > 10 then
				Amount = math.ceil(RewardInformation.Quantity * DailyReward.Multiplier / 5) * 5
			end

			Reward.ImageOfItem.Image = ItemsModule[RewardInformation.Reward].Image
			Reward.Amount.Text = "x" ..StringOperations.CommafyNumber(Amount)
			Reward.Day.Text = "Day " ..((Week - 1) * 7 + i)
			
			if ((Week - 1) * 7 + i) <= DailyReward.Day then
				-- Already claimed
				Reward.Claim.Interactable = false
				Reward.UIStroke.Enabled = false
				Reward.Claimed.Visible = true
				Reward.Locked.Visible = false
			elseif ((Week - 1) * 7 + i) == (DailyReward.Day + 1) then
				-- Current claimable day
				Reward.Claim.Interactable = true
				Reward.UIStroke.Enabled = true
				Reward.Claimed.Visible = false
				Reward.Locked.Visible = false

				Network:FireClient(Player, "DailyRewardClaim", true, i)
			else
				-- Future reward
				Reward.Claim.Interactable = false
				Reward.UIStroke.Enabled = false
				Reward.Claimed.Visible = false
				Reward.Locked.Visible = true
			end
		end

		Network:FireClient(Player, "CloseOthers", DailyRewards)

		-- When the frame closes, inform the client to stop special claim-state behavior
		CloseConnection = DailyRewards:GetPropertyChangedSignal("Visible"):Connect(function()
			if not DailyRewards.Visible then
				CloseConnection:Disconnect()
				Network:FireClient(Player, "DailyRewardClaim", false)
			end
		end)
	end
	
	if (os.time() - Time) >= 86400 then
		if (os.time() - Time) < 172800 then
			-- Regular next-day claim keeps streak
			SetupRewards()
		else
			-- Missing more than a day resets the streak and multiplier
			DailyReward.Day = 0
			DailyReward.Multiplier = 1
			
			SetupRewards()
		end
	end
end

function Manager.RedeemLevelRewards(Player, Levels)
	-- Marks account level milestone rewards as claimed.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	for _, Level in ipairs(Levels) do
		table.insert(Profile.Data.LevelRewardsClaimed, Level)
	end

	Network:FireClient(Player, "RedeemLevelRewards", Levels)
end

function Manager.InsertDeveloperProduct(Player, ProductName)
	-- Logs a developer product purchase in profile history.
	local Profile = Manager.Profiles[Player]
	if not Profile then return end
	
	table.insert(Profile.Data.DeveloperProducts, ProductName)
end

--// Network Event Bindings -------------------------------------------------
-- These expose server-side functionality to the client through the Network module.
-- Most of them are thin wrappers that forward into Manager methods.

Network:BindEvents({
	RollBanner = function(Player, Quantity, CurrentBanner)
		Manager.RollBanner(Player, Quantity, CurrentBanner)
	end,
	AddUnit = function(Player, UnitName, Shiny)
		Manager.AddUnit(Player, UnitName, Shiny)
	end,
	IncrementUnitXP = function(Player, UnitName, UnitIndex, XP)
		Manager.IncrementUnitXP(Player, UnitName, UnitIndex, XP)
	end,
	IncrementShards = function(Player, Amount)
		Manager.IncrementShards(Player, Amount)
	end,
	ChangeTitle = function(Player, Title)
		local Profile = Manager.Profiles[Player]

		Profile.Data.CurrentTitle = Title
		Manager.UpdateNameTag(Player)
	end,
	ChangeAnimation = function(Player, Animation)
		local Profile = Manager.Profiles[Player]

		Profile.Data.CurrentAnimation = Animation
	end,
	AddTitle = function(Player, Title)
		Manager.AddTitle(Player, Title)
	end,
	EquipTitle = function(Player, Title)
		Manager.EquipTitle(Player, Title)
	end,
	UseBoost = function(Player, BoostName)
		Manager.UseBoost(Player, BoostName)
	end,
	ExpireBoost = function(Player, BoostName)
		Manager.ExpireBoost(Player, BoostName)
	end,
	UpdateQuestProgress = function(Player, Action, Amount, QuestTypes)
		Manager.UpdateQuestProgress(Player, Action, Amount, QuestTypes)
	end,
	RemoveItem = function(Player, Item)
		Manager.RemoveItem(Player, Item)
	end,
	FinishQuest = function(Player, QuestName, QuestType)
		Manager.FinishQuest(Player, QuestName, QuestType)
	end,
	VendingMachinePurchase = function(Player, Amount, OfferName)
		Manager.VendingMachinePurchase(Player, Amount, OfferName)
	end,
	RemoveUnit = function(Player, UnitName, UnitIndex)
		Manager.RemoveUnit(Player, UnitName, UnitIndex)
	end,
	IncrementItem = function(Player, Item, Amount)
		Manager.IncrementItem(Player, Item, Amount)
	end,
	ChangeUnitValue = function(Player, UnitName, UnitIndex, ValueName, Value)
		Manager.ChangeUnitValue(Player, UnitName, UnitIndex, ValueName, Value)
	end,
	UpdateSlotValue = function(Player, SlotNumber, Remove, UnitName, UnitIndex)
		Manager.UpdateSlotValue(Player, SlotNumber, Remove, UnitName, UnitIndex)
	end,
	RollSkill = function(Player, UnitName, UnitIndex, Mythic)
		Manager.RollSkill(Player, UnitName, UnitIndex, Mythic)
	end,
	OpenReleaseCrate = function(Player)
		Manager.OpenReleaseCrate(Player)
	end,
	SetGamepassValue = function(Player, Recipient, Gamepass)
		-- Allows server-side systems to grant a gamepass-like flag to another target profile
		Manager.SetGamepassValue(Recipient, Gamepass)
	end,
	ChangeSettingValue = function(Player, SettingName, Value)
		Manager.ChangeSettingValue(Player, SettingName, Value)
	end,
	RedeemCode = function(Player, Code)
		Manager.RedeemCode(Player, Code)
	end,
	DailyRewardClaimed = function(Player)
		-- Finalizes a daily reward claim.
		local Profile = Manager.Profiles[Player]
		if not Profile then return end

		local DailyReward = Profile.Data.LastDailyRewardClaimed
		local Week = math.ceil((DailyReward.Day + 1) / 7)
		local DailyRewards = Player.PlayerGui.TowerDefenseUI.DailyRewardsFrame
		local Reward = DailyRewards.Rewards["Day " ..(DailyReward.Day - 7 * (Week - 1) + 1)]
		local RewardInformation = DailyRewardModule[Reward.Name]
		local Amount = math.ceil(RewardInformation.Quantity * DailyReward.Multiplier)
		
		if RewardInformation.Quantity * DailyReward.Multiplier > 10 then
			Amount = math.ceil(RewardInformation.Quantity * DailyReward.Multiplier / 5) * 5
		end
		
		DailyReward.Day += 1
		DailyReward.Time = os.time()

		-- Every completed 7-day cycle increases the multiplier
		if DailyReward.Day % 7 == 0 then
			DailyReward.Multiplier *= 1.5
		end
		
		Reward.Claim.Interactable = false
		Reward.UIStroke.Enabled = false
		Reward.Claimed.Visible = true
		
		local Closed = Network:InvokeClient(Player, "CloseFrames")
		local Opened = Network:InvokeClient(Player, "OpenItem", {RewardInformation.Reward}, "Reward", {}, {RewardInformation.Type}, {Amount})
		
		Network:FireClient(Player, "CloseOthers", DailyRewards)
	end,
	RedeemLevelRewards = function(Player, Levels)
		Manager.RedeemLevelRewards(Player, Levels)
	end,
})

--// Network Function Bindings ----------------------------------------------
-- These return data back to the caller instead of behaving like fire-and-forget events.

Network:BindFunctions({
	GetGamepassValue = function(Player, Recipient, Gamepass)
		local Profile = Manager.Profiles[Recipient]
		if not Profile then return end

		return Profile.Data.Gamepasses[Gamepass]
	end,
})

return Manager
