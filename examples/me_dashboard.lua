-- ME storage dashboard and cell defrag for Applied ComputerCraft.
--
-- Setup: an AE2 block of the network on one side of the computer (the me_bridge),
-- an advanced monitor on another. A 3 wide by 2 tall monitor at text scale 0.5
-- gives 57 x 24 characters, which fits everything; bigger monitors show more
-- drives and a wider history graph.
--
-- Shows, per storage type (items, fluids, add-on types): bytes used and free,
-- types used and free, a map of every drive and cell, and a usage history graph.
-- Defrag: every few minutes (or when you touch [defrag] on the bottom line)
-- it finds resources spread over several cells and gathers each into as few
-- cells as possible. Every cell holding a type pays bytesPerType for it, so
-- this frees bytes and type slots. Needs a mod version with getCellContents
-- and moveBetweenCells, and these server settings (all on by default):
-- allowNetworkInfo, allowCellMove, allowExport and exposeDrivePositions.
--
-- Offload (optional): moves items out of the cells into drawers that already
-- hold them. Each drawer controller needs a computer next to it running
-- examples/drawer_relay.lua with an ender modem; this computer needs an ender
-- modem too (modemSide). The items are exported into an inventory that leads
-- to the drawers, normally an ME Interface of the network the drawers are on,
-- reached through a wired modem (offloadTarget, its peripheral name). Only
-- items a drawer already holds are sent, and only as many as fit.

local CONFIG = {
  bridgeSide = "left",    -- where the AE2 block is; falls back to peripheral.find
  monitorSide = "bottom", -- where the monitor is; falls back to peripheral.find
  textScale = 0.5,
  refresh = 5,            -- seconds between screen updates
  historyEvery = 30,      -- seconds between graph samples
  defrag = true,          -- automatic defrag on or off
  defragEvery = 300,      -- seconds between automatic defrag runs
  maxMovesPerRun = 64,    -- moves per defrag run, so a run never takes long

  offload = true,         -- move items from the cells into drawers that hold them
  offloadEvery = 300,     -- seconds between automatic offload runs
  offloadTarget = "ae2:interface_0", -- where exported items go (see the top of the file)
  modemSide = "right",    -- ender modem, to talk to the drawer relays
  relayProtocol = "appliedcc_drawers",
  relayTimeout = 3,       -- seconds to wait for relay answers
  maxExportsPerRun = 64,  -- exportItem calls per offload run
}

-- ---------------------------------------------------------------- peripherals

local function findPeripheral(side, ptype)
  if side and peripheral.isPresent(side) and peripheral.hasType(side, ptype) then
    return peripheral.wrap(side)
  end
  return peripheral.find(ptype)
end

local me = findPeripheral(CONFIG.bridgeSide, "me_bridge")
local mon = findPeripheral(CONFIG.monitorSide, "monitor")
if not me then error("No me_bridge found. Put an AE2 block next to the computer.", 0) end
if not mon then error("No monitor found.", 0) end
if not mon.isColor() then error("The monitor must be an advanced (gold) monitor.", 0) end

mon.setTextScale(CONFIG.textScale)
local W, H = mon.getSize()
local win = window.create(mon, 1, 1, W, H, false)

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

-- ---------------------------------------------------------------- drawing

local function put(x, y, text, fg, bg)
  win.setCursorPos(x, y)
  win.setTextColor(fg or colors.white)
  win.setBackgroundColor(bg or colors.black)
  win.write(text)
end

