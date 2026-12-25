local config = require 'config.server'
local sharedConfig = require 'config.shared'
local logger = require '@qbx_core.modules.logger'

local enteredProperty = {}
local insideProperty = {}
local visits = {} ---@type table<integer, { coords: vector3, isFar?: boolean }?> where players were put on entering, isFar stays nil until they arrive
local citizenid = {}
local ring = {}
local spawnedAt = {} ---@type table<integer, integer> nil until a spawn point is chosen, 0 once it was a property
local insideBefore = {} ---@type table<integer, vector3?> positions of the players who were in a property when the resource started
local furniture ---@type table<string, { object: string, label: string }[]>? loaded when it is needed
local hasRentDue ---@type boolean? nil until the start has checked the column
local misplacedExit = vec3(-1452.25, -522.89, 56.93) -- Saved for Richard Majestic until 2025-09-07, stands in Del Perro Heights
local exitProperty

---@param citizenId string
---@param property { owner?: string, keyholders: string }
---@return boolean
local function isResident(citizenId, property)
    return citizenId == property.owner or lib.table.contains(json.decode(property.keyholders), citizenId)
end

exports.ox_inventory:registerHook('openInventory', function(payload)
    local propertyId = enteredProperty[payload.source]
    if not propertyId then return false end

    local property = MySQL.single.await('SELECT property_name, owner, keyholders FROM properties WHERE id = ?', {propertyId})
    local player = exports.qbx_core:GetPlayer(payload.source)
    if not property or not player or not isResident(player.PlayerData.citizenid, property) then return false end

    local stashId = string.format('qbx_properties_%s', property.property_name)
    return payload.inventoryId == (property.owner and string.format('%s:%s', stashId, property.owner) or stashId)
end, {
    inventoryFilter = {
        '^qbx_properties_[%w]+',
    }
})

---@return vector3 origin position of the shell, or zero for interiors at fixed world coordinates
local function getInteriorOrigin(property)
    if not tonumber(property.interior) then return vec3(0.0, 0.0, 0.0) end

    return CalculateOffsetCoords(json.decode(property.coords), vec3(0.0, 0.0, 0.0)).xyz
end

---@param value any
---@return vector3? vector nil if the value cannot be used as one
local function toVector(value)
    if type(value) ~= 'vector3' and type(value) ~= 'table' then return end
    if type(value.x) ~= 'number' or type(value.y) ~= 'number' or type(value.z) ~= 'number' then return end

    local vector = vec3(value.x, value.y, value.z)
    return #vector < 100000.0 and vector or nil
end

---@return table<string, { object: string, label: string }[]>
local function loadFurniture()
    local success, clientConfig = pcall(require, 'config.client')
    if success then return clientConfig.furniture end

    -- The config may call natives that only exist on the client
    return lib.load('config.client', setmetatable({}, {
        __index = function(_, name) return _G[name] or function() end end
    })).furniture
end

---@param model any
---@return boolean
local function isFurniture(model)
    if type(model) ~= 'string' then return false end

    furniture = furniture or loadFurniture()
    for _, category in pairs(furniture) do
        for i = 1, #category do
            if category[i].object == model then return true end
        end
    end

    return false
end

---@return vector3? coords nil if the furniture cannot be placed
---@return vector3? rotation
local function decodeDecoration(decoration, origin)
    local saved = json.decode(decoration.coords)
    local rotation = toVector(json.decode(decoration.rotation)) or vec3(0.0, 0.0, 0.0)
    local coords = toVector(saved)
    if not coords then return end

    -- Furniture in shells used to be saved with world coordinates and without the offset mark
    if saved.offset or #(coords - origin) >= #coords then
        coords = origin + coords
    end

    return coords, rotation
end

local function isNearInterior(property, origin, coords)
    local range = sharedConfig.decoratingRange or 50.0
    for _, options in ipairs({ property.interact_options, property.stash_options }) do
        for _, option in ipairs(json.decode(options)) do
            local point = origin + vec3(option.coords.x, option.coords.y, option.coords.z)
            if #(coords - point) <= range then return true end
        end
    end

    return false
end

---@param exit vector4
---@param decorations { coords: vector3 }[]
---@return vector4 exit
local function getExit(property, exit, decorations)
    local interior = property.interior == 'RichardMajesticApt2' and sharedConfig.interiors.RichardMajesticApt2
    if not interior or #(vec3(exit.x, exit.y, exit.z) - misplacedExit) > 1.0 then return exit end

    -- Furniture that was placed around the old exit has to stay within reach
    for i = 1, #decorations do
        local coords = decorations[i].coords
        if #(coords - misplacedExit) < #(coords - interior.exit.xyz) then return exit end
    end

    return interior.exit
end

