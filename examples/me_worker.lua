-- ME worker for the storage dashboard (Applied ComputerCraft).
--
-- Runs on the computer that touches a block of the network holding the
-- drives (the me_bridge). It reads the drives and cells, sends the numbers to
-- examples/me_dashboard.lua over an ender modem, and runs the two jobs:
--
-- Defrag: finds resources spread over several cells and gathers each into as
-- few cells as possible (every cell holding a type pays bytesPerType for it).
--
-- Offload: moves items out of the cells into drawers that already hold them,
-- never more than fits. Each drawer controller needs a computer next to it
-- running examples/drawer_relay.lua with an ender modem. The items are
-- exported into offloadTarget: an inventory next to THIS computer (a side
-- name such as "front" or "back") or on its wired modem network, which leads
-- to the drawers, normally an ME Interface of the network the drawers are on.
-- That interface must not touch any block of the drives' network (adjacent
-- AE2 blocks join their networks). On the drawers' network, give the storage
-- buses on the drawer controllers the highest priority. With a mod version that
-- has exportToNetwork, the items go straight into that network's storage
-- instead of through the interface's few slots, so a run is not held up there.
--
-- Needs a mod version with getCellContents and moveBetweenCells, and these
-- server settings (all on by default): allowNetworkInfo, allowCellMove,
-- allowExport and exposeDrivePositions (and allowNetworkTransfer for fast
-- offload).

local CONFIG = {
  bridgeSide = "left",    -- the AE2 block of the drives' network; falls back to peripheral.find
  modemSide = "right",    -- ender modem; falls back to any wireless modem
  protocol = "appliedcc_dash",          -- worker <-> dashboard
  relayProtocol = "appliedcc_drawers",  -- worker <-> drawer relays
  refresh = 5,            -- seconds between stats updates

  defrag = true,          -- automatic defrag on or off
  defragEvery = 300,      -- seconds between automatic defrag runs
  maxMovesPerRun = 64,    -- moves per defrag run, so a run never takes long
  bigAt = nil,            -- items (mB for fluids) above which a resource belongs in the biggest cells;
                          -- nil = a smallest cell's bytes per type slot (256k cell, 63 types: about 33k items)

  offload = false,        -- move items from the cells into drawers that hold them (set true once the relays run)
  drawers = true,         -- ask the drawer relays for their fill and show it on the dashboard
  drawerEvery = 30,       -- seconds between those questions (each waits up to relayTimeout)
  offloadEvery = 300,     -- seconds between automatic offload runs
  offloadTarget = "front", -- see the top of the file; "top" and "bottom" mean up and down from the AE block, so use another side
  relayTimeout = 3,       -- seconds to wait for relay answers
  maxExportsPerRun = 512, -- exportItem calls per offload run; an ME Interface takes about 9 stacks per call
  fullRetries = 5,        -- when the target is full, wait a tick and try again this many times

  -- Which computers to talk to, by id (the "id" command shows it). Empty means
  -- any. On a multiplayer server fill these in, or two players' scripts mix up
  -- each other's stats and commands. This stops cross-talk, not attacks: rednet
  -- sender ids can be faked.
  dashboardIds = {},      -- dashboards that get the stats and may send commands
  relayIds = {},          -- drawer relays whose answers count
  minCommandGap = 30,     -- seconds between runs started by a command
}

local function allowed(list, id)
  if #list == 0 then return true end
  for _, v in ipairs(list) do if v == id then return true end end
  return false
end

local me
if CONFIG.bridgeSide and peripheral.isPresent(CONFIG.bridgeSide) and peripheral.hasType(CONFIG.bridgeSide, "me_bridge") then
  me = peripheral.wrap(CONFIG.bridgeSide)
else
  me = peripheral.find("me_bridge")
end
if not me then error("No me_bridge found. Put an AE2 block of the drives' network next to the computer.", 0) end

