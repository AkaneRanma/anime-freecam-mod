-- FreeCam v33：时间停止时按 Wwise playingID 精确暂停/恢复互动语音（PauseOnPlayingID）
local UEHelpers = require("UEHelpers")
local function log(m) print("[FreeCam] " .. tostring(m) .. "\n") end

_G.__fcGen = (_G.__fcGen or 0) + 1
local myGen = _G.__fcGen

local SPEED      = 350    -- 水平：单位/秒
local SPEED_FAST = 2000
local VSPEED     = 70     -- 垂直（Q/E）：慢一档，室内好控
local VSPEED_FAST = 450
local TURN_SPEED = 1.8
local ROT_SENS   = 1.0     -- RotationInput(度) -> 弧度 的缩放
local SLOW_FACTOR = 0.25   -- 按住 Ctrl：移动速度倍率
local TIME_STOP_DILATION = 0.0001  -- 时间停止时全局 TimeDilation（UE 下限附近，等效冻结）
local MOUSE_SENS = 0.12    -- 鼠标每像素：度
local STICK_TURN = 2.4     -- 右摇杆满偏转：弧度/秒
local STICK_DEAD = 0.15    -- 右摇杆死区
local function fileExists(p)
    local f = io.open(p, "rb")
    if f then f:close(); return true end
    return false
end
local function resolveModDir()
    local ok, info = pcall(function() return debug.getinfo(1, "S") end)
    local src = (ok and info and info.source) or ""
    src = src:gsub("\\", "/"):gsub("^@", "")
    local dir = src:match("^(.*)/Scripts/[^/]+$")
    if dir and dir ~= "" then
        for _, c in ipairs({dir, "ue4ss/" .. dir, "ue4ss/Mods/" .. dir, "Mods/" .. dir}) do
            if fileExists(c .. "/Scripts/main.lua") then return c end
        end
        return dir
    end
    for _, c in ipairs({".", "ue4ss/Mods/FreeCam", "Mods/FreeCam", "ue4ss/FreeCam"}) do
        if fileExists(c .. "/Scripts/main.lua") then return c end
    end
    return "ue4ss/Mods/FreeCam"
end
local MOD_DIR    = resolveModDir()
local INPUT_FILE = MOD_DIR .. "/input.txt"
local ACTIVE_FILE = MOD_DIR .. "/active.txt"
local HELPER_EXE = MOD_DIR:gsub("/", "\\") .. "\\FreeCamInput.exe"
local VOICE_MAP = MOD_DIR .. "/voice_map.txt"
local VOICE_LOG_OVERRIDE = MOD_DIR .. "/voice_log_path.txt"
local VOICE_LOG_RESOLVED = MOD_DIR .. "/voice_log_resolved.txt"

local function readTextPath(p)
    local ok, s = pcall(function()
        local f = io.open(p, "rb")
        if not f then return nil end
        local t = f:read("*a") or ""
        f:close()
        t = t:gsub("\r", ""):gsub("\n", "")
        t = t:gsub("^%s+", ""):gsub("%s+$", "")
        if t == "" then return nil end
        return t
    end)
    if ok then return s end
    return nil
end
local function resolveVoiceLog()
    local p = readTextPath(VOICE_LOG_OVERRIDE)
    if p then return p end
    return readTextPath(VOICE_LOG_RESOLVED)
end

local S = { active=false, cam=nil, orig=nil, yaw=0, pitch=0,
            pos={X=0,Y=0,Z=0}, setting=false, grabs=0, cutTracked={},
            timeStopped=false, prevDilation=1.0, pausedVoices={}, pausedIds={}, wwObjs={} }
local M = { nRot=0, yawIn=0, pitchIn=0, lastYaw=0, lastPitch=0,
            fileX=nil, fileY=nil, nextPoll=0, hrx=0, hry=0 }

local function getPC()
    local pc = UEHelpers.GetPlayerController()
    if pc and pc:IsValid() then return pc end
end
local function keyDown(pc, n)
    local ok, r = pcall(function() return pc:IsInputKeyDown({ KeyName = UEHelpers.FindFName(n) }) end)
    return ok and r == true