function EnterProperty(playerSource, id, isSpawn)
    local savedDecorations = MySQL.query.await('SELECT `id`, `model`, `coords`, `rotation` FROM `properties_decorations` WHERE `property_id` = ?', {id})
    local property = MySQL.single.await('SELECT * FROM properties WHERE id = ?', {id})
    if not property then return end -- Lua and its stupid need check nil warnings
    id = property.id
    local propertyCoords = json.decode(property.coords)
    propertyCoords = vec3(propertyCoords.x, propertyCoords.y, propertyCoords.z)
    local playerCoords = GetEntityCoords(GetPlayerPed(playerSource))
    if not isSpawn and #(playerCoords - propertyCoords) > 8.0 then
        if not enteredProperty[playerSource] then TriggerClientEvent('qbx_properties:client:unloadProperty', playerSource) end
        return
    end

    if enteredProperty[playerSource] then exitProperty(playerSource, true) end

    local player = exports.qbx_core:GetPlayer(playerSource)
    citizenid[playerSource] = player.PlayerData.citizenid

    local entrance
    local interactions = {}
    local isInteriorShell = tonumber(property.interior) ~= nil
    local stashes = json.decode(property.stash_options)
    for i = 1, #stashes do
        local stashCoords = isInteriorShell and CalculateOffsetCoords(propertyCoords, stashes[i].coords) or stashes[i].coords
        interactions[#interactions + 1] = {
            type = 'stash',
            coords = vec3(stashCoords.x, stashCoords.y, stashCoords.z)
        }
        exports.ox_inventory:RegisterStash(string.format('qbx_properties_%s', property.property_name), string.format('Property: %s', property.property_name), stashes[i].slots, stashes[i].maxWeight, property.owner)
    end

    if isInteriorShell then
        TriggerClientEvent('qbx_properties:client:createInterior', playerSource, tonumber(property.interior), vec3(propertyCoords.x, propertyCoords.y, propertyCoords.z - sharedConfig.shellUndergroundOffset))
    end

    local origin = getInteriorOrigin(property)
    local decorations = {}
    for i = 1, #savedDecorations do
        local decoration = savedDecorations[i]
        decoration.coords, decoration.rotation = decodeDecoration(decoration, origin)
        if decoration.coords then decorations[#decorations + 1] = decoration end
    end

    local interactData = json.decode(property.interact_options)
    for i = 1, #interactData do
        local coords = isInteriorShell and CalculateOffsetCoords(propertyCoords, interactData[i].coords) or interactData[i].coords
        if interactData[i].type == 'exit' then coords = getExit(property, coords, decorations) end
        if interactData[i].type ~= 'logout' or player.PlayerData.citizenid == property.owner then
            interactions[#interactions + 1] = {
                type = interactData[i].type,
                coords = vec3(coords.x, coords.y, coords.z)
            }
        end
        if interactData[i].type == 'exit' then
            entrance = vec3(coords.x, coords.y, coords.z)
            SetEntityCoords(GetPlayerPed(playerSource), coords.x, coords.y, coords.z, false, false, false, false)
            SetEntityHeading(GetPlayerPed(playerSource), coords.w)
        end
    end

    enteredProperty[playerSource] = id
    visits[playerSource] = entrance and { coords = entrance }
    insideProperty[id] = insideProperty[id] or {}
    insideProperty[id][#insideProperty[id] + 1] = playerSource
    lib.triggerClientEvent('qbx_properties:client:concealPlayers', insideProperty[id], insideProperty[id])

    player.Functions.SetMetaData('currentPropertyId', id)

    TriggerClientEvent('qbx_properties:client:loadDecorations', playerSource, decorations)

    TriggerClientEvent('qbx_properties:client:updateInteractions', playerSource, interactions, property.interior, type(property.rent_interval) == 'number')

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:enterProperty',
        message = locale('logs.enter_property', player.PlayerData.citizenid, property.property_name),
        webhook = config.discordWebhook
    })
end

---@param playerSource integer
---@param isLogout? boolean
---@param isOutside? boolean the player already left without using the exit
function exitProperty(playerSource, isLogout, isOutside)
    local propertyId = enteredProperty[playerSource]
    if not propertyId then return end

    local enterCoords
    if not isLogout and not isOutside then
        enterCoords = json.decode(MySQL.single.await('SELECT coords FROM properties WHERE id = ?', {propertyId}).coords)
        if enteredProperty[playerSource] ~= propertyId then return end
    end

    -- Sent after the query, others who leave meanwhile would hide players from this one again
    TriggerClientEvent('qbx_properties:client:unloadProperty', playerSource)
    TriggerClientEvent('qbx_properties:client:revealPlayers', playerSource)

    if enterCoords then
        SetEntityCoords(GetPlayerPed(playerSource), enterCoords.x, enterCoords.y, enterCoords.z, false, false, false, false)
    end

    for i = 1, #insideProperty[enteredProperty[playerSource]] do
        if insideProperty[enteredProperty[playerSource]][i] == playerSource then
            table.remove(insideProperty[enteredProperty[playerSource]], i)
            break
        end
    end

    lib.triggerClientEvent('qbx_properties:client:concealPlayers', insideProperty[enteredProperty[playerSource]], insideProperty[enteredProperty[playerSource]])
    local logPropertyId = enteredProperty[playerSource]
    enteredProperty[playerSource] = nil

    if isLogout then return end

    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player then return end

    player.Functions.SetMetaData('currentPropertyId', nil)

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:exitProperty',
        message = locale('logs.exit_property', player.PlayerData.citizenid, logPropertyId),
        webhook = config.discordWebhook
    })
end

RegisterNetEvent('qbx_properties:server:exitProperty', function()
    exitProperty(source --[[@as number]])
end)

---@param playerSource integer
---@return vector3? coords nil if the player has no ped at the moment
local function getPlayerCoords(playerSource)
    local ped = GetPlayerPed(playerSource)
    if DoesEntityExist(ped) then return GetEntityCoords(ped) end
end

---@param playerSource integer
---@return boolean hasLeft true if two checks in a row found the player too far away for any interior
local function hasLeft(playerSource)
    local visit, coords = visits[playerSource], getPlayerCoords(playerSource)
    if not visit or not coords then return false end

    local isFar = #(coords - visit.coords) > (sharedConfig.decoratingRange or 50.0) + 150.0
    if isFar and visit.isFar == nil then return false end

    local wasFar = visit.isFar
    visit.isFar = isFar
    return isFar and wasFar
end

CreateThread(function()
    while true do
        Wait(5000)
        for playerSource in pairs(enteredProperty) do
            if hasLeft(playerSource) then
                Citizen.CreateThreadNow(function()
                    exitProperty(playerSource, false, true)
                end)
            end
        end
    end
end)

