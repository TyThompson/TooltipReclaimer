-- Names the addon behind each line of a tooltip.
--
-- AddLine, AddDoubleLine, and the line fontstrings' SetText are hooked, and
-- the calling file is read from debugstack. Lines drawn by the client are
-- "Game" and stay hidden unless /ttr game is on. The labels are a separate
-- frame, redrawn when those lines change rather than on every frame.
-- Detected addon hooks are listed under Options with the file they came from.

local ADDON = ...
local SELF = "TooltipReclaimer"
local MAX_LINES = 200

-- Hot-path globals as upvalues (Lua 5.1 GETGLOBAL is a hash lookup).
local _G = _G
local type = type
local pairs = pairs
local ipairs = ipairs
local next = next
local select = select
local pcall = pcall
local tostring = tostring
local print = print
local GetTime = GetTime
local debugstack = debugstack
local hooksecurefunc = hooksecurefunc
local CreateFrame = CreateFrame
local UIParent = UIParent
local IsShiftKeyDown = IsShiftKeyDown
local IsControlKeyDown = IsControlKeyDown
local IsAltKeyDown = IsAltKeyDown
local floor = math.floor
local max = math.max
local min = math.min
local abs = math.abs
local format = string.format
local tconcat = table.concat
local tsort = table.sort
local secretCheck = issecretvalue

-- One account-wide choice. NONE shows labels all the time.
local MODIFIER_CHOICES = { "NONE", "SHIFT", "CTRL", "ALT" }
local MODIFIER_LABELS = { NONE = "None", SHIFT = "Shift", CTRL = "Ctrl", ALT = "Alt" }

local function CanonicalModifier(value)
    if type(value) ~= "string" then return nil end
    value = value:upper()
    if value == "CONTROL" then value = "CTRL" end
    if MODIFIER_LABELS[value] then return value end
end

local db = {
    enabled = true,
    showGame = false,
    showFile = true,
    labelModifier = "NONE",
    seen = {},
}

local sourceOf = setmetatable({}, { __mode = "k" })
local tracked = {}
local visible = {}
local visibleCount = 0
-- SetText stamps a fontstring with the frame time so AddLine can see that it
-- already recorded the caller, without treating an older write as fresh.
local justWrote = setmetatable({}, { __mode = "k" })
local sizeOf = setmetatable({}, { __mode = "k" })
local hookedMethods = setmetatable({}, { __mode = "k" })
local hookedFonts = setmetatable({}, { __mode = "k" })
local overlays = {}
local errorOnce
local refreshing = false
local driver
local offscreen = setmetatable({}, { __mode = "k" })

local Remember
local QueueRefresh
local AssignSource
local ReadText

local function Say(msg)
    print("|cff6ec6ffTooltip Reclaimer|r  " .. msg)
end

local function LoadDB()
    local saved = TooltipReclaimerDB
    if type(saved) ~= "table" then
        saved = {}
        TooltipReclaimerDB = saved
    end
    if saved.enabled == nil then saved.enabled = true end
    if saved.showGame == nil then saved.showGame = false end
    -- File names start on. This table is account-wide, so turning them off
    -- turns them off for every character.
    if saved.showFile == nil then saved.showFile = true end
    -- labelModifier lives in this account-wide table (SavedVariables, not
    -- per character). Older builds stored a checkbox (requireModifier) plus
    -- modifierKey. The key applied only while that checkbox was on, so an
    -- off checkbox becomes None. An active Shift, Ctrl, or Alt is kept.
    -- This addon never wrote a per-character saved table.
    local chosen = CanonicalModifier(saved.labelModifier)
    if not chosen then
        if saved.requireModifier then
            chosen = CanonicalModifier(saved.modifierKey)
            if not chosen or chosen == "NONE" then chosen = "SHIFT" end
        else
            chosen = "NONE"
        end
    end
    saved.labelModifier = chosen
    saved.requireModifier = nil
    saved.modifierKey = nil
    if type(saved.seen) ~= "table" then saved.seen = {} end
    -- Drop leftover filter data from older versions.
    saved.hidden = nil
    for name, value in pairs(saved.seen) do
        if type(value) ~= "table" then saved.seen[name] = {} end
    end
    db = saved
end