local function center(text, width)
  text = text:sub(1, width)
  local left = math.floor((width - #text) / 2)
  return (" "):rep(left) .. text .. (" "):rep(width - #text - left)
end

-- A bar with the percentage written inside it.
local function bar(x, y, width, f, color)
  if width < 1 then return end
  local n = math.floor(f * width + 0.5)
  local label = center(("%d%%"):format(math.floor(f * 100 + 0.5)), width)
  local bg = hex(color):rep(n) .. hex(colors.gray):rep(width - n)
  win.setCursorPos(x, y)
  win.blit(label, ("0"):rep(width), bg)
end

-- Two lines per storage type: bytes, then types.
local function drawGroup(y, g)
  local labelW, rightW = 7, 17
  local barW = W - labelW - rightW - 1
  put(1, y, g.label:sub(1, labelW - 1), g.color)
  bar(labelW + 1, y, barW, frac(g.used, g.bytes), fillColor(frac(g.used, g.bytes)))
  put(labelW + barW + 2, y, (fmt(g.used) .. "/" .. fmt(g.bytes) .. " B"):sub(1, rightW - 1), colors.lightGray)
  put(2, y + 1, ("%dc"):format(g.cells), colors.gray)
  bar(labelW + 1, y + 1, barW, frac(g.usedTypes, g.types), fillColor(frac(g.usedTypes, g.types)))
  put(labelW + barW + 2, y + 1, (g.usedTypes .. "/" .. g.types .. " types"):sub(1, rightW - 1), colors.lightGray)
end

-- One row per drive: its name, then each slot as a 2-character block coloured
-- by how full the cell's bytes are. T marks a cell whose types are full.
local function drawDrive(y, d)
  local nameW = math.min(12, math.floor(W / 4))
  local name = d.name or "Drive"
  put(1, y, name:sub(1, nameW - 1), d.powered and colors.white or colors.gray)
  local bySlot = {}
  for _, c in ipairs(d.cells) do bySlot[c.slot] = c end
  local x = nameW + 1
  for slot = 1, d.cellCount do
    if x + 1 > W then break end
    local c = bySlot[slot]
    local text, fg, bg = "  ", "00", hex(colors.black):rep(2)
    if not c then
      text, fg, bg = "..", hex(colors.gray):rep(2), hex(colors.black):rep(2)
    elseif c.totalBytes and c.totalBytes > 0 then
      local f = frac(c.usedBytes or 0, c.totalBytes)
      local color = d.powered and fillColor(f) or colors.gray
      if (c.usedBytes or 0) == 0 then color = colors.lightGray end
      text = c.state == "TYPES_FULL" and "T " or "  "
      fg = hex(colors.black):rep(2)
      bg = hex(color):rep(2)
    else
      -- creative or add-on cell without capacity info
      text, fg, bg = "**", hex(colors.purple):rep(2), hex(colors.black):rep(2)
    end
    win.setCursorPos(x, y)
    win.blit(text, fg, bg)
    x = x + 3
  end
end

-- Column chart of overall byte usage, three steps per character row using the
-- 2x3 drawing characters (143 = bottom third shown, 131 = bottom two thirds).
local function drawHistory(top, rows, history)
  local axisW = 5
  local width = W - axisW
  put(1, top, "100%", colors.gray)
  put(1, top + rows - 1, "  0%", colors.gray)
  local start = math.max(1, #history - width + 1)
  for r = 0, rows - 1 do
    local text, fg, bg = {}, {}, {}
    for col = 1, width do
      local s = history[start + col - 1]
      local ch, f, b = " ", "f", "f"
      if s then
        local level = s * rows * 3 - (rows - 1 - r) * 3
        local units = math.max(0, math.min(3, math.floor(level + 0.5)))
        local color = hex(fillColor(s))
        if units == 3 then ch, b = " ", color
        elseif units == 2 then ch, f, b = string.char(131), "f", color
        elseif units == 1 then ch, f, b = string.char(143), "f", color
        end
      elseif r == rows - 1 then
        ch, f = "_", "7"
      end
      text[col], fg[col], bg[col] = ch, f, b
    end
    win.setCursorPos(axisW + 1, top + r)
    win.blit(table.concat(text), table.concat(fg), table.concat(bg))
  end
end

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
local function defrag(onProgress)
  local ok, drives = pcall(me.getDrives)
  if not ok or not drives then return nil, "network not readable" end

  local spread = {} -- "keyType|name" -> { name, keyType, cells = { "x,y,z#slot" -> entry } }
  for _, d in ipairs(drives) do
    if d.powered then
      if not d.position then return nil, "drive positions hidden (exposeDrivePositions)" end
      for _, c in ipairs(d.cells) do
        if c.keyType and (c.usedTypes or 0) > 0 then
          local okc, contents = pcall(me.getCellContents, d.position, c.slot)
          if okc and contents then
            for _, s in ipairs(contents) do
              local k = s.keyType .. "|" .. s.name
              local r = spread[k]
              if not r then r = { name = s.name, keyType = s.keyType, cells = {} }; spread[k] = r end
              local id = ("%d,%d,%d#%d"):format(d.position.x, d.position.y, d.position.z, c.slot)
              local e = r.cells[id]
              if not e then e = { pos = d.position, slot = c.slot, amount = 0 }; r.cells[id] = e end
              e.amount = e.amount + s.count
            end
          end
        end
      end
    end
  end

  local work = {}
  for _, r in pairs(spread) do
    local list = {}
    for _, e in pairs(r.cells) do list[#list + 1] = e end
    if #list > 1 then
      table.sort(list, function(a, b) return a.amount > b.amount end)
      work[#work + 1] = { name = r.name, keyType = r.keyType, list = list }
    end
  end
  if #work == 0 then return { spread = 0, merged = 0, moves = 0, moved = 0 } end

  local moves, moved, merged = 0, 0, 0
  for _, w in ipairs(work) do
    local list = w.list
    local i, j = 1, #list
    while i < j and moves < CONFIG.maxMovesPerRun do
      local src, dst = list[j], list[i]
      local okm, n = pcall(me.moveBetweenCells,
        { name = w.name, keyType = w.keyType, count = src.amount },
        src.pos, src.slot, dst.pos, dst.slot)
      moves = moves + 1
      n = (okm and n) or 0
      moved = moved + n
      src.amount = src.amount - n
      if src.amount <= 0 then
        j = j - 1
        merged = merged + 1
      else
        i = i + 1 -- target full (or the move failed): try the next target
      end
      if onProgress and moves % 8 == 0 then onProgress(moves) end
    end
    if moves >= CONFIG.maxMovesPerRun then break end
  end
  return { spread = #work, merged = merged, moves = moves, moved = moved }
end

-- ---------------------------------------------------------------- offload

local offloadStatus = { text = "idle", last = nil }
local modemOpen = false

local function openModem()
  if modemOpen then return true end
  local side = CONFIG.modemSide
  if not (side and peripheral.hasType(side, "modem")) then
    local m = peripheral.find("modem", function(_, m) return m.isWireless() end)
    side = m and peripheral.getName(m)
  end
  if not side then return false end
  rednet.open(side)
  modemOpen = true
  return true
end

-- Asks every relay what its drawers hold. Returns item name -> free space
-- (limit - count, summed over all relays), and how many relays answered.
-- Note: rednet.receive drops other events while it waits.
local function drawerSpace()
  rednet.broadcast({ type = "list" }, CONFIG.relayProtocol)
  local free, answered, seen = {}, 0, {}
  local deadline = os.clock() + CONFIG.relayTimeout
  while true do
    local left = deadline - os.clock()
    if left <= 0 then break end
    local id, msg = rednet.receive(CONFIG.relayProtocol, left)
    if not id then break end
    if not seen[id] and type(msg) == "table" and msg.type == "list" and type(msg.items) == "table" then
      seen[id] = true
      answered = answered + 1
      for name, e in pairs(msg.items) do
        if type(name) == "string" and type(e) == "table" and type(e.count) == "number" and type(e.limit) == "number" then
          free[name] = (free[name] or 0) + math.max(0, e.limit - e.count)
        end
      end
    end
  end
  return free, answered
end

-- What the cells hold, per item name, leaving out items with components
-- (enchantments, damage...): exportItem matches by name only, so it could
-- pick a different variant than the drawer holds.
local function cellItems()
  local ok, drives = pcall(me.getDrives)
  if not ok or not drives then return nil, "network not readable" end
  local amounts = {}
  for _, d in ipairs(drives) do
    if d.powered and d.position then
      for _, c in ipairs(d.cells) do
        if c.type == "item" and (c.usedTypes or 0) > 0 then
          local okc, contents = pcall(me.getCellContents, d.position, c.slot)
          if okc and contents then
            for _, s in ipairs(contents) do
              if not s.hasComponents then amounts[s.name] = (amounts[s.name] or 0) + s.count end
            end
          end
        end
      end
    elseif d.powered then
      return nil, "drive positions hidden (exposeDrivePositions)"
    end
  end
  return amounts
end

local function offload()
  if not openModem() then return nil, "no ender modem" end
  local free, answered = drawerSpace()
  if answered == 0 then return nil, "no relay answered" end
  local amounts, err = cellItems()
  if not amounts then return nil, err end
  local calls, moved, kinds = 0, 0, 0
  for name, have in pairs(amounts) do
    local want = math.min(have, free[name] or 0)
    local movedThis = 0
    while want > 0 and calls < CONFIG.maxExportsPerRun do
      local ok, n, status = pcall(me.exportItem, { name = name, count = want }, CONFIG.offloadTarget)
      calls = calls + 1
      if not ok then return nil, tostring(n) end
      if status == "INVENTORY_NOT_FOUND" then return nil, "offloadTarget not found" end
      if not n or n <= 0 then break end
      want = want - n
      movedThis = movedThis + n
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

local history = {}
local lastSample = 0
local nextDefrag = now() + 10
local nextOffload = now() + 20
local data, dataErr

local function draw()
  win.setVisible(false)
  win.setBackgroundColor(colors.black)
  win.clear()

  local title = " ME Storage "
  put(1, 1, (" "):rep(W), colors.white, colors.blue)
  put(1, 1, title, colors.white, colors.blue)
  if data then
    local right = fmt(data.used) .. "/" .. fmt(data.total) .. " B "
    put(W - #right + 1, 1, right, colors.white, colors.blue)
  end

  local y = 3
  if not data then
    put(2, y, "Cannot read the network:", colors.red)
    put(2, y + 1, tostring(dataErr):sub(1, W - 2), colors.lightGray)
  else
    if #data.groups == 0 then
      put(2, y, "No cells in powered drives.", colors.lightGray)
      y = y + 2
    end
    for _, g in ipairs(data.groups) do
      if y + 1 > H - 6 then break end
      drawGroup(y, g)
      y = y + 3
    end

    -- rows y .. H-1 are left: the drive map (a heading plus one row per
    -- drive), then the graph (a heading plus 3 to 10 rows)
    local avail = H - y
    local graphRows = math.min(10, avail - (1 + #data.drives) - 2)
    if graphRows < 3 then graphRows = avail >= 10 and 4 or 0 end
    local mapRows = avail - 1 - (graphRows > 0 and graphRows + 2 or 0)
    if mapRows > 0 then
      put(1, y, "Drives", colors.yellow)
      put(8, y, ("green<60% orange<85% red  T=types full"):sub(1, W - 8), colors.gray)
      y = y + 1
      local shown = #data.drives > mapRows and mapRows - 1 or #data.drives
      for idx = 1, shown do
        drawDrive(y, data.drives[idx])
        y = y + 1
      end
      if shown < #data.drives then
        put(1, y, ("+%d more drives (bigger monitor shows more)"):format(#data.drives - shown):sub(1, W), colors.gray)
      end
    end
    if graphRows >= 3 then
      local top = H - graphRows
      put(1, top - 1, ("Usage, one column per %ds"):format(CONFIG.historyEvery), colors.yellow)
      drawHistory(top, graphRows, history)
    end
  end

  -- footer: one status per job, then the two buttons
  local function status(name, on, running, nextAt, last)
    if running then return name .. " running..." end
    if not on then return name .. " off" .. (last and (": " .. last) or "") end
    local t = (" %s %ds"):format(name, math.max(0, math.floor(nextAt - now())))
    return t .. (last and (": " .. last) or "")
  end
  local text = status("D", CONFIG.defrag, defragStatus.text == "running", nextDefrag, defragStatus.last)
    .. " |" .. status("O", CONFIG.offload, offloadStatus.text == "running", nextOffload, offloadStatus.last)
  put(1, H, (" "):rep(W), colors.white, colors.gray)
  put(1, H, text:sub(1, W - 19), colors.white, colors.gray)
  put(W - 18, H, "[defrag]", colors.black, colors.lightGray)
  put(W - 9, H, "[offload]", colors.black, colors.lightGray)

  win.setVisible(true)
end

local function runDefrag()
  defragStatus.text = "running"
  draw()
  local result, err = defrag(function(moves)
    defragStatus.last = ("%d moves"):format(moves)
  end)
  if result then
    if result.spread == 0 then
      defragStatus.last = "clean"
    else
      defragStatus.last = ("%d merged"):format(result.spread)
    end
  else
    defragStatus.last = tostring(err)
  end
  defragStatus.text = "idle"
  nextDefrag = now() + CONFIG.defragEvery
end

local function runOffload()
  offloadStatus.text = "running"
  draw()
  local result, err = offload()
  if result then
    offloadStatus.last = result.moved > 0 and (fmt(result.moved) .. " sent") or "nothing to send"
  else
    offloadStatus.last = tostring(err)
  end
  offloadStatus.text = "idle"
  nextOffload = now() + CONFIG.offloadEvery
end

local timer = os.startTimer(0)
while true do
  local ev, a, b, c = os.pullEvent()
  if ev == "timer" and a == timer then
    data, dataErr = scan()
    if data and now() - lastSample >= CONFIG.historyEvery then
      history[#history + 1] = frac(data.used, data.total)
      while #history > 200 do table.remove(history, 1) end
      lastSample = now()
    end
    if CONFIG.defrag and data and now() >= nextDefrag then
      runDefrag()
      data, dataErr = scan()
    end
    if CONFIG.offload and data and now() >= nextOffload then
      runOffload()
      data, dataErr = scan()
    end
    draw()
    timer = os.startTimer(CONFIG.refresh)
  elseif ev == "monitor_touch" and c == H and b >= W - 18 then
    if b >= W - 9 then runOffload() else runDefrag() end
    data, dataErr = scan()
    draw()
    -- the run may have swallowed the pending refresh timer (peripheral calls
    -- and rednet.receive drop other events while they wait), so start a new one
    timer = os.startTimer(CONFIG.refresh)
  elseif ev == "monitor_resize" then
    mon.setTextScale(CONFIG.textScale)
    W, H = mon.getSize()
    win = window.create(mon, 1, 1, W, H, false)
    draw()
    timer = os.startTimer(CONFIG.refresh)
  end
end