AddEventHandler('qbx_medical:server:playerRespawned', function(playerSource)
    if not enteredProperty[playerSource] then return end

    local visit, coords = visits[playerSource], getPlayerCoords(playerSource)
    Wait(5000) -- The hospital can still refuse the player, and the screen has to stay dark until it moved them
    local newCoords = getPlayerCoords(playerSource)
    if visits[playerSource] ~= visit or not coords or not newCoords or #(newCoords - coords) < 30.0 then return end

    exitProperty(playerSource, false, true)
end)

CreateThread(function()
    for playerSource, player in pairs(exports.qbx_core:GetQBPlayers()) do
        if player.PlayerData.metadata.currentPropertyId and Player(playerSource).state.isLoggedIn then
            insideBefore[playerSource] = getPlayerCoords(playerSource)
        end
    end
end)

---@param propertyId integer
---@param citizenId string
local function saveEntrance(propertyId, citizenId)
    local coords = json.decode(MySQL.single.await('SELECT coords FROM properties WHERE id = ?', {propertyId}).coords)
    MySQL.update('UPDATE players SET position = ? WHERE citizenid = ?', { json.encode(vec4(coords.x, coords.y, coords.z, 0.0)), citizenId })
end

---@param playerSource integer
local function exitByLogout(playerSource)
    local propertyId, citizenId = enteredProperty[playerSource], citizenid[playerSource]
    if not propertyId then return end

    exitProperty(playerSource, true)
    Wait(500) -- Until then the core saves the position inside
    exports.qbx_core:GetOfflinePlayer(citizenId) -- Newer versions of the core only answer once their last save is written
    saveEntrance(propertyId, citizenId)
end

AddEventHandler('QBCore:Server:OnPlayerUnload', function(source)
    spawnedAt[source], insideBefore[source] = nil, nil
    exitByLogout(source)
end)

-- The core waits after the event above, long enough to finish entering a property
AddEventHandler('qbx_core:server:playerLoggedOut', function(source)
    exitByLogout(source)
end)

RegisterNetEvent('QBCore:Server:OnPlayerLoaded', function()
    local playerSource = source --[[@as number]]
    spawnedAt[playerSource] = spawnedAt[playerSource] or os.time()

    Wait(10000) -- Changing metadata saves the player, which too early stores the health of the character preview
    if not spawnedAt[playerSource] or enteredProperty[playerSource] then return end

    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player or not player.PlayerData.metadata.currentPropertyId then return end

    player.Functions.SetMetaData('currentPropertyId', nil)
end)

lib.callback.register('qbx_properties:callback:loadProperties', function()
    local result = MySQL.query.await('SELECT coords FROM properties GROUP BY coords')
    local properties = {}
    for i = 1, #result do
        local coords = json.decode(result[i].coords)
        properties[i] = vec3(coords.x, coords.y, coords.z)
    end

    return properties
end)

lib.callback.register('qbx_properties:callback:requestOwnedProperties', function(source)
    local player = exports.qbx_core:GetPlayer(source)
    if not player then return {} end

    local properties = MySQL.query.await('SELECT property_name, coords FROM properties WHERE owner = ? ORDER BY id', {player.PlayerData.citizenid})
    for i = 1, #properties do
        local coords = json.decode(properties[i].coords)
        properties[i].coords = vec3(coords.x, coords.y, coords.z)
    end

    return properties
end)

lib.callback.register('qbx_properties:callback:requestProperties', function(source, propertyCoords)
    local player = exports.qbx_core:GetPlayer(source)
    if not player then return {} end

    local result = MySQL.query.await('SELECT property_name, owner, id, price, rent_interval, keyholders FROM properties WHERE coords = ?', {json.encode(propertyCoords)})
    local properties = {}
    for i = 1, #result do
        local property = result[i]
        properties[i] = {
            id = property.id,
            property_name = property.property_name,
            price = property.price,
            rent_interval = property.rent_interval,
            isOwned = property.owner ~= nil,
            hasAccess = isResident(player.PlayerData.citizenid, property)
        }
    end

    return properties
end)

local function hasAccess(citizenId, propertyId)
    local property = MySQL.single.await('SELECT owner, keyholders FROM properties WHERE id = ?', {propertyId})

    return property ~= nil and isResident(citizenId, property)
end

---@param playerSource integer
---@param player table
---@param propertyId? integer
local function refuseEntry(playerSource, player, propertyId)
    if enteredProperty[playerSource] then return end

    TriggerClientEvent('qbx_properties:client:unloadProperty', playerSource)
    exports.qbx_core:Notify(playerSource, locale('notify.no_access'), 'error')

    -- Players who logged off inside would stay where the spawn selection keeps them
    if not propertyId or player.PlayerData.metadata.currentPropertyId ~= propertyId then return end
    local property = MySQL.single.await('SELECT coords FROM properties WHERE id = ?', {propertyId})
    if not property then return end

    local coords = json.decode(property.coords)
    SetEntityCoords(GetPlayerPed(playerSource), coords.x, coords.y, coords.z, false, false, false, false)
    player.Functions.SetMetaData('currentPropertyId', nil)
end

---@param playerSource integer
---@return boolean canSpawn true once per login, at most five minutes after the spawn point was chosen
local function useSpawn(playerSource)
    local time = spawnedAt[playerSource]
    spawnedAt[playerSource] = 0

    return not time or os.time() - time < 300
end

RegisterNetEvent('qbx_properties:server:enterProperty', function(data)
    local playerSource = source --[[@as number]]
    local player = exports.qbx_core:GetPlayer(playerSource)
    local propertyId = math.tointeger(data.id)
    local isSpawn = propertyId and data.isSpawn and useSpawn(playerSource)
    if not propertyId or not hasAccess(player.PlayerData.citizenid, propertyId) then
        refuseEntry(playerSource, player, propertyId)
        return
    end

    EnterProperty(playerSource, propertyId, isSpawn)
end)

