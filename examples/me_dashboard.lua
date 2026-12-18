-- ME storage dashboard (Applied ComputerCraft).
--
-- Runs on a computer with an advanced monitor and an ender modem. It shows
-- what examples/me_worker.lua (on the computer next to the drives' network)
-- sends: for items, fluids and add-on storage types, bytes and types used out
-- of total, a map of every drive and cell, a usage graph, and the status of
-- the defrag and offload jobs. Touch [defrag] or [offload] on the bottom line
-- to run one now.
--
-- A 3 wide by 2 tall monitor at text scale 0.5 gives 57 x 24 characters,
-- which fits everything; bigger monitors show more drives and a longer graph.

local CONFIG = {
  monitorSide = "left",   -- falls back to peripheral.find
  modemSide = "front",    -- ender modem; falls back to any wireless modem
  protocol = "appliedcc_dash",
  textScale = 0.5,
  historyEvery = 30,      -- seconds between graph samples
  staleAfter = 20,        -- seconds without news from the worker before saying so
  relayRows = 4,          -- at most this many per-relay drawer lines (0 = summary only)
  workerIds = {},         -- worker computer ids to listen to; empty = any (see the worker's dashboardIds)
}

local function allowed(list, id)
  if #list == 0 then return true end
  for _, v in ipairs(list) do if v == id then return true end end
  return false
end

local mon
if CONFIG.monitorSide and peripheral.isPresent(CONFIG.monitorSide) and peripheral.hasType(CONFIG.monitorSide, "monitor") then
  mon = peripheral.wrap(CONFIG.monitorSide)
else
  mon = peripheral.find("monitor")
end
if not mon then error("No monitor found.", 0) end
if not mon.isColor() then error("The monitor must be an advanced (gold) monitor.", 0) end

local modemSide = CONFIG.modemSide
if not (modemSide and peripheral.hasType(modemSide, "modem")) then
  local m = peripheral.find("modem", function(_, m) return m.isWireless() end)
  modemSide = m and peripheral.getName(m)
end
if not modemSide then error("No ender or wireless modem on this computer.", 0) end
rednet.open(modemSide)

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
local function drawHistory(top, rows, history, marks)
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
      -- drawer fill as a line over the columns, at a third of a row's precision:
      -- "_" sits at the bottom of a character, "-" in the middle, "\175" at the top
      local m = marks and marks[start + col - 1]
      if m and m >= 0 then
        local third = math.min(rows * 3 - 1, math.floor(m * rows * 3))
        if r == rows - 1 - math.floor(third / 3) then
          ch, f = ({ "_", "-", "\175" })[third % 3 + 1], "0"
        end
      end
      text[col], fg[col], bg[col] = ch, f, b
    end
    win.setCursorPos(axisW + 1, top + r)
    win.blit(table.concat(text), table.concat(fg), table.concat(bg))
  end
end

-- ---------------------------------------------------------------- drawers

local function drawerTotals(list)
  local stored, capacity, kinds, live = 0, 0, 0, 0
  for _, r in ipairs(list) do
    stored, capacity, kinds = stored + r.stored, capacity + r.capacity, kinds + r.kinds
    if not r.stale then live = live + 1 end
  end
  return stored, capacity, kinds, live
end

-- One line: label, bar of stored / capacity, then the numbers.
local function drawDrawerLine(y, label, stored, capacity, color, labelColor, right)
  local labelW, rightW = 7, 17
  local barW = W - labelW - rightW - 1
  put(1, y, label:sub(1, labelW - 1), labelColor)
  local f = frac(stored, capacity)
  bar(labelW + 1, y, barW, f, color or fillColor(f))
  put(labelW + barW + 2, y, (right or (fmt(stored) .. "/" .. fmt(capacity))):sub(1, rightW - 1), colors.lightGray)
end

-- ---------------------------------------------------------------- main loop

local history = {}
local drawerHistory = {}  -- drawer fill, sampled with history (nil where unknown)
local lastSample = 0
local data          -- the last stats message from the worker
local workerId      -- who sent it
local lastHeard = 0
local pending       -- "defrag" or "offload" while a touch waits for the worker

local function jobStatus(name, j)
  if not j then return name .. " ?" end
  if j.running or pending == name then return name .. " running..." end
  local last = j.last and (": " .. j.last) or ""
  if not j.on then return name .. " off" .. last end
  local left = math.max(0, math.floor((j.inSec or 0) - (now() - lastHeard)))
  return ("%s %ds%s"):format(name, left, last)
end

local function draw()
  win.setVisible(false)
  win.setBackgroundColor(colors.black)
  win.clear()

  put(1, 1, (" "):rep(W), colors.white, colors.blue)
  put(1, 1, " ME Storage ", colors.white, colors.blue)
  if data and data.total then
    local right = fmt(data.used) .. "/" .. fmt(data.total) .. " B "
    put(W - #right + 1, 1, right, colors.white, colors.blue)
  end

  local y = 3
  if not data then
    put(2, y, "Waiting for the ME worker...", colors.lightGray)
    put(2, y + 1, ("Run me_worker.lua on the drives' computer (%s)."):format(CONFIG.protocol):sub(1, W - 2), colors.gray)
  elseif not data.groups then
    put(2, y, "The worker cannot read the network:", colors.red)
    put(2, y + 1, tostring(data.err):sub(1, W - 2), colors.lightGray)
  else
    if now() - lastHeard > CONFIG.staleAfter then
      put(2, 2, ("No news from the worker for %ds"):format(math.floor(now() - lastHeard)):sub(1, W - 2), colors.red)
    end
    if #data.groups == 0 then
      put(2, y, "No cells in powered drives.", colors.lightGray)
      y = y + 2
    end
    for _, g in ipairs(data.groups) do
      if y + 1 > H - 6 then break end
      drawGroup(y, g)
      y = y + 3
    end

    -- drawers: a summary line, then up to relayRows lines, one per relay
    local relays = data.drawers or {}
    if #relays > 0 and y <= H - 6 then
      local stored, capacity, kinds, live = drawerTotals(relays)
      drawDrawerLine(y, "Drawer", stored, capacity, nil, colors.lime,
        (fmt(stored) .. "/" .. fmt(capacity) .. " " .. kinds .. "t"))
      y = y + 1
      -- how many relays answered, in the label column of the first relay line
      put(1, y, ("%d/%d"):format(live, #relays), live < #relays and colors.red or colors.gray)
      local rows = math.min(CONFIG.relayRows, #relays, math.max(0, H - 8 - y))
      for i = 1, rows do
        local r = relays[i]
        local yy = y + i - 1
        local labelW = 7
        local barW = W - labelW - 17 - 1
        if r.stale then
          put(labelW + 1, yy, ("%s: no answer"):format(r.label):sub(1, W - labelW), colors.red)
        else
          local f = frac(r.stored, r.capacity)
          local name = r.label:sub(1, barW)
          local fillN = math.floor(f * barW + 0.5)
          local text = (name .. (" "):rep(barW)):sub(1, barW)
          win.setCursorPos(labelW + 1, yy)
          win.blit(text, ("0"):rep(barW), hex(fillColor(f)):rep(fillN) .. hex(colors.gray):rep(barW - fillN))
          put(labelW + barW + 2, yy, (("%d%% %s"):format(math.floor(f * 100 + 0.5), fmt(r.capacity - r.stored) .. " free")):sub(1, 16), colors.lightGray)
        end
      end
      y = y + math.max(1, rows) + 1
    end

    -- rows y .. H-1 are left: the drive map (a heading plus one row per
    -- drive), then the graph (a heading plus 3 to H/4 rows, at least 10 when there is room)
    local drives = data.drives or {}
    local avail = H - y
    local graphMax = math.max(10, math.floor(H / 4)) -- taller graph on big monitors
    local graphRows = math.min(graphMax, avail - (1 + #drives) - 2)
    if graphRows < 3 then graphRows = avail >= 10 and 4 or 0 end
    local mapRows = avail - 1 - (graphRows > 0 and graphRows + 2 or 0)
    if mapRows > 0 then
      put(1, y, "Drives", colors.yellow)
      put(8, y, ("green<60% orange<85% red  T=types full"):sub(1, W - 8), colors.gray)
      y = y + 1
      local shown = #drives > mapRows and mapRows - 1 or #drives
      for idx = 1, shown do
        drawDrive(y, drives[idx])
        y = y + 1
      end
      if shown < #drives then
        put(1, y, ("+%d more drives (bigger monitor shows more)"):format(#drives - shown):sub(1, W), colors.gray)
      end
    end
    if graphRows >= 3 then
      local top = H - graphRows
      put(1, top - 1, ("Usage, one column per %ds"):format(CONFIG.historyEvery), colors.yellow)
      drawHistory(top, graphRows, history, drawerHistory)
      local hasDrawers = false
      for _, m in pairs(drawerHistory) do if m >= 0 then hasDrawers = true break end end
      if hasDrawers then put(W - 15, top - 1, "--- = drawers", colors.white) end
    end
  end

  -- footer: one status per job, then the two buttons
  local text = " " .. jobStatus("D", data and data.defrag) .. " | " .. jobStatus("O", data and data.offload)
  put(1, H, (" "):rep(W), colors.white, colors.gray)
  put(1, H, text:sub(1, W - 19), colors.white, colors.gray)
  put(W - 18, H, "[defrag]", colors.black, colors.lightGray)
  put(W - 9, H, "[offload]", colors.black, colors.lightGray)

  win.setVisible(true)
end

local timer = os.startTimer(0)
while true do
  local ev, a, b, c = os.pullEvent()
  if ev == "rednet_message" and c == CONFIG.protocol and type(b) == "table" and b.type == "stats" and allowed(CONFIG.workerIds, a) then
    data, workerId, lastHeard = b, a, now()
    if b.defrag and not b.defrag.running and pending == "D" then pending = nil end
    if b.offload and not b.offload.running and pending == "O" then pending = nil end
    if b.total and now() - lastSample >= CONFIG.historyEvery then
      history[#history + 1] = frac(b.used, b.total)
      local dl = b.drawers or {}
      if #dl > 0 then
        local st, cap = drawerTotals(dl)
        drawerHistory[#history] = frac(st, cap)
      else
        drawerHistory[#history] = -1
      end
      while #history > 200 do
        table.remove(history, 1)
        table.remove(drawerHistory, 1)
      end
      lastSample = now()
    end
    draw()
  elseif ev == "timer" and a == timer then
    draw() -- keeps the countdowns and the "no news" line moving
    timer = os.startTimer(1)
  elseif ev == "monitor_touch" and c == H and b >= W - 18 and workerId then
    local cmd = b >= W - 9 and "offload" or "defrag"
    pending = cmd == "offload" and "O" or "D"
    rednet.send(workerId, { type = "cmd", cmd = cmd }, CONFIG.protocol)
    draw()
  elseif ev == "monitor_resize" then
    mon.setTextScale(CONFIG.textScale)
    W, H = mon.getSize()
    win = window.create(mon, 1, 1, W, H, false)
    draw()
  end
end
