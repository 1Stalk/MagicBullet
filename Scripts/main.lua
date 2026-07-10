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
local ENEMY_CLASS = "BP_Enemy_C"
local PLAYER_GUN_Z_OFFSET = 75.0      -- Estimated vertical height of player's gun/camera above feet
local MAX_FOV_ANGLE = 25.0            -- Maximum angle (degrees) from crosshair to target an enemy

-- List of class name substrings to completely ignore (allies, neutral objects)
local IGNORE_LIST = {
    "Cactus",
    "Cryptic_Nuker_C"
}

-- List of class name substrings to skip head/bone targeting and shoot exactly at their center
local FORCE_CENTER_AIM_LIST = {
    "TrainingTarget"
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
    local loc = nil
    if not player or not player:IsValid() then
        player = resolvePlayer()
    end
    if not player or not player:IsValid() then return nil end
    
    -- Try K2_GetPawnViewLocation (standard eye level for Pawns/Characters)
    pcall(function()
        loc = player:K2_GetPawnViewLocation()
    end)
    
    if loc and loc.X and loc.Y and loc.Z then
        return loc
    end
    
    -- Fallback: Use base actor location (capsule center) plus configured gun offset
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
-- Helper: getEnemyTargetLocation
-- ============================================================================
-- Dynamically obtains the target enemy's center coordinate (capsule center / chest).
-- ============================================================================
local function getEnemyTargetLocation(enemy)
    local loc = nil
    local bone = nil
    
    local forceCenter = false
    pcall(function()
        local className = enemy:GetClass():GetFName():ToString()
        for _, name in ipairs(FORCE_CENTER_AIM_LIST) do
            if string.find(className, name) then
                forceCenter = true
                break
            end
        end
    end)
    
    -- 1. Try to find the exact Head / Critical Bone location dynamically
    if not forceCenter then
        pcall(function()
            local mesh = enemy.Mesh
            if mesh and mesh:IsValid() then
                -- Get the list of critical hit bones the developers defined for this exact enemy type
                local criticalBones = enemy.hitCriticalBonesHitmarker
                if criticalBones then
                    -- Safely iterate over the array up to 5 elements (usually it's just 1 element: the head)
                    for i = 1, 5 do
                        local boneName = criticalBones[i]
                        if not boneName then break end
                        
                        local sLoc = mesh:GetSocketLocation(boneName)
                        -- If valid location is found, we use it
                        if sLoc and (sLoc.X ~= 0 or sLoc.Y ~= 0) then
                            loc = sLoc
                            bone = boneName
                            break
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
        pcall(function()
            rot = player:GetControlRotation()
        end)
    end
    if rot and rot.Pitch and rot.Yaw then
        return rot
    end
    return { Pitch = 0.0, Yaw = 0.0, Roll = 0.0 }
end

-- ============================================================================
-- Target Selector: FOV Aimbot Filter
-- ============================================================================
-- Scans all alive enemies and returns the one closest to the player's crosshair.
-- ============================================================================
local function findBestTarget(player, pLoc, pRot)
    local enemies = FindAllOf(ENEMY_CLASS)
    if not enemies or #enemies == 0 then return nil end
    
    local bestTarget = nil
    local minDist3D = 999999.0
    
    for _, enemy in ipairs(enemies) do
        if enemy and enemy:IsValid() then
            -- Verify enemy is alive
            local isAlive = false
            local hpOk, hp = pcall(function() return enemy.health end)
            if hpOk and hp and hp > 0.0 then
                isAlive = true
            end
            
            -- Check if enemy should be completely ignored (allies)
            local isIgnored = false
            pcall(function()
                local className = enemy:GetClass():GetFName():ToString()
                for _, ignoreName in ipairs(IGNORE_LIST) do
                    if string.find(className, ignoreName) then
                        isIgnored = true
                        break
                    end
                end
            end)
            
            if isAlive and not isIgnored then
                local eLoc, _ = getEnemyTargetLocation(enemy)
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
    -- Query target at most once every 50ms to maintain peak performance
    -- Also re-query immediately if the cached target becomes invalid (e.g., destroyed)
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
        local player = NewOwner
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
                    bullet:K2_SetActorLocation(targetLoc, false, {}, true)
                    log(string.format("Teleported projectile directly to %s (FOV target)", target:GetClass():GetFName():ToString()))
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
                    log(string.format("[DIAG] playerFireZ=%.1f enemyTargetZ=%.1f target=%s bone=%s", pLoc.Z, eLoc.Z, target:GetClass():GetFName():ToString(), tostring(eBone)))
                    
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
                    log(string.format("Redirected hitscan shot onto %s center", target:GetClass():GetFName():ToString()))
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

-- Side mouse button
pcall(function() RegisterKeyBind(Key.XBUTTON_TWO, toggleMod) end)

log("Magic Bullet Mod Loaded! Dynamically scanning for weapon/bullet classes...")
