# Tampere Bus Departures — Design Doc

Single-file web app (`index.html`, no build step, no dependencies) showing the **next 10 buses**
at three Tampere TKL stops: **2585 Metsolankatu**, **2587 Mittaripolku**, **2517 Talvitie**.
Shows line number, direction (headsign), scheduled vs predicted time, and on-time/delay status.
Auto-updates. Works on mobile + desktop, light + dark mode.

## 1. Data sources (verified live 2026-12-28)

All from the ItsFactory / HSL Journeys API. Plain GET, JSON, CORS `Access-Control-Allow-Origin: *`,
no API key. Base: `https://data.itsfactory.fi/journeys/api/1`

### 1a. Timetable (static schedule)
`GET /journeys?stopPointId=2585` (also 2587, 2517) — ~15 KB each, 30 journeys.
Body = array of journeys. Each journey:
- `calls[]`: ordered stops; each has `arrivalTime`/`departureTime` as **"HH:MM:SS"** (local, naive)
  and `stopPoint.shortName` (stop ID, e.g. "2585"). Find the call whose `stopPoint.url` ends with
  the stop ID → that's the scheduled time at our stop.
- `headSign`: destination display (e.g. "Sorin aukio") = direction info.
- `lineUrl`: `.../lines/12` → line number.
- `directionId`: "0"/"1".
- `dayTypes`: e.g. `["monday","tuesday","wednesday","thursday"]` — which weekdays it runs.
- `dayTypeExceptions`: `{from:"YYYY-MM-DD", to:"YYYY-MM-DD", runs:"no"|"yes"}` — override ranges.
- `wheelchairAccessible`: boolean.
- `activityUrl`: contains `journeyRef=12_1015_0574_7023` (lineId_originDepTime_destStopId_originStopId).
- `departureTime`/`arrivalTime`: journey origin/destination times.

