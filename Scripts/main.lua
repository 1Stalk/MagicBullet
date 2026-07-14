-- ============================================================================
-- Far Far West: Magic Bullet Mod (Auto-Hit / Aimbot)
-- ============================================================================
-- Intercepts shots and automatically redirects them to hit the nearest enemy 
-- close to the player's crosshair (FOV-based Silent Aimbot).
-- Supports both projectile-based and hitscan-based weapons.
-- ============================================================================

local isEnabled = true

-- Configurations
local START_BULLET_FN = "/Game/Items/Assets/BP_PlayerBullet.BP_PlayerBullet_C:F_StartBullet"
-- Target classes for the aimbot: includes normal enemies, boss weak points, train sections, and saloon boss planks
local TARGET_CLASSES = {
    "BP_Enemy_C",
    "BP_BossPoint_C",
    "BP_CrypticTrain_Section_Loco_C",
    "BP_CrypticTrain_Section_Cart_C",
    "BP_CrypticTrain_Section_Loco",
    "BP_CrypticTrain_Section_Cart",
    "BP_CrypticSaloon_DestroyablePlanks_C",
    "BP_CrypticSaloon_DestroyablePlanks",
    "BP_CrypticSphere_C",
    "BP_CrypticSphere"
}
local PLAYER_GUN_Z_OFFSET = 75.0      -- Estimated vertical height of player's gun/camera above feet
local MAX_FOV_ANGLE = 25.0            -- Maximum angle (degrees) from crosshair to target an enemy

-- List of class name substrings to completely ignore (allies, neutral objects)
local IGNORE_LIST = {
    "Cactus",
    "Cryptic_Nuker_C",
    "BP_Enemy_Cryptic_Saloon_C",
    "BP_Enemy_Cryptic_Saloon$"
}

-- List of class name substrings to skip head/bone targeting and shoot exactly at their center
local FORCE_CENTER_AIM_LIST = {
    "TrainingTarget",
    "BP_BossPoint",
    "BP_CrypticTrain_Section",
    "BP_CrypticSaloon_DestroyablePlanks",
    "BP_CrypticSphere"
}

-- Log helper
local function log(msg)
    print("[MagicBullet] " .. msg .. "\n")
end

-- ============================================================================
-- Helper: normalizeAngle
-- ============================================================================
-- Wraps an angle in degrees to the [-180, 180] range.
-- ============================================================================
local function normalizeAngle(angle)
    while angle > 180.0 do angle = angle - 360.0 end
    while angle < -180.0 do angle = angle + 360.0 end
    return angle
end

-- ============================================================================
-- Helper: setHitActor
-- ============================================================================
-- Safe helper to assign the hit target to a FHitResult structure.
-- Account for Unreal Engine version differences:
--   - UE4: uses directly HitResult.Actor
--   - UE5.0 - 5.3: uses HitResult.HitObjectHandle.Actor
--   - UE5.4+: uses HitResult.HitObjectHandle.ReferenceObject
-- ============================================================================
local function setHitActor(hit, actor)
    -- 1. Try UE 5.4+ (ReferenceObject under HitObjectHandle)
    if pcall(function()
        local handle = hit.HitObjectHandle
        handle.ReferenceObject = actor
        hit.HitObjectHandle = handle
    end) then return true end
    
    -- 2. Try UE 5.0 - 5.3 (Actor under HitObjectHandle)
    if pcall(function()
        local handle = hit.HitObjectHandle
        handle.Actor = actor
        hit.HitObjectHandle = handle
    end) then return true end
    
    -- 3. Try UE4 (Actor directly on FHitResult)
    if pcall(function()
        hit.Actor = actor
    end) then return true end
    
    return false
end

-- Shared cached references
local localPlayer = nil

