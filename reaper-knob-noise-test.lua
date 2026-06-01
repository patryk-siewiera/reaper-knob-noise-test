--[[
  reaper-test.lua - parameter-noise test for audio effect plugins.
  Run: Actions > "ReaScript: Load..." > pick this file > Run.
--]]

--------------------------------------------------------------------------------
-- CONFIG
--------------------------------------------------------------------------------
local PLUGIN_NAME    = "--plugin--name--" -- exact name as shown in REAPER's FX browser

-- Timing (seconds)
local SLOT_SEC       = 1.0   -- length of each parameter's time slot
local GESTURE_SEC    = 0.5   -- length of the sweep within a slot
local LEAD_SEC       = 5.0   -- silent baseline at the start (0 = none)
local TAIL_SEC       = 1.0   -- extra render time after the last gesture
local LOAD_WAIT_SEC  = 2.0   -- real-time wait for the plugin to load before rendering

-- Parameters
local DEFAULT_VALUE  = 0.5   -- resting value if a param's value can't be read
local MAX_PARAMS     = 0     -- 0 = all; >0 caps the count for a quick run
local LEAD_NAME      = "baseline-after-load-no-param-changes"
local EXCLUDE_PARAMS = { "Input Gain", "Output Gain", "Preset Previous", "Preset Next", "*MIDI*" }
local PIN_PARAMS     = { { "Gate Active", 0.0 }, { "Doubler*", 0.0 }, { "*Active*", 1.0 }, { "*Section*", 1.0 } }
-- Case-insensitive globs (* ?); PIN holds param flat at given value, first match wins.

-- Output
local BITDEPTH       = 24    -- WAV bit depth (16/24/32)
local OUT_NAME       = nil   -- nil = auto "<plugin>__<format>__<id>"
local OUT_DIR        = nil   -- nil = "<script dir>/mixdown/<timestamp>__<plugin>__<format>__<id>"

-- Analysis
local ANALYZE            = true
local NOISE_THRESHOLD_DB = -50.0  -- regions peaking above this (dBFS) are flagged red
local NEAR_DB            = 5.0    -- regions within this many dB below the threshold are flagged orange

--------------------------------------------------------------------------------
-- HELPERS
--------------------------------------------------------------------------------
local function log(s)
  reaper.ShowConsoleMsg(tostring(s) .. "\n")
end

local function die(s)
  reaper.ShowMessageBox(tostring(s), "reaper-test", 0)
  error(s)
end

-- Case-insensitive glob match (* and ?).
local function globMatch(name, pattern)
  local s = tostring(name):gsub("^%s*(.-)%s*$", "%1"):lower()
  local p = tostring(pattern):gsub("^%s*(.-)%s*$", "%1"):lower()
  p = p:gsub("([%(%)%.%%%+%-%[%]%^%$])", "%%%1") -- escape magic chars
  p = p:gsub("%*", ".*"):gsub("%?", ".")
  return s:match("^" .. p .. "$") ~= nil
end

local function scriptDir()
  local path = select(2, reaper.get_action_context())
  return path:match("^(.*)[/\\]") or "."
end

-- Replace non-alphanumeric runs with "_", strip leading/trailing underscores.
local function sanitizeName(name)
  local s = tostring(name):gsub("[^%w%.%-_]+", "_")
  return (s:gsub("^_+", ""):gsub("_+$", ""))
end

local function runTimestamp()
  return os.date("%y-%m-%d__%H-%M-%S")
end

--------------------------------------------------------------------------------
-- PLUGIN METADATA
--------------------------------------------------------------------------------
-- Read a named config param from an FX; returns nil if absent or empty.
local function fxCfg(track, fx, key)
  local ok, val = reaper.TrackFX_GetNamedConfigParm(track, fx, key)
  if ok and val and val ~= "" then return val end
  return nil
end

-- format is always present; version and guid (VST3 class id) are used as fallbacks.
local function gatherFxMeta(track, fx)
  local ident = fxCfg(track, fx, "fx_ident")
  return {
    format  = fxCfg(track, fx, "fx_type"), -- VST / VST3 / AU / CLAP / JS / LV2
    version = fxCfg(track, fx, "fx_version") or fxCfg(track, fx, "version"),
    guid    = ident and ident:match("{(%x+)"),
  }
end