**Runs-today logic**: today's weekday name (from local date) must be in `dayTypes`, UNLESS today's
date falls inside an exception range with `runs:"no"` (then it doesn't run; `runs:"yes"` overrides).
Compare dates as local `YYYY-MM-DD` strings.

### 1b. Real-time stop monitoring
`GET /stop-monitoring?stops=2585,2587,2517` — one call, ~5 KB. Body = object keyed by stop ID,
each an array of vehicles approaching that stop (typically 1–3). Each vehicle:
- `lineRef`: line number ("12").
- `directionRef`, `originShortName`, `destinationShortName`, `originAimedDepartureTime`
  (ISO datetime with +02:00 offset).
- `delay`: ISO 8601 duration, e.g. `"P0Y0M0DT0H3M57.000S"` (positive = late) or
  `"-P0Y0M0DT0H1M58.000S"` (early). Parse robustly (regex on H/M/S; handle leading `-`).
- `vehicleAtStop` (in `call`): boolean — bus is at/past the stop.
- `call.expectedArrivalTime` / `expectedDepartureTime`: ISO datetime (predicted).
- `call.aimedArrivalTime` / `aimedDepartureTime`: ISO datetime (scheduled).
- `call.arrivalStatus` / `departureStatus`: `"onTime"` | `"delayed"`.

**Matching live vehicle → scheduled journey**: build `journeyRef` from the live record as
`lineRef + "_" + HHMM(from originAimedDepartureTime local time) + "_" + destinationShortName + "_" + originShortName`
and compare against the `journeyRef` embedded in each static journey's `activityUrl`.
Fallback match if no ref match: same `lineRef` and `aimedDepartureTime` at our stop within ±2 min.
Matched journeys show predicted times + delay; unmatched journeys show schedule only.

### 1c. Polling
- Timetable: fetch all 3 stops on load, then every **5 minutes**.
- Stop-monitoring: every **20 seconds** (be polite; this is a family page, not a ticker).
- Countdown labels tick client-side every **1 second** from the best-known arrival time.
- Keep last good data on network error; show a "connection lost — showing last known data"
  banner; retry with backoff (20 s → 40 s → 80 s, capped).

## 2. Display algorithm (per stop)

1. From timetable: all journeys running today → scheduled departure time at this stop.
2. From stop-monitoring: live vehicles for this stop → predicted arrival, delay, status.
3. Merge: each scheduled journey gets replaced/augmented by its matched live vehicle
   (predicted time, delay chip, vehicleAtStop). Live vehicles with no schedule match are shown
   as extra rows marked "live" (predicted time only).
4. Drop journeys whose time is more than 30 s in the past (unless `vehicleAtStop`).
5. Sort by effective time (predicted if available else scheduled), ascending.
6. Take next **10**.
7. If fewer than 10 future buses exist, show what exists + a note ("no more departures today").

## 3. UI

Single page, vanilla HTML/CSS/JS, system font stack, CSS custom properties for theming.

- **Header**: app title "Tampere bus departures" + last-updated indicator ("updated 12 s ago",
  ticks every second) + theme toggle button (☀/🌙, remembers choice in `localStorage`,
  defaults to `prefers-color-scheme`).
- **Stop tabs**: three big buttons — Metsolankatu (2585) · Mittaripolku (2587) · Talvitie (2517).
  Selected tab persists in `localStorage`. Each tab shows a small count badge when it has data.
- **Departure list** (max 10 rows), each row:
  - **Line badge**: rounded pill with line number, colored per line (hash line number → hue;
    consistent across sessions).
  - **Direction**: headsign text (e.g. "Sorin aukio"); for live-only rows use destination stop
    short name → fetch name lazily via `/stop-points/{id}` and cache.
  - **Times**: scheduled time (gray, strikethrough-ish muted) and predicted time (bold).
    If no delay: show one time only.
  - **Delay chip**: green "on time" dot / amber "+2 min" / red "+5 min"; negative delay = "early"
    chip (amber too, but text says early). Use `arrivalStatus` when present, else compute from
    delay duration (|delay| ≥ 60 s → delayed/early chip; else on time).
  - **Countdown**: "5 min" / "2 min 10 s" / "now" — big, right-aligned, updates every second.
    If `vehicleAtStop`: row highlighted with "boarding now" state (green left border).
  - **Wheelchair icon** ♿ (small, muted) when `wheelchairAccessible` (schedule rows only).
- **States**: loading skeleton rows; error banner; empty-stop note; "10 more not shown" is not
  needed — max 10 by design.
- **Responsive**: ≤ 600 px → single column, rows stack line/direction above times, tap targets
  ≥ 44 px. Desktop → max-width 720 px centered card layout.
- **Theming**: light + dark via CSS variables on `html[data-theme]`; also respect
  `prefers-color-scheme` when no saved choice. Contrast ≥ 4.5:1 for all text.
- **No external resources** (no fonts, no CDNs, no images) — everything inline.

## 4. Family-friendly extras

- Big countdown + "boarding now" highlight (kids can read it).
- Wheelchair-accessible bus badge.
- Delay chips in plain language: "on time", "+3 min late", "early".
- Last-updated + auto-refresh indicator so parents know data is fresh.
- Stop tabs remember last choice.

## 5. Robustness checklist

- ISO duration parser handles `-P...`, missing fields, `PT#M#S`.
- Naive "HH:MM:SS" schedule times attached to today's local date; if that time already passed,
  it's filtered out (step 4) — no midnight wrap handling needed for a 30-journey window.
- Timezone: all live datetimes carry offsets; use `new Date(iso)` and format with `toLocaleTimeString`.
- If timetable fetch fails but stop-monitoring works, show live rows only (and vice versa).
- Guard against empty `body`, missing `calls`, duplicate vehicles (dedupe by `vehicleRef` + stop).
- Page must work when opened via `file://` (no CORS issues since API allows `*`; test in browser).