end
local function analogKey(pc, n)
    local ok, r = pcall(function() return pc:GetInputAnalogKeyState({ KeyName = UEHelpers.FindFName(n) }) end)
    if ok and type(r) == "number" then return r, true end
    return 0, false
end
local function deadzone(v)
    local a = math.abs(v)
    if a <= STICK_DEAD then return 0 end
    local t = (a - STICK_DEAD) / (1 - STICK_DEAD)
    if t > 1 then t = 1 end
    return v < 0 and -t or t
end
local function readInput()
    local ok, s = pcall(function()
        local f = io.open(INPUT_FILE, "r")
        if not f then return nil end
        local c = f:read("*a") or ""
        f:close()
        return c
    end)
    if not ok or not s then return nil end
    local dx, dy, rx, ry = s:match("([%-%d]+)%s+([%-%d]+)%s+([%-%d]+)%s+([%-%d]+)")
    if not dx then return nil end
    return tonumber(dx), tonumber(dy), tonumber(rx), tonumber(ry)
end
-- 全局时间停止：改 WorldSettings.TimeDilation；FreeCam 的 dt 用 os.clock 真实时间，
-- 所以场景/角色/特效时间冻结时，自由相机仍能正常移动和转向。
local function setWorldDilation(v)
    local ok = pcall(function()
        UEHelpers.GetGameplayStatics():SetGlobalTimeDilation(UEHelpers.GetWorld(), v)
    end)
    return ok
end
local function getWorldDilation()
    local ok, v = pcall(function()
        local ws = UEHelpers.GetWorldSettings()
        if ws and ws:IsValid() then return ws.TimeDilation end
    end)
    if ok and type(v) == "number" and v > 0 then return v end
    return 1.0
end