local function appendIf(parts, value)
  if value then parts[#parts + 1] = sanitizeName(value) end
end

-- Version if reported, else the VST3 class GUID, else nil.
local function buildIdTag(m)
  if m.version then return "v" .. sanitizeName(m.version) end
  if m.guid then return "id-" .. sanitizeName(m.guid) end
  return nil
end

-- "<plugin>__<format>__<idTag>", optionally led by a prefix (e.g. timestamp).
local function buildName(plugin, m, prefix)
  local parts = {}
  appendIf(parts, prefix)
  parts[#parts + 1] = sanitizeName(plugin)
  appendIf(parts, m.format)
  appendIf(parts, buildIdTag(m))
  return table.concat(parts, "__")
end

--------------------------------------------------------------------------------
-- WAV RENDER FORMAT
--------------------------------------------------------------------------------
-- Precomputed RENDER_FORMAT blobs for WAV + embedded cues at 16/24/32-bit.
local WAV_RENDER_CFG = {
  [16] = "ZXZhdxAIAAA=",
  [24] = "ZXZhdxgIAAA=",
  [32] = "ZXZhdyAIAAA=",
}
local function wavRenderCfg(bits)
  return WAV_RENDER_CFG[bits] or WAV_RENDER_CFG[24]
end

--------------------------------------------------------------------------------
-- POST-RENDER ANALYSIS
--------------------------------------------------------------------------------
-- Linear sample amplitude -> dBFS. Returns -inf for silence.
local ALMOST_ZERO = 0.0000001
local function toDbfs(value)
  if value <= ALMOST_ZERO then return -math.huge end -- avoid log(0)
  return 20.0 * math.log(value, 10)
end

-- Import rendered file as a clip on a new top track. Returns the item, or nil on failure.
local function importRenderClip(path)
  local src = reaper.PCM_Source_CreateFromFile(path)
  if not src then
    log("Analysis: could not open rendered file: " .. path)
    return nil
  end

  reaper.InsertTrackAtIndex(0, true)
  local track = reaper.GetTrack(0, 0)
  reaper.GetSetMediaTrackInfo_String(track, "P_NAME", "+24dB RENDER OUTPUT", true)

  local item = reaper.AddMediaItemToTrack(track)
  local take = reaper.AddTakeToMediaItem(item)
  reaper.SetMediaItemTake_Source(take, src)
  reaper.SetMediaItemInfo_Value(item, "D_POSITION", 0)
  reaper.SetMediaItemInfo_Value(item, "D_LENGTH", reaper.GetMediaSourceLength(src))
  reaper.SetMediaItemInfo_Value(item, "D_VOL", 10 ^ (24 / 20)) -- item gain +24 dB

  -- Build waveform peaks (mode 0 = start, 1 = run a pass until it returns 0, 2 = finish).
  if reaper.PCM_Source_BuildPeaks(src, 0) ~= 0 then
    while reaper.PCM_Source_BuildPeaks(src, 1) ~= 0 do end
    reaper.PCM_Source_BuildPeaks(src, 2)
  end
  return item
end

-- Peak amplitude of all samples in [t0, t0+len), in dBFS.
local function regionPeakDb(acc, sr, ch, t0, len)
  local sampleCount = math.floor(len * sr)
  local samples = reaper.new_array(sampleCount * ch)
  samples.clear()
  reaper.GetAudioAccessorSamples(acc, sr, ch, t0, sampleCount, samples)

  local peak = 0.0
  for i = 1, sampleCount * ch do
    local value = math.abs(samples[i])
    if value > peak then peak = value end
  end
  return toDbfs(peak)
end

-- Color region red (above threshold) or orange (within NEAR_DB). Returns true if red.
local RED    = reaper.ColorToNative(230,  60, 60) | 0x1000000
local ORANGE = reaper.ColorToNative(235, 150, 40) | 0x1000000
local function colorRegion(r, db, threshold)
  local isAbove = db > threshold
  local color = isAbove and RED or (db > threshold - NEAR_DB) and ORANGE
  if color then
    reaper.SetProjectMarker3(0, r.num, true, r.t0, r.t0 + r.len, r.name, color)
  end
  return isAbove
end

-- Measure and log peak dBFS per region; color loud ones.
local function analyzeRegions(path, regions, threshold)
  local item = importRenderClip(path)
  if not item then return end

  local take = reaper.GetActiveTake(item)
  local src  = reaper.GetMediaItemTake_Source(take)
  local sr   = reaper.GetMediaSourceSampleRate(src)
  local ch   = reaper.GetMediaSourceNumChannels(src)
  local acc  = reaper.CreateTakeAudioAccessor(take)

  log(string.format("\nPeak analysis (%dch, %dHz), threshold %.1f dBFS:\n", ch, sr, threshold))

  local above = {} -- { name, db } for the trailing summary
  for _, r in ipairs(regions) do
    local db = regionPeakDb(acc, sr, ch, r.t0, r.len)
    local isAbove = colorRegion(r, db, threshold)
    if isAbove then above[#above + 1] = { name = r.name, db = db } end
    local dbStr = (db == -math.huge) and "   -inf" or string.format("%7.2f", db)
    log(string.format("  [%6.2fs] %-40s %s dBFS%s", r.t0, r.name, dbStr, isAbove and "  ABOVE" or ""))
  end

  log(string.format("\n%d of %d region(s) peak above %.1f dBFS.", #above, #regions, threshold))
  for _, a in ipairs(above) do
    log(string.format("    %-40s %7.2f dBFS", a.name, a.db))
  end

  reaper.DestroyAudioAccessor(acc)
  reaper.UpdateArrange()
end

--------------------------------------------------------------------------------
-- PROJECT SETUP
--------------------------------------------------------------------------------
local function createPluginTrack(proj)
  reaper.Main_OnCommand(40859, 0) -- New project tab
  reaper.InsertTrackAtIndex(0, true)
  local track = reaper.GetTrack(proj, 0)
  reaper.GetSetMediaTrackInfo_String(track, "P_NAME", PLUGIN_NAME, true)

  local fx = reaper.TrackFX_AddByName(track, PLUGIN_NAME, false, -1)
  if fx < 0 then die("Plugin not found: " .. PLUGIN_NAME) end
  return track, fx
end

local function pinValueFor(name)
  for _, rule in ipairs(PIN_PARAMS) do
    if globMatch(name, rule[1]) then return rule[2] end
  end
  return nil
end

local function isExcluded(name)
  for _, pat in ipairs(EXCLUDE_PARAMS) do
    if globMatch(name, pat) then return true end
  end
  return false
end

-- Split parameters into tested / pinned, counting the excluded ones.
local function classifyParams(track, fx)
  local count = reaper.TrackFX_GetNumParams(track, fx)
  if MAX_PARAMS > 0 then count = math.min(count, MAX_PARAMS) end
  if count <= 0 then die("Plugin reports no parameters.") end

  local tested, pinned, skipped = {}, {}, 0
  for i = 0, count - 1 do
    local _, name = reaper.TrackFX_GetParamName(track, fx, i, "")
    local pin = pinValueFor(name)
    if isExcluded(name) then
      skipped = skipped + 1
    elseif pin ~= nil then
      pinned[#pinned + 1] = { idx = i, val = pin }
    else
      tested[#tested + 1] = { idx = i, name = name }
    end
  end
  if #tested == 0 then die("All parameters were excluded or pinned; nothing to test.") end
  return tested, pinned, skipped
end

--------------------------------------------------------------------------------
-- ENVELOPES + REGIONS
--------------------------------------------------------------------------------
-- Write flat envelope points across the full length for each pinned param.
local function holdPinnedParams(track, fx, pinned, totalLen)
  for _, p in ipairs(pinned) do
    local env = reaper.GetFXEnvelope(track, fx, p.idx, true)
    if env then
      reaper.DeleteEnvelopePointRange(env, 0, totalLen + 10)
      reaper.InsertEnvelopePoint(env, 0.0,           p.val, 0, 0, false, true)
      reaper.InsertEnvelopePoint(env, totalLen + 10, p.val, 0, 0, false, true)
      reaper.Envelope_SortPoints(env)
    end
  end
end

-- Sweep one parameter 0->1->0 in its slot, anchored at its current value from t=0.
local function layParameterGesture(track, fx, idx, t0, totalLen)
  local rest = reaper.TrackFX_GetParamNormalized(track, fx, idx)
  if rest == nil or rest < 0 then rest = DEFAULT_VALUE end

  local env = reaper.GetFXEnvelope(track, fx, idx, true)
  if not env then return end

  reaper.DeleteEnvelopePointRange(env, 0, totalLen + 10)
  if t0 > 0 then
    reaper.InsertEnvelopePoint(env, 0.0, rest, 0, 0, false, true)
  end
  reaper.InsertEnvelopePoint(env, t0,                     rest, 0, 0, false, true)
  reaper.InsertEnvelopePoint(env, t0 + GESTURE_SEC * 1/3, 1.0,  0, 0, false, true)
  reaper.InsertEnvelopePoint(env, t0 + GESTURE_SEC * 2/3, 0.0,  0, 0, false, true)
  reaper.InsertEnvelopePoint(env, t0 + GESTURE_SEC,       rest, 0, 0, false, true)
  reaper.Envelope_SortPoints(env)
end

-- Build project timeline: baseline region, render anchor, pinned params, and one sweep per tested param.
local function buildTimeline(proj, track, fx, tested, pinned, totalLen)
  local regions = {}
  local function addRegion(name, t0, len, num)
    reaper.AddProjectMarker2(proj, true, t0, t0 + len, name, num, 0)
    regions[#regions + 1] = { name = name, t0 = t0, len = len, num = num }
  end

  if LEAD_SEC > 0 then addRegion(LEAD_NAME, 0, LEAD_SEC, 0) end

  -- REAPER renders only where an item exists; anchor one empty item.
  reaper.CreateNewMIDIItemInProj(track, 0, totalLen, false)

  holdPinnedParams(track, fx, pinned, totalLen)

  for slot, p in ipairs(tested) do
    local t0 = LEAD_SEC + (slot - 1) * SLOT_SEC
    layParameterGesture(track, fx, p.idx, t0, totalLen)
    addRegion(string.format("P%03d %s", p.idx, p.name), t0, SLOT_SEC, slot)
  end

  return regions
end

--------------------------------------------------------------------------------
-- RENDER
--------------------------------------------------------------------------------
local function configureRender(proj, outDir, outName, totalLen)
  reaper.RecursiveCreateDirectory(outDir, 0)
  reaper.GetSetProjectInfo(proj, "RENDER_BOUNDSFLAG", 0, true) -- custom time range
  reaper.GetSetProjectInfo(proj, "RENDER_STARTPOS", 0, true)
  reaper.GetSetProjectInfo(proj, "RENDER_ENDPOS", totalLen, true)
  reaper.GetSetProjectInfo(proj, "RENDER_SETTINGS", 0, true)   -- master mix
  reaper.GetSetProjectInfo(proj, "RENDER_CHANNELS", 2, true)
  reaper.GetSetProjectInfo(proj, "RENDER_SRATE", 0, true)      -- project sample rate
  reaper.GetSetProjectInfo_String(proj, "RENDER_FILE", outDir, true)
  reaper.GetSetProjectInfo_String(proj, "RENDER_PATTERN", outName, true)
  reaper.GetSetProjectInfo_String(proj, "RENDER_FORMAT", wavRenderCfg(BITDEPTH), true)
end

local function reportSummary(fxMeta, tested, pinned, skipped, totalLen, outDir, outName)
  log(string.format(
    "Done.\n  Plugin: %s\n  Format: %s\n  Length: %.2fs\n  Params: %d tested, %d pinned, %d excluded\n  Output: %s/%s.wav",
    PLUGIN_NAME, fxMeta.format or "(n/a)",
    totalLen, #tested, #pinned, skipped, outDir, outName))
end

--------------------------------------------------------------------------------
-- MAIN
--------------------------------------------------------------------------------
local function main()
  reaper.ClearConsole()
  reaper.PreventUIRefresh(1)
  local proj = 0

  local track, fx = createPluginTrack(proj)
  local tested, pinned, skipped = classifyParams(track, fx)

  local totalLen = LEAD_SEC + #tested * SLOT_SEC + TAIL_SEC
  local regions = buildTimeline(proj, track, fx, tested, pinned, totalLen)

  local fxMeta  = gatherFxMeta(track, fx)
  local outName = OUT_NAME or buildName(PLUGIN_NAME, fxMeta)
  local outDir  = OUT_DIR  or (scriptDir() .. "/mixdown/" .. buildName(PLUGIN_NAME, fxMeta, runTimestamp()))
  configureRender(proj, outDir, outName, totalLen)

  reaper.PreventUIRefresh(-1)
  reaper.UpdateArrange()

  -- DSP/IRs load asynchronously; defer until ready or the render will be silent.
  local renderAt = reaper.time_precise() + LOAD_WAIT_SEC
  log(string.format("Plugin inserted; waiting %.1fs for it to load before render...", LOAD_WAIT_SEC))

  local function waitAndRender()
    if reaper.time_precise() < renderAt then
      reaper.defer(waitAndRender)
      return
    end

    reaper.Main_OnCommand(42230, 0) -- Render project, most recent settings, auto-close dialog
    reportSummary(fxMeta, tested, pinned, skipped, totalLen, outDir, outName)

    if ANALYZE then
      analyzeRegions(outDir .. "/" .. outName .. ".wav", regions, NOISE_THRESHOLD_DB)
    end

    reaper.TrackFX_SetOffline(track, fx, true) -- free the plugin's DSP/IRs
  end

  reaper.defer(waitAndRender)
end

reaper.Undo_BeginBlock()
main()
reaper.Undo_EndBlock("Plugin parameter noise test", -1)
