-- No Mercy For Humans - takes the Mercy floor off human victims, so the Mercy ring and the
-- Mercy Hit passive only ever spare pals.
--
-- Mercy cannot be called off before it lands. It is FPalDamageInfo::bCannotKill (Pal.hpp:2116),
-- stamped by OverrideDamageInfoBySkill, which RegisterHook cannot reach: it swaps
-- UFunction::Func (LuaMod.cpp:4145-4148) and the native pipeline calls that one as C++. The
-- flag measured false at both hookable points that carry a defender, on hits that then floored
-- a human NPC at 1 HP, so it is set downstream of anything Lua can touch.
--
-- The decision is reachable though. CallOnDamageDelegateAlways carries the computed Damage
-- while HP still reads its pre-hit value, so a lethal hit is identifiable before the clamp
-- rewrites it. This marks those and finishes the victim once the damage has landed.
--
-- Authority only. HP is server-owned.

local EFFECT_NON_KILLING = 70 -- EPalPassiveSkillEffectType::NonKilling, Pal_enums.hpp:4112
local DEAD_TYPE_ATTACK = 1 -- EPalDeadType::Attack, Pal_enums.hpp:1462
local TRIBE_HUMAN = 336 -- EPalTribeID::Human, Pal_enums.hpp:5410
local MERCY_FLOOR_HP = 1

local PENDING_LIMIT = 64

-- A lone string can contain a "%", an NPC name for instance, that string.format would eat.
local function Log(fmt, ...)
    print("[NoMercyForHumans] " .. (select("#", ...) > 0 and string.format(fmt, ...) or fmt) .. "\n")
end

local CONFIG_DEFAULTS = {
    KillHumans = true,
    DebugLogging = false,
}

local function LoadConfig()
    local config = {}
    for key, default in pairs(CONFIG_DEFAULTS) do config[key] = default end

    local okConfig, loaded = pcall(require, "config")
    if not okConfig then
        Log("no readable config.lua, using defaults - %s", tostring(loaded))
        return config
    end
    if type(loaded) ~= "table" then
        Log("config.lua returned a %s rather than a table - using defaults", type(loaded))
        return config
    end

    -- A metatable makes these reads arbitrary code, and a throw here would stop the mod loading.
    local okRead, readError = pcall(function()
        for key, default in pairs(CONFIG_DEFAULTS) do
            local value = loaded[key]
            if type(value) == type(default) then
                config[key] = value
            elseif value ~= nil then
                Log("config.lua: %s is a %s, expected a %s - using %s",
                    key, type(value), type(default), tostring(default))
            end
        end
        for key in pairs(loaded) do
            if CONFIG_DEFAULTS[key] == nil then
                Log("config.lua: ignoring unrecognized key '%s'", tostring(key))
            end
        end
    end)
    if not okRead then
        Log("config.lua could not be read (%s), using defaults", tostring(readError))
        for key, default in pairs(CONFIG_DEFAULTS) do config[key] = default end
    end
    return config
end

local config = LoadConfig()
local debugLogging = config.DebugLogging

-- Reading an unresolvable name off a struct returns a real nil (LuaUScriptStruct.cpp:216),
-- while the same read off a UObject returns an invalid object (LuaUObject.cpp:2172). This
-- flattens both to an invalid object so callers only ever test IsValid.
local function ReadObject(owner, propertyName)
    if owner == nil or not owner:IsValid() then return CreateInvalidObject() end
    local value = owner[propertyName]
    if value == nil then return CreateInvalidObject() end
    return value
end

local function NameOf(object)
    if not object:IsValid() then return "<invalid>" end
    return tostring(object:GetFullName())
end

local function ShortName(object)
    local full = NameOf(object)
    return full:match("([^%.%/]+)$") or full
end

-- Identity for table keys. GetFullName walks the outer chain and builds an FString;
-- GetAddress is a pointer read, and these hooks run per damage event server-wide.
local function AddressOf(object)
    if not object:IsValid() then return nil end
    return object:GetAddress()
end

-- Palworld ships bUseUObjectArrayCache=false, so a miss walks the entire GUObjectArray. Retried
-- rather than cached anyway: a handle goes invalid only once the engine has deleted the object
-- (FLuaObjectDeleteListener::NotifyUObjectDeleted, LuaUObject.cpp:74), so a cached miss would
-- need a restart to recover.
local function MakeObjectResolver(objectPath, consequence)
    local resolved, warned = nil, false
    return function()
        if resolved ~= nil and resolved:IsValid() then return resolved end

        resolved = StaticFindObject(objectPath)
        if not resolved:IsValid() and not warned then
            warned = true
            Log("WARNING could not resolve %s - %s", objectPath, consequence)
        end
        return resolved
    end
end

local GetFixedPointLibrary = MakeObjectResolver("/Script/Pal.Default__FixedPoint64MathLibrary",
    "no HP can be read, so humans keep their Mercy floor")