-- ============================================================================
-- Helper: resolvePlayer
-- ============================================================================
-- Safely finds and caches the local player pawn.
-- ============================================================================
local function resolvePlayer()
    if not localPlayer or not localPlayer:IsValid() then
        local players = FindAllOf("BP_Player_C")
        if players and #players > 0 then
            localPlayer = players[1]
            log("Resolved player: " .. localPlayer:GetFullName())
        else
            players = FindAllOf("BP_Player_Lobby_C")
            if players and #players > 0 then
                localPlayer = players[1]
                log("Resolved lobby player: " .. localPlayer:GetFullName())
            end
        end
    end
    return localPlayer
end

-- ============================================================================
-- Helper: getPlayerFireLocation
-- ============================================================================
-- Dynamically obtains the player's firing/eyes coordinate.
-- Falls back to the player actor's location if view location is unavailable.
-- ============================================================================
local function getPlayerFireLocation(player)
    if not player or not player:IsValid() then
        player = resolvePlayer()
    end
    if not player or not player:IsValid() then return nil end
    
    local loc = nil
    -- 1. Try to get location from PlayerCameraManager (most accurate for player viewport/camera)
    pcall(function()
        local controller = player.Controller
        if controller and controller:IsValid() then
            local camManager = controller.PlayerCameraManager
            if camManager and camManager:IsValid() then
                local camLoc = camManager:GetCameraLocation()
                if camLoc and camLoc.X and camLoc.Y and camLoc.Z then
                    loc = camLoc
                end
            end
        end
    end)
    
    if loc then return loc end
    
    -- 2. Try K2_GetPawnViewLocation (standard eye level for Pawns/Characters)
    pcall(function()
        loc = player:K2_GetPawnViewLocation()
    end)
    
    if loc and loc.X and loc.Y and loc.Z then
        return loc
    end
    
    -- 3. Fallback: Use base actor location (capsule center) plus configured gun offset
    pcall(function()
        loc = player:K2_GetActorLocation()
        if loc and loc.Z then
            -- We add the offset because the camera/gun is higher than the actor's center/feet
            loc.Z = loc.Z + PLAYER_GUN_Z_OFFSET
        end
    end)
    
    return loc
end

-- ============================================================================
-- Actor Caching System
-- ============================================================================
-- Caches static/semi-static classification properties for each actor to avoid 
-- expensive reflection calls (GetClass, GetFName, ToString) on hot paths.
-- Uses weak keys so garbage collected actors are automatically removed.
-- ============================================================================
local actorCache = {}
setmetatable(actorCache, { __mode = "k" })

local function getActorInfo(actor)
    local info = actorCache[actor]
    if not info then
        local className = actor:GetClass():GetFName():ToString()
        local isBossPoint = string.find(className, "BP_BossPoint") ~= nil
        local isTrainSection = string.find(className, "BP_CrypticTrain_Section") ~= nil
        local isSaloonPlank = string.find(className, "BP_CrypticSaloon_DestroyablePlanks") ~= nil
        local isRaven = string.find(className, "Raven") ~= nil
        local isCrypticSphere = string.find(className, "BP_CrypticSphere") ~= nil
        
        local forceCenter = false
        for _, name in ipairs(FORCE_CENTER_AIM_LIST) do
            if string.find(className, name) then
                forceCenter = true
                break
            end
        end
        
        local isIgnored = false
        for _, ignoreName in ipairs(IGNORE_LIST) do
            if string.find(className, ignoreName) then
                isIgnored = true
                break
            end
        end
        
        info = {
            className = className,
            isBossPoint = isBossPoint,
            isTrainSection = isTrainSection,
            isSaloonPlank = isSaloonPlank,
            isRaven = isRaven,
            isCrypticSphere = isCrypticSphere,
            forceCenter = forceCenter,
            isIgnored = isIgnored
        }
        actorCache[actor] = info
    end
    return info
end

-- Fast location helper for FOV checks (avoids expensive bone/socket lookups)
local function getEnemyTargetLocationFast(enemy, info)
    local loc = nil
    if info.isRaven then
        pcall(function()
            local box = enemy.Box
            if box and box:IsValid() then
                loc = box:K2_GetComponentLocation()
            end
        end)
    end
    if not loc then
        pcall(function()
            loc = enemy:K2_GetActorLocation()
        end)
    end
    return loc