-- 从游戏日志尾部找当前正在播放的互动语音事件名。
-- 日志顺序：OnPlayInteractionVoice -> UVoiceManager::Play "<事件名>" -> ... -> OnPlayVoiceEnd
local function currentVoiceEvent()
    local ok, res, stamp = pcall(function()
        local voiceLog = resolveVoiceLog()
        if not voiceLog then return nil end
        local f = io.open(voiceLog, "rb")
        if not f then return nil end
        local size = f:seek("end") or 0
        local n = math.min(size, 262144)
        if n <= 0 then f:close(); return nil end
        f:seek("set", size - n)
        local data = f:read(n) or ""
        f:close()
        local playMark = 'UVoiceManager::Play "'
        local lastPlayPos, lastName = nil, nil
        local pos = 1
        while true do
            local i = data:find(playMark, pos, true)
            if not i then break end
            local j = data:find('"', i + #playMark, true)
            if not j then break end
            lastPlayPos = i
            lastName = data:sub(i + #playMark, j - 1)
            pos = j + 1
        end
        local lastEndPos = 0
        local p2 = 1
        while true do
            local i = data:find("OnPlayVoiceEnd", p2, true)
            if not i then break end
            lastEndPos = i
            p2 = i + 1
        end
        if lastPlayPos and lastPlayPos > lastEndPos then
            local stamp = ""
            local ls = lastPlayPos
            while ls > 1 and data:sub(ls - 1, ls - 1) ~= "\n" do ls = ls - 1 end
            local line = data:sub(ls, math.min(#data, lastPlayPos + 256))
            local a = line:find("[", 1, true)
            local b = a and line:find("]", a + 1, true)
            if a and b then stamp = line:sub(a + 1, b - 1) end
            return lastName, stamp
        end
        return nil, nil
    end)
    if ok then return res, stamp end
    return nil, nil
end
local function isVoiceEvent(name)
    if not name or #name == 0 then return false end
    local lower = name:lower()
    -- 只处理语音事件，避免误暂停 BGM/环境音
    return lower:find("^play_vo", 1, true) ~= nil or lower:find("_vo_", 1, true) ~= nil
end
-- 助手写出的 时间戳|事件名|id1,id2,... 映射（时间戳取 Game.log 行首）
local function readVoiceMap(stamp, name)
    local f = io.open(VOICE_MAP, "rb")
    if not f then return nil end
    local data = f:read("*a") or ""
    f:close()
    local matched, fallback
    for line in data:gmatch("[^\r\n]+") do
        local t, st, nm, ids = line:match("^([^|]+)|([^|]*)|([^|]+)|([^|]*)$")
        if nm and ids and ids ~= "" then
            local list = {}
            for s in ids:gmatch("%d+") do list[#list + 1] = tonumber(s) end
            local item = { name = nm, ids = list }
            if nm == name then
                fallback = item
                if stamp and stamp ~= "" and st == stamp then matched = item end
            end
        end
    end
    local item = matched or ((not stamp or stamp == "") and fallback or nil)
    if item and item.ids and #item.ids > 0 then return item.ids end
    return nil
end
-- 动态找到 UWwiseLibrary / UWwiseSystemManager 对象（CDO 或存活实例）
local function getWwiseObj(fnName)
    local cached = S.wwObjs[fnName]
    if cached then
        local okv, valid = pcall(function() return cached:IsValid() end)
        if okv and valid then return cached end
        S.wwObjs[fnName] = nil
    end
    local function tryUse(obj, src)
        if obj then
            local okv, valid = pcall(function() return obj:IsValid() end)
            if okv and valid then
                S.wwObjs[fnName] = obj
                local okf, full = pcall(function() return obj:GetFullName() end)
                log("wwise target " .. fnName .. " -> " .. tostring(okf and full or src))
                return obj
            end
        end
    end
    -- 通过 UFunction 的 Outer 找到声明它的类，再找实例或 CDO
    local ok, arr = pcall(FindObjects, 16, "Function", fnName, 0, 0, false)
    if ok and type(arr) == "table" then
        for _, fn in ipairs(arr) do
            local okO, cls = pcall(function() return fn:GetOuter() end)
            if okO and cls and cls:IsValid() then
                local okF, full = pcall(function() return cls:GetFullName() end)
                if okF and full then
                    local short = full:match("([%w_]+)$")
                    if short then
                        local okA, objs = pcall(FindAllOf, short)
                        if okA and type(objs) == "table" then
                            for _, o in ipairs(objs) do
                                local r = tryUse(o, "instance:" .. short)
                                if r then return r end
                            end
                        end
                        local pkg = full:match("^(/[^%.]+)")
                        if pkg then
                            local okS, cdo = pcall(StaticFindObject, pkg .. ".Default__" .. short)
                            if okS then
                                local r = tryUse(cdo, "cdo:" .. short)
                                if r then return r end
                            end
                        end
                    end
                end
            end
        end
    end
    -- 兜底：常见路径
    for _, path in ipairs({
        "/Script/Wwise.Default__WwiseLibrary",
        "/Script/Wwise.Default__WwiseSystemManager",
    }) do
        local okS, o = pcall(StaticFindObject, path)
        if okS then
            local r = tryUse(o, path)
            if r then return r end
        end
    end
    return nil
end
-- UWwiseLibrary::PauseOnPlayingID / ResumeOnPlayingID 的真实签名（二进制 UFunction 元数据确认）：
--   (int32 PlayingID, int32 TransitionDuration) —— 传满 2 个参数。
--   PauseOnEvent 的第二参数是 32 位 gameObjectID，语音的 gameObjectID 是 64 位指针，
--   无法用它暂停语音，所以这里按 playingID 精确暂停/恢复。
local function callWwisePlayingID(fnName, playingId)
    local obj = getWwiseObj(fnName)
    if not obj then return false, "no wwise object" end
    local ok, err
    if fnName == "PauseOnPlayingID" then
        ok, err = pcall(function() obj:PauseOnPlayingID(playingId, 0) end)
    else
        ok, err = pcall(function() obj:ResumeOnPlayingID(playingId, 0) end)
    end
    if ok then return true, "playingId=" .. tostring(playingId) end
    return false, tostring(err)
end
local function pauseCurrentVoice()
    local name, stamp = currentVoiceEvent()
    if not isVoiceEvent(name) then return false end
    local key = (stamp and stamp ~= "") and stamp or name
    if S.pausedVoices[key] then return true end
    local ids = readVoiceMap(stamp, name)
    if not ids then return false end
    local paused = {}
    for _, id in ipairs(ids) do
        if not S.pausedIds[id] then
            local ok, info = callWwisePlayingID("PauseOnPlayingID", id)
            if ok then
                S.pausedIds[id] = true
                paused[#paused + 1] = id
            else
                log("voice pause failed: " .. name .. " id=" .. tostring(id) .. " err=" .. tostring(info))
            end
        else
            paused[#paused + 1] = id
        end
    end
    if #paused > 0 then
        S.pausedVoices[key] = { name = name, ids = ids }
        log("voice paused: " .. name .. " stamp=" .. tostring(stamp) .. " ids=" .. table.concat(paused, ","))
        return true
    end
    return false
end
local function resumePausedVoices()
    local ids = {}
    for id in pairs(S.pausedIds) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local ok, info = callWwisePlayingID("ResumeOnPlayingID", id)
        log("voice resume: id=" .. tostring(id) .. " ok=" .. tostring(ok) .. " (" .. tostring(info) .. ")")
    end
    S.pausedIds = {}
    S.pausedVoices = {}
end
local function toggleTimeStop()
    if S.timeStopped then
        resumePausedVoices()
        setWorldDilation(S.prevDilation or 1.0)
        S.timeStopped = false
        log("time stop OFF dilation=" .. tostring(S.prevDilation or 1.0))
    else
        local cur = getWorldDilation()
        if cur <= TIME_STOP_DILATION * 1.5 then cur = 1.0 end
        S.prevDilation = cur
        if setWorldDilation(TIME_STOP_DILATION) then
            S.timeStopped = true
            log("time stop ON prev=" .. tostring(cur))
            pauseCurrentVoice()
        else
            log("time stop failed")
        end
    end
end
local function resumeTimeIfStopped()
    if S.timeStopped then
        resumePausedVoices()
        setWorldDilation(S.prevDilation or 1.0)
        S.timeStopped = false
        log("time stop restored on exit")
    end
end
local function setActive(v)
    pcall(function()
        local f = io.open(ACTIVE_FILE, "w")
        if f then
            f:write(v and "1" or "0")
            f:close()
        end
    end)
end
setActive(false)
-- 启动输入助手（互斥锁保证只跑一个；游戏退出后它自己结束）
pcall(function()
    local cmd = 'start "" "' .. HELPER_EXE .. '"'
    if os and os.execute then os.execute(cmd) end
end)
-- 互动/演出会播放带 CameraCut 的 LevelSequence，每帧把 ViewTarget 切到演出相机。
-- 自由视角开启期间把相关 SequencePlayer 的镜头切换关掉（动画照常播），
-- 只让我们的相机生效；关闭自由视角时恢复。
local function disableCuts(p)
    if not p then return false end
    local okv, valid = pcall(function() return p:IsValid() end)
    if not okv or not valid then return false end
    local okA, addr = pcall(function() return p:GetAddress() end)
    if not okA or not addr then return false end
    if S.cutTracked[addr] then return false end
    local okD = pcall(function() p:SetDisableCameraCuts(true) end)
    if okD then
        S.cutTracked[addr] = p
        return true
    end
    return false
end
local function scanSequencePlayers()
    local n = 0
    for _, cls in ipairs({ "LevelSequencePlayer", "MovieSceneSequencePlayer" }) do
        local ok, arr = pcall(FindAllOf, cls)
        if ok and type(arr) == "table" then
            for i = 1, #arr do
                if disableCuts(arr[i]) then n = n + 1 end
            end
        end
    end
    if n > 0 then S.cutDisabled = (S.cutDisabled or 0) + n end
    return n
end
local function restoreSequenceCuts()
    for _, p in pairs(S.cutTracked) do
        if p then
            local okv, valid = pcall(function() return p:IsValid() end)
            if okv and valid then
                pcall(function() p:SetDisableCameraCuts(false) end)
            end
        end
    end
    S.cutTracked = {}
end
local function onSequencePlay(Context)
    if not S.active then return end
    local ok, p = pcall(function() return Context:get() end)
    if ok then
        if disableCuts(p) then S.cutDisabled = (S.cutDisabled or 0) + 1 end
    end
end
for _, path in ipairs({
    "/Script/MovieScene.MovieSceneSequencePlayer:Play",
    "/Script/MovieScene.MovieSceneSequencePlayer:PlayLooping",
    "/Script/MovieScene.MovieSceneSequencePlayer:PlayReverse",
}) do
    pcall(function() RegisterHook(path, onSequencePlay) end)
end
local function same(a,b)
    if not a or not b then return false end
    local o1,x = pcall(function() return a:GetAddress() end)
    local o2,y = pcall(function() return b:GetAddress() end)
    return o1 and o2 and x == y
end
local function rotationInput(pc)
    local ok, r = pcall(function() return pc.RotationInput end)
    if ok and r then
        local y = 0; local p = 0
        local oky, yv = pcall(function() return r.Yaw end)
        local okp, pv = pcall(function() return r.Pitch end)
        if oky and type(yv) == "number" then y = yv end
        if okp and type(pv) == "number" then p = pv end
        return y, p
    end
    return 0, 0
end
-- 鼠标旋转：拦 PlayerController 的鼠标轴向调用（游戏捕获鼠标时才会触发）
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:AddYawInput", function(Context, Val)
        local v = tonumber(Val) or 0
        M.yawIn = M.yawIn + v
        M.nRot = M.nRot + 1
        M.lastYaw = v
        M.lastHookT = os.clock()
    end)
end)
pcall(function()
    RegisterHook("/Script/Engine.PlayerController:AddPitchInput", function(Context, Val)
        local v = tonumber(Val) or 0
        M.pitchIn = M.pitchIn + v
        M.nRot = M.nRot + 1
        M.lastPitch = v
        M.lastHookT = os.clock()
    end)
end)

local function ourSet(pc, target)
    S.setting = true
    pcall(function() pc:SetViewTargetWithBlend(target, 0.0, 0, 0.0, false) end)
    S.setting = false
end
-- 用 post-hook：游戏原函数把 ViewTarget 改到演出相机之后再夺回，
-- 否则 pre-hook 里改回会被紧随其后的原函数覆盖。
local function reassertViewTarget(Context)
    if not S.active or S.setting then return end
    if not S.cam or not S.cam:IsValid() then return end
    local ok, pc = pcall(function() return Context:get() end)
    if not ok or not pc or not pc:IsValid() then return end
    local okC, cur = pcall(function() return pc:GetViewTarget() end)
    if okC and cur and same(cur, S.cam) then return end
    S.grabs = S.grabs + 1
    if S.grabs < 5000 then ourSet(pc, S.cam) end
end
for _, path in ipairs({
    "/Script/Engine.PlayerController:SetViewTargetWithBlend",
    "/Script/Engine.PlayerController:SetViewTarget",
}) do
    pcall(function()
        RegisterHook(path, function() end, function(Context, NewViewTarget)
            reassertViewTarget(Context)
        end)
    end)
end
local function camClass()
    local c = StaticFindObject("/Script/Engine.CameraActor")
    if c and c:IsValid() then return c end
    return StaticFindObject("/Script/Engine.Actor")
end
local function poseValid(p)
    return p and (math.abs(p.X) > 1 or math.abs(p.Y) > 1 or math.abs(p.Z) > 1)
end
local function startPose(pc)
    -- 优先取 PlayerCameraManager 当前实际渲染 POV：
    -- 有些场景(如宿舍小游戏)的 ViewTarget Actor 在原点，相机偏移在组件上，
    -- 读 Actor 坐标会得到 (0,0,0) 导致 F6 一直判定 pose not ready。
    local okp, pmc = pcall(function() return pc.PlayerCameraManager end)
    if okp and pmc and pmc:IsValid() then
        local okL, l = pcall(function() return pmc:GetCameraLocation() end)
        local okR, r = pcall(function() return pmc:GetCameraRotation() end)
        if okL and okR and l and r then
            local p = { X=l.X, Y=l.Y, Z=l.Z }
            if poseValid(p) then return p, r.Yaw, r.Pitch, "pmc" end
        end
    end
    local pawn = pc.Pawn
    if pawn and pawn:IsValid() then
        local l = pawn:K2_GetActorLocation()
        local r = pawn:K2_GetActorRotation()
        local yr = math.rad(r.Yaw)
        local p = { X=l.X-math.cos(yr)*320, Y=l.Y-math.sin(yr)*320, Z=l.Z+170 }
        if poseValid(p) then return p, r.Yaw, -6, "pawn" end
    end
    local vt = pc:GetViewTarget()
    if vt and vt:IsValid() and not same(vt, pc) then
        local ok1, l = pcall(function() return vt:K2_GetActorLocation() end)
        local ok2, r = pcall(function() return vt:K2_GetActorRotation() end)
        if ok1 and ok2 and l and r then
            local p = { X=l.X, Y=l.Y, Z=l.Z }
            if poseValid(p) then return p, r.Yaw, r.Pitch, "viewTarget" end
        end
    end
    local ok3, ca = pcall(function() return FindFirstOf("CameraActor") end)
    if ok3 and ca and ca:IsValid() then
        local l = ca:K2_GetActorLocation()
        local r = ca:K2_GetActorRotation()
        local p = { X=l.X, Y=l.Y, Z=l.Z }
        if poseValid(p) then return p, r.Yaw, r.Pitch, "sceneCamera" end
    end
    return nil
end
local function enable(pc)
    local world = UEHelpers.GetWorld()
    local cls = camClass()
    if not (world and world:IsValid() and cls and cls:IsValid()) then log("world/class missing"); return end
    local p, yaw, pitch, src = startPose(pc)
    if not p then
        S.pending = true; S.pendT = 0
        log("pose not ready, waiting")
        return
    end
    S.pos = p; S.yaw = math.rad(yaw); S.pitch = math.rad(pitch)
    local tf = { Translation={X=p.X,Y=p.Y,Z=p.Z}, Rotation={X=0,Y=0,Z=0,W=1}, Scale3D={X=1,Y=1,Z=1} }
    local ok, cam = pcall(function() return world:SpawnActor(cls, tf, {}) end)
    if not ok or not cam or not cam:IsValid() then log("spawn failed: "..tostring(cam)); return end
    pcall(function() cam:K2_SetActorRotation({Pitch=pitch,Yaw=yaw,Roll=0}, true) end)
    S.orig = pc:GetViewTarget()
    S.cam = cam; S.active = true; S.grabs = 0
    M.nShake = 0; M.nFix = 0; M.shakeT = 0
    M.frames = 0; M.accT = 0; M.lastT = nil
    M.lastX, M.lastY = nil, nil; M.nRot = 0
    M.yawIn, M.pitchIn = 0, 0
    M.lastHookT = nil; M.nextPoll = 0; M.hrx, M.hry = 0, 0
    M.spacePrev = keyDown(pc, "SpaceBar") or false
    M.voiceCheck = 0
    local _, pok = analogKey(pc, "Gamepad_RightX")
    M.padApi = pok
    local hx, hy = readInput()
    M.fileX, M.fileY = hx, hy
    log(string.format("ON src=%s pos=%.0f %.0f %.0f yaw=%.0f pitch=%.0f padApi=%s helper=%s",
        src, p.X,p.Y,p.Z, yaw, pitch, tostring(pok), tostring(hx ~= nil)))
    ourSet(pc, cam)
    setActive(true)
    S.cutDisabled = 0
    scanSequencePlayers()
    if (S.cutDisabled or 0) > 0 then
        log("disabled sequence camera cuts: " .. tostring(S.cutDisabled))
    end
end
local function disable(pc)
    local orig = S.orig
    S.active = false
    setActive(false)
    resumeTimeIfStopped()
    restoreSequenceCuts()
    if orig and orig:IsValid() then
        S.setting = true
        pcall(function() pc:SetViewTargetWithBlend(orig, 0.15, 0, 0.0, false) end)
        S.setting = false
    end
    if S.cam and S.cam:IsValid() then pcall(function() S.cam:K2_DestroyActor() end) end
    S.cam = nil
    local avg = (M.frames and M.frames > 0) and (M.accT / M.frames) or 0
    log(string.format("OFF grabs=%d shake=%d fix=%d rot=%d frames=%d avgdt=%.1fms last=%.1f/%.1f",
        S.grabs, M.nShake or 0, M.nFix or 0, M.nRot,
        M.frames or 0, avg * 1000, M.lastYaw, M.lastPitch))
end

local loopHandle = nil
local function frame()
    if _G.__fcGen ~= myGen then
        setActive(false)
        resumeTimeIfStopped()
        restoreSequenceCuts()
        if loopHandle and CancelDelayedAction then pcall(CancelDelayedAction, loopHandle) end
        return true
    end
    local pc = getPC(); if not pc then return false end
    if S.pending then
        S.pendT = (S.pendT or 0) + 1
        if S.pendT > 900 then
            S.pending = false
            log("pose timeout")
            return false
        end
        local p = startPose(pc)
        if p and (math.abs(p.X) > 1 or math.abs(p.Y) > 1 or math.abs(p.Z) > 1) then
            S.pending = false
            enable(pc)
        end
        return false
    end
    if not S.active then return false end
    if not S.cam or not S.cam:IsValid() then
        S.active = false
        resumeTimeIfStopped()
        return false
    end

    M.shakeT = (M.shakeT or 0) + 1

    -- 兜底：如果演出 Sequence 不是通过 Play() 启动（或 hook 没赶上），
    -- 定期扫一遍现存 SequencePlayer，补上禁用镜头切换
    S.seqScan = (S.seqScan or 0) + 1
    if S.seqScan >= 10 then
        S.seqScan = 0
        scanSequencePlayers()
    end

    -- 每帧检查 ViewTarget：游戏（Sequencer / 切镜头）一设回去就立刻夺回，
    -- 让渲染时的 POV 始终是我们的相机，不会两个机位交替（那就是抖的来源）
    local cur = pc:GetViewTarget()
    if not same(cur, S.cam) then
        scanSequencePlayers()
        ourSet(pc, S.cam)
    end

    -- 镜头震动/镜头动画：PlayerCameraManager 每帧都会把它们叠加到最终 POV 上，
    -- 自由相机同样会被震，所以要持续清掉
    local okp, pmc = pcall(function() return pc.PlayerCameraManager end)
    if okp and pmc and pmc:IsValid() then
        if M.shakeT % 10 == 0 then
            local okc, arr = pcall(function() return pmc.ActiveCameraShakes end)
            if okc and arr then
                local okn, n = pcall(function() return #arr end)
                if okn and type(n) == "number" and n > 0 then
                    M.nShake = (M.nShake or 0) + 1
                end
            end
        end
        pcall(function() pmc:StopAllCameraShakes(true) end)
        pcall(function() pmc:StopAllCameraAnimations(true) end)
    end



    -- 用真实时间差：LoopAsync 的间隔和游戏帧率不同步时，
    -- 固定 1/60 会让相机每两帧才更新一次，移动/转向看上去在抖
    local now = os.clock()
    local dt = (M.lastT and (now - M.lastT)) or (1.0/60.0)
    M.lastT = now
    if dt <= 0 or dt > 0.1 then dt = 1.0/60.0 end
    M.frames = (M.frames or 0) + 1
    M.accT = (M.accT or 0) + dt
    local slow = keyDown(pc, "LeftControl") or keyDown(pc, "RightControl")
    local fast = keyDown(pc, "LeftShift") and not slow
    local slowMul = slow and SLOW_FACTOR or 1.0
    local step = (fast and SPEED_FAST or SPEED) * slowMul * dt
    local vstep = (fast and VSPEED_FAST or VSPEED) * slowMul * dt
    local turn = TURN_SPEED * dt * (fast and 2.0 or 1.0)

    -- 空格：切换全局时间停止（只在按下的那一帧触发）
    local spaceNow = keyDown(pc, "SpaceBar")
    if spaceNow and not M.spacePrev then toggleTimeStop() end
    M.spacePrev = spaceNow
    if S.timeStopped then
        M.voiceCheck = (M.voiceCheck or 0) + 1
        if M.voiceCheck >= 15 then
            M.voiceCheck = 0
            pauseCurrentVoice()
        end
    end

    if keyDown(pc, "Left")  then S.yaw = S.yaw - turn end
    if keyDown(pc, "Right") then S.yaw = S.yaw + turn end
    if keyDown(pc, "Up")    then S.pitch = S.pitch + turn end
    if keyDown(pc, "Down")  then S.pitch = S.pitch - turn end

    -- 手柄右摇杆：优先走游戏输入（兼容各类已映射设备），取不到再用助手的 XInput
    local avx, aokx = analogKey(pc, "Gamepad_RightX")
    local avy, aoky = analogKey(pc, "Gamepad_RightY")
    local gx, gy = 0, 0
    if aokx and aoky and (avx ~= 0 or avy ~= 0) then
        gx, gy = deadzone(avx), deadzone(avy)
    else
        gx, gy = deadzone(M.hrx or 0), deadzone(M.hry or 0)
    end
    if gx ~= 0 then S.yaw = S.yaw + gx * STICK_TURN * dt end
    if gy ~= 0 then S.pitch = S.pitch + gy * STICK_TURN * dt end

    -- 鼠标 A：游戏捕获鼠标（3D 关卡）时由 AddYawInput/AddPitchInput 的 hook 累积
    if M.yawIn ~= 0 or M.pitchIn ~= 0 then
        S.yaw = S.yaw + math.rad(M.yawIn) * ROT_SENS
        S.pitch = S.pitch - math.rad(M.pitchIn) * ROT_SENS
        M.yawIn, M.pitchIn = 0, 0
    end
    -- 鼠标 B：互动/UI 场景里游戏不产生视角输入，读助手的光标增量（每 8ms 一次，累计值差值不丢帧）
    if now >= (M.nextPoll or 0) then
        M.nextPoll = now + 0.008
        local fdx, fdy, frx, fry = readInput()
        if fdx then
            if M.fileX == nil then M.fileX, M.fileY = fdx, fdy end
            local mdx, mdy = fdx - M.fileX, fdy - M.fileY
            M.fileX, M.fileY = fdx, fdy
            if math.abs(mdx) > 5000 or math.abs(mdy) > 5000 then mdx, mdy = 0, 0 end
            local hookActive = (M.lastHookT and (now - M.lastHookT) < 0.25) or false
            if not hookActive then
                if mdx ~= 0 then S.yaw = S.yaw + math.rad(mdx * MOUSE_SENS) end
                if mdy ~= 0 then S.pitch = S.pitch - math.rad(mdy * MOUSE_SENS) end
            end
            M.hrx, M.hry = frx / 1000, fry / 1000
        end
    end

    if S.pitch >  1.55 then S.pitch =  1.55 end
    if S.pitch < -1.55 then S.pitch = -1.55 end

    local cp, sp = math.cos(S.pitch), math.sin(S.pitch)
    local fx, fy = cp*math.cos(S.yaw), cp*math.sin(S.yaw)
    local rx, ry2 = -math.sin(S.yaw), math.cos(S.yaw)
    if keyDown(pc,"W") then S.pos.X=S.pos.X+fx*step; S.pos.Y=S.pos.Y+fy*step; S.pos.Z=S.pos.Z+sp*step end
    if keyDown(pc,"S") then S.pos.X=S.pos.X-fx*step; S.pos.Y=S.pos.Y-fy*step; S.pos.Z=S.pos.Z-sp*step end
    if keyDown(pc,"D") then S.pos.X=S.pos.X+rx*step; S.pos.Y=S.pos.Y+ry2*step end
    if keyDown(pc,"A") then S.pos.X=S.pos.X-rx*step; S.pos.Y=S.pos.Y-ry2*step end
    if keyDown(pc,"E") then S.pos.Z=S.pos.Z+vstep end
    if keyDown(pc,"Q") then S.pos.Z=S.pos.Z-vstep end

    local loc = {X=S.pos.X,Y=S.pos.Y,Z=S.pos.Z}
    local rot = {Pitch=math.deg(S.pitch),Yaw=math.deg(S.yaw),Roll=0}
    local okSet = pcall(function() S.cam:K2_SetActorLocationAndRotation(loc, rot, false, {}, true) end)
    if not okSet then
        pcall(function() S.cam:K2_SetActorLocation(loc, false, {}, true) end)
        pcall(function() S.cam:K2_SetActorRotation(rot, true) end)
    end
    return false
end

RegisterKeyBindAsync(Key.F6, {}, function()
    local pc = getPC(); if not pc then return end
    if S.active then disable(pc)
    elseif S.pending then S.pending = false; log("pending cancelled")
    else enable(pc) end
end)
local frameLoop = false
pcall(function()
    if EngineTickAvailable ~= false then
        loopHandle = LoopInGameThreadAfterFrames(1, frame)
        frameLoop = loopHandle ~= nil
    end
end)
if not frameLoop then
    loopHandle = nil
    LoopAsync(1, frame)
end
log("v32 ready (F6) gen=" .. myGen .. " loop=" .. (frameLoop and "frame" or "async"))
