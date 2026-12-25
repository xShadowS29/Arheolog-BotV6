script_name("ArheologBot")
script_author("xShady")
script_version("6")

local sampev = require 'samp.events'
local inicfg = require 'inicfg'
local okUI, imgui = pcall(require, 'mimgui')

-- ================= CONFIG (moonloader/config/ArheologBot.ini) =================
local cfg = inicfg.load({
    main = {
        margin      = 0.8,    -- metri in interiorul marginii checkpointului
        clickMin    = 400,
        clickMax    = 800,
        pauseMin    = 1200,
        pauseMax    = 2500,
        stepGap     = 3.9,    -- secunde minime intre 2 click-uri (serverul le ignora daca sunt mai dese)
        maxFails    = 8,      -- cate erori la rand suporta inainte sa se opreasca
        returnHome  = true,
        stopFull    = true,
        maxArt      = 0,
        hideOnStart = true,
        manualWait  = 1.2,
        method      = 1,      -- metoda de miscare (1-4), se schimba singura daca e prea lent
        startX      = 0,      -- punctul de start memorat (se completeaza singur)
        startY      = 0,
        startZ      = 0,
        usePath     = true,   -- foloseste harta obiectelor + A* (false = doar senzorii vechi)
        autoScan    = true,   -- citeste obiectele serverului automat si le salveaza in config/arh_map.txt
        radius      = 0.5,    -- grosimea personajului pentru ocolit obstacole (metri)
        stepH       = 0.6,    -- obiectele mai joase de atat (de la sol) se ignora
        headH       = 1.7,    -- obiectele al caror fund e mai sus de atat (de la sol) se ignora
        turnRate    = 300,    -- viteza de intoarcere, grade/secunda (mai mic = mai natural)
        ignoreModels = '',    -- modele ignorate (fara coliziune), separate prin virgula; vezi /arhignore
        useMap      = true,   -- botul merge DOAR pe verdele din harta desenata (/harta)
        mapMargin   = 0.4,    -- cat de departe de rosu sta botul (metri)
        camFollow   = false,  -- camera urmareste directia de mers
        jumpRun     = false,  -- sare cand alearga drept
        accepted    = false,
        jumpDelay   = 1.0,    -- secunde intre salturi, numarate de la inceputul alergarii
    }
}, 'ArheologBot.ini')
if cfg.main.method < 1 or cfg.main.method > 4 then cfg.main.method = 1 end
cfg.main.jumpDelay = math.max(0.5, cfg.main.jumpDelay)
local function saveCfg() inicfg.save(cfg, 'ArheologBot.ini') end

local METHOD_NAMES = {
    "1: taste W + Space (tinute)",
    "2: taste W + Space (apasari repetate)",
    "3: comanda sprint",
    "4: comanda alergare",
}

-- ================= JURNAL + DEBUG =================
local logPath = getWorkingDirectory() .. "\\arh_bot.log"
local dbgPath = getWorkingDirectory() .. "\\arh_debug.txt"
local logLines = {}
local dbgCount = 0

do  -- debug-ul se reia curat la fiecare incarcare a scriptului
    local f = io.open(dbgPath, "w")
    if f then f:write("=== ArheologBot v6 by xShady ===\n"); f:close() end
end

local function dbg(msg)
    dbgCount = dbgCount + 1
    if dbgCount > 15000 then return end
    local f = io.open(dbgPath, "a")
    if f then
        f:write(string.format("%s [%8.2f] %s\n", os.date("%H:%M:%S"), os.clock(), tostring(msg)))
        f:close()
    end
end

local function log(msg)
    local line = os.date("%H:%M:%S") .. "  " .. msg
    table.insert(logLines, line)
    if #logLines > 40 then table.remove(logLines, 1) end
    local f = io.open(logPath, "a")
    if f then f:write(line .. "\n"); f:close() end
    dbg("LOG " .. msg)
end

local function say(t) sampAddChatMessage("{FFB870}[Arh] {FFFFFF}" .. t, -1) end

-- ================= STARE =================
local enabled = false
local home = nil
local startPos = nil          -- punctul de unde se da /work (memorat si in ini)
local statusText = "Oprit"
local stats = { rounds = 0, art = 0 }
local winOpen = nil

local tds = {}            -- [id] = {text=, sel=bool}
local tasks = {}
local unknownTask = nil
local lastCP, lastCPAt = nil, 0
local urmeaza = false
local gotArtifact = false
local notAtStart = false
local alreadyWorking = false
local lastResult, resultStamp, lastAction = nil, 0, nil
local dlgStamp = 0            -- creste cand (re)apare fereastra cu butoane
local lastClickAt = 0
local failStreak = 0
local inv, invMax = 0, 10
local watchChatUntil = 0

local S = { phase = nil, cp = nil, okCount = 0 }   -- cursa memorata: phase nil|'walk'|'steps'|'return'
local drive = { on = false, fwd = -128, sprint = false, jump = 0 }
local moveMethod = cfg.main.method

if (cfg.main.startX ~= 0 or cfg.main.startY ~= 0) then
    startPos = { x = cfg.main.startX, y = cfg.main.startY, z = cfg.main.startZ }
end

local function setStatus(s) statusText = s end

local function clean(s)
    s = tostring(s):gsub("~.-~", ""):gsub("{%x%x%x%x%x%x}", "")
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function rand(a, b)
    a, b = math.floor(math.min(a, b)), math.floor(math.max(a, b))
    return math.random(a, b)
end

local function mapTask(line)
    local l = line:lower()
    if l:find("curata") then return "curata" end
    if l:find("sterge") or l:find("peri") then return "sterge" end
    if l:find("sap") then return "sapa" end
    return nil
end

local VERB = { curatat = "curata", periat = "sterge", sapat = "sapa" }

local function tasksReady()
    for i = 1, 3 do
        if not tasks[i] or tasks[i] == "?" then return false end
    end
    return true
end

local function resetRound()
    tasks = {}; unknownTask = nil
    S.phase = nil; S.cp = nil; S.okCount = 0
    urmeaza = false; gotArtifact = false
end

local function guard(name, f)
    return function(...)
        local ok, e = pcall(f, ...)
        if not ok then dbg("EROARE in " .. name .. ": " .. tostring(e)) end
    end
end

-- ================= EVENIMENTE =================
local function onText(id, text, sel)
    local t = clean(text)
    local e = tds[id] or {}
    e.text = t
    if sel ~= nil then e.sel = sel end
    tds[id] = e

    local tl = t:lower()

    if tl:find("^incercari ramase") then dlgStamp = dlgStamp + 1 end

    if not tl:find("pentru a incepe", 1, true) then
        if tl:find("sapa") or tl:find("sterge") or tl:find("curata") or tl:find("incercari")
            or tl:find("urmeaza") or tl:find("procedura") or tl:find("artefact") or tl:match("^%d %- ") then
            dbg(string.format("TD id=%d '%s' sel=%s", id, t, tostring(e.sel)))
        end
    end

    if tl:find("urmeaza pasii", 1, true) and not urmeaza then
        urmeaza = true
        if lastCP then S.cp = { x = lastCP.x, y = lastCP.y, z = lastCP.z, r = lastCP.r }; S.phase = 'walk' end
        dbg("URMEAZA PASII, cp=" .. (S.cp and string.format("%.1f %.1f r=%.1f", S.cp.x, S.cp.y, S.cp.r or 0) or "nil"))
    end

    local n, rest = t:match("^(%d) %- (.+)$")
    n = tonumber(n)
    if n == 1 then
        tasks = {}; unknownTask = nil
        S.phase = nil; S.cp = nil; S.okCount = 0
        urmeaza = false; gotArtifact = false
        local px, py, pz = getCharCoordinates(PLAYER_PED)
        home = { x = px, y = py, z = pz }
        dbg(string.format("PANOU nou, home=%.1f %.1f", px, py))
        -- memoram punctul de start (il folosim daca serverul zice ca nu suntem la start)
        if not startPos or math.sqrt((px - startPos.x) ^ 2 + (py - startPos.y) ^ 2) > 3 then
            startPos = { x = px, y = py, z = pz }
            cfg.main.startX, cfg.main.startY, cfg.main.startZ = px, py, pz
            saveCfg()
        end
    end
    if n and n >= 2 and n <= 4 then
        local m = mapTask(rest)
        if m then tasks[n - 1] = m else unknownTask = rest; tasks[n - 1] = "?" end
        dbg(string.format("SARCINA %d: '%s' -> %s", n - 1, rest, tostring(m)))
    end
end

sampev.onShowTextDraw = guard("onShowTextDraw", function(id, data)
    -- IMPORTANT: 'selectable' vine ca numar (0/1); in Lua si 0 este "adevarat"
    local s = data.selectable
    onText(id, data.text, (s == true or s == 1))
end)
sampev.onTextDrawSetString = guard("onTextDrawSetString", function(id, text) onText(id, text, nil) end)
sampev.onTextDrawHide = guard("onTextDrawHide", function(id) tds[id] = nil end)

sampev.onSendClickTextDraw = guard("onSendClickTextDraw", function(id)
    local e = tds[id]
    dbg(string.format("CLICK trimis id=%s text='%s' sel=%s", tostring(id), e and e.text or "?", e and tostring(e.sel) or "?"))
end)

local function setCP(x, y, z, r, kind)
    lastCP = { x = x, y = y, z = z, r = r }
    lastCPAt = os.clock()
    dbg(string.format("CHECKPOINT(%s) %.1f %.1f %.1f r=%.1f", kind, x, y, z, r or 0))
end
sampev.onSetCheckpoint = guard("onSetCheckpoint", function(pos, radius) setCP(pos.x, pos.y, pos.z, radius, "normal") end)
sampev.onSetRaceCheckpoint = guard("onSetRaceCheckpoint", function(ctype, pos, nextPos, size) setCP(pos.x, pos.y, pos.z, size, "race") end)
sampev.onDisableCheckpoint = guard("onDisableCheckpoint", function() dbg("CHECKPOINT oprit") end)
sampev.onDisableRaceCheckpoint = guard("onDisableRaceCheckpoint", function() dbg("RACECP oprit") end)

sampev.onServerMessage = guard("onServerMessage", function(color, text)
    local t = clean(text)
    local tl = t:lower()
    if os.clock() < watchChatUntil then log("chat: " .. t:sub(1, 100)) end

    if tl:find("nu esti la locul de unde se incep misiunile", 1, true) then notAtStart = true; dbg("MSG nu esti la start") end
    if tl:find("deja lucrezi", 1, true) then alreadyWorking = true; dbg("MSG deja lucrezi") end

    if tl:find("nu ai urmat pasii corect", 1, true) then
        lastResult = 'bad'; resultStamp = resultStamp + 1
        dbg("MSG pas gresit")
    elseif tl:find("^ai ") and tl:find("corect", 1, true) and not tl:find("recuperat", 1, true) then
        -- "Ai curatat corect artefactul." / "Ai periat corect artefactul." / "Ai sapat artefactul corect."
        -- (la sapat cuvantul 'corect' vine la sfarsit, de aceea vechiul tipar nu il prindea)
        local verb = tl:match("^ai (%a+)")
        lastAction = VERB[verb] or verb
        lastResult = 'ok'; resultStamp = resultStamp + 1
        if tasksReady() and not gotArtifact then S.okCount = S.okCount + 1 end
        dbg("MSG pas corect: '" .. t .. "' actiune=" .. tostring(lastAction) .. " okCount=" .. S.okCount)
    end

    if tl:find("ai recuperat un artefact", 1, true) then
        gotArtifact = true
        S.phase = 'return'
        local a, b = tl:match("inventar: (%d+)/(%d+)")
        if a then inv, invMax = tonumber(a), tonumber(b) end
        dbg("MSG artefact recuperat, inventar " .. tostring(a) .. "/" .. tostring(b))
    end
end)