RegisterNetEvent('qbx_properties:server:clientRestarted', function()
    local playerSource = source --[[@as number]]
    local coords = insideBefore[playerSource]
    insideBefore[playerSource] = nil
    local player = coords and exports.qbx_core:GetPlayer(playerSource)
    local propertyId = player and player.PlayerData.metadata.currentPropertyId
    if not propertyId then return end

    -- Players stay hidden on the client when the resource stops
    TriggerClientEvent('qbx_properties:client:revealPlayers', playerSource)

    local property = MySQL.single.await('SELECT coords, interior, interact_options, stash_options FROM properties WHERE id = ?', {propertyId})
    if not property or not isNearInterior(property, getInteriorOrigin(property), coords) then return end

    -- The value can be old, players in front of the building have to stay there
    local door = json.decode(property.coords)
    if #(coords - vec3(door.x, door.y, door.z)) < 100.0 and math.abs(coords.z - door.z) < 8.0 then return end

    local canEnter = hasAccess(player.PlayerData.citizenid, propertyId)
    if enteredProperty[playerSource] then return end

    if canEnter then
        EnterProperty(playerSource, propertyId, true)
    else
        refuseEntry(playerSource, player, propertyId)
    end
end)

RegisterNetEvent('qbx_properties:server:ringProperty', function(data)
    local playerSource = source --[[@as number]]
    local propertyId = math.tointeger(data.id)
    if not propertyId then return end

    local property = MySQL.single.await('SELECT owner FROM properties WHERE id = ?', {propertyId})
    local owner = exports.qbx_core:GetPlayerByCitizenId(property.owner)

    ring[propertyId] = ring[propertyId] or {}
    if not lib.table.contains(ring[propertyId], playerSource) then
        ring[propertyId][#ring[propertyId] + 1] = playerSource
        SetTimeout(300000, function()
            for i = 1, #ring[propertyId] do
                if ring[propertyId][i] == playerSource then
                    table.remove(ring[propertyId], i)
                    break
                end
            end
        end)
    end
    if owner and enteredProperty[owner.PlayerData.source] == propertyId then
        exports.qbx_core:Notify(owner.PlayerData.source, locale('notify.someone_at_door'))
    end
end)

lib.callback.register('qbx_properties:callback:requestKeyHolders', function(source)
    local propertyId = enteredProperty[source]
    local result = MySQL.single.await('SELECT owner, keyholders FROM properties WHERE id = ?', {propertyId})
    local player = exports.qbx_core:GetPlayer(source)

    if player.PlayerData.citizenid ~= result.owner then return end

    local keyholders = json.decode(result.keyholders)
    local currentholders = {}
    for i = 1, #keyholders do
        local offlinePlayer = exports.qbx_core:GetOfflinePlayer(keyholders[i])
        if offlinePlayer then
            currentholders[#currentholders + 1] = {
                citizenid = offlinePlayer.PlayerData.citizenid,
                name = offlinePlayer.PlayerData.charinfo.firstname .. ' ' .. offlinePlayer.PlayerData.charinfo.lastname
            }
        end
    end
    return currentholders
end)

lib.callback.register('qbx_properties:callback:requestPotentialKeyholders', function(source)
    local propertyId = enteredProperty[source]
    local result = MySQL.single.await('SELECT owner FROM properties WHERE id = ?', {propertyId})
    local owner = exports.qbx_core:GetPlayer(source)

    if owner.PlayerData.citizenid ~= result.owner then return end

    local players = insideProperty[propertyId]
    local insidePlayers = {}
    for i = 1, #players do
        local player = exports.qbx_core:GetPlayer(players[i])
        if player and not hasAccess(player.PlayerData.citizenid, propertyId) then
            insidePlayers[#insidePlayers + 1] = {
                citizenid = player.PlayerData.citizenid,
                name = player.PlayerData.charinfo.firstname .. ' ' .. player.PlayerData.charinfo.lastname
            }
        end
    end
    return insidePlayers
end)

lib.callback.register('qbx_properties:callback:requestRingers', function(source)
    local propertyId = enteredProperty[source]
    local result = MySQL.single.await('SELECT owner FROM properties WHERE id = ?', {propertyId})
    local owner = exports.qbx_core:GetPlayer(source)

    if not result or not owner or owner.PlayerData.citizenid ~= result.owner then return end

    local players = ring[propertyId] or {}
    local ringers = {}
    for i = 1, #players do
        local player = exports.qbx_core:GetPlayer(players[i])
        if player then
            ringers[#ringers + 1] = {
                citizenid = player.PlayerData.citizenid,
                name = player.PlayerData.charinfo.firstname .. ' ' .. player.PlayerData.charinfo.lastname
            }
        end
    end
    return ringers
end)

lib.callback.register('qbx_properties:callback:checkAccess', function(source)
    local propertyId = enteredProperty[source]
    local result = MySQL.single.await('SELECT owner FROM properties WHERE id = ?', {propertyId})
    return result.owner == exports.qbx_core:GetPlayer(source).PlayerData.citizenid
end)

RegisterNetEvent('qbx_properties:server:letRingerIn', function(visitorCid)
    local playerSource = source --[[@as number]]
    local player = exports.qbx_core:GetPlayer(playerSource)
    local propertyId = enteredProperty[playerSource]
    local result = MySQL.single.await('SELECT owner, interior FROM properties WHERE id = ?', {propertyId})

    if player.PlayerData.citizenid ~= result.owner then return end

    local visitor = exports.qbx_core:GetPlayerByCitizenId(visitorCid)
    if not visitor then return end

    EnterProperty(visitor.PlayerData.source, propertyId)
    for i = 1, #ring[propertyId] do
        if ring[propertyId][i] == visitor.PlayerData.source then
            table.remove(ring[propertyId], i)
            break
        end
    end
end)

RegisterNetEvent('qbx_properties:server:addKeyholder', function(keyholderCid)
    if type(keyholderCid) ~= 'string' then return end

    local playerSource = source --[[@as number]]
    local owner = exports.qbx_core:GetPlayer(playerSource)
    local propertyId = enteredProperty[playerSource]
    local result = MySQL.single.await('SELECT owner, keyholders FROM properties WHERE id = ?', {propertyId})

    if owner.PlayerData.citizenid ~= result.owner then return end

    local keyholders = json.decode(result.keyholders)
    if lib.table.contains(keyholders, keyholderCid) then return end

    local keyholder = exports.qbx_core:GetPlayerByCitizenId(keyholderCid)
    if not keyholder then return end

    keyholders[#keyholders + 1] = keyholderCid
    MySQL.Sync.execute('UPDATE properties SET keyholders = ? WHERE id = ? AND owner = ?', {json.encode(keyholders), propertyId, result.owner})
    exports.qbx_core:Notify(playerSource, keyholder.PlayerData.charinfo.firstname.. locale('notify.keyholder'))
    exports.qbx_core:Notify(keyholder.PlayerData.source, locale('notify.added_as_keyholder'))

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:addKeyholder',
        message = locale('logs.added_keyholder', keyholderCid, propertyId),
        webhook = config.discordWebhook
    })
end)