-- NONE shows labels all the time. Otherwise that key must be held (same
-- idea as the client's hold-Shift item compare).
local function ModifierHeld()
    local key = db.labelModifier
    if key == "CTRL" then
        return IsControlKeyDown and IsControlKeyDown() and true or false
    end
    if key == "ALT" then
        return IsAltKeyDown and IsAltKeyDown() and true or false
    end
    if key == "SHIFT" then
        return IsShiftKeyDown and IsShiftKeyDown() and true or false
    end
    return true
end

local function ModifierKeyLabel()
    return MODIFIER_LABELS[db.labelModifier] or "None"
end

local function IsClient(addon)
    return addon == "Game"
        or addon == "Blizzard"
        or addon:sub(1, 9) == "Blizzard_"
end

local function IsPlayer(addon)
    return addon and not IsClient(addon)
end

-- Midnight tooltips hand back secret values. type() still says "string" or
-- "number", and a comparison raises once this addon has tainted the execution.
-- debugstack does this when the call stack itself is secret.
local function IsSecret(value)
    if not secretCheck then return false end
    local ok, secret = pcall(secretCheck, value)
    return ok and secret and true or false
end

local function PlainNumber(value)
    if type(value) ~= "number" or IsSecret(value) then return nil end
    return value
end

local function Metric(obj, method)
    if type(obj) ~= "table" or type(obj[method]) ~= "function" then return nil end
    local ok, value = pcall(obj[method], obj)
    if not ok then return nil end
    return PlainNumber(value)
end

local function Flag(obj, method)
    if type(obj) ~= "table" or type(obj[method]) ~= "function" then return nil end
    local ok, value = pcall(obj[method], obj)
    if not ok or IsSecret(value) then return nil end
    return value
end

-- Hoisted pcall targets so secret-safe compares do not allocate a closure.
local function IsEmptyString(value)
    return value == ""
end

local function SizeEqual(slot, width, height)
    return slot[1] == width and slot[2] == height
end

local function SizeWrite(slot, width, height)
    slot[1], slot[2] = width, height
end

local onAddonSeen
local seenRefreshQueued

local function FlushSeen()
    seenRefreshQueued = false
    if onAddonSeen then onAddonSeen() end
end

local function SourceFile(detail)
    if type(detail) ~= "string" or detail == "" then return nil end
    return detail:match("^(.*):%d+$") or detail
end

local function FileLabel(addon)
    local files = type(db.seen) == "table" and db.seen[addon]
    if type(files) ~= "table" then return "" end
    local list = {}
    for file, on in pairs(files) do
        if on and type(file) == "string" then
            list[#list + 1] = file
        end
    end
    tsort(list)
    return tconcat(list, ",  ")
end

local function NoteSeen(addon, detail)
    if not IsPlayer(addon) then return end
    if type(db.seen) ~= "table" then db.seen = {} end
    local files = db.seen[addon]
    local first = type(files) ~= "table"
    if first then
        files = {}
        db.seen[addon] = files
    end
    local file = SourceFile(detail)
    local added = file and not files[file]
    if added then files[file] = true end
    if not first and not added then return end
    if not onAddonSeen or seenRefreshQueued then return end
    seenRefreshQueued = true
    if C_Timer and C_Timer.After then
        C_Timer.After(0, FlushSeen)
    else
        FlushSeen()
    end
end

local function HSV(h, s, v)
    local c = v * s
    local hp = h / 60
    local x = c * (1 - abs(hp % 2 - 1))
    local m = v - c
    local r, g, b = 0, 0, 0
    if hp < 1 then r, g, b = c, x, 0
    elseif hp < 2 then r, g, b = x, c, 0
    elseif hp < 3 then r, g, b = 0, c, x
    elseif hp < 4 then r, g, b = 0, x, c
    elseif hp < 5 then r, g, b = x, 0, c
    else r, g, b = c, 0, x
    end
    return r + m, g + m, b + m
end

local function Color(addon)
    if IsClient(addon) then return 0.67, 0.67, 0.67 end
    local hash = 0
    for i = 1, #addon do
        hash = (hash * 33 + addon:byte(i)) % 997
    end
    return HSV(hash % 360, 0.55, 1)
end

local colored = {}

local function Colored(addon)
    local cached = colored[addon]
    if cached then return cached end
    local r, g, b = Color(addon)
    cached = format("|cff%02x%02x%02x%s|r",
        floor(r * 255 + 0.5),
        floor(g * 255 + 0.5),
        floor(b * 255 + 0.5),
        addon)
    colored[addon] = cached
    return cached
end

-- Closest addon frame in the stack. Blizzard frames are kept only as a fallback
-- so a line the client drew is "Game", while a line an addon asked AddLine to
-- draw is named for that addon even though FrameXML sits between them.
--
-- The near slice is enough for almost every addon. The far slice runs only
-- when that slice had no player addon, so a client line does not format a
-- 40-frame stack and an addon line usually formats about a dozen.
local STACK_NEAR, STACK_FAR = 12, 24

local function StackSlice(start, count)
    if type(debugstack) ~= "function" then return nil end
    local ok, stack = pcall(debugstack, start, count, 0)
    -- A secret stack raises on `==` and on every string op. Check first, and
    -- if a compare still raises, treat the stack as unreadable. That was
    -- erroring on every tooltip write once debugstack started returning secrets.
    if not ok or IsSecret(stack) or type(stack) ~= "string" then return nil end
    local plain, empty = pcall(IsEmptyString, stack)
    if not plain or empty then return nil end
    return stack
end

local function ParseStack(stack, blizz, blizzDetail)
    local seen = 0
    for line in stack:gmatch("[^\r\n]+") do
        seen = seen + 1
        if not line:find(SELF, 1, true)
            and (line:find("ddOns", 1, true) or line:find("ddons", 1, true)) then
            local name = line:match("[Aa]dd[Oo]ns[/\\]+([^/\\:\"%]]+)")
            if name and name ~= SELF then
                local file, num = line:match("([^/\\:\"%]]+%.lua)%D+(%d+)")
                if not file then
                    file, num = line:match("([^/\\:\"%]]+%.xml)%D+(%d+)")
                end
                local detail = file and num and (file .. ":" .. num) or nil
                if not IsClient(name) then
                    return name, detail, blizz, blizzDetail, seen
                elseif not blizz then
                    blizz, blizzDetail = name, detail
                end
            end
        end
    end
    return nil, nil, blizz, blizzDetail, seen
end

-- nil means the stack could not be read. Callers leave the previous source
-- alone: a secret stack is not evidence the line came from the client.
local function Caller()
    if not db.enabled then return "Game" end
    local stack = StackSlice(2, STACK_NEAR)
    if not stack then return end
    local name, detail, blizz, blizzDetail, seen = ParseStack(stack)
    if name then return name, detail end
    -- Fewer lines than we asked for means the stack ended. A client line
    -- usually ends here, so it never pays for a second walk.
    if (seen or 0) >= STACK_NEAR then
        local deeper = StackSlice(2 + STACK_NEAR, STACK_FAR)
        if deeper then
            name, detail, blizz, blizzDetail = ParseStack(deeper, blizz, blizzDetail)
            if name then return name, detail end
        end
    end
    if blizz then return blizz, blizzDetail end
    return "Game"
end

local function Now()
    return GetTime and GetTime() or 0
end

local function FontString(tooltip, side, index)
    local key = side .. index
    local fs = tooltip[key]
    if fs then return fs end
    local name = tooltip.GetName and tooltip:GetName()
    if name then return _G[name .. key] end
end

local function ForEachLine(tooltip, fn)
    for i = 1, MAX_LINES do
        local left = FontString(tooltip, "TextLeft", i)
        local right = FontString(tooltip, "TextRight", i)
        if not left and not right then return end
        fn(i, left, right)
    end
end

-- Spacer lines are real fontstrings (" ", a color code, a texture) with enough
-- width to pass a pixel check. Labeling them puts a name in the gap and makes
-- the column look shifted off the text.
local function HasVisibleText(fs)
    if type(fs.GetText) ~= "function" then return true end
    local ok, text = pcall(fs.GetText, fs)
    if not ok or IsSecret(text) or type(text) ~= "string" then return true end
    if text == "" then return false end
    -- Plain lines skip the markup strip (no '|' and no NBSP).
    if not text:find("|", 1, true) and not text:find("\194\160", 1, true) then
        return text:find("%S") ~= nil
    end
    text = text:gsub("|[cC]%x%x%x%x%x%x%x%x", ""):gsub("|[rR]", "")
    text = text:gsub("|[nN]", ""):gsub("|T.-|t", ""):gsub("|A.-|a", "")
    text = text:gsub("\194\160", "")
    return text:find("%S") ~= nil
end

local function Shown(fs)
    if not fs then return false end
    local shown = Flag(fs, "IsShown")
    if shown == nil or shown == false then return false end
    if not HasVisibleText(fs) then return false end
    local width = Metric(fs, "GetStringWidth")
    if not width then return true end
    return width > 1
end

local function CenterOf(fs)
    local top = Metric(fs, "GetTop")
    local bottom = Metric(fs, "GetBottom")
    if not top or not bottom then return nil end
    return (top + bottom) / 2, top - bottom
end

-- Remember the function hooksecurefunc left behind. Comparing against the
-- original would see a new wrapper every time and stack another hook per call.
local function HookMethod(tooltip, method, handler)
    local fn = tooltip[method]
    if type(fn) ~= "function" or not hooksecurefunc then return end
    local state = hookedMethods[tooltip]
    if not state then
        state = {}
        hookedMethods[tooltip] = state
    end
    if state[method] == fn then return end
    hooksecurefunc(tooltip, method, handler)
    state[method] = tooltip[method]
end

local function OnFontStringWrite(self, tooltip)
    if not db.enabled then return end
    local addon, detail = Caller()
    -- Leave justWrote unset when the stack is secret so AddLine can
    -- try again from its own frame. A secret stack is not "Game",
    -- and rewriting health must not refresh or replace the source.
    if not addon then return end
    justWrote[self] = Now()
    if not AssignSource(self, addon, detail, ReadText(self), false) then return end
    QueueRefresh(tooltip)
end

local function HookFontString(fs, tooltip)
    if not fs or not hooksecurefunc then return end
    local state = hookedFonts[fs]
    if state and state.SetText == fs.SetText and state.SetFormattedText == fs.SetFormattedText then
        return
    end
    if not tooltip and fs.GetParent then
        local ok, parent = pcall(fs.GetParent, fs)
        if ok and type(parent) == "table" then tooltip = parent end
    end
    -- One shared handler per fontstring, closed over tooltip once at install.
    local function written(self)
        OnFontStringWrite(self, tooltip)
    end
    local function hook(method)
        local fn = fs[method]
        if type(fn) ~= "function" then return end
        local hooked = hookedFonts[fs]
        if not hooked then
            hooked = {}
            hookedFonts[fs] = hooked
        end
        if hooked[method] == fn then return end
        hooksecurefunc(fs, method, written)
        hooked[method] = fs[method]
    end
    hook("SetText")
    hook("SetFormattedText")
end

ReadText = function(fs)
    if type(fs) ~= "table" or type(fs.GetText) ~= "function" then return nil end
    local ok, text = pcall(fs.GetText, fs)
    if not ok or IsSecret(text) or type(text) ~= "string" then return nil end
    return text
end

local function LineCount(text)
    local n, i = 1, 1
    while true do
        local nl = text:find("\n", i, true)
        local bar = text:find("|n", i, true)
        local barN = text:find("|N", i, true)
        local pos, len
        if nl and (not bar or nl < bar) and (not barN or nl < barN) then
            pos, len = nl, 1
        elseif bar and (not barN or bar < barN) then
            pos, len = bar, 2
        elseif barN then
            pos, len = barN, 2
        else
            break
        end
        n = n + 1
        i = pos + len
    end
    return n
end

-- The text an addon joined onto a line someone else already wrote, after a
-- newline. NodeSight does this so "Gathered with Mining" shares the game's
-- "Crafting Reagent" fontstring.
local function Appended(prev, text)
    if type(prev) ~= "string" or type(text) ~= "string" then return nil end
    if #text <= #prev or text:sub(1, #prev) ~= prev then return nil end
    local rest = text:sub(#prev + 1)
    if rest:sub(1, 1) == "\n" then return rest:sub(2) end
    local lead = rest:sub(1, 2)
    if lead == "|n" or lead == "|N" then return rest:sub(3) end
    return nil
end

local function SameParts(a, b)
    if not a or not b or #a ~= #b then return false end
    for i = 1, #a do
        if a[i].addon ~= b[i].addon or a[i].detail ~= b[i].detail or a[i].n ~= b[i].n then
            return false
        end
    end
    return true
end

-- Reuse part records across AssignSource rewrites to cut GC on tooltip rebuilds.
local partPool, partPoolN = {}, 0
local partsBuf = {}

local function AcquirePart(addon, detail, n)
    local part
    if partPoolN > 0 then
        part = partPool[partPoolN]
        partPool[partPoolN] = nil
        partPoolN = partPoolN - 1
    else
        part = {}
    end
    part.addon = addon
    part.detail = detail
    part.n = n
    return part
end

local function ReleaseParts(parts)
    if not parts then return end
    for i = 1, #parts do
        local part = parts[i]
        parts[i] = nil
        part.addon, part.detail, part.n = nil, nil, nil
        partPoolN = partPoolN + 1
        partPool[partPoolN] = part
    end
end

local function CopyParts(src)
    local n = #src
    for i = 1, n do
        local part = src[i]
        partsBuf[i] = AcquirePart(part.addon, part.detail, part.n)
    end
    for i = n + 1, #partsBuf do
        partsBuf[i] = nil
    end
    return partsBuf, n
end

-- True when the label text or which line it sits on changed.
-- upgradeOnly fills a line AddLine created before its fontstring was hooked.
-- A later SetText (upgradeOnly false) is the real writer and replaces it.
AssignSource = function(fs, addon, detail, text, upgradeOnly)
    if not fs or not addon then return false end
    local prev = sourceOf[fs]
    local usable = type(text) == "string" and text or nil
    if upgradeOnly and prev and (IsPlayer(prev.addon) or not IsPlayer(addon)) then
        if usable and not prev.text then prev.text = usable end
        return false
    end
    -- Can't see the new text. Leave a line that already holds more than one
    -- source alone; replacing it would put one name back in the gap.
    if not usable and prev and prev.parts
        and (#prev.parts > 1 or (prev.parts[1].n or 1) > 1) then
        return false
    end
    -- Setting the same string again must not collapse a split line back into
    -- one source. Tooltip rebuilds repeat the append.
    if prev and usable and prev.text == usable and prev.addon == addon and prev.detail == detail then
        return false
    end

    local parts
    if prev and usable and type(prev.text) == "string" then
        local rest = Appended(prev.text, usable)
        if rest then
            if prev.parts then
                CopyParts(prev.parts)
            else
                partsBuf[1] = AcquirePart(prev.addon, prev.detail, LineCount(prev.text))
                for i = 2, #partsBuf do partsBuf[i] = nil end
            end
            parts = {}
            for i = 1, #partsBuf do
                parts[i] = partsBuf[i]
                partsBuf[i] = nil
            end
            local added = LineCount(rest)
            local last = parts[#parts]
            if last and last.addon == addon and last.detail == detail then
                last.n = (last.n or 1) + added
            else
                parts[#parts + 1] = AcquirePart(addon, detail, added)
            end
        end
    end
    if not parts then
        local n = usable and LineCount(usable) or 1
        -- Same addon, one line, new words (health, auras). Keep the label.
        if prev and prev.addon == addon and prev.detail == detail and n == 1
            and prev.parts and #prev.parts == 1 and (prev.parts[1].n or 1) == 1 then
            if usable then prev.text = usable end
            return false
        end
        parts = { AcquirePart(addon, detail, n) }
    end

    local multi = #parts > 1 or (parts[1].n or 1) > 1
    local changed = not prev or prev.addon ~= addon or prev.detail ~= detail
        or not SameParts(prev.parts, parts)
        or (multi and usable and prev.text ~= usable)
    if not changed then
        if usable then prev.text = usable end
        ReleaseParts(parts)
        return false
    end
    NoteSeen(addon, detail)
    if prev then
        ReleaseParts(prev.parts)
        prev.addon = addon
        prev.detail = detail
        prev.text = usable or prev.text or nil
        prev.parts = parts
    else
        sourceOf[fs] = {
            addon = addon,
            detail = detail,
            text = usable,
            parts = parts,
        }
    end
    return true
end

Remember = function(fs, addon, detail, upgradeOnly, tooltip)
    if not fs or not addon then return end
    HookFontString(fs, tooltip)
    AssignSource(fs, addon, detail, ReadText(fs), upgradeOnly)
end

local OnAdded, ClearSources
local methodHandlers = setmetatable({}, { __mode = "k" })

local function Handlers(tooltip)
    local handlers = methodHandlers[tooltip]
    if handlers then return handlers end
    handlers = {
        added = function(self) OnAdded(self, false) end,
        addedDouble = function(self) OnAdded(self, true) end,
    }
    methodHandlers[tooltip] = handlers
    return handlers
end

local function InstallHooks(tooltip)
    local handlers = Handlers(tooltip)
    HookMethod(tooltip, "AddLine", handlers.added)
    HookMethod(tooltip, "AddDoubleLine", handlers.addedDouble)
    HookMethod(tooltip, "ClearLines", ClearSources)
    local count = PlainNumber(select(2, pcall(tooltip.NumLines, tooltip)))
    if not count then
        ForEachLine(tooltip, function(_, left, right)
            HookFontString(left, tooltip)
            HookFontString(right, tooltip)
        end)
        return
    end
    for i = 1, count do
        HookFontString(FontString(tooltip, "TextLeft", i), tooltip)
        HookFontString(FontString(tooltip, "TextRight", i), tooltip)
    end
end

-- True when this fontstring's SetText hook already named the line during the
-- AddLine that is running now. GetTime is stable for the whole frame, and the
-- stamp is cleared so a later AddLine cannot reuse it.
local function FreshWrite(fs, now)
    if not fs then return false end
    local stamp = justWrote[fs]
    justWrote[fs] = nil
    return stamp ~= nil and stamp == now
end

OnAdded = function(tooltip, isDouble)
    local count = PlainNumber(select(2, pcall(tooltip.NumLines, tooltip)))
    if not count or count < 1 then return end
    local left = FontString(tooltip, "TextLeft", count)
    local right = isDouble and FontString(tooltip, "TextRight", count) or nil
    if not db.enabled then
        HookFontString(left, tooltip)
        HookFontString(right, tooltip)
        if left then justWrote[left] = nil end
        if right then justWrote[right] = nil end
        return
    end
    local now = Now()
    local leftFresh = FreshWrite(left, now)
    local rightFresh = not right or FreshWrite(right, now)
    if not (leftFresh and rightFresh) then
        local addon, detail = Caller()
        if addon then
            Remember(left, addon, detail, true, tooltip)
            if right then Remember(right, addon, detail, true, tooltip) end
        end
    end
    QueueRefresh(tooltip)
end

ClearSources = function(tooltip)
    ForEachLine(tooltip, function(_, left, right)
        if left then
            local src = sourceOf[left]
            if src then ReleaseParts(src.parts) end
            sourceOf[left] = nil
            justWrote[left] = nil
        end
        if right then
            local src = sourceOf[right]
            if src then ReleaseParts(src.parts) end
            sourceOf[right] = nil
            justWrote[right] = nil
        end
    end)
    QueueRefresh(tooltip)
end

local function IsGameTooltip(frame)
    if type(frame) ~= "table" or tracked[frame] then return false end
    if frame.IsForbidden then
        local ok, forbidden = pcall(frame.IsForbidden, frame)
        if ok and forbidden then return false end
    end
    if not frame.GetObjectType then return false end
    local ok, kind = pcall(frame.GetObjectType, frame)
    return ok and kind == "GameTooltip"
end

local function OnScreen(tooltip)
    local alpha = Metric(tooltip, "GetAlpha")
    if alpha and alpha < 0.05 then return false end
    local left, right = Metric(tooltip, "GetLeft"), Metric(tooltip, "GetRight")
    local top, bottom = Metric(tooltip, "GetTop"), Metric(tooltip, "GetBottom")
    if not (left and right and top and bottom) then return true end
    local uiRight = Metric(UIParent, "GetRight") or 0
    local uiTop = Metric(UIParent, "GetTop") or 0
    if right < 0 or bottom > uiTop or left > uiRight or top < 0 then return false end
    if left < -2000 or bottom < -2000 then return false end
    return true
end

-- Reused so a tooltip rebuild does not allocate a table per line.
local collectBuf = {}

local function Collect(left, right, includeGame)
    local n = 0
    local function add(fs)
        if not Shown(fs) then return end
        local src = sourceOf[fs]
        local addon = src and src.addon or "Game"
        if not includeGame and IsClient(addon) then return end
        local detail = src and src.detail
        local last = n > 0 and collectBuf[n]
        if last and last.addon == addon and last.detail == detail then return end
        n = n + 1
        local slot = collectBuf[n]
        if not slot then
            slot = {}
            collectBuf[n] = slot
        end
        slot.addon = addon
        slot.detail = detail
    end
    add(left)
    add(right)
    for i = n + 1, #collectBuf do
        collectBuf[i] = nil
    end
    return collectBuf
end

-- One label per source that shares a fontstring, sitting on the first visual
-- line of that source. A single line returns 0 and the caller keeps the
-- centered box, which is the same point. Word wrap and an appended newline
-- (NodeSight under "Crafting Reagent") would otherwise put the name in the gap.
local slotBuf = {}

local function VisualLines(fs, logical)
    local n = Metric(fs, "GetNumLines")
    if n and n > 1 then return n end
    if logical and logical > 1 then return logical end
    return 1
end

local function LineSlots(fs)
    local src = sourceOf[fs]
    local parts = src and src.parts
    local logical = 0
    if parts then
        for i = 1, #parts do
            logical = logical + (parts[i].n or 1)
        end
    end
    local count = VisualLines(fs, logical)
    if not ((parts and #parts > 1) or count > 1) then return 0 end
    local top = Metric(fs, "GetTop")
    local bottom = Metric(fs, "GetBottom")
    if not top or not bottom or top <= bottom then return 0 end
    local lineH = (top - bottom) / count
    local n = 0
    local function put(addon, detail, index)
        n = n + 1
        local slot = slotBuf[n]
        if not slot then
            slot = {}
            slotBuf[n] = slot
        end
        slot.addon = addon
        slot.detail = detail
        slot.mid = top - (index + 0.5) * lineH
        slot.height = lineH
    end
    if parts and (#parts > 1 or (parts[1] and (parts[1].n or 1) > 1)) then
        local index = 0
        for i = 1, #parts do
            if index >= count then break end
            local part = parts[i]
            put(part.addon, part.detail, index)
            index = index + (part.n or 1)
        end
    else
        put(src and src.addon or "Game", src and src.detail, 0)
    end
    for i = n + 1, #slotBuf do
        slotBuf[i] = nil
    end
    return n
end

local function LeadSource(fs)
    if not Shown(fs) then return nil end
    local src = sourceOf[fs]
    local part = src and src.parts and src.parts[1]
    if part then return part.addon, part.detail end
    return src and src.addon or "Game", src and src.detail
end

local function FillPair(a, aDetail, b, bDetail, includeGame)
    local n = 0
    local function add(addon, detail)
        if not addon then return end
        if not includeGame and IsClient(addon) then return end
        local last = n > 0 and collectBuf[n]
        if last and last.addon == addon and last.detail == detail then return end
        n = n + 1
        local slot = collectBuf[n]
        if not slot then
            slot = {}
            collectBuf[n] = slot
        end
        slot.addon = addon
        slot.detail = detail
    end
    add(a, aDetail)
    add(b, bDetail)
    for i = n + 1, #collectBuf do
        collectBuf[i] = nil
    end
    return n
end

local formatNames, formatDetails = {}, {}

local function FormatSources(sources, withFile)
    local names, details = formatNames, formatDetails
    local nn, nd = 0, 0
    for i = 1, #sources do
        local src = sources[i]
        nn = nn + 1
        names[nn] = Colored(src.addon)
        if src.detail then
            nd = nd + 1
            details[nd] = src.detail
        end
    end
    for i = nn + 1, #names do names[i] = nil end
    for i = nd + 1, #details do details[i] = nil end
    local text = tconcat(names, "  |cff777777/|r  ")
    if withFile and nd > 0 then
        text = text .. "  |cff9a9a9a" .. tconcat(details, " / ") .. "|r"
    end
    return text
end

local function MakeOverlay(tooltip)
    local overlay = CreateFrame("Frame", nil, UIParent)
    overlay:SetFrameStrata("TOOLTIP")
    overlay:EnableMouse(false)
    overlay.rows = {}

    local border = overlay:CreateTexture(nil, "BACKGROUND")
    border:SetPoint("TOPLEFT", -1, 1)
    border:SetPoint("BOTTOMRIGHT", 1, -1)
    border:SetTexture("Interface\\Buttons\\WHITE8X8")
    border:SetVertexColor(0.18, 0.18, 0.18, 0.95)

    local fill = overlay:CreateTexture(nil, "BORDER")
    fill:SetAllPoints()
    fill:SetTexture("Interface\\Buttons\\WHITE8X8")
    fill:SetVertexColor(0.04, 0.04, 0.04, 0.92)

    overlay:Hide()
    overlays[tooltip] = overlay
    return overlay
end

-- Pin the name to the edge that touches the tooltip. On the right of the
-- tooltip the text grows away from it. On the left it is the same edge,
-- flipped, so the name still ends against the tooltip. Justification alone
-- leaves a row on the font's left default after the text has been drawn.
local function AlignRow(row, justify)
    if not row or not justify then return end
    local text = row.text
    text:ClearAllPoints()
    text:SetJustifyH(justify)
    text:SetJustifyV("MIDDLE")
    if justify == "RIGHT" then
        text:SetPoint("RIGHT", row, "RIGHT", 0, 0)
    else
        text:SetPoint("LEFT", row, "LEFT", 0, 0)
    end
    row.justified = justify
    if row.cachedText and row.alignText ~= justify then
        text:SetText(row.cachedText)
        row.alignText = justify
    end
end

local function Row(overlay, index)
    local row = overlay.rows[index]
    if row then return row end
    row = CreateFrame("Frame", nil, overlay)
    row:EnableMouse(false)
    row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    if row.text.SetWordWrap then row.text:SetWordWrap(false) end
    row.text:SetShadowColor(0, 0, 0, 1)
    row.text:SetShadowOffset(1, -1)
    row.text:SetJustifyV("MIDDLE")
    if overlay.justified then
        AlignRow(row, overlay.justified)
    end
    overlay.rows[index] = row
    return row
end

local function SideBlocked(tooltip, width, direction)
    local tipLeft, tipRight = Metric(tooltip, "GetLeft"), Metric(tooltip, "GetRight")
    if not tipLeft or not tipRight then return false end
    for _, other in pairs(visible) do
        if other ~= tooltip and Flag(other, "IsShown") then
            local left, right = Metric(other, "GetLeft"), Metric(other, "GetRight")
            if left and right then
                if direction == "right" and left >= tipRight - 8 and left < tipRight + width + 12 then
                    return true
                end
                if direction == "left" and right <= tipLeft + 8 and right > tipLeft - width - 12 then
                    return true
                end
            end
        end
    end
    return false
end

local function ShouldPlaceRight(tooltip, width)
    local uiRight = Metric(UIParent, "GetRight") or 0
    local tipRight = Metric(tooltip, "GetRight")
    local tipLeft = Metric(tooltip, "GetLeft")
    if not tipRight or not tipLeft then return true end
    local need = width + 10
    local rightFree = (uiRight - tipRight) >= need and not SideBlocked(tooltip, width, "right")
    if rightFree then return true end
    local leftFree = tipLeft >= need and not SideBlocked(tooltip, width, "left")
    if leftFree then return false end
    return (uiRight - tipRight) >= tipLeft
end

local function ApplyPlacement(tooltip, overlay, placeRight)
    local y = overlay.relY or 0
    if overlay.placeRight ~= placeRight or overlay.relYApplied ~= y then
        overlay.placeRight = placeRight
        overlay.relYApplied = y
        overlay:ClearAllPoints()
        if placeRight then
            overlay:SetPoint("TOPLEFT", tooltip, "TOPRIGHT", 4, y)
        else
            overlay:SetPoint("TOPRIGHT", tooltip, "TOPLEFT", -4, y)
        end
    end
    local justify = placeRight and "LEFT" or "RIGHT"
    overlay.justified = justify
    for i = 1, overlay.shownRows or 0 do
        AlignRow(overlay.rows[i], justify)
    end
end

local function VisitLines(tooltip, fn)
    local count = PlainNumber(select(2, pcall(tooltip.NumLines, tooltip)))
    if not count then
        ForEachLine(tooltip, fn)
        return
    end
    for i = 1, count do
        fn(i, FontString(tooltip, "TextLeft", i), FontString(tooltip, "TextRight", i))
    end
end

local entryBuf = {}

local function AcceptSample(overlay, sig, textChanged, count)
    local trusted = overlay.seenSig == sig
    overlay.seenSig = sig
    if not trusted then
        overlay.pendingConfirm = nil
        overlay.recheck = true
        if textChanged or not overlay:IsShown() or overlay.shownRows ~= count then
            overlay.appliedSig = nil
            overlay:Hide()
        end
        return false
    end
    if overlay.pendingConfirm and not textChanged and overlay:IsShown()
        and overlay.appliedSig == sig and overlay.shownRows == count then
        overlay.pendingConfirm = nil
        return false
    end
    return true
end

local sigParts = {}

local function EntrySig(count)
    for i = 1, count do
        local entry = entryBuf[i]
        sigParts[i] = tostring(entry.rel) .. "/" .. tostring(entry.height) .. "/" .. (entry.text or "")
    end
    for i = count + 1, #sigParts do
        sigParts[i] = nil
    end
    return tconcat(sigParts, "\n")
end

local function Refresh(tooltip)
    local overlay = overlays[tooltip]
    if not db.enabled or not Flag(tooltip, "IsShown") then
        if overlay then
            overlay:Hide()
            overlay.seenSig = nil
            overlay.appliedSig = nil
            overlay.pendingConfirm = nil
        end
        return
    end
    if not ModifierHeld() then
        if overlay then
            overlay:Hide()
            overlay.seenSig = nil
            overlay.appliedSig = nil
            overlay.pendingConfirm = nil
        end
        return
    end
    if not OnScreen(tooltip) then
        offscreen[tooltip] = true
        if overlay then
            overlay:Hide()
            overlay.seenSig = nil
            overlay.pendingConfirm = nil
        end
        return
    end
    offscreen[tooltip] = nil

    local tipTop = Metric(tooltip, "GetTop")
    if not tipTop then
        if overlay then
            overlay:Hide()
            overlay.seenSig = nil
            overlay.pendingConfirm = nil
        end
        return
    end

    overlay = overlay or MakeOverlay(tooltip)

    local n = 0
    local maxWidth = 40
    local textChanged = false
    local function Push(sources, mid, height)
        if not mid then return end
        n = n + 1
        local row = Row(overlay, n)
        local text = FormatSources(sources, db.showFile)
        local width = row.cachedWidth
        if row.cachedText ~= text then
            textChanged = true
            row.text:SetText(text)
            row.cachedText = text
            width = Metric(row.text, "GetStringWidth") or 0
            row.cachedWidth = width
        end
        width = width or 0
        if width > maxWidth then maxWidth = width end
        local entry = entryBuf[n]
        if not entry then
            entry = {}
            entryBuf[n] = entry
        end
        -- Screen position moves with the cursor. The distance from the
        -- tooltip top does not, so a moving tooltip can keep its anchors.
        entry.mid = mid
        entry.rel = floor((mid - tipTop) * 2 + 0.5) / 2
        entry.height = floor((height or 12) * 2 + 0.5) / 2
        entry.text = text
    end
    VisitLines(tooltip, function(_, left, right)
        local slots, side = 0, nil
        if Shown(left) then
            slots = LineSlots(left)
            if slots > 0 then side = left end
        end
        if slots < 1 and Shown(right) then
            slots = LineSlots(right)
            if slots > 0 then side = right end
        end
        if slots > 0 then
            local other = side == left and right or left
            local oAddon, oDetail = LeadSource(other)
            for i = 1, slots do
                local slot = slotBuf[i]
                local extra, extraDetail
                if i == 1 then
                    extra, extraDetail = oAddon, oDetail
                end
                if FillPair(slot.addon, slot.detail, extra, extraDetail, db.showGame) > 0 then
                    Push(collectBuf, slot.mid, slot.height)
                end
            end
            return
        end
        local anchor = Shown(left) and left or (Shown(right) and right or nil)
        if not anchor then return end
        local sources = Collect(left, right, db.showGame)
        if #sources == 0 then return end
        local mid, height = CenterOf(anchor)
        Push(sources, mid, height)
    end)

    if n == 0 then
        overlay.shownRows = 0
        overlay.appliedSig = nil
        overlay.seenSig = nil
        overlay.pendingConfirm = nil
        overlay:Hide()
        return
    end

    -- Line rects update a frame after the text, and a fast hover reads them
    -- while the tooltip is still the previous item. Two identical samples
    -- mean the layout has caught up. Until then keep the last good column,
    -- or hide it when the labels themselves changed, so a shifted column
    -- cannot stick for the rest of the hover.
    local sig = EntrySig(n)
    if not AcceptSample(overlay, sig, textChanged, n) then return end

    local padX, padY = 6, 3
    local width = maxWidth + padX * 2

    local topEdge, botEdge
    for i = 1, n do
        local entry = entryBuf[i]
        local half = max(entry.height, 12) / 2
        local top = entry.mid + half
        local bot = entry.mid - half
        topEdge = topEdge and max(topEdge, top) or top
        botEdge = botEdge and min(botEdge, bot) or bot
    end

    local level = (Metric(tooltip, "GetFrameLevel") or 0) + 20
    if level > 65535 then level = 65535 end
    if overlay.cachedStrata ~= "TOOLTIP" then
        overlay:SetFrameStrata("TOOLTIP")
        overlay.cachedStrata = "TOOLTIP"
    end
    if overlay.cachedLevel ~= level then
        overlay:SetFrameLevel(level)
        overlay.cachedLevel = level
    end
    if overlay.cachedWidth ~= width then
        overlay:SetWidth(width)
        overlay.cachedWidth = width
    end
    local boxH = (topEdge - botEdge) + padY * 2
    if overlay.cachedHeight ~= boxH then
        overlay:SetHeight(boxH)
        overlay.cachedHeight = boxH
    end

    local overlayTop = topEdge + padY
    for i = 1, n do
        local entry = entryBuf[i]
        local row = overlay.rows[i]
        local rowH = max(entry.height or 12, 12)
        local rowTop = entry.mid + rowH / 2
        local yOff = rowTop - overlayTop
        local same = row.rel == entry.rel and row.lastH == entry.height
            and row.lastRowH == rowH and row.lastYOff == yOff
            and row.lastPadX == padX
        row.rel = entry.rel
        row.lastH = entry.height
        row.lastRowH = rowH
        row.lastYOff = yOff
        row.lastPadX = padX
        if not same then
            row:SetHeight(rowH)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", overlay, "TOPLEFT", padX, yOff)
            row:SetPoint("TOPRIGHT", overlay, "TOPRIGHT", -padX, yOff)
        end
        row:Show()
    end
    overlay.shownRows = n
    for i = n + 1, #overlay.rows do
        overlay.rows[i]:Hide()
    end

    overlay.relY = overlayTop - tipTop
    overlay.placeWidth = width
    overlay.appliedSig = sig
    overlay.pendingConfirm = true
    overlay.recheck = true
    ApplyPlacement(tooltip, overlay, ShouldPlaceRight(tooltip, width))
    overlay:Show()
end

local function SafeRefresh(tooltip)
    refreshing = true
    local ok, err = pcall(Refresh, tooltip)
    refreshing = false
    if not ok and not errorOnce then
        errorOnce = true
        Say("|cffff8888couldn't draw labels:|r " .. tostring(err))
    end
end

local function Reposition(tooltip)
    if not db.enabled or not Flag(tooltip, "IsShown") then return end
    if not ModifierHeld() then
        local overlay = overlays[tooltip]
        if overlay and overlay:IsShown() then overlay:Hide() end
        return
    end
    local overlay = overlays[tooltip]
    if not OnScreen(tooltip) then
        offscreen[tooltip] = true
        if overlay and overlay:IsShown() then overlay:Hide() end
        return
    end
    if offscreen[tooltip] then
        offscreen[tooltip] = nil
        QueueRefresh(tooltip)
        return
    end
    if not overlay or not overlay:IsShown() or not overlay.placeWidth then return end
    local placeRight = ShouldPlaceRight(tooltip, overlay.placeWidth)
    if placeRight == overlay.placeRight then return end
    ApplyPlacement(tooltip, overlay, placeRight)
end

-- The overlay is anchored to the tooltip, so it follows the cursor without
-- being rebuilt. GetTop is still the previous tooltip until the next frame,
-- so a hover that lands in this frame is drawn on the one after. Which side
-- the column sits on is checked on a short timer, only while a tooltip is
-- on screen.
local PLACE_EVERY = 0.1
local hold, ready = {}, {}
local wave = {}

local function Pending()
    return next(hold) ~= nil or next(ready) ~= nil
end

local function Watch(tooltip, on)
    if on then
        if visible[tooltip] then return end
        visible[tooltip] = true
        visibleCount = visibleCount + 1
    else
        if not visible[tooltip] then return end
        visible[tooltip] = nil
        visibleCount = visibleCount - 1
    end
    if visibleCount > 0 or Pending() then
        driver:Show()
    end
end

-- hold waits out the rest of this frame. OnUpdate moves it to ready, and the
-- next OnUpdate draws it. A tooltip that changes again this frame stays in
-- hold, so the draw uses the layout from after the last change.
local function Schedule(tooltip)
    if not db.enabled or not tooltip or hold[tooltip] then return end
    if not tracked[tooltip] then return end
    if not Flag(tooltip, "IsShown") then return end
    hold[tooltip] = true
    driver:Show()
end

QueueRefresh = function(tooltip)
    if refreshing then return end
    Schedule(tooltip)
end

local function FinishRefresh(tooltip)
    SafeRefresh(tooltip)
    local overlay = overlays[tooltip]
    if overlay and overlay.recheck then
        overlay.recheck = nil
        Schedule(tooltip)
    end
end

local function Take(set)
    local n = 0
    for tooltip in pairs(set) do
        n = n + 1
        wave[n] = tooltip
    end
    for i = 1, n do
        set[wave[i]] = nil
    end
    return n
end

driver = CreateFrame("Frame")
driver:Hide()
driver.placeIn = PLACE_EVERY
driver:SetScript("OnUpdate", function(self, elapsed)
    local n = Take(ready)
    for i = 1, n do
        local tooltip = wave[i]
        wave[i] = nil
        if not hold[tooltip] then
            FinishRefresh(tooltip)
        end
    end
    n = Take(hold)
    for i = 1, n do
        local tooltip = wave[i]
        wave[i] = nil
        ready[tooltip] = true
    end

    if visibleCount == 0 then
        if not Pending() then self:Hide() end
        return
    end

    self.placeIn = self.placeIn - elapsed
    if self.placeIn > 0 then return end
    self.placeIn = PLACE_EVERY
    for tooltip in pairs(visible) do
        if not hold[tooltip] and not ready[tooltip] then
            Reposition(tooltip)
        end
    end
end)

local function RefreshShown()
    for tooltip in pairs(tracked) do
        if db.enabled and Flag(tooltip, "IsShown") then
            Watch(tooltip, true)
            FinishRefresh(tooltip)
        else
            Watch(tooltip, false)
            local overlay = overlays[tooltip]
            if overlay then overlay:Hide() end
        end
    end
end

local function Track(tooltip)
    if not IsGameTooltip(tooltip) then return end
    tracked[tooltip] = tooltip
    local ok, err = pcall(function()
        InstallHooks(tooltip)
        tooltip:HookScript("OnShow", function(self)
            if not db.enabled then return end
            Watch(self, true)
            QueueRefresh(self)
        end)
        tooltip:HookScript("OnHide", function(self)
            Watch(self, false)
            local overlay = overlays[self]
            if overlay then
                overlay:Hide()
                overlay.appliedSig = nil
                overlay.seenSig = nil
                overlay.pendingConfirm = nil
                overlay.recheck = nil
            end
        end)
        tooltip:HookScript("OnSizeChanged", function(self, width, height)
            if refreshing or not db.enabled then return end
            local slot = sizeOf[self]
            if slot then
                local okSame, equal = pcall(SizeEqual, slot, width, height)
                if okSame and equal then return end
            else
                slot = {}
                sizeOf[self] = slot
            end
            pcall(SizeWrite, slot, width, height)
            QueueRefresh(self)
        end)
        if db.enabled and Flag(tooltip, "IsShown") then
            Watch(tooltip, true)
            QueueRefresh(tooltip)
        end
    end)
    if not ok and not errorOnce then
        errorOnce = true
        Say("|cffff8888couldn't watch a tooltip:|r " .. tostring(err))
    end
end

local function ScanChildren(frame, depth)
    if type(frame) ~= "table" or depth > 2 then return end
    if frame.IsForbidden then
        local ok, forbidden = pcall(frame.IsForbidden, frame)
        if ok and forbidden then return end
    end
    if IsGameTooltip(frame) then Track(frame) end
    if not frame.GetChildren then return end
    local ok, children = pcall(function() return { frame:GetChildren() } end)
    if not ok or type(children) ~= "table" then return end
    for _, child in ipairs(children) do
        ScanChildren(child, depth + 1)
    end
end

local function ScanGlobals()
    local names = {
        "GameTooltip", "ItemRefTooltip",
        "ShoppingTooltip1", "ShoppingTooltip2", "ShoppingTooltip3",
        "WorldMapTooltip", "WorldMapCompareTooltip1", "WorldMapCompareTooltip2",
        "EmbeddedItemTooltip", "SmallTextTooltip",
    }
    for _, name in ipairs(names) do
        if IsGameTooltip(_G[name]) then Track(_G[name]) end
    end
    if type(EmbeddedItemTooltip) == "table" and IsGameTooltip(EmbeddedItemTooltip.Tooltip) then
        Track(EmbeddedItemTooltip.Tooltip)
    end
    if type(GameTooltip) == "table" and type(GameTooltip.shoppingTooltips) == "table" then
        for _, tip in ipairs(GameTooltip.shoppingTooltips) do
            if IsGameTooltip(tip) then Track(tip) end
        end
    end
    for key, value in pairs(_G) do
        if type(key) == "string" and type(value) == "table" and key:find("Tooltip") then
            if IsGameTooltip(value) then Track(value) end
        end
    end
    if UIParent then ScanChildren(UIParent, 0) end
end

local function Dump(tooltip)
    if not tooltip or not Flag(tooltip, "IsShown") then
        Say("Hover something first, then run /ttr list.")
        return
    end
    local any = false
    ForEachLine(tooltip, function(i, left, right)
        if not Shown(left) and not Shown(right) then return end
        any = true
        local sources = Collect(left, right, true)
        if #sources == 0 then
            Say(i .. "  " .. Colored("Game"))
        else
            Say(i .. "  " .. FormatSources(sources, true))
        end
    end)
    if not any then Say("That tooltip has no text lines.") end
end

local function Status()
    local modifier
    local key = db.labelModifier
    if key == "SHIFT" or key == "CTRL" or key == "ALT" then
        modifier = "hold " .. ModifierKeyLabel()
    else
        modifier = "always"
    end
    Say(format("%s. Client lines %s. File names %s. Labels %s.",
        db.enabled and "|cff7dffa0on|r" or "|cffff8888off|r",
        db.showGame and "shown" or "hidden",
        db.showFile and "shown" or "hidden",
        modifier))
end

local function Help()
    Say("|cffdddddd/ttr|r  toggle the labels")
    Say("|cffdddddd/ttr options|r  open the options menu")
    Say("|cffdddddd/ttr game|r  also name lines that come from the game client")
    Say("|cffdddddd/ttr file|r  toggle the file and line that wrote each one")
    Say("|cffdddddd/ttr list|r  print sources for the tooltip under the cursor")
end

-- Canvas options, same registration path and Waypoint-style chrome as TyGear.
local InterfaceOptions_AddCategory = InterfaceOptions_AddCategory or function(frame)
    frame.OnCommit = frame.okay
    frame.OnDefault = frame.default
    frame.OnRefresh = frame.refresh
    if frame.parent then
        local category = Settings.GetCategory(frame.parent)
        return Settings.RegisterCanvasLayoutSubcategory(category, frame, frame.name)
    end
    local category = Settings.RegisterCanvasLayoutCategory(frame, frame.name, frame.name)
    Settings.RegisterAddOnCategory(category)
    return category
end

local optionChecks = {}
local modifierRadios = {}
local optionsCategory, optionsPanel

local function SyncModifierRadios()
    local key = db.labelModifier
    if key ~= "SHIFT" and key ~= "CTRL" and key ~= "ALT" then
        key = "NONE"
    end
    for name, radio in pairs(modifierRadios) do
        if radio and radio.SetChecked then
            radio:SetChecked(name == key)
        end
    end
end

local function SetOption(key, value)
    db[key] = value and true or false
    local check = optionChecks[key]
    if check and check.SetChecked then
        check:SetChecked(db[key])
    end
    RefreshShown()
end

local function SetLabelModifier(key)
    if key ~= "SHIFT" and key ~= "CTRL" and key ~= "ALT" then
        key = "NONE"
    end
    db.labelModifier = key
    SyncModifierRadios()
    RefreshShown()
end

local function ApplySectionBlockBackdrop(frame)
    frame:SetBackdrop({
        bgFile = "Interface/ChatFrame/ChatFrameBackground",
        edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    frame:SetBackdropColor(0.11, 0.11, 0.12, 0.92)
    frame:SetBackdropBorderColor(0.48, 0.48, 0.48, 0.95)
end

local function HookBlockRowHoverChild(row, frame)
    local highlight = row and row.ttrHoverHighlight
    if not highlight or not frame or not frame.HookScript then return end
    frame:HookScript("OnEnter", function()
        highlight:Show()
    end)
    frame:HookScript("OnLeave", function()
        if row:IsMouseOver() then return end
        highlight:Hide()
    end)
end

local function AttachBlockRowHover(row, ...)
    local highlight = row:CreateTexture(nil, "BACKGROUND")
    highlight:SetPoint("TOPLEFT", 1, -1)
    highlight:SetPoint("BOTTOMRIGHT", -1, 1)
    if highlight.SetColorTexture then
        highlight:SetColorTexture(1, 1, 1, 0.12)
    else
        highlight:SetTexture("Interface\\Buttons\\WHITE8X8")
        highlight:SetVertexColor(1, 1, 1, 0.12)
    end
    highlight:Hide()
    row.ttrHoverHighlight = highlight

    row:EnableMouse(true)
    row:HookScript("OnEnter", function() highlight:Show() end)
    row:HookScript("OnLeave", function()
        if row:IsMouseOver() then return end
        highlight:Hide()
    end)
    for i = 1, select("#", ...) do
        HookBlockRowHoverChild(row, select(i, ...))
    end
end

local function CreateInfoButton(parent, title, description)
    local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
    btn:SetSize(18, 18)
    btn:EnableMouse(true)
    btn:SetBackdrop({
        bgFile = "Interface/ChatFrame/ChatFrameBackground",
        edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
        tile = true, tileSize = 8, edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 },
    })
    btn:SetBackdropColor(0.12, 0.12, 0.14, 0.95)
    btn:SetBackdropBorderColor(0.55, 0.55, 0.55, 0.95)

    local mark = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    mark:SetPoint("CENTER", 0, 0)
    mark:SetText("i")

    btn:SetScript("OnEnter", function(self)
        self:SetBackdropBorderColor(0.85, 0.75, 0.35, 1)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(title, NORMAL_FONT_COLOR.r, NORMAL_FONT_COLOR.g, NORMAL_FONT_COLOR.b, true)
        if description and description ~= "" then
            GameTooltip:AddLine(description, HIGHLIGHT_FONT_COLOR.r, HIGHLIGHT_FONT_COLOR.g, HIGHLIGHT_FONT_COLOR.b, true)
        end
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function(self)
        self:SetBackdropBorderColor(0.55, 0.55, 0.55, 0.95)
        GameTooltip:Hide()
    end)
    return btn
end

local function NewBlockSettingRow(parent, key, label, description)
    local row = CreateFrame("Frame", nil, parent)
    row:SetSize(500, 28)

    local check = CreateFrame("CheckButton", "TooltipReclaimer" .. key .. "CheckButton", row, "InterfaceOptionsCheckButtonTemplate")
    check:SetPoint("RIGHT", row, "RIGHT", -2, 0)
    local templateText = _G[check:GetName() .. "Text"]
    if templateText then
        templateText:SetText("")
        templateText:Hide()
    end
    check:SetHitRectInsets(0, 0, 0, 0)
    check:SetChecked(db[key] and true or false)
    check:SetScript("OnClick", function(self)
        local tick = self:GetChecked()
        SetOption(key, tick and true or false)
        if tick then
            PlaySound(SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON)
        else
            PlaySound(SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_OFF)
        end
    end)
    optionChecks[key] = check

    local info
    if description and description ~= "" then
        info = CreateInfoButton(row, label, description)
    end

    local title = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    title:SetText(label)

    if info then
        info:SetPoint("RIGHT", check, "LEFT", -6, 0)
        title:SetPoint("LEFT", 4, 0)
        title:SetPoint("RIGHT", info, "LEFT", -8, 0)
    else
        title:SetPoint("LEFT", 4, 0)
        title:SetPoint("RIGHT", check, "LEFT", -14, 0)
    end

    AttachBlockRowHover(row, check, info)
    row:SetScript("OnMouseUp", function(_, button)
        if button and button ~= "LeftButton" then return end
        if not check:IsEnabled() then return end
        if check.IsMouseOver and check:IsMouseOver() then return end
        if info and info.IsMouseOver and info:IsMouseOver() then return end
        check:Click()
    end)

    return row
end

local function NewLabelModifierRow(parent)
    local row = CreateFrame("Frame", nil, parent)
    row:SetSize(500, 28)

    local title = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    title:SetText("Hold modifier to show labels")
    title:SetPoint("LEFT", 4, 0)

    local info = CreateInfoButton(row, "Hold modifier to show labels",
        "Show source labels only while this key is held. None shows them all the time.")

    local hoverKids = { info }
    -- Right edge to right edge. Wide enough for the label plus a 16px radio
    -- without crowding the question on a normal options page.
    local CHOICE_SPAN = 64
    local leftmost
    local count = #MODIFIER_CHOICES
    for i = count, 1, -1 do
        local key = MODIFIER_CHOICES[i]
        local fromRight = count - i
        local radio = CreateFrame("CheckButton",
            "TooltipReclaimerLabelModifier" .. key,
            row, "UIRadioButtonTemplate")
        local templateText = _G[radio:GetName() .. "Text"] or radio.Text
        if templateText then
            templateText:SetText("")
            templateText:Hide()
        end
        radio:SetChecked(db.labelModifier == key)
        radio:SetScript("OnClick", function(self)
            -- Clicking the selected radio unchecks it. One option stays on.
            if self.GetChecked and not self:GetChecked() then
                self:SetChecked(true)
            end
            SetLabelModifier(key)
            PlaySound(SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON)
        end)
        modifierRadios[key] = radio

        local label = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
        label:SetText(MODIFIER_LABELS[key])
        label:SetJustifyH("RIGHT")

        radio:SetPoint("RIGHT", row, "RIGHT", -2 - fromRight * CHOICE_SPAN, 0)
        label:SetPoint("RIGHT", radio, "LEFT", -2, 0)
        -- Cover the word as well as the circle. Stop short of the info
        -- button, which sits 10px left of the leftmost label.
        local labelWidth = label.GetStringWidth and label:GetStringWidth() or 0
        if not labelWidth or labelWidth < 8 then labelWidth = 36 end
        radio:SetHitRectInsets(-(labelWidth + 4), 0, -6, -6)
        hoverKids[#hoverKids + 1] = radio
        leftmost = label
    end

    info:SetPoint("RIGHT", leftmost, "LEFT", -10, 0)
    title:SetPoint("RIGHT", info, "LEFT", -8, 0)

    AttachBlockRowHover(row, unpack(hoverKids))
    return row
end

local function NewAddonRow(parent, addon)
    local row = CreateFrame("Frame", nil, parent)
    row:SetSize(500, 28)
    row.addon = addon

    local title = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    title:SetText(Colored(addon))
    row.title = title

    local file = row:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    file:SetJustifyH("LEFT")
    file:SetJustifyV("TOP")
    file:SetWordWrap(true)
    file:SetTextColor(0.62, 0.62, 0.62)
    row.file = file

    function row:Reflow()
        local text = FileLabel(self.addon)
        self.title:ClearAllPoints()
        self.file:ClearAllPoints()
        if text == "" then
            self.file:SetText("")
            self.file:Hide()
            self.title:SetPoint("LEFT", 4, 0)
            self.title:SetPoint("RIGHT", -4, 0)
            self:SetHeight(28)
            return
        end
        self.file:Show()
        self.file:SetText(text)
        self.title:SetPoint("TOPLEFT", 4, -5)
        self.title:SetPoint("TOPRIGHT", -4, -5)
        self.file:SetPoint("TOPLEFT", self.title, "BOTTOMLEFT", 0, -1)
        self.file:SetPoint("RIGHT", -4, 0)
        local height = Metric(self.file, "GetStringHeight") or 12
        self:SetHeight(max(40, 8 + 16 + height))
    end
    row:Reflow()
    AttachBlockRowHover(row)

    return row
end

-- BigWigs Packager replaces these on a version tag. An unpackaged checkout
-- still has the @...@ token, which is not a build you can match. The date
-- baked here is only for that checkout; a packaged zip uses X-Last-Updated.
local SOURCE_UPDATED = "11-30-2026"

local function AddonMeta(field)
    local function read(fn, name)
        if type(fn) ~= "function" or type(name) ~= "string" then return end
        local ok, value = pcall(fn, name, field)
        if not ok or type(value) ~= "string" then return end
        if value == "" or value:sub(1, 1) == "@" then return end
        return value
    end
    local fromCatalog = C_AddOns and C_AddOns.GetAddOnMetadata
    return read(fromCatalog, ADDON)
        or read(fromCatalog, SELF)
        or read(GetAddOnMetadata, ADDON)
        or read(GetAddOnMetadata, SELF)
end

local function UpdatedDate(raw)
    if type(raw) ~= "string" then return nil end
    local year, month, day = raw:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    if not year then return nil end
    return month .. "-" .. day .. "-" .. year
end

local function VersionLine()
    local version = AddonMeta("Version") or "dev"
    local updated = UpdatedDate(AddonMeta("X-Last-Updated")) or SOURCE_UPDATED
    return "Version " .. version .. "  |  " .. updated
end

local function RegisterOptions()
    if not (_G.InterfaceOptions_AddCategory
        or (Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory)) then
        return
    end

    local PAGE_PAD, BLOCK_PAD, BLOCK_ROW_GAP = 12, 12, 6
    local BLOCK_INSET, RIGHT_MARGIN = 8, 36

    local panel = CreateFrame("Frame", "TooltipReclaimerOptionsMenu")
    panel:SetWidth(1)
    panel:SetHeight(1)

    local scroll = CreateFrame("ScrollFrame", "TooltipReclaimerOptionsScrollFrame", nil, "UIPanelScrollFrameTemplate")
    scroll.name = "TooltipReclaimer"
    scroll:SetScrollChild(panel)

    local scrollBar = scroll.ScrollBar or _G[scroll:GetName() .. "ScrollBar"]
    if scrollBar then
        local function anchorBar()
            scrollBar:ClearAllPoints()
            scrollBar:SetWidth(18)
            scrollBar:SetPoint("TOPLEFT", scroll, "TOPRIGHT", -28, -18)
            scrollBar:SetPoint("BOTTOMLEFT", scroll, "BOTTOMRIGHT", -28, 18)
        end
        anchorBar()
        scroll:HookScript("OnShow", anchorBar)
        scroll:HookScript("OnSizeChanged", anchorBar)
    end

    local version = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    version:SetPoint("TOPRIGHT", -8, -12)
    version:SetJustifyH("RIGHT")
    version:SetWordWrap(false)
    version:SetTextColor(0.62, 0.62, 0.62)
    version:SetText(VersionLine())

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 8, -8)
    title:SetPoint("RIGHT", version, "LEFT", -12, 0)
    title:SetJustifyH("LEFT")
    title:SetWordWrap(false)
    title:SetText("TooltipReclaimer")

    local credit = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    credit:SetPoint("TOPLEFT", 8, -28)
    credit:SetJustifyH("LEFT")
    credit:SetText("Names the addon that added each tooltip line.")

    local container = CreateFrame("Frame", "TooltipReclaimerOptionsContainer", panel, "BackdropTemplate")
    container:SetBackdrop({
        bgFile = "Interface/ChatFrame/ChatFrameBackground",
        edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
        tile = true, tileSize = 16, edgeSize = 14,
        insets = { left = 4, right = 4, top = 4, bottom = 4 },
    })
    container:SetBackdropColor(0.1, 0.1, 0.1, 0.3)
    container:SetBackdropBorderColor(0.5, 0.5, 0.5)
    container:SetPoint("TOPLEFT", panel, "TOPLEFT", 8, -46)

    local page = CreateFrame("Frame", nil, container)
    page:SetPoint("TOPLEFT", container, "TOPLEFT", PAGE_PAD, -PAGE_PAD)
    page:SetPoint("TOPRIGHT", container, "TOPRIGHT", -PAGE_PAD, -PAGE_PAD)

    local header = CreateFrame("Frame", nil, page)
    header:SetSize(400, 20)
    header:SetPoint("TOPLEFT", page, "TOPLEFT", 0, 0)
    local headerText = header:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    headerText:SetPoint("BOTTOMLEFT", 4, 2)
    headerText:SetText("Labels")

    local block = CreateFrame("Frame", nil, page, "BackdropTemplate")
    ApplySectionBlockBackdrop(block)
    block:SetPoint("TOPLEFT", header, "BOTTOMLEFT", BLOCK_INSET, -6)

    local rows = {
        NewBlockSettingRow(block, "enabled", "Show source labels",
            "Name the addon that added each tooltip line. Labels sit beside the tooltip."),
        NewBlockSettingRow(block, "showGame", "Show client lines",
            "Also label lines drawn by the game client (shown as Game / Blizzard)."),
        NewBlockSettingRow(block, "showFile", "Show file names",
            "Append the Lua/XML file and line that wrote each labeled source."),
        NewLabelModifierRow(block),
    }

    local SECTION_GAP = 18
    local addonRows, addonOrder = {}, {}

    local addonHeader = CreateFrame("Frame", nil, page)
    addonHeader:SetSize(400, 20)
    local addonHeaderText = addonHeader:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    addonHeaderText:SetPoint("BOTTOMLEFT", 4, 2)
    addonHeaderText:SetText("Detected addon hooks")
    local addonInfo = CreateInfoButton(addonHeader, "Detected addon hooks",
        "Addons that have written a tooltip line, and the file the hook came from.")
    addonInfo:SetPoint("LEFT", addonHeaderText, "RIGHT", 6, 0)

    local addonBlock = CreateFrame("Frame", nil, page, "BackdropTemplate")
    ApplySectionBlockBackdrop(addonBlock)

    local empty = CreateFrame("Frame", nil, addonBlock)
    empty:SetHeight(36)
    local emptyText = empty:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    emptyText:SetPoint("LEFT", 4, 0)
    emptyText:SetPoint("RIGHT", -4, 0)
    emptyText:SetJustifyH("LEFT")
    emptyText:SetJustifyV("MIDDLE")
    emptyText:SetWordWrap(true)
    emptyText:SetTextColor(0.62, 0.62, 0.62)
    emptyText:SetText("None yet. Hover a tooltip and the hooks that write to it show up here.")

    local function SyncAddonRows()
        local names = {}
        if type(db.seen) == "table" then
            for name in pairs(db.seen) do
                if type(name) == "string" and IsPlayer(name) then
                    names[#names + 1] = name
                end
            end
        end
        tsort(names, function(a, b)
            local al, bl = a:lower(), b:lower()
            if al == bl then return a < b end
            return al < bl
        end)
        addonOrder = names
        for _, name in ipairs(names) do
            local row = addonRows[name]
            if not row then
                row = NewAddonRow(addonBlock, name)
                addonRows[name] = row
            else
                row:Reflow()
            end
        end
    end

    local function Layout()
        local width = max((scroll:GetWidth() or 0) - RIGHT_MARGIN, 1)
        panel:SetWidth(width + 8)
        local inner = max(width - PAGE_PAD * 2 - BLOCK_INSET, 1)
        local blockWidth = max(inner - BLOCK_INSET, 1)
        block:SetWidth(blockWidth)
        addonBlock:SetWidth(blockWidth)

        local y = BLOCK_PAD
        for i, row in ipairs(rows) do
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", block, "TOPLEFT", BLOCK_PAD, -y)
            row:SetPoint("TOPRIGHT", block, "TOPRIGHT", -BLOCK_PAD, -y)
            y = y + (row:GetHeight() or 28) + (i < #rows and BLOCK_ROW_GAP or 0)
        end
        block:SetHeight(y + BLOCK_PAD)

        addonHeader:ClearAllPoints()
        addonHeader:SetPoint("TOPLEFT", block, "BOTTOMLEFT", -BLOCK_INSET, -SECTION_GAP)
        addonBlock:ClearAllPoints()
        addonBlock:SetPoint("TOPLEFT", addonHeader, "BOTTOMLEFT", BLOCK_INSET, -6)

        local ay = BLOCK_PAD
        if #addonOrder == 0 then
            empty:Show()
            empty:ClearAllPoints()
            empty:SetPoint("TOPLEFT", addonBlock, "TOPLEFT", BLOCK_PAD, -ay)
            empty:SetPoint("TOPRIGHT", addonBlock, "TOPRIGHT", -BLOCK_PAD, -ay)
            ay = ay + (empty:GetHeight() or 36)
        else
            empty:Hide()
            for i, name in ipairs(addonOrder) do
                local row = addonRows[name]
                row:Show()
                row:SetWidth(max(addonBlock:GetWidth() - BLOCK_PAD * 2, 1))
                row:Reflow()
                row:ClearAllPoints()
                row:SetPoint("TOPLEFT", addonBlock, "TOPLEFT", BLOCK_PAD, -ay)
                row:SetPoint("TOPRIGHT", addonBlock, "TOPRIGHT", -BLOCK_PAD, -ay)
                ay = ay + (row:GetHeight() or 28) + (i < #addonOrder and BLOCK_ROW_GAP or 0)
            end
        end
        addonBlock:SetHeight(ay + BLOCK_PAD)

        local pageHeight = 20 + 6 + block:GetHeight()
            + SECTION_GAP + 20 + 6 + addonBlock:GetHeight()
            + PAGE_PAD
        page:SetHeight(pageHeight)
        container:SetWidth(width)
        container:SetHeight(pageHeight + PAGE_PAD)
        panel:SetHeight(46 + container:GetHeight() + 16)
    end

    local function RefreshChecks()
        for key, check in pairs(optionChecks) do
            check:SetChecked(db[key] and true or false)
        end
        SyncModifierRadios()
    end

    onAddonSeen = function()
        SyncAddonRows()
        Layout()
    end
    SyncAddonRows()

    scroll:HookScript("OnShow", function()
        RefreshChecks()
        Layout()
    end)
    scroll:HookScript("OnSizeChanged", Layout)
    panel:HookScript("OnShow", function()
        RefreshChecks()
        Layout()
    end)

    optionsPanel = scroll
    optionsCategory = InterfaceOptions_AddCategory(scroll)
    Layout()
end

local function CategoryID()
    if optionsCategory and optionsCategory.GetID then
        local ok, id = pcall(optionsCategory.GetID, optionsCategory)
        if ok and id then return id end
    end
    if not (SettingsPanel and SettingsPanel.GetAllCategories and optionsPanel) then return end
    local ok, categories = pcall(SettingsPanel.GetAllCategories, SettingsPanel)
    if not ok or type(categories) ~= "table" then return end
    for _, category in pairs(categories) do
        if category.name == optionsPanel.name and category.GetID then
            local idOk, id = pcall(category.GetID, category)
            if idOk and id then return id end
        end
    end
end

local function OpenOptions()
    if InCombatLockdown and InCombatLockdown() then
        Say("The options menu can't be opened in combat.")
        return
    end
    if not optionsPanel then
        Say("Options aren't ready yet.")
        return
    end
    if Settings and Settings.OpenToCategory then
        local id = CategoryID()
        if id and pcall(Settings.OpenToCategory, id) then return end
        if optionsPanel.name and pcall(Settings.OpenToCategory, optionsPanel.name) then return end
    end
    if InterfaceOptionsFrame_OpenToCategory then
        -- The first call only selects the category on some clients.
        InterfaceOptionsFrame_OpenToCategory(optionsPanel)
        InterfaceOptionsFrame_OpenToCategory(optionsPanel)
        return
    end
    Say("Open |cffddddddEsc > Options > AddOns > TooltipReclaimer|r.")
end

SLASH_TOOLTIPRECLAIMER1 = "/ttr"
SLASH_TOOLTIPRECLAIMER2 = "/tooltipreclaimer"
SlashCmdList.TOOLTIPRECLAIMER = function(msg)
    LoadDB()
    msg = (msg or ""):lower():match("^%s*(.-)%s*$") or ""
    if msg == "" or msg == "toggle" then
        SetOption("enabled", not db.enabled)
        Status()
    elseif msg == "on" then
        SetOption("enabled", true)
        Status()
    elseif msg == "off" then
        SetOption("enabled", false)
        Status()
    elseif msg == "options" or msg == "option" or msg == "config" then
        OpenOptions()
        return
    elseif msg == "game" then
        SetOption("showGame", not db.showGame)
        Status()
    elseif msg == "file" then
        SetOption("showFile", not db.showFile)
        Status()
    elseif msg == "list" or msg == "dump" or msg == "where" then
        Dump(GameTooltip)
        return
    elseif msg == "status" then
        Status()
        return
    else
        Help()
        return
    end
end

local catchQueued, pendingTips = false, {}
local childrenBuf = {}

-- Pack GetChildren() varargs into a reused buffer (no `{...}` table).
local function PackChildren(...)
    local count = select("#", ...)
    for i = 1, count do
        childrenBuf[i] = select(i, ...)
    end
    for i = count + 1, #childrenBuf do
        childrenBuf[i] = nil
    end
    return count
end

local function ChildrenOf(frame)
    return PackChildren(frame:GetChildren())
end

local function CatchNewTooltips()
    catchQueued = false
    local batch = pendingTips
    pendingTips = {}
    for i = 1, #batch do
        local item = batch[i]
        local name, parent = item[1], item[2]
        if type(name) == "string" and IsGameTooltip(_G[name]) then
            Track(_G[name])
        end
        if type(parent) == "string" then parent = _G[parent] end
        if type(parent) == "table" and parent.GetChildren then
            local ok, count = pcall(ChildrenOf, parent)
            if ok and type(count) == "number" then
                for c = 1, count do
                    local child = childrenBuf[c]
                    if IsGameTooltip(child) then Track(child) end
                end
            end
        end
    end
end

if hooksecurefunc then
    hooksecurefunc("CreateFrame", function(kind, name, parent)
        if kind ~= "GameTooltip" then return end
        pendingTips[#pendingTips + 1] = { name, parent }
        if catchQueued then return end
        catchQueued = true
        if C_Timer and C_Timer.After then
            C_Timer.After(0, CatchNewTooltips)
        else
            CatchNewTooltips()
        end
    end)
end

local function RefreshVisibleLabels()
    if not db.enabled or visibleCount == 0 then return end
    if not ModifierHeld() then
        for tooltip in pairs(visible) do
            local overlay = overlays[tooltip]
            if overlay then
                overlay:Hide()
                overlay.seenSig = nil
                overlay.appliedSig = nil
                overlay.pendingConfirm = nil
            end
        end
        return
    end
    for tooltip in pairs(visible) do
        QueueRefresh(tooltip)
    end
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_LOGIN")
events:RegisterEvent("MODIFIER_STATE_CHANGED")
events:SetScript("OnEvent", function(_, event, name)
    if event == "MODIFIER_STATE_CHANGED" then
        local key = db.labelModifier
        if (key ~= "SHIFT" and key ~= "CTRL" and key ~= "ALT") or not db.enabled then return end
        RefreshVisibleLabels()
        return
    end
    if event == "ADDON_LOADED" then
        if name ~= ADDON then return end
        LoadDB()
        RegisterOptions()
        ScanGlobals()
        return
    end
    if event == "PLAYER_LOGIN" then
        LoadDB()
        if db.enabled then
            Say("On. Labels sit beside the tooltip. |cffc7c7c7/ttr options|r opens the menu.")
        end
    end
end)