end

-- ============================================================================
-- Helper: getEnemyTargetLocation
-- ============================================================================
-- Dynamically obtains the target enemy's center coordinate (capsule center / chest).
-- ============================================================================
local function getEnemyTargetLocation(enemy)
    local loc = nil
    local bone = nil
    
    local info = getActorInfo(enemy)
    
    -- Special rule for Ravens: target their Box collision component directly
    if info.isRaven and not info.forceCenter then
        local boxLoc = nil
        pcall(function()
            local box = enemy.Box
            if box and box:IsValid() then
                boxLoc = box:K2_GetComponentLocation()
            end
        end)
        if boxLoc then
            return boxLoc, nil
        end
    end
    
    -- 1. Try to find the exact Head / Critical Bone location dynamically
    if not info.forceCenter then
        pcall(function()
            local mesh = enemy.Mesh
            if mesh and mesh:IsValid() then
                local criticalBones = enemy.hitCriticalBonesHitmarker
                if criticalBones then
                    -- 1. Prioritize "head_x" specifically (animated head for flying bosses)
                    for i = 1, 5 do
                        local boneName = criticalBones[i]
                        if not boneName then break end
                        local nameStr = boneName:ToString()
                        if string.find(nameStr, "head_x") then
                            local sLoc = mesh:GetSocketLocation(boneName)
                            if sLoc and (sLoc.X ~= 0 or sLoc.Y ~= 0) then
                                loc = sLoc
                                bone = boneName
                                break
                            end
                        end
                    end
                    
                    -- 2. Prioritize any other bone containing "_x" (like neck_x)
                    if not loc then
                        for i = 1, 5 do
                            local boneName = criticalBones[i]
                            if not boneName then break end
                            local nameStr = boneName:ToString()
                            if string.find(nameStr, "_x") then
                                local sLoc = mesh:GetSocketLocation(boneName)
                                if sLoc and (sLoc.X ~= 0 or sLoc.Y ~= 0) then
                                    loc = sLoc
                                    bone = boneName
                                    break
                                end
                            end
                        end
                    end
                    
                    -- 3. Fallback: standard bone lookup (e.g. Head, DEF_Head)
                    if not loc then
                        for i = 1, 5 do
                            local boneName = criticalBones[i]
                            if not boneName then break end
                            local sLoc = mesh:GetSocketLocation(boneName)
                            if sLoc and (sLoc.X ~= 0 or sLoc.Y ~= 0) then
                                loc = sLoc
                                bone = boneName
                                break
                            end
                        end
                    end
                end
            end
        end)
    end
    
    if loc then return loc, bone end
    
    -- 2. Fallback: Return the center of the actor collision.
    pcall(function()
        loc = enemy:K2_GetActorLocation()
    end)
    
    return loc, bone
end