local GetRideMarkerClass = MakeObjectResolver("/Script/Pal.PalRideMarkerComponent",
    "mounted attacks keep their Mercy floor")
local GetPlayerCharacterClass = MakeObjectResolver("/Script/Pal.PalPlayerCharacter",
    "players cannot be told from humans, so nothing will be finished")

-- UPalStaticCharacterParameterComponent::IsPal (UE4SS_ObjectDump.txt:59544) is per-character
-- class data. UPalUtility::IsPalCharacter is not a substitute, it reads true for human NPCs.
-- The type check is what rejects an absent property, since that comes back as an invalid object
-- rather than nil. Returning nil here means no readable component, which is not false.
local function ReadIsPal(actor)
    local staticComponent = ReadObject(actor, "StaticCharacterParameterComponent")
    if not staticComponent:IsValid() then return nil end

    local isPal = staticComponent.IsPal
    if type(isPal) ~= "boolean" then return nil end
    return isPal
end

-- UPalUtility::IsPlayerControlActor was tried first. It tracks control, not class: it read true
-- for pals as well as players, and both ways for the player itself. The class is resolved once
-- because IsA(string) re-runs StaticFindObject on every call (is_a_implementation,
-- LuaUObject.cpp:2132), and that walks the whole array here.
local function IsPlayerCharacter(actor)
    local playerClass = GetPlayerCharacterClass()
    if not playerClass:IsValid() then return nil end
    return actor:IsValid() and actor:IsA(playerClass)
end

local function ReadTribeID(actor)
    local paramComponent = ReadObject(actor, "CharacterParameterComponent")
    if not paramComponent:IsValid() then return nil end

    local individual = paramComponent:GetIndividualParameter()
    if not individual:IsValid() then return nil end
    return tonumber(individual:GetTribeID())
end

-- Two independent reads have to agree before anything dies. IsPal is the cheap one and runs
-- first; the tribe walk only ever sees non-pals, and it only gets a vote when it reads.
local function IsTargetHuman(actor)
    if ReadIsPal(actor) ~= false then return false end
    -- Players read tribe 0, so the gate below excludes them too. This one covers the case
    -- where the tribe is unreadable: nil is "could not tell", which has to exclude.
    if IsPlayerCharacter(actor) ~= false then return false end

    local tribe = ReadTribeID(actor)
    if tribe ~= nil and tribe ~= TRIBE_HUMAN then return false end
    return true
end

local function HasNonKilling(character)
    local passiveComponent = ReadObject(character, "PassiveSkillComponent")
    if not passiveComponent:IsValid() then return false end

    -- containEquip=true is required. The ring is equipment and the bare query misses it.
    return passiveComponent:HasSkill(EFFECT_NON_KILLING, true) or false
end

-- A mount reads false for NonKilling itself while the game still applies its rider's ring to
-- its attacks, so the ring has to be looked up through the saddle. Resolves only while ridden,
-- which is the line the game draws: an unmounted otomo does not inherit its owner's ring.
local function ResolveRider(attacker)
    local markerClass = GetRideMarkerClass()
    if not markerClass:IsValid() or not attacker:IsValid() then return CreateInvalidObject() end

    local rideMarker = attacker:GetComponentByClass(markerClass)
    if not rideMarker:IsValid() or not rideMarker:IsRiding() then return CreateInvalidObject() end
    return rideMarker:GetRiderCharacter()
end

local function MercyApplies(attacker)
    if HasNonKilling(attacker) then return true, "own Mercy" end
    if HasNonKilling(ResolveRider(attacker)) then return true, "ridden" end
    return false
end

local function DisplayHP(character)
    local paramComponent = ReadObject(character, "CharacterParameterComponent")
    if not paramComponent:IsValid() then return nil end

    local library = GetFixedPointLibrary()
    if not library:IsValid() then return nil end
    return tonumber(library:Convert_FixedPoint64ToInt(paramComponent:GetHP()))
end

-- Not cached: one process can leave a dedicated server and start a singleplayer game, where it
-- becomes the authority, and a cached "no" would stay wrong all session.
local warnedNotAuthority = false

local function OnAuthority(actor)
    if actor:HasAuthority() then
        warnedNotAuthority = false
        return true
    end

    if not warnedNotAuthority then
        warnedNotAuthority = true
        Log("not the authority - install this on the host or dedicated server. "
            .. "Nothing will change here.")
    end
    return false
end

-- Keyed by object address, holding hits that were lethal before Mercy clamped them.
local pendingKill = {}
local pendingCount = 0

-- SlipDamage lands as another damage event, so without this the finishing blow re-enters the
-- hooks that produced it.
local finishing = false

