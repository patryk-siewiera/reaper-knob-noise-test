# reaper-knob-noise-test

A REAPER ReaScript that automatically tests every knob of an audio plugin for parameter noise, clicks, pops, or unwanted artifacts that occur when a control is swept.

## What it does

1. Opens a new REAPER project tab and inserts the target plugin on a track.
2. Builds a timeline where each parameter gets its own time slot. Inside that slot the parameter is swept 0 → 1 → 0 while all other parameters sit at their resting values.
3. Waits for the plugin to fully load (DSP, IRs, etc.), then renders the full timeline to a WAV file.
4. Reads the rendered audio back, measures the peak dBFS of every region, and color-codes the REAPER markers:
   - **Red** — peak is above `NOISE_THRESHOLD_DB` (noisy)
   - **Orange** — peak is within `NEAR_DB` of the threshold (borderline)
5. Prints a full per-parameter report to the REAPER console.

The rendered file and its containing folder are placed under `<script dir>/mixdown/` by default.

## Requirements

- [REAPER](https://www.reaper.fm/) 
- The plugin you want to test already installed and visible in REAPER's FX browser

## Installation

1. Copy `reaper-knob-noise-test.lua` anywhere on your machine (e.g. your REAPER Scripts folder).
2. Open REAPER → **Actions** → **ReaScript: Load...** → select the file → **Run**.

## Usage

1. Open REAPER's **FX browser** (right-click a track → **Add FX**, or **View → FX Browser**).
2. Find the plugin you want to test, right-click it, and choose **Rename plugin** — this shows you the exact name REAPER uses internally.
3. Copy that name.
4. Open `reaper-knob-noise-test.lua` in a text editor and replace the placeholder in:
   ```lua
   local PLUGIN_NAME = "--plugin--name--" -- exact name as shown in REAPER's FX browser
   ```
   with the name you copied, e.g.:
   ```lua
   local PLUGIN_NAME = "VST3: Surge XT (Surge Synth Team)"
   ```
5. Save the script and run it via **Actions → ReaScript: Run** (or re-load it).

## Configuration

All options are at the top of the script.

### Required

| Variable | Description |
|---|---|
| `PLUGIN_NAME` | Exact plugin name as shown in REAPER's FX browser |

### Timing

| Variable | Default | Description |
|---|---|---|
| `SLOT_SEC` | `1.0` | Duration of each parameter's time slot (seconds) |
| `GESTURE_SEC` | `0.5` | Duration of the 0→1→0 sweep within a slot |
| `LEAD_SEC` | `5.0` | Silent baseline recorded before any parameter is swept (`0` to skip) |
| `TAIL_SEC` | `1.0` | Extra silence rendered after the last sweep |
| `LOAD_WAIT_SEC` | `2.0` | Real-time delay before rendering starts, allowing the plugin to fully initialise |

### Parameters

| Variable | Default | Description |
|---|---|---|
| `DEFAULT_VALUE` | `0.5` | Resting normalised value used when a parameter's current value cannot be read |
| `MAX_PARAMS` | `0` | Cap the number of parameters tested (`0` = all) — useful for a quick sanity check |
| `EXCLUDE_PARAMS` | see script | List of parameter name globs to skip entirely |
| `PIN_PARAMS` | see script | List of `{ glob, value }` pairs — matching parameters are held flat at the given value for the entire render (e.g. keep a gate or section switch in a known state) |

Globs are case-insensitive and support `*` (any characters) and `?` (any single character). First match wins for `PIN_PARAMS`.

### Output

| Variable | Default | Description |
|---|---|---|
| `BITDEPTH` | `24` | WAV bit depth: `16`, `24`, or `32` |
| `OUT_NAME` | `nil` | Output file stem; `nil` = auto-generated as `<plugin>__<format>__<version>` |
| `OUT_DIR` | `nil` | Output directory; `nil` = `<script dir>/mixdown/<timestamp>__<plugin>__<format>__<version>` |

### Analysis

| Variable | Default | Description |
|---|---|---|
| `ANALYZE` | `true` | Run post-render peak analysis and color the regions |
| `NOISE_THRESHOLD_DB` | `-50.0` | Regions peaking above this level (dBFS) are flagged red |
| `NEAR_DB` | `5.0` | Regions within this many dB below the threshold are flagged orange |

## Output

- **WAV file** — stereo, project sample rate, at the configured bit depth, with one region per parameter, regions are embeded inside file!
- **Console log** — per-region peak dBFS table and a summary listing any parameters that exceeded the threshold.
- **REAPER markers/regions** — color-coded directly in the project so you can jump straight to a noisy parameter.

## Example console output

```
Plugin inserted; waiting 2.0s for it to load before render...

Peak analysis (2ch, 44100Hz), threshold -50.0 dBFS:

  [  0.00s] baseline-after-load-no-param-changes      -inf dBFS
  [  5.00s] P001 Filter Cutoff                        -62.14 dBFS
  [  6.00s] P002 Resonance                            -47.83 dBFS  ABOVE
  [  7.00s] P003 Drive                                -38.01 dBFS  ABOVE
  ...

2 of 24 region(s) peak above -50.0 dBFS.
    P002 Resonance                              -47.83 dBFS
    P003 Drive                                  -38.01 dBFS
```