local modemSide = CONFIG.modemSide
if not (modemSide and peripheral.hasType(modemSide, "modem")) then
  local m = peripheral.find("modem", function(_, m) return m.isWireless() end)
  modemSide = m and peripheral.getName(m)
end
if not modemSide then error("No ender or wireless modem on this computer.", 0) end
rednet.open(modemSide)

local function now() return os.epoch("utc") / 1000 end

-- ---------------------------------------------------------------- formatting

local function fmt(n)
  n = n or 0
  if n >= 1e12 then return ("%.1fT"):format(n / 1e12) end
  if n >= 1e9 then return ("%.1fG"):format(n / 1e9) end
  if n >= 1e6 then return ("%.1fM"):format(n / 1e6) end
  if n >= 1e4 then return ("%.1fk"):format(n / 1e3) end
  return tostring(math.floor(n))
end

local function frac(used, total)
  if not total or total <= 0 then return 0 end
  return math.max(0, math.min(1, used / total))
end

local function fillColor(f)
  if f < 0.6 then return colors.green end
  if f < 0.85 then return colors.orange end
  return colors.red
end

local GROUP_COLOR = { item = colors.lightBlue, fluid = colors.cyan }

local function groupLabel(cell)
  if cell.type == "item" then return "Items" end
  if cell.type == "fluid" then return "Fluids" end
  local id = cell.keyType or "?"
  local short = id:match(":(.+)$") or id
  return short:sub(1, 1):upper() .. short:sub(2)
end

local function hex(c) return colors.toBlit(c) end

-- ---------------------------------------------------------------- data