local function Finish(component, victim)
    if finishing then return end

    local victimAddress = AddressOf(victim)
    if victimAddress == nil then return end

    local record = pendingKill[victimAddress]
    if record == nil then return end

    -- Consumed by the first damage event after the hit that set it, whatever that event is, so
    -- it can never be spent on an unrelated hit later.
    pendingKill[victimAddress] = nil
    pendingCount = pendingCount - 1

    local hp = DisplayHP(victim)
    if hp ~= nil and hp <= 0 then return end

    -- Mercy floors at exactly 1, so anything else means the hit never landed as computed. A
    -- player's shield swallows whole ones without HP moving (measured: 78 damage on
    -- 11227/11227, unchanged). Unreadable HP lands here too: both are a spent mark that
    -- produced nothing, which is the one outcome worth naming.
    if hp == nil or hp > MERCY_FLOOR_HP then
        if debugLogging then
            Log("%s was marked but reads %s HP, not the Mercy floor",
                ShortName(victim), tostring(hp))
        end
        return
    end

    -- Causer becomes FPalDeadInfo::LastAttacker, and null credits the victim with its own death.
    -- A stale handle has to be nil here, since the game dereferences whatever pointer it gets.
    local causer = record.attacker:IsValid() and record.attacker or nil

    -- SlipDamage is the DoT primitive and carries no bCannotKill, which is the whole reason burn
    -- kills through Mercy. Here that is the point. Causer was added after 1.0.2, and UE4SS throws
    -- unless every parameter is passed, nil included.
    finishing = true
    local okKill, killError = pcall(function()
        component:SlipDamage(hp, true, DEAD_TYPE_ATTACK, false, causer)
    end)
    finishing = false

    if not okKill then
        Log("could not finish %s - %s", ShortName(victim), tostring(killError))
    elseif debugLogging then
        Log("finished %s - %s hit it for %d (%s)",
            ShortName(victim), ShortName(record.attacker), record.damage, record.route)
    end
end

-- One pcall per hook: a name that does not resolve to a UFunction comes back as an object
-- (LuaUObject.cpp:2172) and calling it throws. These run on every damage event, so an
-- unexpected actor class would otherwise spam the log every frame.

-- NetMulticast forces this through ProcessEvent, so it fires on every damage event server-wide.
-- HP still reads its pre-hit value here and ActualDamage is still 0, so Damage against current
-- HP is what says the hit was lethal.
RegisterHook("/Script/Pal.PalDamageReactionComponent:CallOnDamageDelegateAlways",
    function(Context, DamageResult)
        local okHook, hookError = pcall(function()
            if finishing or not config.KillHumans then return end

            local result = DamageResult:get()
            local defender = ReadObject(result, "Defender")
            if not defender:IsValid() or not OnAuthority(defender) then return end
            if not IsTargetHuman(defender) then return end

            local damage = tonumber(result.Damage)
            if damage == nil then return end

            -- A hit that leaves 1 HP on its own was not saved by Mercy, so it is not ours to
            -- finish. IsKillShot uses <= 1 and was copied here for a while; that widget runs
            -- early anyway (a Gumoss at 124 HP took 49, showed "Mercy Hit", dropped to 75).
            local hp = DisplayHP(defender)
            if hp == nil or hp <= 0 or damage < hp then return end

            -- Last, because it is the only test here that can walk a saddle.
            local attacker = ReadObject(result, "Attacker")
            local mercy, route = MercyApplies(attacker)
            if not mercy then return end

            local victimAddress = AddressOf(defender)
            if victimAddress == nil then return end

            -- Cleared before the insert, not after, or the mark this hit just earned would be
            -- the one thrown away. A mark is consumed by the victim's next damage event, so one
            -- only survives if that never comes: past the limit the table is stale, not busy.
            if pendingCount > PENDING_LIMIT then pendingKill, pendingCount = {}, 0 end

            if pendingKill[victimAddress] == nil then pendingCount = pendingCount + 1 end
            pendingKill[victimAddress] = {
                damage = damage,
                route = route,
                -- Held as an object: naming costs an outer-chain walk and only a debug line
                -- reads it.
                attacker = attacker,
            }
        end)
        if not okHook then Log("detect hook error: %s", tostring(hookError)) end
    end)

-- Runs once the damage has landed, which is where HP finally reads the clamped value.
-- MulticastDamageReact was hooked alongside this as a fallback and never won a race in 22
-- measured kills, so it is not worth a second callback on every damage event server-wide.
RegisterHook("/Script/Pal.PalDamageReactionComponent:CallOnActualDamageProcessed_ToAll",
    function(Context, Attacker, Defender, ActualDamage)
        local okHook, hookError = pcall(function()
            local component = Context:get()
            local defender = Defender:get()
            if not component:IsValid() or not defender:IsValid() then return end
            Finish(component, defender)
        end)
        if not okHook then Log("actual-damage hook error: %s", tostring(hookError)) end
    end)

if config.KillHumans then
    Log("loaded - Mercy will not spare humans%s",
        debugLogging and " (debug logging on)" or "")
else
    Log("loaded, but KillHumans is off - nothing will change")
end