-- ================= UTILITARE =================
-- butoanele cu textul dat; cele clickabile (sel) primele. Cele ne-clickabile (id-uri vechi reutilizate)
-- sunt folosite doar daca nu exista niciunul clickabil.
local function buttonCandidates(name)
    local sels, others = {}, {}
    for id, e in pairs(tds) do
        if e.text and e.text:lower() == name then
            if e.sel then sels[#sels + 1] = { id = id, sel = true } else others[#others + 1] = { id = id, sel = false } end
        end
    end
    table.sort(sels, function(a, b) return a.id > b.id end)
    table.sort(others, function(a, b) return a.id > b.id end)
    if #sels > 0 then return sels end
    return others
end

local function dialogOpen()
    for _, e in pairs(tds) do
        if e.text and e.text:lower():find("^incercari ramase") then return true end
    end
    return false
end

local function waitFor(cond, timeout)
    local t = os.clock()
    while os.clock() - t < timeout do
        if not enabled then return false end
        if cond() then return true end
        wait(50)
    end
    return false
end

local function stopDrive() drive.on = false; drive.sprint = false; drive.side = 0 end

local function stop(msg)
    if enabled then
        enabled = false
        stopDrive()
        pcall(clearCharTasks, PLAYER_PED)
        setStatus("Oprit")
        say("OPRIT: " .. msg)
        log("OPRIT: " .. msg)
    end
end

-- eroare recuperabila: nu oprim botul, reluam runda; ne oprim doar daca sunt prea multe la rand
local function fail(msg)
    if not enabled then return end
    failStreak = failStreak + 1
    log(string.format("Problema (%d/%d): %s -> reiau runda", failStreak, cfg.main.maxFails, tostring(msg)))
    stopDrive(); pcall(clearCharTasks, PLAYER_PED)
    if failStreak >= cfg.main.maxFails then return stop("prea multe erori la rand: " .. tostring(msg)) end
    resetRound()
    setStatus("Recuperare dupa eroare")
    waitFor(function() return false end, rand(1500, 3000) / 1000)
end

local function userInput()
    if sampIsChatInputActive() or sampIsDialogActive() then return false end
    return isKeyDown(0x57) or isKeyDown(0x41) or isKeyDown(0x53) or isKeyDown(0x44)
end

local function headingTo(px, py, tx, ty)
    local h = math.deg(math.atan2(-(tx - px), ty - py))
    if h < 0 then h = h + 360 end
    return h
end
local function angDiff(a, b) return (a - b + 540) % 360 - 180 end
local function clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

-- ================= SENZORI DE OBSTACOLE =================
-- Trimitem "raze" (linii de vedere) in fata personajului. Daca drumul spre tinta e blocat
-- (perete, stanca, masina, groapa), alegem imediat directia libera cea mai apropiata de tinta.
local LOOK_STEPS = { 1.2, 2.4, 4.0 }
local LOOK = 4.0
local OFFS = { 0, 22, -22, 45, -45, 70, -70, 100, -100, 135, -135 }

local function hitLine(x1, y1, z1, x2, y2, z2)
    local ok, hit = pcall(processLineOfSight, x1, y1, z1, x2, y2, z2, true, true, false, true, false, false, false, false)
    return (ok and hit) and true or false
end

local function probeBlocked(px, py, pz, h, dist)
    local hr = math.rad(h)
    local x2, y2 = px - math.sin(hr) * dist, py + math.cos(hr) * dist
    local z2 = pz
    local okg, g1, g2 = pcall(getGroundZFor3dCoord, x2, y2, pz + 1.0)
    if okg then
        local gz = (type(g2) == 'number') and g2 or g1
        if type(gz) == 'number' and gz > -90 then
            if gz < pz - 3.2 then return true end            -- prapastie / groapa adanca
            if math.abs(gz - (pz - 1.0)) < 3.0 then z2 = gz + 0.9 end   -- raza urmareste terenul (pante usoare nu conteaza)
        end
    end
    return hitLine(px, py, pz, x2, y2, z2)
end

local function clearAlong(px, py, pz, h)
    for k = #LOOK_STEPS, 1, -1 do
        if not probeBlocked(px, py, pz, h, LOOK_STEPS[k]) then return LOOK_STEPS[k] end
    end
    return 0
end

local function pickOffset(px, py, pz, hd, prefSign)
    local bestOff, bestClear, bestScore = 0, 0, -1e9
    for _, off in ipairs(OFFS) do
        local c = clearAlong(px, py, pz, hd + off)
        local score = c - math.abs(off) * 0.03
        if prefSign ~= 0 and off ~= 0 and ((off > 0) == (prefSign > 0)) then score = score + 0.5 end
        if score > bestScore then bestScore, bestOff, bestClear = score, off, c end
    end
    return bestOff, bestClear
end

-- ================= HARTA OBIECTELOR (grila + A*) =================
-- Citeste obiectele serverului (getAllObjects), le transforma in dreptunghiuri 2D si construieste
-- o grila de ocupare. Drumul se calculeaza cu A* si se netezeste; senzorii (raze) raman ca plasa de siguranta.
local mapPath = getWorkingDirectory() .. "\\config\\arh_map.txt"
local viewPath = getWorkingDirectory() .. "\\arh_map_view.txt"
local CELL = 0.5
local obstacles, obsKey, dimsCache = {}, {}, {}
local ignoreModel = {}
local mapDirty = false
local lastPlanView = nil
local scanErrs = 0

for m in tostring(cfg.main.ignoreModels or ""):gmatch("%d+") do ignoreModel[tonumber(m)] = true end

local function addObstacle(m, x, y, z, h, x1, y1, z1, x2, y2, z2, kind)
    if #obstacles > 30000 then return false end
    local key = string.format("%s%d:%.1f:%.1f:%.1f:%.0f", kind, m, x, y, z, h)
    if obsKey[key] then return false end
    obsKey[key] = true
    obstacles[#obstacles + 1] = { k = kind, m = m, x = x, y = y, z = z, h = h,
                                  x1 = x1, y1 = y1, z1 = z1, x2 = x2, y2 = y2, z2 = z2 }
    mapDirty = true
    return true
end

local function scanObjects()
    local ok, list = pcall(getAllObjects)
    if not ok or type(list) ~= 'table' then return 0 end
    local added = 0
    for _, hnd in ipairs(list) do
        local okp, e = pcall(function()
            if not doesObjectExist(hnd) then return end
            local m = getObjectModel(hnd)
            if not m or m <= 0 or ignoreModel[m] then return end
            local x, y, z = getObjectCoordinates(hnd)
            local h = getObjectHeading(hnd)
            local key = string.format("O%d:%.1f:%.1f:%.1f:%.0f", m, x, y, z, h)
            if obsKey[key] then return end
            local d = dimsCache[m]
            if not d then
                local x1, y1, z1, x2, y2, z2 = getModelDimensions(m)
                if not x1 then return end
                d = { x1, y1, z1, x2, y2, z2 }
                dimsCache[m] = d
                if math.max(x2 - x1, y2 - y1) > 30 then
                    dbg(string.format("MAP atentie: model %d are amprenta mare (%.0f x %.0f m); daca blocheaza zone libere: /arhignore %d", m, x2 - x1, y2 - y1, m))
                end
            end
            if math.max(d[4] - d[1], d[5] - d[2]) < 0.15 then obsKey[key] = true; return end
            if addObstacle(m, x, y, z, h, d[1], d[2], d[3], d[4], d[5], d[6], 'O') then added = added + 1 end
        end)
        if not okp and scanErrs < 5 then scanErrs = scanErrs + 1; dbg("MAP eroare scanare: " .. tostring(e)) end
    end
    return added
end

local function saveMap()
    local f = io.open(mapPath, "w")
    if not f then dbg("MAP nu pot salva " .. mapPath); return false end
    for _, o in ipairs(obstacles) do
        f:write(string.format("%s %d %.2f %.2f %.2f %.1f %.2f %.2f %.2f %.2f %.2f %.2f\n",
            o.k, o.m, o.x, o.y, o.z, o.h, o.x1, o.y1, o.z1, o.x2, o.y2, o.z2))
    end
    f:close()
    mapDirty = false
    return true
end

local function loadMap()
    local f = io.open(mapPath, "r")
    if not f then return end
    local n = 0
    for line in f:lines() do
        local k, rest = line:match("^(%a) (.+)$")
        if k then
            local t = {}
            for v in rest:gmatch("%S+") do t[#t + 1] = tonumber(v) end
            if #t >= 11 and t[1] and not ignoreModel[t[1]] then
                if addObstacle(t[1], t[2], t[3], t[4], t[5], t[6], t[7], t[8], t[9], t[10], t[11], k) then n = n + 1 end
            end
        end
    end
    f:close()
    mapDirty = false
    dbg("MAP incarcata: " .. n .. " obstacole din fisier")
end

function onScriptTerminate(scr, quit)
    if scr == thisScript() and mapDirty then pcall(saveMap) end
end

-- grila in jurul traseului: blk[idx]=true (obstacol, deja umflat cu raza personajului), near[idx]=true (aproape de obstacol)
local function buildGrid(px, py, gx, gy, zg, rad)
    local M = 30
    local minX, maxX = math.min(px, gx) - M, math.max(px, gx) + M
    local minY, maxY = math.min(py, gy) - M, math.max(py, gy) + M
    local W, H = math.ceil((maxX - minX) / CELL), math.ceil((maxY - minY) / CELL)
    if W * H > 250000 then return nil end
    local g = { minX = minX, minY = minY, W = W, H = H, blk = {}, near = {}, rad = rad }
    local blk = g.blk
    for _, o in ipairs(obstacles) do
        if (o.z + o.z1) < zg + cfg.main.headH and (o.z + o.z2) > zg + cfg.main.stepH then
            local hr = math.rad(o.h)
            local c, s = math.cos(hr), math.sin(hr)
            local ex = { o.x1 - rad, o.x2 + rad }
            local ey = { o.y1 - rad, o.y2 + rad }
            local bx1, by1, bx2, by2 = 1e9, 1e9, -1e9, -1e9
            for i = 1, 2 do
                for j = 1, 2 do
                    local wx = o.x + ex[i] * c - ey[j] * s
                    local wy = o.y + ex[i] * s + ey[j] * c
                    if wx < bx1 then bx1 = wx end
                    if wx > bx2 then bx2 = wx end
                    if wy < by1 then by1 = wy end
                    if wy > by2 then by2 = wy end
                end
            end
            if not (bx2 < minX or bx1 > maxX or by2 < minY or by1 > maxY) then
                local cx1 = math.max(0, math.floor((bx1 - minX) / CELL))
                local cx2 = math.min(W - 1, math.floor((bx2 - minX) / CELL))
                local cy1 = math.max(0, math.floor((by1 - minY) / CELL))
                local cy2 = math.min(H - 1, math.floor((by2 - minY) / CELL))
                for cy = cy1, cy2 do
                    local wy = minY + (cy + 0.5) * CELL
                    for cx = cx1, cx2 do
                        local wx = minX + (cx + 0.5) * CELL
                        local dx, dy = wx - o.x, wy - o.y
                        local lx = dx * c + dy * s
                        local ly = -dx * s + dy * c
                        if lx >= ex[1] and lx <= ex[2] and ly >= ey[1] and ly <= ey[2] then
                            blk[cy * W + cx + 1] = true
                        end
                    end
                end
            end
        end
    end
    -- zona "aproape de perete": costa mai mult, ca drumul sa tina distanta
    local near = g.near
    for i in pairs(blk) do
        local cy = math.floor((i - 1) / W)
        local cx = (i - 1) - cy * W
        for dy = -1, 1 do
            for dx = -1, 1 do
                local nx, ny = cx + dx, cy + dy
                if nx >= 0 and nx < W and ny >= 0 and ny < H then
                    local j = ny * W + nx + 1
                    if not blk[j] then near[j] = true end
                end
            end
        end
    end
    return g
end

local function gridBlockedAt(g, x, y)
    local cx, cy = math.floor((x - g.minX) / CELL), math.floor((y - g.minY) / CELL)
    if cx < 0 or cx >= g.W or cy < 0 or cy >= g.H then return true end
    return g.blk[cy * g.W + cx + 1] and true or false
end

local function gridLOS(g, x1, y1, x2, y2)
    local d = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
    local n = math.max(1, math.ceil(d / 0.25))
    for k = 0, n do
        local t = k / n
        if gridBlockedAt(g, x1 + (x2 - x1) * t, y1 + (y2 - y1) * t) then return false end
    end
    return true
end

-- obstacol temporar (invatat la blocaj) in grila curenta; nu atinge celulele de sub personaj
local function markTemp(g, ax, ay, r, px, py)
    local W = g.W
    local rc = math.ceil(r / CELL)
    local cx0, cy0 = math.floor((ax - g.minX) / CELL), math.floor((ay - g.minY) / CELL)
    for dy = -rc, rc do
        for dx = -rc, rc do
            local cx, cy = cx0 + dx, cy0 + dy
            if cx >= 0 and cx < W and cy >= 0 and cy < g.H then
                local wx, wy = g.minX + (cx + 0.5) * CELL, g.minY + (cy + 0.5) * CELL
                if (wx - ax) ^ 2 + (wy - ay) ^ 2 <= r * r and (wx - px) ^ 2 + (wy - py) ^ 2 > 0.55 ^ 2 then
                    g.blk[cy * W + cx + 1] = true
                end
            end
        end
    end
end

local DIRS8 = { {1,0,1}, {-1,0,1}, {0,1,1}, {0,-1,1}, {1,1,1.414}, {1,-1,1.414}, {-1,1,1.414}, {-1,-1,1.414} }

-- A* pana la orice celula aflata la cel mult 'inner' metri de centrul checkpointului C
local function findPath(g, px, py, C, inner)
    local W, H, blk, near = g.W, g.H, g.blk, g.near
    local scx, scy = math.floor((px - g.minX) / CELL), math.floor((py - g.minY) / CELL)
    if scx < 0 or scx >= W or scy < 0 or scy >= H then return nil end

    -- celulele din jurul personajului sunt libere (poate sta lipit de un perete)
    local rc = math.ceil(0.55 / CELL)
    for dy = -rc, rc do
        for dx = -rc, rc do
            local x, y = scx + dx, scy + dy
            if x >= 0 and x < W and y >= 0 and y < H then
                local wx, wy = g.minX + (x + 0.5) * CELL, g.minY + (y + 0.5) * CELL
                if (wx - px) ^ 2 + (wy - py) ^ 2 <= 0.55 ^ 2 then blk[y * W + x + 1] = nil end
            end
        end
    end

    local hf, hi, hn = {}, {}, 0
    local function push(f, i)
        hn = hn + 1
        local k = hn
        while k > 1 do
            local p = math.floor(k / 2)
            if hf[p] <= f then break end
            hf[k], hi[k] = hf[p], hi[p]
            k = p
        end
        hf[k], hi[k] = f, i
    end
    local function pop()
        local f0, i0 = hf[1], hi[1]
        local f, i = hf[hn], hi[hn]
        hf[hn] = nil; hi[hn] = nil
        hn = hn - 1
        if hn > 0 then
            local k = 1
            while true do
                local c = k * 2
                if c > hn then break end
                if c < hn and hf[c + 1] < hf[c] then c = c + 1 end
                if hf[c] >= f then break end
                hf[k], hi[k] = hf[c], hi[c]
                k = c
            end
            hf[k], hi[k] = f, i
        end
        return f0, i0
    end

    local function hh(cx, cy)
        local wx, wy = g.minX + (cx + 0.5) * CELL, g.minY + (cy + 0.5) * CELL
        local dd = math.sqrt((wx - C.x) ^ 2 + (wy - C.y) ^ 2) - inner
        return (dd > 0 and dd or 0) / CELL
    end

    local gS, par, closed = {}, {}, {}
    local sidx = scy * W + scx + 1
    gS[sidx] = 0
    push(hh(scx, scy), sidx)
    local pops, goalIdx = 0, nil
    while hn > 0 do
        local _, cur = pop()
        if not closed[cur] then
            closed[cur] = true
            local cy = math.floor((cur - 1) / W)
            local cx = (cur - 1) - cy * W
            local wx, wy = g.minX + (cx + 0.5) * CELL, g.minY + (cy + 0.5) * CELL
            if (wx - C.x) ^ 2 + (wy - C.y) ^ 2 <= inner * inner then goalIdx = cur; break end
            pops = pops + 1
            if pops > 90000 then break end
            if pops % 4000 == 0 then wait(0) end
            for k = 1, 8 do
                local d = DIRS8[k]
                local nx, ny = cx + d[1], cy + d[2]
                if nx >= 0 and nx < W and ny >= 0 and ny < H then
                    local j = ny * W + nx + 1
                    if not blk[j] and not closed[j] then
                        local ok = true
                        if d[1] ~= 0 and d[2] ~= 0 then
                            if blk[cy * W + nx + 1] or blk[ny * W + cx + 1] then ok = false end
                        end
                        if ok then
                            local ng = gS[cur] + d[3] + (near[j] and 0.9 or 0)
                            if not gS[j] or ng < gS[j] then
                                gS[j] = ng
                                par[j] = cur
                                push(ng + hh(nx, ny), j)
                            end
                        end
                    end
                end
            end
        end
    end
    if not goalIdx then return nil end

    -- reconstructie
    local raw = {}
    local i = goalIdx
    while i do
        local cy = math.floor((i - 1) / W)
        local cx = (i - 1) - cy * W
        table.insert(raw, 1, { x = g.minX + (cx + 0.5) * CELL, y = g.minY + (cy + 0.5) * CELL })
        if i == sidx then break end
        i = par[i]
    end
    raw[1] = { x = px, y = py }
    if #raw < 2 then return nil end

    -- netezire: sarim peste punctele intermediare cat timp linia dreapta e libera
    local sm = { raw[1] }
    local a = 1
    while a < #raw do
        local b = #raw
        while b > a + 1 and not gridLOS(g, raw[a].x, raw[a].y, raw[b].x, raw[b].y) do b = b - 1 end
        sm[#sm + 1] = raw[b]
        a = b
    end

    -- mica abatere laterala la colturi (nu mergem pe sine)
    for k = 2, #sm - 1 do
        local dx, dy = sm[k + 1].x - sm[k - 1].x, sm[k + 1].y - sm[k - 1].y
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 0.1 then
            local off = (math.random() * 2 - 1) * 0.4
            local nx, ny = sm[k].x - dy / len * off, sm[k].y + dx / len * off
            if not gridBlockedAt(g, nx, ny) and gridLOS(g, sm[k - 1].x, sm[k - 1].y, nx, ny)
                and gridLOS(g, nx, ny, sm[k + 1].x, sm[k + 1].y) then
                sm[k] = { x = nx, y = ny }
            end
        end
    end
    return sm
end

local function planRoute(C, inner)
    if not cfg.main.usePath then return nil, nil end
    pcall(scanObjects)
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    local zg = pz - 1.0
    local rads = { cfg.main.radius, math.max(0.3, cfg.main.radius - 0.2) }
    local lastG = nil
    for _, rad in ipairs(rads) do
        local g = buildGrid(px, py, C.x, C.y, zg, rad)
        if not g then dbg("PLAN: zona prea mare pentru grila"); return nil, nil end
        lastG = g
        local pts = findPath(g, px, py, C, inner)
        if pts then
            lastPlanView = { g = g, pts = pts, px = px, py = py, C = C, inner = inner }
            local len = 0
            for k = 2, #pts do len = len + math.sqrt((pts[k].x - pts[k - 1].x) ^ 2 + (pts[k].y - pts[k - 1].y) ^ 2) end
            dbg(string.format("PLAN ok: %d obstacole, raza=%.2f, %d puncte, lungime=%.1f m", #obstacles, rad, #pts, len))
            return { pts = pts, idx = 2 }, g
        end
        dbg(string.format("PLAN: nu exista drum cu raza %.2f (%d obstacole)", rad, #obstacles))
    end
    return nil, lastG
end

-- /arhmap: scrie in arh_map_view.txt harta ultimului plan (# obstacol, + aproape de perete, * drum, @ start, G tinta)
local function dumpView()
    local v = lastPlanView
    if not v then say("Nu exista inca niciun plan. Porneste botul o data."); return end
    local g = v.g
    local mark = {}
    for k = 1, #v.pts - 1 do
        local a, b = v.pts[k], v.pts[k + 1]
        local n = math.max(1, math.ceil(math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2) / 0.25))
        for s = 0, n do
            local x, y = a.x + (b.x - a.x) * s / n, a.y + (b.y - a.y) * s / n
            local cx, cy = math.floor((x - g.minX) / CELL), math.floor((y - g.minY) / CELL)
            mark[cy * g.W + cx + 1] = '*'
        end
    end
    local scx, scy = math.floor((v.px - g.minX) / CELL), math.floor((v.py - g.minY) / CELL)
    local gcx, gcy = math.floor((v.C.x - g.minX) / CELL), math.floor((v.C.y - g.minY) / CELL)
    mark[scy * g.W + scx + 1] = '@'
    mark[gcy * g.W + gcx + 1] = 'G'
    local f = io.open(viewPath, "w")
    if not f then say("Nu pot scrie " .. viewPath); return end
    f:write(string.format("# 1 caracter = %.1f m; sus = nord. start=(%.1f, %.1f) tinta=(%.1f, %.1f)\n", CELL, v.px, v.py, v.C.x, v.C.y))
    for cy = g.H - 1, 0, -1 do
        local row = {}
        for cx = 0, g.W - 1 do
            local i = cy * g.W + cx + 1
            row[#row + 1] = mark[i] or (g.blk[i] and '#') or (g.near[i] and '+') or '.'
        end
        f:write(table.concat(row) .. "\n")
    end
    f:close()
    say("Harta scrisa in " .. viewPath)
end

-- ================= HARTA DESENATA (editorul /harta) =================
-- Verde = voie, rosu = interzis. Totul sta in tabelul H (Lua limiteaza numarul de variabile locale).
local H = {
    file = getWorkingDirectory() .. "\\config\\editor_harta.txt",   -- acelasi fisier ca vechiul editor
    map = nil,          -- {minX, minY, size, cols, rows, blocked = {}}
    learned = {},       -- portocaliu: locuri unde botul s-a lovit (doar pana la repornire)
    version = 0,        -- creste la fiecare modificare, ca botul sa recalculeze drumul
    dirty = false,
    status = "Seteaza coltul 1 si coltul 2",
    pts = nil,          -- traseul curent (coordonate din joc)
    goal = nil,         -- tinta curenta {x, y, r}
}

H.used, H.cur, H.seed = {}, {}, 0
function H.idx(c, r) return r * H.map.cols + c + 1 end
function H.inside(c, r) return c >= 0 and r >= 0 and c < H.map.cols and r < H.map.rows end
function H.toCell(x, y)
    return math.floor((x - H.map.minX) / H.map.size), math.floor((y - H.map.minY) / H.map.size)
end
function H.toWorld(c, r)
    return H.map.minX + (c + 0.5) * H.map.size, H.map.minY + (r + 0.5) * H.map.size
end
function H.changed() H.version = H.version + 1; H.cache = nil end
function H.setCell(c, r, value)
    if H.map and H.inside(c, r) and H.map.blocked[H.idx(c, r)] ~= value then
        H.map.blocked[H.idx(c, r)] = value
        if not value then H.learned[H.idx(c, r)] = nil end
        H.dirty = true
        H.cache = nil
    end
end

function H.save()
    if not H.map then return end
    createDirectory(getWorkingDirectory() .. "\\config")
    local f = io.open(H.file, "w")
    if not f then H.status = "Nu pot salva"; return end
    local m = H.map
    f:write(m.minX, " ", m.minY, " ", m.size, " ", m.cols, " ", m.rows, "\n")
    for r = 0, m.rows - 1 do
        local line = {}
        for c = 0, m.cols - 1 do line[#line + 1] = m.blocked[H.idx(c, r)] and "1" or "0" end
        f:write(table.concat(line), "\n")
    end
    f:close()
    H.dirty = false
    H.status = "Salvat"
end

function H.load()
    local f = io.open(H.file, "r")
    if not f then H.status = "Nu exista harta salvata"; return end
    local v = {}
    for s in (f:read("*l") or ""):gmatch("%S+") do v[#v + 1] = tonumber(s) end
    if #v ~= 5 then f:close(); H.status = "Fisier stricat"; return end
    H.map = { minX = v[1], minY = v[2], size = v[3], cols = v[4], rows = v[5], blocked = {} }
    for r = 0, H.map.rows - 1 do
        local line = f:read("*l") or ""
        for c = 0, H.map.cols - 1 do
            if line:sub(c + 1, c + 1) == "1" then H.map.blocked[H.idx(c, r)] = true end
        end
    end
    f:close()
    H.learned, H.pts, H.goal, H.dirty = {}, nil, nil, false
    H.changed()
    H.status = "Harta incarcata"
end

function H.create(a, b, size)
    if not (a and b) then H.status = "Lipsesc colturile"; return end
    local minX, maxX = math.min(a[1], b[1]), math.max(a[1], b[1])
    local minY, maxY = math.min(a[2], b[2]), math.max(a[2], b[2])
    local cols, rows = math.ceil((maxX - minX) / size), math.ceil((maxY - minY) / size)
    if cols < 2 or rows < 2 or cols > 400 or rows > 400 then H.status = "Zona prea mica sau prea mare"; return end
    if H.map then os.remove(H.file .. ".bak"); os.rename(H.file, H.file .. ".bak") end
    H.map = { minX = minX, minY = minY, size = size, cols = cols, rows = rows, blocked = {} }
    H.learned, H.pts, H.goal = {}, nil, nil
    H.changed()
    H.save()
    H.status = ("Grila noua %d x %d"):format(cols, rows)
end

function H.rotate()
    local m = H.map
    if not m then return end
    if H.usedFor ~= m then H.used, H.cur, H.usedFor = {}, {}, m end
    for i, v in pairs(H.used) do
        v = v * 0.7
        H.used[i] = v > 0.2 and v or nil
    end
    for i in pairs(H.cur) do
        local r = math.floor((i - 1) / m.cols)
        local c = (i - 1) - r * m.cols
        for dr = -2, 2 do
            for dc = -2, 2 do
                if H.inside(c + dc, r + dr) then
                    local j = H.idx(c + dc, r + dr)
                    H.used[j] = (H.used[j] or 0) + ((math.max(math.abs(dc), math.abs(dr)) <= 1) and 1 or 0.5)
                end
            end
        end
    end
    H.cur = {}
end

-- celulele interzise pentru centrul personajului: rosu, portocaliu si marginea din jurul lor
function H.zones()
    local margin = cfg.main.mapMargin
    if H.cache and H.cache.margin == margin then return H.cache end
    local m = H.map
    local z = { margin = margin, soft = {}, near = {} }
    local k = math.ceil(margin / m.size)
    local function spread(i)
        local r = math.floor((i - 1) / m.cols)
        local c = (i - 1) - r * m.cols
        for dr = -k - 1, k + 1 do
            for dc = -k - 1, k + 1 do
                local x, y = c + dc, r + dr
                if H.inside(x, y) then
                    local ex = math.max(math.abs(dc) - 0.5, 0) * m.size   -- distanta centru celula -> patratul rosu
                    local ey = math.max(math.abs(dr) - 0.5, 0) * m.size
                    local j = H.idx(x, y)
                    if (dc == 0 and dr == 0) or ex * ex + ey * ey < margin * margin then z.soft[j] = true
                    else z.near[j] = true end
                end
            end
        end
    end
    for i in pairs(m.blocked) do spread(i) end
    for i in pairs(H.learned) do spread(i) end
    H.cache = z
    return z
end

function H.isRed(x, y)
    local c, r = H.toCell(x, y)
    if not H.inside(c, r) then return true end
    local i = H.idx(c, r)
    return (H.map.blocked[i] or H.learned[i]) and true or false      -- portocaliul e tot zid
end

-- punctul e mai aproape de rosu/portocaliu decat distanta ceruta? (in metri reali, si la colturi)
function H.isSoft(x, y)
    local c, r = H.toCell(x, y)
    if not H.inside(c, r) then return true end
    local z, i = H.zones(), H.idx(c, r)
    if not (z.soft[i] or z.near[i]) then return false end
    local m, margin = H.map, z.margin
    local k = math.ceil(margin / m.size)
    for dr = -k, k do
        for dc = -k, k do
            local cc, rr = c + dc, r + dr
            if H.inside(cc, rr) then
                local j = H.idx(cc, rr)
                if m.blocked[j] or H.learned[j] then
                    local x1, y1 = m.minX + cc * m.size, m.minY + rr * m.size
                    local ex = math.max(x1 - x, 0, x - x1 - m.size)
                    local ey = math.max(y1 - y, 0, y - y1 - m.size)
                    if ex * ex + ey * ey < margin * margin then return true end
                end
            end
        end
    end
    return false
end

-- linie dreapta libera? Daca pornim din margine, avem voie sa iesim din ea, dar nu sa trecem prin rosu.
function H.clear(x1, y1, x2, y2)
    local d = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
    local n = math.max(1, math.ceil(d / 0.1))
    local leaving = H.isSoft(x1, y1)
    local inRed = H.isRed(x1, y1)
    for k = 0, n do
        local x, y = x1 + (x2 - x1) * k / n, y1 + (y2 - y1) * k / n
        local red = H.isRed(x, y)
        if not red then inRed = false end
        if red and not inRed then return false end
        if H.isSoft(x, y) then
            if not leaving then return false end
        else
            leaving = false
        end
    end
    return true
end

-- A* pe harta, pana la orice celula verde aflata la cel mult 'inner' metri de C
function H.plan(px, py, C, inner, canYield)
    local m = H.map
    if not m then return nil, "nu exista harta" end
    local sc, sr = H.toCell(px, py)
    if not H.inside(sc, sr) then return nil, "personajul e in afara hartii" end
    local z = H.zones()
    local cols = m.cols
    local heap = {}
    local seed = H.seed or 0
    local used = (H.usedFor == m) and H.used or {}
    local function rnd(i)
        local n = math.sin(i * 12.9898 + seed * 0.37) * 43758.5453
        return n - math.floor(n)
    end
    local function extra(c, r, i)
        local u = used[i]
        if u then
            local x, y = H.toWorld(c, r)
            if (x - px) ^ 2 + (y - py) ^ 2 < 9 then u = nil end
        end
        return rnd(i) * 0.4 + 0.8 * math.min(u or 0, 3)
    end
    local function push(f, i)
        heap[#heap + 1] = { f, i }
        local k = #heap
        while k > 1 do
            local p = math.floor(k / 2)
            if heap[p][1] <= heap[k][1] then break end
            heap[p], heap[k] = heap[k], heap[p]
            k = p
        end
    end
    local function pop()
        local top, last = heap[1], table.remove(heap)
        if #heap > 0 then
            heap[1] = last
            local k = 1
            while true do
                local l, r, s = k * 2, k * 2 + 1, k
                if heap[l] and heap[l][1] < heap[s][1] then s = l end
                if heap[r] and heap[r][1] < heap[s][1] then s = r end
                if s == k then break end
                heap[s], heap[k] = heap[k], heap[s]
                k = s
            end
        end
        return top[2]
    end
    -- extra cost al unei celule; nil = interzisa. Langa start se poate iesi din margine/rosu.
    local function penalty(c, r)
        local i = H.idx(c, r)
        if not z.soft[i] then return (z.near[i] and 0.5 or 0) + extra(c, r, i) end
        local x, y = H.toWorld(c, r)
        local d = math.sqrt((x - px) ^ 2 + (y - py) ^ 2)
        if m.blocked[i] or H.learned[i] then
            if H.isRed(px, py) and d <= 1.5 + m.size then return 40 end
            return nil
        end
        if H.isSoft(px, py) and d <= 1.0 + m.size then return 8 end
        return nil
    end
    local function heur(c, r)
        local x, y = H.toWorld(c, r)
        return math.max(math.sqrt((x - C.x) ^ 2 + (y - C.y) ^ 2) - inner, 0) / m.size
    end

    local start = H.idx(sc, sr)
    local cost, parent, closed = { [start] = 0 }, {}, {}
    push(heur(sc, sr), start)
    local pops, goal = 0, nil
    while #heap > 0 do
        local cur = pop()
        if not closed[cur] then
            closed[cur] = true
            local r = math.floor((cur - 1) / cols)
            local c = (cur - 1) - r * cols
            local x, y = H.toWorld(c, r)
            if (x - C.x) ^ 2 + (y - C.y) ^ 2 <= inner * inner and not z.soft[cur] then goal = cur; break end
            pops = pops + 1
            if canYield and pops % 3000 == 0 then wait(0) end
            for dr = -1, 1 do
                for dc = -1, 1 do
                    local nc, nr = c + dc, r + dr
                    if (dc ~= 0 or dr ~= 0) and H.inside(nc, nr) then
                        local j = H.idx(nc, nr)
                        local pen = not closed[j] and penalty(nc, nr)
                        -- pe diagonala nu taiem coltul unui obstacol
                        if pen and (dc == 0 or dr == 0 or (penalty(nc, r) and penalty(c, nr))) then
                            local g = cost[cur] + ((dc ~= 0 and dr ~= 0) and 1.414 or 1) + pen
                            if not cost[j] or g < cost[j] then
                                cost[j], parent[j] = g, cur
                                push(g + heur(nc, nr), j)
                            end
                        end
                    end
                end
            end
        end
    end
    if not goal then return nil, "nu exista drum pe verde pana la tinta" end

    local raw, i = {}, goal
    while i do
        local r = math.floor((i - 1) / cols)
        local x, y = H.toWorld((i - 1) - r * cols, r)
        table.insert(raw, 1, { x = x, y = y })
        i = parent[i]
    end
    raw[1] = { x = px, y = py }
    if #raw == 1 then raw[2] = raw[1] end
    local pts, a = { raw[1] }, 1
    while a < #raw do
        local b = a + 1
        while b < #raw and H.clear(raw[a].x, raw[a].y, raw[b + 1].x, raw[b + 1].y) do b = b + 1 end
        pts[#pts + 1] = raw[b]
        a = b
    end
    for k = 2, #pts - 1 do
        local dx, dy = pts[k + 1].x - pts[k - 1].x, pts[k + 1].y - pts[k - 1].y
        local len = math.sqrt(dx * dx + dy * dy)
        if len > 0.1 then
            local off = (rnd(k * 31 + 7) * 2 - 1) * 0.6
            local nx, ny = pts[k].x - dy / len * off, pts[k].y + dx / len * off
            if not H.isSoft(nx, ny) and H.clear(pts[k - 1].x, pts[k - 1].y, nx, ny) and H.clear(nx, ny, pts[k + 1].x, pts[k + 1].y) then
                pts[k] = { x = nx, y = ny }
            end
        end
    end
    return pts
end

-- ================= MERS PE HARTA =================
-- Inlocuieste complet senzorii, abaterile aleatoare si sariturile: botul urmeaza doar traseul de pe verde.
local function walkOnMap(C, R, margin, stopCond, timeout, exitOnArrive, label)
    local inner0 = math.max(R - margin, 1.0)
    local inner = math.max(inner0 * (0.75 + 0.25 * math.random()), 1.0)
    local t0, manualUntil, camAt, lastTurnAt, issuedAt, planAt = os.clock(), 0, 0, 0, 0, 0
    local pts, idx, version = nil, 2, -1
    local standSince, mark, stuck = nil, nil, 0
    local sT = nil
    H.goal = { x = C.x, y = C.y, r = inner }
    H.rotate(); H.seed = math.random(1, 999999)

    local function halt()
        stopDrive()
        if moveMethod >= 3 then pcall(clearCharTasks, PLAYER_PED) end
        issuedAt = 0
    end
    local function replan(px, py)
        planAt = os.clock()
        version = H.version
        local p, why = H.plan(px, py, C, inner, true)
        if not p and inner < inner0 then inner = inner0; H.goal.r = inner; p, why = H.plan(px, py, C, inner, true) end
        if not p and next(H.learned) then          -- portocaliul a inchis drumul: il uitam
            H.learned = {}; H.cache = nil
            p, why = H.plan(px, py, C, inner, true)
        end
        pts, idx, H.pts = p, 2, p
        issuedAt = 0
        return p, why
    end
    local function giveUp(why)
        halt()
        dbg(string.format("HARTA oprire '%s': %s (tinta %.1f %.1f)", tostring(label), why, C.x, C.y))
        stop("harta: " .. why .. ". Corecteaza in /harta si apasa F9.")
        return false
    end

    local px, py = getCharCoordinates(PLAYER_PED)
    if math.sqrt((px - C.x) ^ 2 + (py - C.y) ^ 2) > inner + 0.3 then
        local p, why = replan(px, py)
        if not p then return giveUp(why) end
    end
    dbg(string.format("HARTA start '%s' -> %.1f %.1f inner=%.1f", tostring(label), C.x, C.y, inner))

    while os.clock() - t0 < timeout do
        if not enabled then halt(); return false end
        if stopCond and stopCond() then halt(); H.pts = nil; return true end

        local now = os.clock()
        if userInput() then
            halt()
            manualUntil = now + cfg.main.manualWait
            setStatus("Pauza: control manual")
            wait(50)
        elseif now < manualUntil then
            pts, mark, sT = nil, nil, nil
            wait(50)
        else
            px, py = getCharCoordinates(PLAYER_PED)
            local cc, rr = H.toCell(px, py)
            if H.inside(cc, rr) then H.cur[H.idx(cc, rr)] = true end
            local d = math.sqrt((px - C.x) ^ 2 + (py - C.y) ^ 2)
            if d <= inner + 0.3 then
                halt(); mark = nil
                if exitOnArrive then H.pts = nil; return true end
                standSince = standSince or now
                if now - standSince > 2.0 then       -- fereastra nu a aparut: intram mai mult in cerc, daca se poate
                    local smaller = math.max(inner - 0.7, 0.5)
                    if H.plan(px, py, C, smaller, true) then inner = smaller; pts = nil; H.goal.r = inner end
                    standSince = nil
                end
                wait(80)
            else
                standSince = nil
                if not pts or version ~= H.version then
                    local p, why = replan(px, py)
                    if not p then return giveUp(why) end
                end
                -- trecem la punctul urmator doar daca pana la el linia e verde
                while idx < #pts do
                    local w, n = pts[idx], pts[idx + 1]
                    if ((w.x - px) ^ 2 + (w.y - py) ^ 2 < 1.3 ^ 2) or H.clear(px, py, n.x, n.y) then idx = idx + 1 else break end
                end
                local wp = pts[idx]
                local wd = math.sqrt((wp.x - px) ^ 2 + (wp.y - py) ^ 2)
                if (wd < 0.25 or not H.clear(px, py, wp.x, wp.y)) and now - planAt > 0.5 then
                    pts = nil                          -- am deviat de la traseu
                else
                    local T0 = headingTo(px, py, wp.x, wp.y)
                    sT = sT and (sT + angDiff(T0, sT) * 0.14) % 360 or T0
                    local T = sT
                    local cur = getCharHeading(PLAYER_PED)
                    local err = angDiff(T, cur)
                    local hr = math.rad(cur)
                    local redAhead = not H.isRed(px, py) and H.isRed(px - math.sin(hr) * 0.7, py + math.cos(hr) * 0.7)
                    setStatus("Merg pe harta (" .. tostring(label) .. ")")
                    if moveMethod <= 2 then
                        -- tastele se calculeaza fata de camera: poti misca mouse-ul, botul tine directia
                        local cx, cy = getActiveCameraCoordinates()
                        local ax, ay = getActiveCameraPointAt()
                        local rel = math.rad(angDiff(T, headingTo(cx, cy, ax, ay)))
                        drive.side = math.floor(-math.sin(rel) * 128 + 0.5)
                        drive.fwd = math.floor(-math.cos(rel) * 128 + 0.5)
                        -- se intoarce lin, din mers; doar daca are rosu in fata se intoarce brusc
                        if math.abs(err) > 1.5 then
                            local maxStep = cfg.main.turnRate * clamp(now - lastTurnAt, 0.01, 0.1)
                            local step = clamp(err, -maxStep * (redAhead and 3 or 1), maxStep * (redAhead and 3 or 1))
                            setCharHeading(PLAYER_PED, (cur + step) % 360)
                        end
                        lastTurnAt = now
                        drive.on = true
                        drive.sprint = wd > 4 and math.abs(err) < 25
                    else
                        stopDrive()
                        if now - issuedAt > 0.6 then
                            taskGoStraightToCoord(PLAYER_PED, wp.x, wp.y, C.z, (moveMethod == 3 and wd > 5) and 7 or 6, 2000)
                            issuedAt = now
                        end
                    end
                    -- blocaj: 1.5 s fara sa ne miscam
                    if not mark then mark = { t = now, x = px, y = py } end
                    if (px - mark.x) ^ 2 + (py - mark.y) ^ 2 > 0.5 ^ 2 then
                        mark = { t = now, x = px, y = py }
                    elseif now - mark.t > 1.5 then
                        stuck = stuck + 1
                        mark = nil
                        halt()
                        if stuck > 6 then
                            return giveUp(string.format("blocat la %.1f %.1f, deseneaza obstacolul cu rosu", px, py))
                        end
                        local tr = math.rad(T)
                        local c, r = H.toCell(px - math.sin(tr) * 0.9, py + math.cos(tr) * 0.9)
                        local sc, sr = H.toCell(px, py)
                        if H.inside(c, r) and (c ~= sc or r ~= sr) then
                            H.learned[H.idx(c, r)] = true
                            H.cache = nil
                        end
                        log("M-am lovit de ceva (portocaliu pe harta), caut alt drum")
                        pts = nil
                    end
                end
                wait(30)
            end
        end
    end
    halt()
    dbg("HARTA timeout")
    return false
end

-- ================= MERS =================
-- Alearga pana la marginea cercului (C, R); se opreste 'margin' metri in interior.
local function walkToEdge(C, R, margin, stopCond, timeout, exitOnArrive, label)
    if cfg.main.useMap then
        if not H.map then
            stop("nu exista harta. Fa una cu /harta sau debifeaza 'Botul merge DOAR pe verde'.")
            return false
        end
        return walkOnMap(C, R, margin, stopCond, timeout, exitOnArrive, label)
    end
    local t0 = os.clock()
    local inner = math.max(R - margin, 1.0)
    local standSince = nil
    local manualUntil = 0
    local offset, commitUntil, side, sideUntil = 0, 0, 0, 0
    local scanAt, camAt, telAt, sampAt, histAt = 0, 0, 0, 0, 0
    local hist, samples = {}, {}
    local stuck, stuckAt = 0, 0
    local escUntil, escHeading = 0, 0
    local runningSince = nil
    local issuedAt, issuedHeading = 0, nil
    local lastDetour = 0
    local lastTurnAt = 0
    local replans = 0
    local plan, gridCur = planRoute(C, inner)

    dbg(string.format("WALK start '%s' -> %.1f %.1f R=%.1f inner=%.1f metoda=%d", tostring(label), C.x, C.y, R, inner, moveMethod))

    while os.clock() - t0 < timeout do
        if not enabled then stopDrive(); return false end
        if stopCond and stopCond() then
            stopDrive(); pcall(clearCharTasks, PLAYER_PED)
            dbg("WALK oprit: conditie indeplinita")
            return true
        end

        local now = os.clock()
        if userInput() then
            stopDrive(); pcall(clearCharTasks, PLAYER_PED)
            manualUntil = now + cfg.main.manualWait
            runningSince = nil; samples = {}; hist = {}; issuedAt = 0
            setStatus("Pauza: control manual")
            wait(50)
        elseif now < manualUntil then
            stopDrive()
            wait(50)
        else
            local px, py, pz = getCharCoordinates(PLAYER_PED)
            local dx, dy = px - C.x, py - C.y
            local d = math.sqrt(dx * dx + dy * dy)
            if d < 0.01 then dx, dy, d = 1, 0, 1 end

            if d <= inner + 0.3 then
                stopDrive(); pcall(clearCharTasks, PLAYER_PED)
                runningSince = nil
                if exitOnArrive then dbg(string.format("WALK ajuns (d=%.1f)", d)); return true end
                standSince = standSince or now
                if now - standSince > 2.0 then
                    inner = math.max(inner - 0.7, 0.5)
                    dbg(string.format("WALK in pozitie dar fara fereastra, inner -> %.1f", inner))
                    standSince = nil
                end
                wait(80)
            else
                standSince = nil
                local ux, uy = dx / d, dy / d
                local tx, ty = C.x + ux * inner, C.y + uy * inner
                local rem = d - inner
                if plan then
                    local wp = plan.pts[plan.idx]
                    while wp do
                        local wd = math.sqrt((wp.x - px) ^ 2 + (wp.y - py) ^ 2)
                        local last = (plan.idx >= #plan.pts)
                        if wd < (last and 0.7 or 1.5) then
                            if last then plan = nil; wp = nil; break end
                            plan.idx = plan.idx + 1
                            wp = plan.pts[plan.idx]
                        else
                            break
                        end
                    end
                    if wp then tx, ty = wp.x, wp.y end
                end
                local hd = headingTo(px, py, tx, ty)

                -- ---------- alegerea directiei (senzori) ----------
                local T
                if now < escUntil then
                    T = escHeading
                else
                    if now - scanAt >= 0.08 then
                        scanAt = now
                        local straight = clearAlong(px, py, pz, hd)
                        local need = math.min(LOOK, math.max(1.2, rem))
                        if straight >= need - 0.01 then
                            if now >= commitUntil then offset = 0 end
                        else
                            local curBad = (offset ~= 0) and (clearAlong(px, py, pz, hd + offset) < 1.6)
                            if now >= commitUntil or curBad then
                                local off = pickOffset(px, py, pz, hd, (now < sideUntil) and side or 0)
                                if off ~= offset then lastDetour = now end
                                offset = off
                                if off ~= 0 then side = (off > 0) and 1 or -1; sideUntil = now + 2.5 end
                                commitUntil = now + 0.35
                            end
                        end
                    end
                    local wob = 0
                    if rem > 5 and offset == 0 then wob = 2.0 * math.sin(now * 1.3) + 1.2 * math.sin(now * 2.9 + 1.0) end
                    T = (hd + offset + wob) % 360
                end

                local cur = getCharHeading(PLAYER_PED)
                local err = angDiff(T, cur)

                if moveMethod <= 2 then
                    -- intoarcere rapida (la fiecare tick) + camera in spate, apoi W (+ Space)
                    if math.abs(err) > 1.5 then
                        local step
                        local dtT = clamp(now - lastTurnAt, 0.01, 0.1)
                        local maxStep = cfg.main.turnRate * dtT
                        if math.abs(err) <= 3 then step = err else step = clamp(err * 0.45, -maxStep, maxStep) end
                        setCharHeading(PLAYER_PED, (cur + step) % 360)
                        if math.abs(err) > 3 and now - camAt > 0.05 then
                            setCameraBehindPlayer()
                            camAt = now
                        end
                    end
                    drive.fwd = -128
                    drive.sprint = (rem > 4 and math.abs(err) < 35)
                    drive.on = (math.abs(err) < 70)
                    lastTurnAt = now
                else
                    -- comanda de joc (fara taste): tinta intermediara la 6 m pe directia aleasa
                    stopDrive()
                    local mode = (moveMethod == 3) and 7 or 6
                    if now - issuedAt > 0.6 or (issuedHeading and math.abs(angDiff(T, issuedHeading)) > 12) then
                        local hr = math.rad(T)
                        local px2, py2 = px - math.sin(hr) * 6, py + math.cos(hr) * 6
                        taskGoStraightToCoord(PLAYER_PED, px2, py2, C.z, mode, 2000)
                        issuedAt = now; issuedHeading = T
                    end
                end

                local active = (moveMethod >= 3) or drive.on
                if active and not runningSince then runningSince = now end
                if not active then runningSince = nil end

                -- ---------- istoric pozitie (blocaj + viteza) ----------
                if now - histAt >= 0.1 then
                    hist[#hist + 1] = { t = now, x = px, y = py }
                    if #hist > 8 then table.remove(hist, 1) end
                    histAt = now
                end
                if now - sampAt >= 0.5 then
                    samples[#samples + 1] = { t = now, x = px, y = py }
                    if #samples > 6 then table.remove(samples, 1) end
                    sampAt = now
                end
                local spd = 0
                if #samples >= 5 then
                    local a, b = samples[#samples - 4], samples[#samples]
                    spd = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2) / (b.t - a.t)
                end

                -- ---------- telemetrie ----------
                if now - telAt >= 1.0 then
                    telAt = now
                    dbg(string.format("TEL pos=%.1f,%.1f d=%.1f rem=%.1f viteza=%.1f m/s err=%.0f metoda=%d drive=%s sprint=%s off=%d stuck=%d",
                        px, py, d, rem, spd, err, moveMethod, tostring(drive.on), tostring(drive.sprint), offset, stuck))
                end

                -- ---------- prea lent (dar se misca): metoda urmatoare ----------
                if runningSince and now - runningSince > 3.5 and rem > 6 and spd > 0.6 and spd < 3.3
                    and moveMethod < 4 and stuck == 0 and now - lastDetour > 3 and now - stuckAt > 3 then
                    moveMethod = moveMethod + 1
                    cfg.main.method = moveMethod
                    saveCfg()
                    runningSince = nil; samples = {}; issuedAt = 0; stopDrive()
                    log(string.format("Viteza mica (%.1f m/s). Schimb metoda -> %s", spd, METHOD_NAMES[moveMethod]))
                end

                -- ---------- blocaj: detectie rapida (0.5 s) + reactie in trepte ----------
                if active and runningSince and now - runningSince > 0.9 and now - stuckAt > 0.7 and #hist >= 6 then
                    local a, b = hist[#hist - 5], hist[#hist]
                    local moved = math.sqrt((b.x - a.x) ^ 2 + (b.y - a.y) ^ 2)
                    if moved < 0.45 then
                        stuck = stuck + 1
                        stuckAt = now
                        if gridCur and replans < 6 then
                            local chd = math.rad(getCharHeading(PLAYER_PED))
                            local ax, ay = px - math.sin(chd) * 1.0, py + math.cos(chd) * 1.0
                            markTemp(gridCur, ax, ay, 0.6, px, py)
                            if stuck >= 2 then
                                addObstacle(0, ax, ay, pz - 1.0, 0, -0.3, -0.3, 0, 0.3, 0.3, 2.0, 'L')
                                dbg(string.format("MAP am invatat un obstacol la %.1f %.1f", ax, ay))
                            end
                            local pts = findPath(gridCur, px, py, C, inner)
                            replans = replans + 1
                            if pts then plan = { pts = pts, idx = 2 }; dbg("REPLAN dupa blocaj: " .. #pts .. " puncte") end
                        end
                        if stuck == 1 then
                            drive.jump = 8
                            local off = pickOffset(px, py, pz, hd, 0)
                            if off == 0 then off = ((math.random(2) == 1) and 1 or -1) * 70 end
                            offset = off; commitUntil = now + 0.9
                            side = (off > 0) and 1 or -1; sideUntil = now + 3
                            dbg("BLOCAJ 1 -> sar + ocolesc " .. off)
                        elseif stuck == 2 then
                            local sgn = -((side ~= 0) and side or 1)
                            offset = sgn * 100; commitUntil = now + 1.0
                            side = sgn; sideUntil = now + 3
                            drive.jump = 8
                            dbg("BLOCAJ 2 -> partea opusa " .. offset)
                        elseif stuck == 3 then
                            escHeading = (hd + 180 + rand(-40, 40)) % 360
                            escUntil = now + 1.1
                            dbg("BLOCAJ 3 -> ma retrag")
                        else
                            escHeading = (hd + rand(0, 359)) % 360
                            escUntil = now + 1.5
                            stuck = 0
                            dbg("BLOCAJ 4 -> directie aleatoare")
                        end
                        hist = {}
                        runningSince = now
                    end
                end
                if stuck > 0 and now - stuckAt > 3.0 then stuck = 0 end
            end
            wait(30)
        end
    end
    stopDrive(); pcall(clearCharTasks, PLAYER_PED)
    dbg("WALK timeout")
    return false
end

-- ================= PASII DIN FEREASTRA =================
-- Apasa DOAR butonul corect. Serverul ignora click-urile prea dese (sub ~3.5 s), de aceea
-- respectam o pauza minima intre ele si reincercam acelasi buton daca nu a raspuns.
local function pressStep(i)
    local want = tasks[i]
    if not waitFor(function() return gotArtifact or #buttonCandidates(want) > 0 end, 12) then
        return false, "butoanele nu au aparut"
    end
    if gotArtifact then return true end

    for attempt = 1, 3 do
        local human = rand(cfg.main.clickMin, cfg.main.clickMax) / 1000
        local need = math.max(cfg.main.stepGap - (os.clock() - lastClickAt), human)
        if attempt > 1 then need = math.max(need, cfg.main.stepGap) end
        waitFor(function() return gotArtifact end, need)
        if not enabled then return false, "oprit" end
        if gotArtifact then return true end

        local cands = buttonCandidates(want)
        if #cands == 0 then
            if not waitFor(function() return gotArtifact or #buttonCandidates(want) > 0 end, 6) then
                return false, "buton lipsa: " .. want
            end
            if gotArtifact then return true end
            cands = buttonCandidates(want)
        end

        local c = cands[1]
        local stamp, dstamp = resultStamp, dlgStamp
        dbg(string.format("PAS %d: vreau '%s', folosesc id %d%s (incercarea %d)", i, want, c.id, c.sel and "*" or "", attempt))
        sampSendClickTextdraw(c.id)
        lastClickAt = os.clock()
        log(string.format("Pas %d: click %s (id %d)", i, want, c.id))

        waitFor(function() return resultStamp ~= stamp or gotArtifact or dlgStamp ~= dstamp end, 4.5)
        if not enabled then return false, "oprit" end

        if resultStamp ~= stamp then
            if lastResult == 'ok' or gotArtifact then
                if lastAction and lastAction ~= want then
                    log(string.format("ATENTIE: pasul %d era '%s' dar serverul a confirmat '%s'", i, want, lastAction))
                end
                return true
            end
            return false, "pas gresit (apasasem '" .. want .. "')"
        end
        if gotArtifact then return true end
        if dlgStamp ~= dstamp then
            -- fereastra s-a redesenat fara mesaj: click acceptat, mesajul a fost pierdut
            dbg("click acceptat fara mesaj (fereastra redesenata)")
            if tasksReady() and S.okCount < i then S.okCount = i end
            return true
        end
        dbg("fara raspuns, reincerc acelasi buton")
    end
    return false, "serverul nu raspunde la click"
end

local function doSteps()
    S.phase = 'steps'
    while S.okCount < 3 and not gotArtifact do
        local i = S.okCount + 1
        setStatus(string.format("Pas %d/3: %s", i, tostring(tasks[i])))
        local okStep, err = pressStep(i)
        if not enabled then return false end
        if gotArtifact then break end
        if not okStep then return false, "pas " .. i .. ": " .. tostring(err) end
        if S.okCount < 3 and not gotArtifact then
            waitFor(function() return gotArtifact or not dialogOpen() end, 3)
            if not gotArtifact then
                if not waitFor(function() return gotArtifact or dialogOpen() end, 10) then
                    if not enabled then return false end
                    return false, "fereastra nu a reaparut"
                end
            end
        end
    end
    setStatus("Astept confirmarea")
    if not waitFor(function() return gotArtifact end, 6) then
        if not enabled then return false end
        return false, "n-am primit confirmarea artefactului"
    end
    return true
end

local function newRound()
    for attempt = 1, 4 do
        resetRound(); notAtStart = false; alreadyWorking = false
        setStatus("Trimit /work")
        watchChatUntil = os.clock() + 6
        local sentAt = os.clock()
        dbg("/work incercarea " .. attempt)
        sampSendChat("/work")
        waitFor(function() return tasksReady() or notAtStart or alreadyWorking or unknownTask end, 5)
        if not enabled then return false end
        if unknownTask then return false, "text necunoscut la sarcina: '" .. unknownTask .. "'" end
        if tasksReady() then
            log("Sarcini: " .. table.concat(tasks, " > "))
            return true
        end
        if notAtStart then
            setStatus("Merg la punctul de start")
            -- prima data punctul rosu primit de la server; altfel punctul de start memorat
            waitFor(function() return lastCPAt >= sentAt end, 3)
            if not enabled then return false end
            local c
            if lastCP and lastCPAt >= sentAt then
                c = { x = lastCP.x, y = lastCP.y, z = lastCP.z, r = lastCP.r }
                log("Nu sunt la start, merg la punctul rosu")
            elseif startPos then
                c = { x = startPos.x, y = startPos.y, z = startPos.z, r = 3 }
                log("Nu sunt la start, merg la startul memorat")
            else
                return false, "nu stiu unde e startul (serverul n-a trimis punctul rosu)"
            end
            dbg(string.format("START cp=%.1f %.1f r=%.1f", c.x, c.y, c.r or 0))
            if not walkToEdge(c, math.max(c.r or 3, 3), 1.5, nil, 90, true, "start") then
                if not enabled then return false end
                return false, "n-am ajuns la punctul de start"
            end
            wait(rand(800, 1500))
        elseif alreadyWorking then
            log("Serverul spune 'Deja lucrezi'")
            local target = home or startPos
            if target then
                local px, py = getCharCoordinates(PLAYER_PED)
                if math.sqrt((px - target.x) ^ 2 + (py - target.y) ^ 2) > 3 then
                    setStatus("Merg la start (deja lucrezi)")
                    if not walkToEdge(target, 2.0, 0.5, nil, 90, true, "home-deja-lucrezi") then
                        if not enabled then return false end
                        return false, "n-am ajuns la start"
                    end
                end
            end
            waitFor(function() return false end, 3)
        end
    end
    return false, "n-am putut citi sarcinile dupa /work (vezi arh_debug.txt)"
end

local function goHome()
    S.phase = 'return'
    local target = home or startPos
    if cfg.main.returnHome and target then
        setStatus("Ma intorc la start")
        if not walkToEdge(target, 2.0, 0.5, nil, 90, true, "home") then
            if not enabled then return false end
            return false, "n-am ajuns inapoi la start"
        end
    end
    S.phase = nil
    return true
end

local function cycle()
    local err
    local entry
    if gotArtifact or S.phase == 'return' then entry = 'return'
    elseif dialogOpen() and tasksReady() then entry = 'steps'
    elseif tasksReady() and S.cp and (S.phase == 'walk' or S.phase == 'steps') then entry = 'walk'
    else entry = 'new' end
    dbg(string.format("CYCLE entry=%s phase=%s okCount=%d tasks=%s", entry, tostring(S.phase), S.okCount, table.concat(tasks, ",")))

    if entry ~= 'new' then
        log("Reiau cursa memorata: " .. entry .. " (" .. table.concat(tasks, " > ") .. ", pasi gata: " .. S.okCount .. ")")
    end

    if entry == 'new' then
        local ok
        ok, err = newRound()
        if not enabled then return end
        if not ok then return fail(err or "runda noua a esuat") end
        setStatus("Caut artefactul (" .. table.concat(tasks, ", ") .. ")")
        if not waitFor(function() return urmeaza end, 45) then
            if not enabled then return end
            return fail("n-a aparut 'Urmeaza pasii'")
        end
        wait(300)
        if not S.cp then return fail("n-am primit checkpoint") end
        entry = 'walk'
    end

    if entry == 'walk' then
        local cp = S.cp
        log(string.format("Alerg la artefact (%.1f %.1f, raza %.1f)", cp.x, cp.y, cp.r or 0))
        setStatus("Alerg la artefact")
        local arrived = walkToEdge(cp, cp.r or 10, cfg.main.margin, dialogOpen, 120, false, "artefact")
        if not enabled then return end
        if not arrived then return fail("n-am ajuns la artefact") end
        wait(rand(250, 600))
        entry = 'steps'
    end

    if entry == 'steps' then
        local ok
        ok, err = doSteps()
        if not enabled then return end
        if not ok then return fail(err or "pasi nefinalizati") end
        failStreak = 0
        stats.rounds = stats.rounds + 1
        stats.art = stats.art + 1
        log(string.format("Artefact recuperat (inventar %d/%d)", inv, invMax))
        if cfg.main.stopFull and inv >= invMax then return stop("inventar plin, vinde la negustor") end
        if cfg.main.maxArt > 0 and stats.art >= cfg.main.maxArt then return stop("limita de artefacte atinsa") end
        entry = 'return'
    end

    if entry == 'return' then
        local ok
        ok, err = goHome()
        if not enabled then return end
        if not ok then return fail(err) end
        setStatus("Pauza intre runde")
        waitFor(function() return false end, rand(cfg.main.pauseMin, cfg.main.pauseMax) / 1000)
        resetRound()
    end
end

local function toggleBot()
    if enabled then
        stop("oprit manual (cursa ramane memorata)")
    elseif okUI and not cfg.main.accepted then
        winOpen[0] = true
        say("Accepta intai riscul din meniu (/arh).")
    else
        saveCfg()
        enabled = true
        failStreak = 0
        setStatus("Pornit")
        log("Pornit (metoda miscare: " .. METHOD_NAMES[moveMethod] .. ")")
        say("PORNIT (F9 = oprire).")
        if okUI and cfg.main.hideOnStart and winOpen then winOpen[0] = false end
        if H.show then H.cursor = false end   -- harta ramane vizibila, fara cursor, ca botul sa poata merge
    end
end

-- ================= FEREASTRA HARTII (/harta) =================
if okUI then
    local vkeys = require 'vkeys'
    local new = imgui.new
    local CANVAS = 600
    local cellSize = new.float(1.0)
    local brush = new.int(1)
    local marginUI = new.float(cfg.main.mapMargin)
    local useUI = new.bool(cfg.main.useMap)
    local targetMode = new.bool(false)
    local cornerA, cornerB, lastC, lastR
    H.show = new.bool(false)
    H.cursor = true

    local function paint(c, r, value)
        local lo = -math.floor((brush[0] - 1) / 2)
        for dr = lo, lo + brush[0] - 1 do
            for dc = lo, lo + brush[0] - 1 do H.setCell(c + dc, r + dr, value) end
        end
    end

    local function drawMap()
        local m = H.map
        local scale = CANVAS / math.max(m.cols, m.rows)
        local origin = imgui.GetCursorScreenPos()
        local w, h = m.cols * scale, m.rows * scale
        imgui.InvisibleButton('canvas', imgui.ImVec2(w, h))
        local dl = imgui.GetWindowDrawList()
        local function point(c, r) return imgui.ImVec2(origin.x + c * scale, origin.y + h - r * scale) end  -- nordul sus
        local function world(x, y) return point((x - m.minX) / m.size, (y - m.minY) / m.size) end

        dl:AddRectFilled(origin, imgui.ImVec2(origin.x + w, origin.y + h), 0xFF2E8B2E)
        for r = 0, m.rows - 1 do
            for c = 0, m.cols - 1 do
                local i = H.idx(c, r)
                if m.blocked[i] then dl:AddRectFilled(point(c, r + 1), point(c + 1, r), 0xFF2222CC)
                elseif H.learned[i] then dl:AddRectFilled(point(c, r + 1), point(c + 1, r), 0xFF0088FF) end
            end
        end
        if scale >= 6 then
            for c = 0, m.cols do dl:AddLine(point(c, 0), point(c, m.rows), 0x40000000) end
            for r = 0, m.rows do dl:AddLine(point(0, r), point(m.cols, r), 0x40000000) end
        end
        if H.pts then
            for i = 2, #H.pts do
                dl:AddLine(world(H.pts[i - 1].x, H.pts[i - 1].y), world(H.pts[i].x, H.pts[i].y), 0xFF00FFFF, 2)
            end
        end
        if H.goal then
            local p = world(H.goal.x, H.goal.y)
            dl:AddCircleFilled(p, 4, 0xFFFFFFFF)
            dl:AddCircle(p, math.max(H.goal.r / m.size * scale, 5), 0xFFFFFFFF, 32)
        end
        local x, y = getCharCoordinates(PLAYER_PED)
        local c, r = (x - m.minX) / m.size, (y - m.minY) / m.size
        if c >= 0 and r >= 0 and c <= m.cols and r <= m.rows then
            local a = math.rad(getCharHeading(PLAYER_PED))
            local p = point(c, r)
            dl:AddCircleFilled(p, 5, 0xFFFF5500)
            dl:AddLine(p, imgui.ImVec2(p.x - math.sin(a) * 14, p.y - math.cos(a) * 14), 0xFFFF5500, 2)
        end

        local down = imgui.IsMouseDown(0) or imgui.IsMouseDown(1)
        if imgui.IsItemHovered() then
            local mouse = imgui.GetIO().MousePos
            local mc = math.floor((mouse.x - origin.x) / scale)
            local mr = math.floor((origin.y + h - mouse.y) / scale)
            if targetMode[0] then
                if imgui.IsMouseClicked(0) and H.inside(mc, mr) and not enabled then
                    local tx, ty = H.toWorld(mc, mr)
                    H.goal = { x = tx, y = ty, r = m.size }
                    local why
                    H.pts, why = H.plan(x, y, H.goal, m.size, false)
                    H.status = H.pts and "Traseu gasit (linia galbena)" or why
                end
            elseif down then
                -- umplem si celulele dintre doua pozitii ale mouse-ului, ca sa nu ramana gauri in zid
                local value = imgui.IsMouseDown(0) and true or nil
                local fc, fr = lastC or mc, lastR or mr
                local n = math.max(math.abs(mc - fc), math.abs(mr - fr), 1)
                for k = 0, n do
                    paint(math.floor(fc + (mc - fc) * k / n + 0.5), math.floor(fr + (mr - fr) * k / n + 0.5), value)
                end
                lastC, lastR = mc, mr
            end
        end
        if not down then
            lastC, lastR = nil, nil
            if H.dirty then H.changed(); H.save() end     -- salvare automata cand dai drumul la mouse
        end
    end

    imgui.OnFrame(function() return H.show[0] end, function(frame)
        frame.HideCursor = not H.cursor
        imgui.Begin('ARHEOLOG - Harta | xShady', H.show, imgui.WindowFlags.AlwaysAutoResize)

        if imgui.Button('<  INAPOI LA MENIU  (Backspace)', imgui.ImVec2(600, 36)) then
            H.show[0] = false; winOpen[0] = true
        end
        imgui.Separator()
        if imgui.Button('Coltul 1') then
            local x, y = getCharCoordinates(PLAYER_PED); cornerA = { x, y }; H.status = 'Coltul 1 setat'
        end
        imgui.SameLine()
        if imgui.Button('Coltul 2') then
            local x, y = getCharCoordinates(PLAYER_PED); cornerB = { x, y }; H.status = 'Coltul 2 setat'
        end
        imgui.SameLine()
        if imgui.Button('Creeaza grila (sterge)') then H.create(cornerA, cornerB, cellSize[0]) end
        imgui.SliderFloat('Marime celula (m)', cellSize, 0.5, 2.0)
        imgui.SliderInt('Grosime pensula (celule)', brush, 1, 6)
        if imgui.SliderFloat('Distanta fata de rosu (m)', marginUI, 0.2, 1.5, '%.1f') then
            cfg.main.mapMargin = marginUI[0]; H.changed(); saveCfg()
        end
        if imgui.Checkbox('Botul merge DOAR pe verde', useUI) then cfg.main.useMap = useUI[0]; saveCfg() end

        if imgui.Button('Salveaza') then H.save() end
        imgui.SameLine()
        if imgui.Button('Incarca') then H.load() end
        imgui.SameLine()
        if imgui.Button('Portocaliu -> rosu') then
            local list = H.learned
            H.learned = {}
            for i in pairs(list) do H.map.blocked[i] = true end
            H.changed(); H.save()
        end
        imgui.SameLine()
        if imgui.Button('Sterge portocaliu') then H.learned = {}; H.changed() end

        imgui.Checkbox('Click pune tinta (test traseu)', targetMode)
        imgui.Text(H.status)
        imgui.Text('Bot: ' .. (enabled and statusText or 'oprit') .. '   F9 = pornit/oprit')
        imgui.Text('Click stanga: rosu   Click dreapta: verde   Num1: cursor   Num0: rosu in fata ta')

        if H.map then drawMap() end
        imgui.End()
    end)

    function H.keys()
        if not H.show[0] or sampIsChatInputActive() or sampIsDialogActive() then return end
        if isKeyJustPressed(vkeys.VK_NUMPAD1) then H.cursor = not H.cursor end
        if isKeyJustPressed(vkeys.VK_NUMPAD0) and H.map then
            local x, y = getCharCoordinates(PLAYER_PED)
            local a = math.rad(getCharHeading(PLAYER_PED))
            local c, r = H.toCell(x - math.sin(a) * H.map.size, y + math.cos(a) * H.map.size)
            H.setCell(c, r, true)
            if H.dirty then H.changed(); H.save() end
        end
    end
end

-- ================= INTERFATA (mimgui) =================
if okUI then
    local new, V = imgui.new, imgui.ImVec2
    local vk = require 'vkeys'
    local W, ROW = 480, 42
    local WHITE, BLACK, ORANGE, DARK = 0xFFFFFFFF, 0xFF000000, 0xFF20B0FF, 0xEE120E0E
    local RISK = "Folosesti acest script pe propriul risc. xShady nu raspunde pentru ban, jail, "
        .. "pierderi in joc sau alte consecinte. Botii pot incalca regulamentul serverului."
    local page, sel = 'main', 1
    winOpen = new.bool(false)

    imgui.OnInitialize(function()
        local io, path = imgui.GetIO(), getFolderPath(0x14) .. '\\arialbd.ttf'
        io.IniFilename = nil
        if doesFileExist(path) then
            io.Fonts:Clear()
            io.Fonts:AddFontFromFileTTF(path, 16)
        end
        local c, col = imgui.GetStyle().Colors, imgui.Col
        local orange, dark = imgui.ImVec4(0.75, 0.42, 0.08, 1), imgui.ImVec4(0.06, 0.06, 0.07, 0.94)
        c[col.WindowBg] = dark
        c[col.TitleBg], c[col.TitleBgActive], c[col.TitleBgCollapsed] = orange, orange, orange
        c[col.Button], c[col.ButtonHovered], c[col.ButtonActive] = imgui.ImVec4(0.2, 0.2, 0.22, 1), orange, orange
        c[col.SliderGrab], c[col.SliderGrabActive], c[col.CheckMark] = orange, orange, orange
        local st = imgui.GetStyle()
        st.WindowRounding, st.FrameRounding, st.GrabRounding = 8, 5, 5
        st.FramePadding, st.ItemSpacing = V(10, 6), V(8, 8)
    end)

    local function go(p) page, sel = p, 1 end
    local function toggle(label, key)
        local function flip() cfg.main[key] = not cfg.main[key]; saveCfg() end
        return { label, function() return cfg.main[key] and 'ON' or 'OFF' end, flip, flip }
    end
    local function number(label, key, step, lo, hi, fmt)
        local function adj(d)
            cfg.main[key] = math.floor(clamp(cfg.main[key] + d * step, lo, hi) * 10 + 0.5) / 10
            saveCfg()
        end
        return { label, function() return '<  ' .. string.format(fmt, cfg.main[key]) .. '  >' end, nil, adj }
    end
    local function link(label, p) return { label, function() return '>' end, function() go(p) end } end
    local function info(label, value) return { label, function() return value end } end
    local function method(d)
        moveMethod = (moveMethod - 1 + d) % 4 + 1
        cfg.main.method = moveMethod; saveCfg()
    end

    local pages = {
        main = { 'MENIU PRINCIPAL', function()
            local t = {
                { enabled and 'Opreste botul' or 'Porneste botul', function() return 'F9' end, toggleBot },
                link('Miscare', 'move'), link('Timp', 'time'), link('Siguranta', 'safe'),
                { 'Harta', function() return '>' end, function() H.show[0] = true; H.cursor = true; winOpen[0] = false end },
                link('Jurnal', 'log'), link('Credite', 'credits'),
            }
            if tasksReady() and S.phase then
                t[#t + 1] = { 'Uita cursa memorata', function() return S.okCount .. '/3' end, resetRound }
            end
            return t
        end },
        move = { 'MISCARE', function() return {
            { 'Metoda', function() return '<  ' .. moveMethod .. '  >' end, nil, method },
            number('Distanta fata de margine', 'margin', 0.1, 0.2, 4, '%.1f m'),
            number('Reia dupa control manual', 'manualWait', 0.1, 0.3, 5, '%.1f s'),
            toggle('Revino la start', 'returnHome'),
            toggle('Camera urmareste', 'camFollow'),
            toggle('Sare cand alearga', 'jumpRun'),
            number('Interval saritura', 'jumpDelay', 0.5, 0.5, 10, '%.1f s'),
        } end, function() return METHOD_NAMES[moveMethod] end },
        time = { 'TIMP', function() return {
            number('Pauza intre pasi', 'stepGap', 0.1, 2.5, 6, '%.1f s'),
            number('Click minim', 'clickMin', 100, 200, 3000, '%d ms'),
            number('Click maxim', 'clickMax', 100, 200, 4000, '%d ms'),
            number('Pauza runda minim', 'pauseMin', 100, 500, 10000, '%d ms'),
            number('Pauza runda maxim', 'pauseMax', 100, 500, 15000, '%d ms'),
        } end },
        safe = { 'SIGURANTA', function() return {
            toggle('Stop la inventar plin', 'stopFull'),
            number('Limita artefacte (0 = fara)', 'maxArt', 1, 0, 200, '%d'),
            number('Erori pana la oprire', 'maxFails', 1, 1, 30, '%d'),
            toggle('Ascunde meniul la pornire', 'hideOnStart'),
        } end },
        log = { 'JURNAL', function() return {} end, function()
            local t = {}
            for i = math.max(1, #logLines - 11), #logLines do t[#t + 1] = logLines[i] end
            return #t > 0 and table.concat(t, '\n') or 'Jurnal gol.'
        end },
        credits = { 'CREDITE', function() return {
            info('Creat de', 'xShady'), info('Discord', 'xshady029'), info('Versiune', 'v6'),
        } end, function() return RISK end },
        risk = { 'ATENTIE - xShady', function() return {
            { 'Accept riscul', function() return '' end, function() cfg.main.accepted = true; saveCfg(); go('main') end },
            { 'Inchide', function() return '' end, function() winOpen[0] = false end },
        } end, function() return RISK end },
    }

    local function current()
        if not cfg.main.accepted then page = 'risk' end
        local p = pages[page]
        local items = p[2]()
        if page ~= 'main' and page ~= 'risk' then
            items[#items + 1] = { 'Inapoi', function() return '<' end, function() go('main') end }
        end
        sel = clamp(sel, 1, math.max(1, #items))
        return p, items
    end

    local function band(h, color, draw)
        local p = imgui.GetCursorScreenPos()
        imgui.Dummy(V(W, h))
        local dl = imgui.GetWindowDrawList()
        dl:AddRectFilled(p, V(p.x + W, p.y + h), color)
        if draw then draw(dl, p) end
    end
    local function text(dl, x, y, color, s) dl:AddText(V(x, y), color, s) end

    imgui.OnFrame(function() return winOpen[0] end, function(frame)
        frame.HideCursor = false
        local p, items = current()
        imgui.SetNextWindowPos(V(40, 20), imgui.Cond.FirstUseEver)
        imgui.PushStyleVarVec2(imgui.StyleVar.WindowPadding, V(0, 0))
        imgui.PushStyleVarVec2(imgui.StyleVar.ItemSpacing, V(0, 0))
        imgui.PushStyleVarFloat(imgui.StyleVar.WindowBorderSize, 0)
        imgui.PushStyleColor(imgui.Col.WindowBg, imgui.ImVec4(0, 0, 0, 0))
        imgui.Begin('ArheologMenu', winOpen, imgui.WindowFlags.NoTitleBar + imgui.WindowFlags.AlwaysAutoResize)

        band(36, 0xD8000000, function(dl, o)
            text(dl, o.x + 16, o.y + 10, WHITE, p[1])
            local n = sel .. ' / ' .. #items
            text(dl, o.x + W - 48 - imgui.CalcTextSize(n).x, o.y + 10, WHITE, n)
            local after = imgui.GetCursorScreenPos()
            imgui.SetCursorScreenPos(V(o.x + W - 36, o.y + 3))
            if imgui.InvisibleButton('close', V(30, 30)) then winOpen[0] = false end
            if imgui.IsItemHovered() then dl:AddRectFilled(V(o.x + W - 36, o.y + 3), V(o.x + W - 6, o.y + 33), 0xFF2222CC) end
            text(dl, o.x + W - 21 - imgui.CalcTextSize('X').x / 2, o.y + 10, WHITE, 'X')
            imgui.SetCursorScreenPos(after)
        end)

        for i, it in ipairs(items) do
            local o = imgui.GetCursorScreenPos()
            if imgui.InvisibleButton('row' .. i, V(W, ROW)) then
                sel = i
                local mx = imgui.GetIO().MousePos.x - o.x
                if it[3] then it[3]()
                elseif it[4] and mx >= W - 180 and mx < W - 135 then it[4](-1)
                elseif it[4] and mx >= W - 52 then it[4](1) end
            end
            local m = imgui.GetIO().MouseDelta
            if imgui.IsItemHovered() and (m.x ~= 0 or m.y ~= 0) then sel = i end
            if imgui.IsItemHovered() and imgui.IsMouseClicked(1) then
                sel = i
                if it[4] then it[4](-1) end
            end
            local dl, on = imgui.GetWindowDrawList(), i == sel
            dl:AddRectFilled(o, V(o.x + W, o.y + ROW), on and WHITE or 0xC0000000)
            local value, color = it[2](), on and BLACK or WHITE
            text(dl, o.x + 16, o.y + 12, color, it[1])
            if value == 'ON' or value == 'OFF' then
                local x = o.x + W - 56
                dl:AddRectFilled(V(x, o.y + 9), V(x + 40, o.y + 29), value == 'ON' and 0xFF6ACF5C or 0xFF666666, 10)
                dl:AddCircleFilled(V(x + (value == 'ON' and 30 or 10), o.y + 19), 9, on and BLACK or WHITE)
            elseif value:sub(1, 3) == '<  ' then
                local v = value:sub(4, -4)
                for _, a in ipairs({ { '<', W - 174 }, { '>', W - 46 } }) do
                    local x = o.x + a[2]
                    dl:AddRectFilled(V(x, o.y + 6), V(x + 34, o.y + ROW - 6), on and 0xFFDDDDDD or 0x40FFFFFF, 4)
                    text(dl, x + 17 - imgui.CalcTextSize(a[1]).x / 2, o.y + 12, color, a[1])
                end
                text(dl, o.x + W - 93 - imgui.CalcTextSize(v).x / 2, o.y + 12, color, v)
            else
                text(dl, o.x + W - 16 - imgui.CalcTextSize(value).x, o.y + 12, color, value)
            end
        end

        if p[3] then
            imgui.PushStyleColor(imgui.Col.ChildBg, imgui.ImVec4(0, 0, 0, 0.75))
            imgui.BeginChild('info', V(W, page == 'log' and 240 or 80), false)
            imgui.Dummy(V(W, 8))
            imgui.Indent(16)
            imgui.PushTextWrapPos(W - 16)
            imgui.TextUnformatted(p[3]())
            imgui.PopTextWrapPos()
            imgui.Unindent(16)
            imgui.EndChild()
            imgui.PopStyleColor()
        end

        imgui.Dummy(V(W, 4))
        band(68, 0xA6000000, function(dl, o)
            dl:AddRectFilled(o, V(o.x + W, o.y + 3), WHITE)
            text(dl, o.x + 16, o.y + 13, WHITE, string.format('Stare: %s | Artefacte: %d', enabled and 'PORNIT' or 'OPRIT', stats.art))
            local n = inv .. ' / ' .. invMax .. (inv >= invMax and '  PLIN' or '')
            text(dl, o.x + W - 16 - imgui.CalcTextSize(n).x, o.y + 13, inv >= invMax and 0xFF1FD2FF or WHITE, n)
            local x1, x2 = o.x + 16, o.x + W - 16
            dl:AddRectFilled(V(x1, o.y + 42), V(x2, o.y + 54), 0x33FFFFFF, 6)
            local f = clamp(inv / math.max(invMax, 1), 0, 1)
            if f > 0 then dl:AddRectFilled(V(x1, o.y + 42), V(x1 + (x2 - x1) * f, o.y + 54), 0xFF1FD2FF, 6) end
        end)
        imgui.Dummy(V(W, 4))
        band(34, 0xA6000000, function(dl, o)
            text(dl, o.x + 16, o.y + 9, WHITE, 'v6 - creat de xShady')
            local d = 'Discord: xshady029'
            text(dl, o.x + W - 16 - imgui.CalcTextSize(d).x, o.y + 9, 0xFF1FD2FF, d)
        end)

        imgui.End()
        imgui.PopStyleColor()
        imgui.PopStyleVar(3)
    end)

    function H.menuKeys()
        if sampIsChatInputActive() or sampIsDialogActive() then return end
        if H.show[0] and isKeyJustPressed(vk.VK_BACK) then H.show[0] = false; winOpen[0] = true; return end
        if not winOpen[0] then return end
        local _, items = current()
        local n, it = #items, items[sel]
        if isKeyJustPressed(vk.VK_BACK) then
            if page == 'main' or page == 'risk' then winOpen[0] = false else go('main') end
        elseif n == 0 then return
        elseif isKeyJustPressed(vk.VK_UP) then sel = (sel - 2) % n + 1
        elseif isKeyJustPressed(vk.VK_DOWN) then sel = sel % n + 1
        elseif isKeyJustPressed(vk.VK_LEFT) and it[4] then it[4](-1)
        elseif isKeyJustPressed(vk.VK_RIGHT) and it[4] then it[4](1)
        elseif isKeyJustPressed(vk.VK_RETURN) and it[3] then it[3]()
        end
    end
end

function main()
    while not isSampAvailable() do wait(100) end
    math.randomseed(os.time())

    dbg("mimgui=" .. tostring(okUI) .. "  " .. tostring(_VERSION))
    pcall(function() dbg("moonloader=" .. tostring(getMoonloaderVersion())) end)
    for k, v in pairs(cfg.main) do dbg("CFG " .. k .. "=" .. tostring(v)) end

    sampRegisterChatCommand("arh", function()
        if okUI then winOpen[0] = not winOpen[0] else say("mimgui lipseste, foloseste /arhgo sau F9") end
    end)
    sampRegisterChatCommand("arhgo", toggleBot)

    pcall(loadMap)
    pcall(H.load)
    sampRegisterChatCommand("harta", function()
        if not okUI then say("mimgui lipseste"); return end
        H.show[0] = not H.show[0]
        H.cursor = true
    end)
    sampRegisterChatCommand("arhscan", function()
        local n = scanObjects()
        saveMap()
        say(string.format("Obiecte noi: %d. Total obstacole in harta: %d (salvat in config/arh_map.txt).", n, #obstacles))
    end)
    sampRegisterChatCommand("arhmap", dumpView)
    sampRegisterChatCommand("arhignore", function(arg)
        local m = tonumber(arg)
        if not m then say("Folosire: /arhignore <id model>  (obiecte fara coliziune, ex. decor)"); return end
        ignoreModel[m] = true
        local kept = {}
        obsKey = {}
        for _, o in ipairs(obstacles) do
            if o.m ~= m then
                kept[#kept + 1] = o
                obsKey[string.format("%s%d:%.1f:%.1f:%.1f:%.0f", o.k, o.m, o.x, o.y, o.z, o.h)] = true
            end
        end
        obstacles = kept
        cfg.main.ignoreModels = tostring(cfg.main.ignoreModels or "") .. "," .. m
        saveCfg(); saveMap()
        say("Modelul " .. m .. " este ignorat de acum.")
    end)
    sampRegisterChatCommand("arhunlearn", function()
        local kept = {}
        obsKey = {}
        for _, o in ipairs(obstacles) do
            if o.k ~= 'L' then
                kept[#kept + 1] = o
                obsKey[string.format("%s%d:%.1f:%.1f:%.1f:%.0f", o.k, o.m, o.x, o.y, o.z, o.h)] = true
            end
        end
        obstacles = kept
        saveMap()
        say("Obstacolele invatate la blocaj au fost sterse.")
    end)

    -- citeste obiectele serverului din cand in cand si salveaza harta
    lua_thread.create(function()
        local lastSave = os.clock()
        while true do
            wait(2000)
            pcall(function()
                if cfg.main.autoScan then scanObjects() end
                if mapDirty and os.clock() - lastSave > 20 then saveMap(); lastSave = os.clock() end
            end)
        end
    end)

    -- fir "driver": tine tastele apasate la fiecare frame
    local tap = false
    local mem = require 'memory'
    local runAt, jumpedAt, badAt = nil, 0, 0
    lua_thread.create(function()
        while true do
            wait(0)
            local ok, e = pcall(function()
                if enabled and drive.on and moveMethod <= 2 then
                    setGameKeyState(0, drive.side or 0)
                    setGameKeyState(1, drive.fwd)
                    if drive.sprint then
                        if moveMethod == 1 then
                            setGameKeyState(16, 255)
                        else
                            tap = not tap
                            setGameKeyState(16, tap and 255 or 0)
                        end
                    end
                end
                local t = os.clock()
                if cfg.main.jumpRun and enabled and drive.on and drive.sprint and math.abs(drive.side or 0) < 40 and getCharSpeed(PLAYER_PED) > 2 then
                    runAt = runAt or t
                    if t - badAt > 0.3 and drive.jump == 0 and not isCharInAir(PLAYER_PED) and t - math.max(runAt, jumpedAt) >= cfg.main.jumpDelay then
                        drive.jump = 6; jumpedAt = t
                    end
                else
                    badAt = t
                    if t - jumpedAt > 0.6 then runAt = nil end
                end
                if cfg.main.camFollow and not isCharInAnyCar(PLAYER_PED) and not isKeyDown(2) then
                    local vx, vy = getCharVelocity(PLAYER_PED)
                    if vx * vx + vy * vy > 0.001 then
                        local cx, cy = getActiveCameraCoordinates()
                        local ax, ay = getActiveCameraPointAt()
                        local want = enabled and (math.rad(getCharHeading(PLAYER_PED)) + math.pi / 2) or math.atan2(vy, vx)
                        local d = (want - math.atan2(ay - cy, ax - cx) + math.pi) % (2 * math.pi) - math.pi
                        mem.setfloat(0xB6F258, mem.getfloat(0xB6F258) + clamp(d * 0.15, -0.07, 0.07))
                    end
                end
                if enabled and drive.jump > 0 then
                    setGameKeyState(14, 255)
                    drive.jump = drive.jump - 1
                end
            end)
            if not ok then dbg("EROARE driver: " .. tostring(e)); wait(500) end
        end
    end)

    -- F9 = pornit/oprit
    lua_thread.create(function()
        while true do
            wait(0)
            local ok, e = pcall(function()
                if isKeyJustPressed(0x78) and not sampIsChatInputActive() and not sampIsDialogActive() then toggleBot() end
                if H.keys then H.keys() end
                if H.menuKeys then H.menuKeys() end
            end)
            if not ok then dbg("EROARE F9: " .. tostring(e)); wait(500) end
        end
    end)

    say("ArheologBot v6 by xShady (Discord: xshady029) incarcat. /harta = harta, /arh = fereastra, /arhgo sau F9 = pornit/oprit." .. (okUI and "" or " (fara interfata: mimgui lipseste)"))

    while true do
        if enabled then
            local ok, err = xpcall(cycle, debug.traceback)
            if not ok then
                dbg("EROARE cycle: " .. tostring(err))
                -- eroare interna: nu ne oprim, reluam runda (oprire doar dupa prea multe la rand)
                failStreak = failStreak + 1
                stopDrive()
                pcall(clearCharTasks, PLAYER_PED)
                resetRound()
                log("Eroare interna (" .. failStreak .. "/" .. cfg.main.maxFails .. ") - vezi arh_debug.txt")
                if failStreak >= cfg.main.maxFails then
                    enabled = false
                    setStatus("Oprit (erori interne)")
                    say("Prea multe erori interne. Trimite arh_debug.txt.")
                else
                    wait(2000)
                end
            end
        end
        wait(100)
    end
end