RegisterNetEvent('qbx_properties:server:removeKeyholder', function(keyholderCid)
    if type(keyholderCid) ~= 'string' then return end

    local playerSource = source --[[@as number]]
    local owner = exports.qbx_core:GetPlayer(playerSource)
    local propertyId = enteredProperty[playerSource]

    local result = MySQL.single.await('SELECT owner, keyholders FROM properties WHERE id = ?', {propertyId})
    if owner.PlayerData.citizenid ~= result.owner then return end

    local keyholders = json.decode(result.keyholders)
    if not lib.table.contains(keyholders, keyholderCid) then return end

    for i = 1, #keyholders do
        if keyholders[i] == keyholderCid then
            table.remove(keyholders, i)
            break
        end
    end

    MySQL.Sync.execute('UPDATE properties SET keyholders = ? WHERE id = ? AND owner = ?', {json.encode(keyholders), propertyId, result.owner})
    local keyholder = exports.qbx_core:GetOfflinePlayer(keyholderCid)
    exports.qbx_core:Notify(playerSource, keyholder.PlayerData.charinfo.firstname.. locale('notify.removed_as_keyholder'))

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:removeKeyholder',
        message = locale('logs.removed_keyholder', keyholderCid, propertyId),
        webhook = config.discordWebhook
    })
end)

RegisterNetEvent('qbx_properties:server:logoutProperty', function()
    local playerSource = source --[[@as number]]
    local propertyId = enteredProperty[playerSource]
    if not propertyId then return end

    local result = MySQL.single.await('SELECT owner, coords FROM properties WHERE id = ?', {propertyId})
    local player = exports.qbx_core:GetPlayer(playerSource)
    if player.PlayerData.citizenid ~= result.owner then
        exports.qbx_core:Notify(playerSource, locale('notify.no_access'), 'error')
        return
    end

    TriggerClientEvent('qbx_properties:client:unloadProperty', playerSource)
    TriggerClientEvent('qbx_properties:client:revealPlayers', playerSource)
    for i = 1, #insideProperty[enteredProperty[playerSource]] do
        if insideProperty[enteredProperty[playerSource]][i] == playerSource then
            table.remove(insideProperty[enteredProperty[playerSource]], i)
            break
        end
    end

    lib.triggerClientEvent('qbx_properties:client:concealPlayers', insideProperty[enteredProperty[playerSource]], insideProperty[enteredProperty[playerSource]])
    enteredProperty[playerSource] = nil
    exports.qbx_core:Logout(playerSource)
    Wait(50)
    local coords = json.decode(result.coords)
    MySQL.update('UPDATE players SET position = ? WHERE citizenid = ?', { json.encode(vec4(coords.x, coords.y, coords.z, 0.0)), player.PlayerData.citizenid })
end)

RegisterNetEvent('qbx_properties:server:openStash', function()
    local playerSource = source --[[@as number]]
    local propertyId = enteredProperty[playerSource]
    local player = exports.qbx_core:GetPlayer(playerSource)
    if not hasAccess(player.PlayerData.citizenid, propertyId) then return end

    local property = MySQL.single.await('SELECT property_name FROM properties WHERE id = ?', {propertyId})
    exports.ox_inventory:forceOpenInventory(playerSource, 'stash', { id = string.format('qbx_properties_%s', property.property_name) })
end)

AddEventHandler('playerDropped', function ()
    local playerSource = source --[[@as number]]
    local propertyId, citizenId = enteredProperty[playerSource], citizenid[playerSource]
    spawnedAt[playerSource], enteredProperty[playerSource], visits[playerSource], citizenid[playerSource], insideBefore[playerSource] = nil, nil, nil, nil, nil

    if not propertyId then return end

    for i = 1, #insideProperty[propertyId] do
        if insideProperty[propertyId][i] == playerSource then
            table.remove(insideProperty[propertyId], i)
            break
        end
    end

    Wait(50)
    saveEntrance(propertyId, citizenId)
end)

local function getGarageName(propertyName)
    return 'property_' .. string.gsub(string.lower(propertyName), ' ', '_')
end