-- ============================================================================
-- Helper: getPlayerLookRotation
-- ============================================================================
-- Retrieves the player controller's current looking rotation.
-- ============================================================================
local function getPlayerLookRotation(player)
    local rot = nil
    if not player or not player:IsValid() then
        player = resolvePlayer()
    end
    if player and player:IsValid() then
        -- 1. Try PlayerCameraManager
        pcall(function()
            local controller = player.Controller
            if controller and controller:IsValid() then
                local camManager = controller.PlayerCameraManager
                if camManager and camManager:IsValid() then
                    local camRot = camManager:GetCameraRotation()
                    if camRot and camRot.Pitch and camRot.Yaw then
                        rot = camRot
                    end
                end
            end
        end)
        
        -- 2. Fallback to ControlRotation
        if not rot then
            pcall(function()
                rot = player:GetControlRotation()
            end)
        end
    end
    if rot and rot.Pitch and rot.Yaw then
        return rot
    end
    return { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
end

-- ============================================================================
-- Target Selector: FOV Aimbot Filter
-- ============================================================================
-- Scans all alive/active targets and returns the one closest to the player's crosshair.
-- ============================================================================
local cachedByClass = {}
local currentClassIndex = 1

local targetClasses = {
    "BP_Enemy_C",
    "BP_BossPoint_C",
    "BP_CrypticTrain_Section_Loco_C",
    "BP_CrypticTrain_Section_Cart_C",
    "BP_CrypticTrain_Section_Loco",
    "BP_CrypticTrain_Section_Cart",
    "BP_CrypticSaloon_DestroyablePlanks_C",
    "BP_CrypticSaloon_DestroyablePlanks",
    "BP_CrypticSphere_C",
    "BP_CrypticSphere"
}

-- Initialize empty tables for each class
for _, class in ipairs(targetClasses) do
    cachedByClass[class] = {}
end

-- Time-sliced background scanner: scans exactly ONE target class every 500ms in the background
-- This completely decouples synchronous GObject memory scans from firing frames, removing all stutters.
LoopAsync(500, function()
    pcall(function()
        local classToScan = targetClasses[currentClassIndex]
        local found = FindAllOf(classToScan)
        cachedByClass[classToScan] = found or {}
        
        -- Move to the next class for the next tick
        currentClassIndex = currentClassIndex + 1
        if currentClassIndex > #targetClasses then
            currentClassIndex = 1
        end
    end)
    return false -- Keep background timer running indefinitely
end)

local function findBestTarget(player, pLoc, pRot)
    local candidates = {}
    
    -- Gather all valid actors from the class-keyed cache tables
    for _, list in pairs(cachedByClass) do
        for _, actor in ipairs(list) do
            if actor and actor:IsValid() then
                table.insert(candidates, actor)
            end
        end
    end

    
    if #candidates == 0 then return nil end
    
    local bestTarget = nil
    local minDist3D = 999999.0
    
    for _, enemy in ipairs(candidates) do
        local info = getActorInfo(enemy)
        
        if not info.isIgnored then
            -- Verify target is alive/active
            local isAlive = false
            if info.isBossPoint then
                -- Boss points (weak spots) are targetable if they are valid and not hidden
                local hiddenOk, hidden = pcall(function() return enemy:IsActorHiddenInGame() end)
                if hiddenOk and not hidden then
                    isAlive = true
                end
            elseif info.isTrainSection or info.isSaloonPlank or info.isCrypticSphere then
                -- Train sections, saloon planks, and cryptic spheres are always targetable while they exist in the level
                isAlive = true
            else
                -- Regular enemies use the health property
                local hpOk, hp = pcall(function() return enemy.health end)
                if hpOk and hp and hp > 0.0 then
                    isAlive = true
                end
            end
            
            if isAlive then
                local eLoc = getEnemyTargetLocationFast(enemy, info)
                if eLoc and pLoc then
                    local dx = eLoc.X - pLoc.X
                    local dy = eLoc.Y - pLoc.Y
                    local dz = eLoc.Z - pLoc.Z
                    local dist = math.sqrt(dx*dx + dy*dy)
                    
                    if dist > 10.0 then
                        -- Calculate 3D distance to the player
                        local dist3D = math.sqrt(dx*dx + dy*dy + dz*dz)
                        
                        -- Calculate angular distance to player's crosshair
                        local targetYaw = math.deg(math.atan(dy, dx))
                        local targetPitch = math.deg(math.atan(dz, dist))
                        local diffYaw = math.abs(normalizeAngle(targetYaw - pRot.Yaw))
                        local diffPitch = math.abs(normalizeAngle(targetPitch - pRot.Pitch))
                        local angleDist = math.sqrt(diffYaw*diffYaw + diffPitch*diffPitch)
                        
                        -- Filter to only target enemies within the FOV circle
                        if angleDist <= MAX_FOV_ANGLE then
                            -- Out of the enemies in the circle, find the closest to the PLAYER (Distance target)
                            if dist3D < minDist3D then
                                minDist3D = dist3D
                                bestTarget = enemy
                            end
                        end
                    end
                end
            end
        end
    end
    
    return bestTarget
end
 
-- Cache state to optimize multiple traces in a single frame
local cachedTarget = nil
local lastTargetUpdateTime = 0
 
local function getBestTarget(player, pLoc, pRot)
    local now = os.clock()
    -- Query target at most once every 50ms (candidate evaluation is extremely lightweight now)
    if not cachedTarget or not cachedTarget:IsValid() or (now - lastTargetUpdateTime > 0.05) then
        cachedTarget = findBestTarget(player, pLoc, pRot)
        lastTargetUpdateTime = now
    end
    return cachedTarget
end

-- ============================================================================
-- Hook: F_StartBullet (Projectile Bullets)
-- ============================================================================
local function onStartBullet(self, NewOwner, Transform, goThroughEntities, ricochetsLeft, ignoredActors, isRicocheting, damageBonusPercent)
    if not isEnabled then return end
    
    local ok, err = pcall(function()
        local player = nil
        if NewOwner and NewOwner.get then
            player = NewOwner:get()
        else
            player = NewOwner
        end
        if not player or not player:IsValid() then
            player = resolvePlayer()
        end
        if not player or not player:IsValid() then return end
        
        local pLoc = getPlayerFireLocation(player)
        local pRot = getPlayerLookRotation(player)
        
        local target = getBestTarget(player, pLoc, pRot)
        if target and target:IsValid() then
            local targetLoc, targetBone = getEnemyTargetLocation(target)
            if targetLoc then
                local bullet = self:get()
                if bullet and bullet:IsValid() then
                    bullet:K2_SetActorLocation(targetLoc, true, {}, true)
                end
            end
        end
    end)
    if not ok then
        log("Error in onStartBullet hook: " .. tostring(err))
    end
end

-- ============================================================================
-- Hook: F_TraceBullet (Hitscan Bullets)
-- ============================================================================
local function onItemTrace(self, spreadAngle, staticSpreadAngle, OutHit, LookAt)
    if not isEnabled then return end
    
    local overridden = false
    local ok, err = pcall(function()
        local weapon = self:get()
        local player = weapon.OwningPlayer
        if not player or not player:IsValid() then 
            player = resolvePlayer()
        end
        
        if player and player:IsValid() then
            local pLoc = getPlayerFireLocation(player)
            local pRot = LookAt:get()
            
            local target = getBestTarget(player, pLoc, pRot)
            if target and target:IsValid() then
                local eLoc, eBone = getEnemyTargetLocation(target)
                if eLoc and pLoc then
                    local dx = eLoc.X - pLoc.X
                    local dy = eLoc.Y - pLoc.Y
                    local dz = eLoc.Z - pLoc.Z
                    local dist = math.sqrt(dx*dx + dy*dy)
                    
                    local yaw = math.deg(math.atan(dy, dx))
                    local pitch = math.deg(math.atan(dz, dist))
                    
                    -- Modify hit registration details
                    local hit = OutHit:get()
                    hit.bBlockingHit = true
                    setHitActor(hit, target)
                    hit.ImpactPoint = { X = eLoc.X, Y = eLoc.Y, Z = eLoc.Z }
                    hit.Location = { X = eLoc.X, Y = eLoc.Y, Z = eLoc.Z }
                    if eBone then
                        pcall(function()
                            hit.BoneName = eBone
                        end)
                    end
                    
                    -- Modify trace direction
                    local rot = LookAt:get()
                    rot.Pitch = pitch
                    rot.Yaw = yaw
                    rot.Roll = 0.0
                    
                    overridden = true
                end
            end
        end
    end)
    if not ok then
        log("Error in onItemTrace hook: " .. tostring(err))
    end
    
    if overridden then
        return true -- Force trace to register as a successful hit
    end
end

-- ============================================================================
-- Registration Loops
-- ============================================================================
local isBulletHooked = false
local isItemHooked = false

-- Defer registering F_StartBullet hook until target classes are fully loaded
LoopAsync(500, function()
    if not isBulletHooked then
        local ok, err = pcall(function()
            RegisterHook(START_BULLET_FN, onStartBullet)
        end)
        if ok then
            isBulletHooked = true
            log("F_StartBullet hook registered successfully!")
            return true -- Stop timer loop
        end
    end
    return false
end)

-- Scan dynamically for base class parent BP_Item_C to safely hook F_TraceBullet
LoopAsync(500, function()
    if not isItemHooked then
        local ok, err = pcall(function()
            local itemObj = FindFirstOf("BP_Item_C")
            if itemObj and itemObj:IsValid() then
                local currentClass = itemObj:GetClass()
                local discoveredPath = nil
                while currentClass and currentClass:IsValid() do
                    local name = currentClass:GetFName():ToString()
                    if name == "BP_Item_C" then
                        discoveredPath = currentClass:GetFullName()
                        break
                    end
                    local superClass = currentClass:GetSuperStruct()
                    if not superClass or not superClass:IsValid() then
                        break
                    end
                    currentClass = superClass
                end
                
                if discoveredPath then
                    local classPath = string.gsub(discoveredPath, "^%a+%s+", "")
                    local hookPath = classPath .. ":F_TraceBullet"
                    RegisterHook(hookPath, onItemTrace)
                    isItemHooked = true
                    log("BP_Item F_TraceBullet dynamically hooked at: " .. hookPath)
                    return true -- Stop timer loop
                end
            end
        end)
        if not ok then
            log("Error scanning for BP_Item: " .. tostring(err))
        end
    end
    return false
end)

-- ============================================================================
-- Debug Helper: Dump Nearby Actors
-- ============================================================================
local function debugDumpNearbyActors()
    local player = resolvePlayer()
    if not player or not player:IsValid() then
        log("Debug: Player not found!")
        return
    end
    
    local pLoc = nil
    pcall(function()
        pLoc = player:K2_GetActorLocation()
    end)
    if not pLoc or not pLoc.X then
        log("Debug: Player location not found!")
        return
    end
    
    log(string.format("=== DEBUG: Dumping actors near player (%.1f, %.1f, %.1f) ===", pLoc.X, pLoc.Y, pLoc.Z))
    
    local allActors = FindAllOf("Actor")
    if not allActors then
        log("Debug: FindAllOf('Actor') returned nil")
        return
    end
    
    local foundCount = 0
    for _, actor in ipairs(allActors) do
        if actor and actor:IsValid() and actor ~= player then
            local success, aLoc = pcall(function() return actor:K2_GetActorLocation() end)
            if success and aLoc and aLoc.X then
                local dx = aLoc.X - pLoc.X
                local dy = aLoc.Y - pLoc.Y
                local dz = aLoc.Z - pLoc.Z
                local dist = math.sqrt(dx*dx + dy*dy + dz*dz)
                
                -- Only show actors within 2000 units (20 meters)
                if dist < 2000.0 then
                    local className = actor:GetClass():GetFName():ToString()
                    local fullName = actor:GetFullName()
                    log(string.format("Dist: %.1f | Class: %s | FullName: %s", dist, className, fullName))
                    foundCount = foundCount + 1
                end
            end
        end
    end
    log(string.format("=== DEBUG: Dump complete. Found %d actors near player ===", foundCount))
end

-- ============================================================================
-- Keybinds
-- ============================================================================
-- Toggle Helper
local function toggleMod()
    isEnabled = not isEnabled
    log("Magic Bullet cheat is now " .. (isEnabled and "ENABLED" or "DISABLED"))
end

-- Default F6
RegisterKeyBind(Key.F6, toggleMod)

-- Additional Z key
RegisterKeyBind(Key.Z, toggleMod)

-- Debug Dump F7
RegisterKeyBind(Key.F7, debugDumpNearbyActors)

-- Side mouse button
pcall(function() RegisterKeyBind(Key.XBUTTON_TWO, toggleMod) end)

log("Magic Bullet Mod Loaded! Dynamically scanning for weapon/bullet classes...")

