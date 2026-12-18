-- Drawer relay for examples/me_worker.lua (Applied ComputerCraft).
--
-- Runs on a computer placed next to a Functional Storage controller (or any
-- other block that exposes an inventory), with an ender (or wireless) modem
-- on the computer. It keeps a snapshot of what the drawers hold and answers
-- the worker's requests over rednet: for each item, how many are stored and
-- how many fit in total (the drawer limits), so the worker only exports items
-- that already have a drawer and only as many as fit.
--
-- A modem placed on the controller itself does nothing: CC only talks to
-- blocks next to a computer or on a wired modem network.

local CONFIG = {
  inventory = nil,              -- peripheral name of the controller; nil = find it
  protocol = "appliedcc_drawers",
  refresh = 30,                 -- seconds between drawer scans
  workerIds = {},               -- worker computer ids to answer; empty = any (stops cross-talk, not attacks)
}

local function allowed(list, id)
  if #list == 0 then return true end
  for _, v in ipairs(list) do if v == id then return true end end
  return false
end

local function findInventory()
  if CONFIG.inventory then return peripheral.wrap(CONFIG.inventory), CONFIG.inventory end
  local fallback
  for _, name in ipairs(peripheral.getNames()) do
    if peripheral.hasType(name, "inventory") then
      local t = table.concat({ peripheral.getType(name) }, " ")
      if t:find("controller") then return peripheral.wrap(name), name end
      fallback = fallback or name
    end
  end
  if fallback then return peripheral.wrap(fallback), fallback end
end

local inv, invName = findInventory()
if not inv then error("No inventory found. Put the computer next to the storage controller.", 0) end

local modem = peripheral.find("modem", function(_, m) return m.isWireless() end)
if not modem then error("No ender or wireless modem on this computer.", 0) end
rednet.open(peripheral.getName(modem))

local label = os.getComputerLabel() or ("relay " .. os.getComputerID())
local snapshot = { items = {}, time = 0, slots = 0 }
local answered, lastAsker = 0, nil

-- item name -> { count, limit } summed over every drawer slot holding it.
-- Slot limits are read once and kept, since a drawer's limit only changes
-- when its upgrades do; a slot that changes item is read again.
local limits = {}
local function scan()
  local list = inv.list()
  local items, slots = {}, 0
  for slot, it in pairs(list) do
    slots = slots + 1
    local key = slot .. "|" .. it.name
    local limit = limits[key]
    if not limit then
      local ok, l = pcall(inv.getItemLimit, slot)
      limit = ok and l or it.count
      limits[key] = limit
    end
    local e = items[it.name]
    if not e then e = { count = 0, limit = 0 }; items[it.name] = e end
    e.count = e.count + it.count
    e.limit = e.limit + math.max(limit, it.count)
  end
  snapshot = { items = items, time = os.epoch("utc"), slots = slots }
end

local function scanner()
  while true do
    local ok, err = pcall(scan)
    if not ok then print("scan failed: " .. tostring(err)) end
    term.clear()
    term.setCursorPos(1, 1)
    print(("Drawer relay '%s'"):format(label))
    print(("Inventory: %s"):format(invName))
    print(("Slots with items: %d"):format(snapshot.slots))
    print(("Last scan: %s"):format(textutils.formatTime(os.time(), true)))
    print(("Protocol: %s on %s"):format(CONFIG.protocol, peripheral.getName(modem)))
    print(("Requests answered: %d%s"):format(answered, lastAsker and (" (last from #" .. lastAsker .. ")") or ""))
    sleep(CONFIG.refresh)
  end
end

local function responder()
  while true do
    local id, msg = rednet.receive(CONFIG.protocol)
    if type(msg) == "table" and msg.type == "list" and allowed(CONFIG.workerIds, id) then
      rednet.send(id, { type = "list", label = label, items = snapshot.items, time = snapshot.time }, CONFIG.protocol)
      answered, lastAsker = answered + 1, id
    end
  end
end

parallel.waitForAny(scanner, responder)