---@param garageName string
---@param citizenId? string
---@return boolean
local function hasParkedVehicle(garageName, citizenId)
    if GetResourceState('qbx_vehicles') ~= 'started' then return false end

    return exports.qbx_vehicles:GetPlayerVehicles({garage = garageName, citizenid = citizenId, states = 1})[1] ~= nil
end

---@param property { id: integer, property_name: string, garage: string }
local function registerGarage(property)
    local garageName = getGarageName(property.property_name)
    local garage = json.decode(property.garage)
    exports.qbx_garages:RegisterGarage(garageName, {
        label = property.property_name,
        vehicleType = 'car',
        accessPoints = {
            {
                coords = vec4(garage.x, garage.y, garage.z, garage.w),
            }
        },
        canAccess = function(source)
            local player = exports.qbx_core:GetPlayer(source)
            if not player then return false end

            local citizenId = player.PlayerData.citizenid
            if hasAccess(citizenId, property.id) then return true end

            -- Vehicles left behind at the end of a rental can still be taken out, but no others put in
            return GetVehiclePedIsIn(GetPlayerPed(source), false) == 0 and hasParkedVehicle(garageName, citizenId)
        end
    })
end

local function registerGarages()
    local properties = MySQL.query.await('SELECT id, property_name, owner, garage FROM properties WHERE garage IS NOT NULL')
    if not properties then return end
    for i = 1, #properties do
        local property = properties[i]
        if property.owner or hasParkedVehicle(getGarageName(property.property_name)) then
            registerGarage(property)
        end
    end
end

---@param playerSource integer
---@param propertyId any
---@return table? property
local function getPropertyAtDoor(playerSource, propertyId)
    propertyId = math.tointeger(propertyId)
    if not propertyId then return end

    local property = MySQL.single.await('SELECT id, price, property_name, coords, rent_interval, garage FROM properties WHERE id = ?', {propertyId})
    if not property then return end

    local coords = json.decode(property.coords)
    if #(GetEntityCoords(GetPlayerPed(playerSource)) - vec3(coords.x, coords.y, coords.z)) > 8.0 then return end

    return property
end

---@param player table
---@param price integer
---@param accounts string[]
---@return boolean
local function canPay(player, price, accounts)
    for i = 1, #accounts do
        if player.PlayerData.money[accounts[i]] >= price then return true end
    end

    return false
end

---@param playerSource integer
---@param citizenId string
---@param price integer
---@param accounts string[] tried in this order
---@param reason string
---@return boolean success
local function pay(playerSource, citizenId, price, accounts, reason)
    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player or player.PlayerData.citizenid ~= citizenId then return false end

    for i = 1, #accounts do
        if player.PlayerData.money[accounts[i]] >= price and player.Functions.RemoveMoney(accounts[i], price, reason) then
            return true
        end
    end

    return false
end

---@param rentInterval integer hours
---@return integer timestamp
local function getNextRentDue(rentInterval)
    return os.time() + math.max(rentInterval, 1) * 3600
end

---@param rentDue? integer
---@return string assignment empty if the column could not be added
local function getRentDueAssignment(rentDue)
    while hasRentDue == nil do Wait(100) end

    return hasRentDue and string.format(', rent_due = %s', rentDue or 'NULL') or ''
end

---@param citizenId string
---@param property { id: integer, rent_interval?: integer }
---@return boolean success false if somebody else was faster
local function claimProperty(citizenId, property)
    local rentDue = getRentDueAssignment(property.rent_interval and getNextRentDue(property.rent_interval))
    return MySQL.update.await(string.format('UPDATE properties SET owner = ?, keyholders = JSON_OBJECT()%s WHERE id = ? AND owner IS NULL AND rent_interval <=> ?', rentDue), {citizenId, property.id, property.rent_interval}) == 1
end

---@param propertyId integer
---@param tenant string
---@return boolean success false if the property was not rented by the tenant anymore
local function endRental(propertyId, tenant)
    local query = string.format('UPDATE properties SET owner = NULL, keyholders = JSON_OBJECT()%s WHERE id = ? AND owner = ? AND rent_interval IS NOT NULL', getRentDueAssignment())
    if MySQL.update.await(query, {propertyId, tenant}) ~= 1 then return false end

    local player = exports.qbx_core:GetPlayerByCitizenId(tenant)
    if player then TriggerClientEvent('qbx_properties:client:refreshOwnedProperties', player.PlayerData.source) end

    for _, playerSource in ipairs(insideProperty[propertyId] or {}) do
        if enteredProperty[playerSource] == propertyId then
            CreateThread(function()
                exitProperty(playerSource)
            end)
        end
    end

    return true
end

---@param property { id: integer, owner: string, price: integer, property_name: string }
---@return boolean paid an error means that nothing was paid
local function takeRent(property)
    local player = exports.qbx_core:GetPlayerByCitizenId(property.owner)
    if not player then
        local offlinePlayer = exports.qbx_core:GetOfflinePlayer(property.owner)
        -- The tenant may have logged in while the database answered
        player = exports.qbx_core:GetPlayerByCitizenId(property.owner) or offlinePlayer
    end

    if not player then
        print(string.format('%s does not exist anymore, consider checking property id %s', property.owner, property.id))
        return false
    end

    if player.PlayerData.money.bank - property.price < 0 then
        if not player.Offline then
            exports.qbx_core:Notify(player.PlayerData.source, locale('notify.not_enough_rent', property.property_name), 'error')
        end

        return false
    end

    if player.Offline then
        -- RemoveMoney does not save offline players before qbx_core 1.24.0
        if not lib.checkDependency('qbx_core', '1.24.0') then
            player.PlayerData.money.bank = player.PlayerData.money.bank - property.price
            exports.qbx_core:SaveOffline(player.PlayerData)
            return true
        end

        if not exports.qbx_core:RemoveMoney(property.owner, 'bank', property.price, string.format('Rent for %s', property.property_name)) then
            error('the payment was refused or could not be saved', 0)
        end
        return true
    end

    local success, paid = pcall(player.Functions.RemoveMoney, 'bank', property.price, string.format('Rent for %s', property.property_name))
    if not success then
        -- The money can already be gone at this point, trying again could take it twice
        lib.print.error(string.format('Rent for property id %s: %s', property.id, paid))
        return true
    end

    if not paid then error('the payment was refused', 0) end

    return true