local function scan()
  local ok, drives, err = pcall(me.getDrives)
  if not ok then return nil, tostring(drives) end
  if not drives then return nil, err or "NOT_CONNECTED" end
  local groups, order = {}, {}
  local total, used = 0, 0
  for _, d in ipairs(drives) do
    for _, c in ipairs(d.cells) do
      if d.powered and c.keyType and c.totalBytes then
        local g = groups[c.keyType]
        if not g then
          g = { label = groupLabel(c), color = GROUP_COLOR[c.type] or colors.purple, type = c.type,
                bytes = 0, used = 0, types = 0, usedTypes = 0, cells = 0 }
          groups[c.keyType] = g
          order[#order + 1] = c.keyType
        end
        g.bytes = g.bytes + c.totalBytes
        g.used = g.used + (c.usedBytes or 0)
        g.types = g.types + (c.totalTypes or 0)
        g.usedTypes = g.usedTypes + (c.usedTypes or 0)
        g.cells = g.cells + 1
        total = total + c.totalBytes
        used = used + (c.usedBytes or 0)
      end
    end
  end
  local rank = { item = 1, fluid = 2 }
  table.sort(order, function(a, b)
    local ra, rb = rank[groups[a].type] or 3, rank[groups[b].type] or 3
    if ra ~= rb then return ra < rb end
    return a < b
  end)
  local list = {}
  for _, k in ipairs(order) do list[#list + 1] = groups[k] end
  return { drives = drives, groups = list, total = total, used = used }
end

-- ---------------------------------------------------------------- defrag

local defragStatus = { text = "idle", last = nil }

-- Gathers each resource that sits in several cells into as few cells as
-- possible: the cell holding the most of it takes from the one holding the
-- least, until that one is empty or the target is full, and so on.
-- Defrag also sorts by size when the network mixes cell sizes (per storage
-- type): a resource bigger than bigAt goes to the biggest cells, so one big
-- resource can fill a big cell by itself, and the many small ones go to the
-- smaller cells, where they use up type slots instead of a big cell's.
-- With one cell size it only gathers each resource into as few cells as it can.
local function amountPerByte(cellType)
  return cellType == "fluid" and 8000 or 8
end

local function defrag(onProgress)
  local ok, drives = pcall(me.getDrives)
  if not ok or not drives then return nil, "network not readable" end

  -- every cell, and per storage type the biggest and smallest cell size
  local cellsById, sizes = {}, {} -- sizes[keyType] = { max, min, minTypes, apb }
  local spread = {} -- "keyType|name" -> { name, keyType, total, cells = { id -> entry } }
  for _, d in ipairs(drives) do
    if d.powered then
      if not d.position then return nil, "drive positions hidden (exposeDrivePositions)" end
      for _, c in ipairs(d.cells) do
        if c.keyType and c.totalBytes then
          local id = ("%d,%d,%d#%d"):format(d.position.x, d.position.y, d.position.z, c.slot)
          local cell = { id = id, pos = d.position, slot = c.slot, keyType = c.keyType,
            totalBytes = c.totalBytes, usedBytes = c.usedBytes or 0,
            totalTypes = c.totalTypes or 0, usedTypes = c.usedTypes or 0, bytesPerType = c.bytesPerType or 0 }
          cellsById[id] = cell
          local sz = sizes[c.keyType]
          if not sz then
            sz = { max = c.totalBytes, min = c.totalBytes, minTypes = cell.totalTypes, apb = amountPerByte(c.type) }
            sizes[c.keyType] = sz
          end
          if c.totalBytes > sz.max then sz.max = c.totalBytes end
          if c.totalBytes < sz.min then sz.min, sz.minTypes = c.totalBytes, cell.totalTypes end
          if (c.usedTypes or 0) > 0 then
            local okc, contents = pcall(me.getCellContents, d.position, c.slot)
            if okc and contents then
              for _, st in ipairs(contents) do
                local k = st.keyType .. "|" .. st.name
                local r = spread[k]
                if not r then r = { name = st.name, keyType = st.keyType, total = 0, cells = {} }; spread[k] = r end
                local e = r.cells[id]
                if not e then e = { cell = cell, amount = 0 }; r.cells[id] = e end
                e.amount = e.amount + st.count
                r.total = r.total + st.count
              end
            end
          end
        end
      end
    end
  end

  -- each resource gets an ordered list: best place first, worst last
  local work, misplaced = {}, 0
  for _, r in pairs(spread) do
    local sz = sizes[r.keyType]
    local tiered = sz and sz.max > sz.min
    local big = false
    if tiered then
      -- default: more than a smallest cell's share per type
      local bigAt = CONFIG.bigAt or (sz.min / math.max(1, sz.minTypes)) * sz.apb
      big = r.total > bigAt
    end
    local function right(cell) -- the cell size this resource belongs in
      if not tiered then return true end
      if big then return cell.totalBytes == sz.max end
      return cell.totalBytes < sz.max
    end
    local good, bad = {}, {}
    for _, e in pairs(r.cells) do
      if right(e.cell) then good[#good + 1] = e else bad[#bad + 1] = e end
    end
    table.sort(good, function(a, b) return a.amount > b.amount end)
    table.sort(bad, function(a, b) return a.amount > b.amount end)
    local list = {}
    for _, e in ipairs(good) do list[#list + 1] = e end
    if tiered and #bad > 0 then
      -- room for it in a cell of the right size: a few cells with a free type slot
      local need = r.total / sz.apb
      local extra = {}
      for _, cell in pairs(cellsById) do
        if cell.keyType == r.keyType and right(cell) and not r.cells[cell.id]
           and cell.usedTypes < cell.totalTypes
           and cell.totalBytes - cell.usedBytes - cell.bytesPerType > math.min(need, cell.totalBytes / 8) then
          extra[#extra + 1] = cell
        end
      end
      -- big ones: the emptiest cell first; small ones: the fullest that still fits, to pack them
      table.sort(extra, function(a, b)
        local fa, fb = a.totalBytes - a.usedBytes, b.totalBytes - b.usedBytes
        if big then return fa > fb end
        return a.usedTypes > b.usedTypes
      end)
      for n = 1, math.min(3, #extra) do list[#list + 1] = { cell = extra[n], amount = 0, empty = true } end
      if #list > 0 then misplaced = misplaced + 1 end
    end
    for _, e in ipairs(bad) do list[#list + 1] = e end
    local holders = #good + #bad
    if holders > 1 or (tiered and #bad > 0 and #list > #bad) then
      work[#work + 1] = { name = r.name, keyType = r.keyType, list = list, total = r.total, big = big }
    end
  end
  if #work == 0 then return { spread = 0, misplaced = 0, merged = 0, moves = 0, moved = 0 } end
  -- big resources first, so they claim the big cells before small ones fill them
  table.sort(work, function(a, b)
    if a.big ~= b.big then return a.big end
    return a.total > b.total
  end)

  local moves, moved, merged = 0, 0, 0
  for _, w in ipairs(work) do
    local list = w.list
    local i, j = 1, #list
    while i < j and moves < CONFIG.maxMovesPerRun do
      local src, dst = list[j], list[i]
      if src.amount <= 0 then
        j = j - 1 -- a cell with room, not holding any: nothing to take from it
      else
        local okm, n = pcall(me.moveBetweenCells,
          { name = w.name, keyType = w.keyType, count = src.amount },
          src.cell.pos, src.cell.slot, dst.cell.pos, dst.cell.slot)
        moves = moves + 1
        n = (okm and n) or 0
        moved = moved + n
        src.amount = src.amount - n
        if n > 0 and dst.amount == 0 then dst.cell.usedTypes = dst.cell.usedTypes + 1 end
        dst.amount = dst.amount + n
        dst.cell.usedBytes = dst.cell.usedBytes + n / (sizes[w.keyType] and sizes[w.keyType].apb or 8)
        if src.amount <= 0 then
          src.cell.usedTypes = math.max(0, src.cell.usedTypes - 1)
          j = j - 1
          merged = merged + 1
        else
          i = i + 1 -- target full (or the move failed): try the next target
        end
        if onProgress and moves % 8 == 0 then onProgress(moves) end
      end
    end
    if moves >= CONFIG.maxMovesPerRun then break end
  end
  return { spread = #work, misplaced = misplaced, merged = merged, moves = moves, moved = moved }
end

-- ---------------------------------------------------------------- offload

local offloadStatus = { text = "idle", last = nil }
-- Asks every relay what its drawers hold. Returns item name -> free space
-- (limit - count, summed over all relays), and how many relays answered.
-- Note: rednet.receive drops other events while it waits.
-- Per relay id: { label, stored, capacity, kinds, time } from its last answer.
local relays = {}

local function drawerSpace()
  rednet.broadcast({ type = "list" }, CONFIG.relayProtocol)
  local free, answered, seen = {}, 0, {}
  local deadline = os.clock() + CONFIG.relayTimeout
  while true do
    local left = deadline - os.clock()
    if left <= 0 then break end
    local id, msg = rednet.receive(CONFIG.relayProtocol, left)
    if not id then break end
    if not seen[id] and allowed(CONFIG.relayIds, id) and type(msg) == "table" and msg.type == "list" and type(msg.items) == "table" then
      seen[id] = true
      answered = answered + 1
      local r = { label = tostring(msg.label or ("relay " .. id)), stored = 0, capacity = 0, kinds = 0, time = now() }
      for name, e in pairs(msg.items) do
        if type(name) == "string" and type(e) == "table" and type(e.count) == "number" and type(e.limit) == "number" then
          free[name] = (free[name] or 0) + math.max(0, e.limit - e.count)
          r.stored = r.stored + e.count
          r.capacity = r.capacity + math.max(e.limit, e.count)
          r.kinds = r.kinds + 1
        end
      end
      relays[id] = r
    end
  end
  return free, answered
end

-- What the cells hold, per item name. A name that has any variant with
-- components (enchantments, damage, a custom name...) in any cell is left out
-- altogether: exportItem matches by name only, so it could pick that variant.
local function cellItems()
  local ok, drives = pcall(me.getDrives)
  if not ok or not drives then return nil, "network not readable" end
  local amounts, variants = {}, {}
  for _, d in ipairs(drives) do
    if d.powered and d.position then
      for _, c in ipairs(d.cells) do
        if c.type == "item" and (c.usedTypes or 0) > 0 then
          local okc, contents = pcall(me.getCellContents, d.position, c.slot)
          if okc and contents then
            for _, s in ipairs(contents) do
              if s.hasComponents then variants[s.name] = true
              else amounts[s.name] = (amounts[s.name] or 0) + s.count end
            end
          end
        end
      end
    elseif d.powered then
      return nil, "drive positions hidden (exposeDrivePositions)"
    end
  end
  for name in pairs(variants) do amounts[name] = nil end
  return amounts
end

-- Moves up to want of name into offloadTarget. Prefers exportToNetwork, which puts things
-- straight into the storage of the network behind offloadTarget (no buffer to wait for);
-- falls back to exportItem when the mod has no exportToNetwork, the server turned it off,
-- or offloadTarget is not an AE2 block (a chest, say).
local direct = me.exportToNetwork ~= nil
local function exportOne(name, want)
  if direct then
    local ok, n, status = pcall(me.exportToNetwork, { name = name, count = want }, CONFIG.offloadTarget)
    if not ok or status == "NETWORK_NOT_FOUND" or status == "TARGET_NOT_ALLOWED" then
      direct = false -- turned off, or not an AE2 block: use exportItem from now on
    elseif status == "SAME_NETWORK" then
      error("offloadTarget is on the drives' network", 0)
    elseif status == "TARGET_NOT_CONNECTED" then
      error("offloadTarget's network is not powered", 0)
    else
      return n, status
    end
  end
  return me.exportItem({ name = name, count = want }, CONFIG.offloadTarget)
end

local function offload(onProgress)
  local free, answered = drawerSpace()
  if answered == 0 then return nil, "no relay answered" .. (#CONFIG.relayIds > 0 and " (check relayIds)" or "") end
  local amounts, err = cellItems()
  if not amounts then return nil, err end
  local calls, moved, kinds = 0, 0, 0
  for name, have in pairs(amounts) do
    local want = math.min(have, free[name] or 0)
    local movedThis, fullTries = 0, 0
    while want > 0 and calls < CONFIG.maxExportsPerRun do
      local ok, n, status = pcall(exportOne, name, want)
      calls = calls + 1
      if not ok then return nil, tostring(n) end
      if status == "INVENTORY_NOT_FOUND" then return nil, "offloadTarget not found" end
      if status == "TARGET_FULL" and fullTries < CONFIG.fullRetries then
        -- an ME Interface empties its buffer into its network every tick: wait for that
        fullTries = fullTries + 1
        sleep(0.05)
      elseif not n or n <= 0 then
        break
      else
        fullTries = 0
      end
      want = want - n
      movedThis = movedThis + n
      if onProgress and calls % 64 == 0 then onProgress(moved + movedThis) end
    end
    if movedThis > 0 then
      kinds = kinds + 1
      moved = moved + movedThis
    end
    if calls >= CONFIG.maxExportsPerRun then break end
  end
  return { relays = answered, kinds = kinds, moved = moved }
end

-- ---------------------------------------------------------------- main loop

local nextDefrag = now() + 10
local nextOffload = now() + 20
local nextDrawers = now() + 3
local data, dataErr

-- What the dashboard needs, without the cell contents.
local function stats()
  local msg = { type = "stats", time = os.epoch("utc"), err = dataErr }
  if data then
    msg.groups = data.groups
    msg.total, msg.used = data.total, data.used
    msg.drives = {}
    for _, d in ipairs(data.drives) do
      local cells = {}
      for _, c in ipairs(d.cells) do
        cells[#cells + 1] = { slot = c.slot, totalBytes = c.totalBytes, usedBytes = c.usedBytes, state = c.state }
      end
      msg.drives[#msg.drives + 1] = { name = d.name, powered = d.powered, cellCount = d.cellCount, cells = cells }
    end
  end
  local t = now()
  msg.defrag = { on = CONFIG.defrag, running = defragStatus.text == "running", inSec = math.max(0, math.floor(nextDefrag - t)), last = defragStatus.last }
  msg.offload = { on = CONFIG.offload, running = offloadStatus.text == "running", inSec = math.max(0, math.floor(nextOffload - t)), last = offloadStatus.last }
  if CONFIG.drawers or CONFIG.offload then
    -- relays that answered in the last 5 minutes, sorted by label; stale = missed the last two questions
    local list = {}
    for id, r in pairs(relays) do
      if t - r.time <= 300 then
        list[#list + 1] = { id = id, label = r.label, stored = r.stored, capacity = r.capacity, kinds = r.kinds,
                            stale = t - r.time > 2 * CONFIG.drawerEvery + CONFIG.relayTimeout }
      end
    end
    table.sort(list, function(x, y) return x.label < y.label end)
    msg.drawers = list
  end
  return msg
end

local function send()
  local msg = stats()
  if #CONFIG.dashboardIds == 0 then
    rednet.broadcast(msg, CONFIG.protocol)
  else
    for _, id in ipairs(CONFIG.dashboardIds) do rednet.send(id, msg, CONFIG.protocol) end
  end
  term.clear()
  term.setCursorPos(1, 1)
  print("ME worker, sending to the dashboard")
  print(data and (fmt(data.used) .. " / " .. fmt(data.total) .. " bytes used") or ("Cannot read the network: " .. tostring(dataErr)))
  print("Defrag:  " .. (defragStatus.last or "not run yet"))
  print("Offload: " .. (offloadStatus.last or "not run yet"))
end

local function runDefrag()
  defragStatus.text = "running"
  send()
  local result, err = defrag()
  if result then
    -- spread = resources found in more than one cell; one run makes at most maxMovesPerRun moves
    defragStatus.last = result.spread == 0 and "clean" or ("%d moves, %d to do"):format(result.moves, result.spread)
  else
    defragStatus.last = tostring(err)
  end
  defragStatus.text = "idle"
  nextDefrag = now() + CONFIG.defragEvery
end

local function runOffload()
  offloadStatus.text = "running"
  send()
  local result, err = offload(function(sent)
    -- a long run keeps the dashboards up to date instead of going quiet
    offloadStatus.last = fmt(sent) .. " sent so far"
    send()
  end)
  if result then
    offloadStatus.last = result.moved > 0 and (fmt(result.moved) .. " sent") or "nothing to send"
  else
    offloadStatus.last = tostring(err)
  end
  offloadStatus.text = "idle"
  nextOffload = now() + CONFIG.offloadEvery
end

local lastCommand = 0
local timer = os.startTimer(0)
while true do
  local ev, a, b, c = os.pullEvent()
  if ev == "timer" and a == timer then
    data, dataErr = scan()
    if CONFIG.defrag and data and now() >= nextDefrag then
      runDefrag()
      data, dataErr = scan()
    end
    if CONFIG.drawers and now() >= nextDrawers then
      drawerSpace()
      nextDrawers = now() + CONFIG.drawerEvery
    end
    if CONFIG.offload and data and now() >= nextOffload then
      runOffload()
      data, dataErr = scan()
    end
    send()
    timer = os.startTimer(CONFIG.refresh)
  elseif ev == "rednet_message" and c == CONFIG.protocol and type(b) == "table" and b.type == "cmd"
      and allowed(CONFIG.dashboardIds, a) and now() - lastCommand >= CONFIG.minCommandGap then
    lastCommand = now()
    if b.cmd == "defrag" then runDefrag() elseif b.cmd == "offload" then runOffload() end
    data, dataErr = scan()
    send()
    -- the run may have swallowed the pending timer (peripheral calls and
    -- rednet.receive drop other events while they wait), so start a new one
    timer = os.startTimer(CONFIG.refresh)
  end
end
