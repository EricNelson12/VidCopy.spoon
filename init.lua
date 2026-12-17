--- === VidCopy ===
---
--- Copies videos from an Android phone when it's plugged in, and shows progress
--- in a small box in the top-right corner. The work is done by vidcopy.sh;
--- its settings are in vidcopy.conf.

local obj = {}
obj.__index = obj

obj.name = "VidCopy"
obj.version = "1.0"
obj.author = "Eric Nelson"
obj.license = "MIT - https://opensource.org/licenses/MIT"

--- VidCopy.usbVendorID
--- Variable
--- USB vendor ID of the phone. Default: 0x18d1 (Google).
obj.usbVendorID = 0x18d1

local SCRIPT = hs.spoons.resourcePath("vidcopy.sh")
local STATE_DIR = os.getenv("HOME") .. "/.local/state/vidcopy/"
local STATUS = STATE_DIR .. "status"
local W, H, PAD = 340, 76, 16

local function hidePanel()
  if obj.timer then obj.timer:stop(); obj.timer = nil end
  if obj.panel then obj.panel:delete(0.3); obj.panel = nil end
end

local function newPanel()
  local sf = hs.screen.mainScreen():frame()
  local c = hs.canvas.new({x = sf.x + sf.w - W - 12, y = sf.y + 12, w = W, h = H})
  c:level(hs.canvas.windowLevels.overlay)
  c:behavior({"canJoinAllSpaces", "stationary"})
  c:appendElements(
    {type = "rectangle", action = "fill", roundedRectRadii = {xRadius = 12, yRadius = 12},
     fillColor = {white = 0.13, alpha = 0.94}},
    {type = "text", text = "", textSize = 13, textColor = {white = 1},
     frame = {x = PAD, y = 11, w = W - 2 * PAD, h = 18}},
    {type = "text", text = "", textSize = 11, textColor = {white = 0.7},
     frame = {x = PAD, y = 31, w = W - 2 * PAD, h = 16}},
    {type = "rectangle", action = "fill", roundedRectRadii = {xRadius = 3, yRadius = 3},
     fillColor = {white = 1, alpha = 0.18},
     frame = {x = PAD, y = 55, w = W - 2 * PAD, h = 6}},
    {type = "rectangle", action = "fill", roundedRectRadii = {xRadius = 3, yRadius = 3},
     fillColor = {red = 0.25, green = 0.6, blue = 1},
     frame = {x = PAD, y = 55, w = 0, h = 6}}
  )
  c:show(0.2)
  return c
end

local function render()
  local f = io.open(STATUS, "r")
  if not f then hidePanel(); return end
  local line = f:read("*l"); f:close()
  -- vidcopy.sh writes: title <tab> detail <tab> fraction done (0-1)
  local title, detail, frac = (line or ""):match("^([^\t]*)\t([^\t]*)\t([%d%.]+)$")
  if not title then return end
  frac = math.max(0, math.min(tonumber(frac) or 0, 1))

  obj.panel = obj.panel or newPanel()
  obj.panel[2].text = title
  obj.panel[3].text = string.format("%s   %d%%", detail, math.floor(frac * 100))
  obj.panel[5].frame = {x = PAD, y = 55, w = (W - 2 * PAD) * frac, h = 6}
end

--- VidCopy:start()
--- Method
--- Starts watching for the phone.
function obj:start()
  self:stop()

  self.usbWatcher = hs.usb.watcher.new(function(ev)
    if ev.eventType == "added" and ev.vendorID == self.usbVendorID then
      hs.timer.doAfter(3, function()
        hs.task.new("/bin/bash", nil, {SCRIPT}):start()
      end)
    end
  end):start()

  -- The folder has to exist before it can be watched.
  hs.execute(string.format("/bin/mkdir -p '%s'", STATE_DIR))
  self.statusWatcher = hs.pathwatcher.new(STATE_DIR, function()
    if not self.timer and hs.fs.attributes(STATUS) then
      render()
      self.timer = hs.timer.doEvery(0.5, render)
    end
  end):start()

  return self
end

--- VidCopy:stop()
--- Method
--- Stops watching and hides the progress box. A copy already running continues.
function obj:stop()
  if self.usbWatcher then self.usbWatcher:stop(); self.usbWatcher = nil end
  if self.statusWatcher then self.statusWatcher:stop(); self.statusWatcher = nil end
  hidePanel()
  return self
end

return obj