end

---@param property { id: integer, owner: string, price: integer, rent_interval: integer, rent_due: integer, property_name: string }
local function collectRent(property)
    local rentDue = getNextRentDue(property.rent_interval)
    -- Moved before the payment, so a tenant can never pay twice when the server stops in between
    local isDue = MySQL.update.await('UPDATE properties SET rent_due = ? WHERE id = ? AND owner = ? AND rent_due = ?', {rentDue, property.id, property.owner, property.rent_due}) == 1
    if not isDue then return end

    local success, paid = pcall(takeRent, property)
    if not success then
        MySQL.update.await('UPDATE properties SET rent_due = ? WHERE id = ? AND owner = ? AND rent_due = ?', {property.rent_due, property.id, property.owner, rentDue})
        error(paid, 0)
    end

    if not paid then
        endRental(property.id, property.owner)
        return
    end

    local player = exports.qbx_core:GetPlayerByCitizenId(property.owner)
    if not player then return end

    exports.qbx_core:Save(player.PlayerData.source)
    exports.qbx_core:Notify(player.PlayerData.source, locale('notify.rent_paid', property.price, property.property_name, property.rent_interval))
end

local function collectDueRents()
    local success, properties = pcall(MySQL.query.await, 'SELECT id, owner, price, rent_interval, rent_due, property_name FROM properties WHERE owner IS NOT NULL AND rent_interval IS NOT NULL AND rent_due <= ?', {os.time()})
    if not success then
        lib.print.error(string.format('Could not check which rents are due, trying again in a minute: %s', properties))
        return
    end

    for i = 1, #properties do
        local collected, message = pcall(collectRent, properties[i])
        if not collected then
            lib.print.error(string.format('Could not collect the rent for property id %s, trying again in a minute: %s', properties[i].id, message))
        end
    end
end

RegisterNetEvent('qbx_properties:server:rentProperty', function(propertyId)
    local playerSource = source --[[@as number]]
    local property = getPropertyAtDoor(playerSource, propertyId)
    if not property or not property.rent_interval then return end

    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player then return end

    local citizenId = player.PlayerData.citizenid
    if not canPay(player, property.price, {'bank'}) then
        exports.qbx_core:Notify(playerSource, locale('notify.cannot_afford_rent'), 'error')
        return
    end

    if not claimProperty(citizenId, property) then
        exports.qbx_core:Notify(playerSource, locale('notify.property_taken'), 'error')
        return
    end

    if not pay(playerSource, citizenId, property.price, {'bank'}, string.format('Rent for %s', property.property_name)) then
        endRental(property.id, citizenId)
        exports.qbx_core:Notify(playerSource, locale('notify.cannot_afford_rent'), 'error')
        return
    end

    exports.qbx_core:Save(playerSource)

    if property.garage then
        registerGarage(property)
    end

    exports.qbx_core:Notify(playerSource, locale('notify.rent_started', property.property_name), 'success')
    exports.qbx_core:Notify(playerSource, locale('notify.rent_paid', property.price, property.property_name, property.rent_interval))
    TriggerClientEvent('qbx_properties:client:refreshOwnedProperties', playerSource)

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:rentProperty',
        message = locale('logs.rent_property', citizenId, property.id),
        webhook = config.discordWebhook
    })
end)

RegisterNetEvent('qbx_properties:server:buyProperty', function(propertyId)
    local playerSource = source --[[@as number]]
    local property = getPropertyAtDoor(playerSource, propertyId)
    if not property or property.rent_interval then return end

    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player then return end

    local citizenId = player.PlayerData.citizenid
    if not canPay(player, property.price, {'cash', 'bank'}) then
        exports.qbx_core:Notify(playerSource, locale('notify.cannot_afford_purchase'), 'error')
        return
    end

    if not claimProperty(citizenId, property) then
        exports.qbx_core:Notify(playerSource, locale('notify.property_taken'), 'error')
        return
    end

    if not pay(playerSource, citizenId, property.price, {'cash', 'bank'}, string.format('Purchased %s', property.property_name)) then
        MySQL.update.await('UPDATE properties SET owner = NULL WHERE id = ? AND owner = ?', {property.id, citizenId})
        exports.qbx_core:Notify(playerSource, locale('notify.cannot_afford_purchase'), 'error')
        return
    end

    exports.qbx_core:Save(playerSource)

    if property.garage then
        registerGarage(property)
    end

    TriggerClientEvent('qbx_properties:client:refreshOwnedProperties', playerSource)
    exports.qbx_core:Notify(playerSource, locale('notify.purchased', property.property_name, property.price))

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:buyProperty',
        message = locale('logs.buy_property', citizenId, property.id),
        webhook = config.discordWebhook
    })
end)

---@param file string
---@return string? message reason of the database if it failed
local function runSqlFile(file)
    local success, message = pcall(MySQL.query.await, LoadResourceFile(cache.resource, file))
    if not success then return tostring(message):match('[^\n]+%s*$') end
end

---@param column string
---@return boolean
local function hasColumn(column)
    while true do
        local success, result = pcall(MySQL.scalar.await, "SELECT 1 FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'properties' AND COLUMN_NAME = ?", {column})
        if success then return result ~= nil end

        Wait(5000)
    end
end

