local config = require 'config.server'
local sharedConfig = require 'config.shared'
local logger = require '@qbx_core.modules.logger'
local isReadable, coreConfig = pcall(require, '@qbx_core.config.client')

if isReadable and not coreConfig.characters.startingApartment then return end

local isSelecting = {} ---@type table<string, true?> citizen ids

---@param playerSource integer
---@param citizenId string
---@param apartmentIndex integer
---@return integer? propertyId nil if the character already has a property
local function createApartment(playerSource, citizenId, apartmentIndex)
    local hasApartment = MySQL.single.await('SELECT * FROM properties WHERE owner = ?', {citizenId})
    if hasApartment then return end

    local interior = sharedConfig.apartmentOptions[apartmentIndex].interior
    local interactData = {
        {
            type = 'logout',
            coords = sharedConfig.interiors[interior].logout
        },
        {
            type = 'clothing',
            coords = sharedConfig.interiors[interior].clothing
        },
        {
            type = 'exit',
            coords = sharedConfig.interiors[interior].exit
        }
    }
    local stashData = {
        {
            coords = sharedConfig.interiors[interior].stash,
            slots = config.apartmentStash.slots,
            maxWeight = config.apartmentStash.maxWeight,
        }
    }

    local result = MySQL.single.await('SELECT id FROM properties ORDER BY id DESC')
    local apartmentNumber = result?.id or 0

    ::again::

    apartmentNumber += 1
    local numberExists = MySQL.single.await('SELECT * FROM properties WHERE property_name = ?', {string.format('%s %s', sharedConfig.apartmentOptions[apartmentIndex].label, apartmentNumber)})
    if numberExists then goto again end

    local id = MySQL.insert.await('INSERT INTO `properties` (`coords`, `property_name`, `owner`, `interior`, `interact_options`, `stash_options`) VALUES (?, ?, ?, ?, ?, ?)', {
        json.encode(sharedConfig.apartmentOptions[apartmentIndex].enter),
        string.format('%s %s', sharedConfig.apartmentOptions[apartmentIndex].label, apartmentNumber),
        citizenId,
        interior,
        json.encode(interactData),
        json.encode(stashData),
    })

    logger.log({
        source = playerSource,
        event = 'qbx_properties:server:apartmentSelect',
        message = locale('logs.apartment_selected', citizenId, sharedConfig.apartmentOptions[apartmentIndex].label, apartmentNumber),
        webhook = config.discordWebhook
    })

    return id
end

RegisterNetEvent('qbx_properties:server:apartmentSelect', function(apartmentIndex)
    local playerSource = source --[[@as number]]
    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player or not sharedConfig.apartmentOptions[apartmentIndex] then return end

    local citizenId = player.PlayerData.citizenid
    if isSelecting[citizenId] then return end

    isSelecting[citizenId] = true
    local success, id = pcall(createApartment, playerSource, citizenId, apartmentIndex)
    isSelecting[citizenId] = nil
    if not success then error(id, 0) end
    if not id then return end

    TriggerClientEvent('qbx_properties:client:addProperty', -1, sharedConfig.apartmentOptions[apartmentIndex].enter)
    TriggerClientEvent('qbx_properties:client:refreshOwnedProperties', playerSource)
    EnterProperty(playerSource, id, true)

    local interior = sharedConfig.apartmentOptions[apartmentIndex].interior
    local spawnCoord = sharedConfig.interiors[interior].firstspawn
    if spawnCoord then
        if type(interior) == 'number' then
            spawnCoord = CalculateOffsetCoords(sharedConfig.apartmentOptions[apartmentIndex].enter, spawnCoord)
        end
        local ped = GetPlayerPed(playerSource)
        SetEntityCoords(ped, spawnCoord.x, spawnCoord.y, spawnCoord.z, false, false, false, false)
        if spawnCoord.w then SetEntityHeading(ped, spawnCoord.w) end
    end

    Wait(200)
    TriggerClientEvent('qb-clothes:client:CreateFirstCharacter', playerSource)
end)

-- The config may call natives that only exist on the client, new characters can still choose an apartment then
if not isReadable then error(coreConfig, 0) end

RegisterNetEvent('QBCore:Server:OnPlayerLoaded', function()
    local playerSource = source --[[@as number]]
    local player = exports.qbx_core:GetPlayer(playerSource)
    if not player then return end

    local hasApartment = MySQL.single.await('SELECT * FROM properties WHERE owner = ?', {player.PlayerData.citizenid})
    if not hasApartment then
        TriggerClientEvent('apartments:client:setupSpawnUI', playerSource)
    end
end)