---@param column string
---@param file string
---@return boolean success
local function addColumn(column, file)
    if hasColumn(column) then return true end

    local message = runSqlFile(file)
    if hasColumn(column) then return true end

    lib.print.error(string.format('The column %s is missing in the table properties and could not be added. Run %s on your database with a user who may alter tables, then restart %s. %s', column, file, cache.resource, message))
    return false
end

Citizen.CreateThreadNow(function()
    MySQL.ready.await()

    for _, file in ipairs({ 'property.sql', 'decorations.sql' }) do
        local message = runSqlFile(file)
        if message then lib.print.warn(string.format('Could not run %s: %s', file, message)) end
    end

    addColumn('garage', 'property_garages.sql')
    hasRentDue = addColumn('rent_due', 'property_rent.sql')

    if hasRentDue then
        CreateThread(function()
            -- Tenants from before rent_due existed paid when the resource last started
            while not pcall(MySQL.update.await, 'UPDATE properties SET rent_due = ? + GREATEST(rent_interval, 1) * 3600 WHERE owner IS NOT NULL AND rent_interval IS NOT NULL AND rent_due IS NULL', {os.time()}) do
                Wait(60000)
            end

            while true do
                collectDueRents()
                Wait(60000)
            end
        end)
    else
        lib.print.error('Until then tenants only pay the first rent.')
    end

    -- Rentals that ended without payment used to keep their key holders
    MySQL.update.await('UPDATE properties SET keyholders = JSON_OBJECT() WHERE owner IS NULL AND rent_interval IS NOT NULL')

    registerGarages()
end)

RegisterNetEvent('qbx_properties:server:stopRenting', function()
    local player = exports.qbx_core:GetPlayer(source)
    local propertyId = enteredProperty[source]
    if not player or not propertyId then return end

    local property = MySQL.single.await('SELECT property_name FROM properties WHERE id = ?', {propertyId})
    if not property or not endRental(propertyId, player.PlayerData.citizenid) then return end

    exports.qbx_core:Notify(player.PlayerData.source, locale('notify.rent_stopped', property.property_name), 'success')

    logger.log({
        source = player.PlayerData.source,
        event = 'qbx_properties:server:stopRenting',
        message = locale('logs.stop_renting', player.PlayerData.citizenid, propertyId),
        webhook = config.discordWebhook
    })
end)

RegisterNetEvent('qbx_properties:server:addDecoration', function(model, coords, rotation, objectId)
    if objectId and math.type(objectId) ~= 'integer' then return end

    local playerSource = source --[[@as number]]
    local player = exports.qbx_core:GetPlayer(playerSource)
    local propertyId = enteredProperty[playerSource]
    local property = MySQL.single.await('SELECT owner, property_name, coords, interior, interact_options, stash_options FROM properties WHERE id = ?', {propertyId})
    if not player or not property or player.PlayerData.citizenid ~= property.owner then return end

    local origin = getInteriorOrigin(property)
    local decoration = objectId and MySQL.single.await('SELECT id, model, coords, rotation FROM properties_decorations WHERE id = ? AND property_id = ?', {objectId, propertyId})
    if objectId and not decoration then return end
    if not decoration and not isFurniture(model) then return end

    if decoration then
        objectId, model = decoration.id, decoration.model
    end

    coords, rotation = toVector(coords), toVector(rotation)
    if not coords or not rotation or not isNearInterior(property, origin, coords) then
        exports.qbx_core:Notify(playerSource, locale('notify.furniture_outside'), 'error')
        if decoration then
            local savedCoords, savedRotation = decodeDecoration(decoration, origin)
            if savedCoords then TriggerClientEvent('qbx_properties:client:addDecoration', playerSource, objectId, model, savedCoords, savedRotation) end
        end
        return
    end

    local offset = coords - origin
    local savedCoords = json.encode({ x = offset.x, y = offset.y, z = offset.z, offset = true })

    if objectId then
        lib.triggerClientEvent('qbx_properties:client:removeDecoration', insideProperty[propertyId], objectId)
        MySQL.update.await('UPDATE properties_decorations SET coords = ?, rotation = ? WHERE id = ? AND property_id = ?', { savedCoords, json.encode(rotation), objectId, propertyId })
        lib.triggerClientEvent('qbx_properties:client:addDecoration', insideProperty[propertyId], objectId, model, coords, rotation)
    else
        local id = MySQL.insert.await('INSERT INTO `properties_decorations` (property_id, model, coords, rotation) VALUES (?, ?, ?, ?)', {propertyId, model, savedCoords, json.encode(rotation)})
        lib.triggerClientEvent('qbx_properties:client:addDecoration', insideProperty[propertyId], id, model, coords, rotation)
    end

    logger.log({
        source = player.PlayerData.source,
        event = 'qbx_properties:server:addDecoration',
        message = locale('logs.add_decoration', player.PlayerData.citizenid, model, propertyId),
        webhook = config.discordWebhook
    })
end)

RegisterNetEvent('qbx_properties:server:removeDecoration', function(objectId)
    if math.type(objectId) ~= 'integer' then return end

    local player = exports.qbx_core:GetPlayer(source)
    local propertyId = enteredProperty[source]
    local property = MySQL.single.await('SELECT owner FROM properties WHERE id = ?', {propertyId})
    if player.PlayerData.citizenid ~= property.owner then return end

    MySQL.query.await('DELETE FROM properties_decorations WHERE id = ? AND property_id = ?', {objectId, propertyId})
    lib.triggerClientEvent('qbx_properties:client:removeDecoration', insideProperty[propertyId], objectId)

    logger.log({
        source = player.PlayerData.source,
        event = 'qbx_properties:server:removeDecoration',
        message = locale('logs.remove_decoration', player.PlayerData.citizenid, objectId, propertyId),
        webhook = config.discordWebhook
    })
end)
