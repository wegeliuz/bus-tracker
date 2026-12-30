# Build schedule.json from the Tampere GTFS feed for the stops shown in index.html.
#
# Source: https://data.itsfactory.fi/journeys/files/gtfs/latest/gtfs_tampere.zip
# Run:    pwsh -ExecutionPolicy Bypass -File tools\build-schedule.ps1 [-Force]
#
# Output shape (consumed by index.html):
#   { "version", "generatedAt", "stops": [...],
#     "heads": ["..."],                       # destination headsign strings
#     "services": [{"id","start","end","dows":[mo..su 0/1]}],
#     "serviceDates": [{"id","date","type"}], # 1 = added service, 2 = removed
#     "trips": [{"r","d","h","s","t":{"<stopId>": sec}}] }
#   r = route short name, d = GTFS direction_id (number),
#   h = index into heads, s = service id, t = seconds at each tracked stop.
#
# index.html merges today's trips with the live feed by route + time proximity
# (every tracked platform serves a single direction), so no trip keys are needed.
#
# Known limitation: fields are split on commas, so a quoted field containing a
# comma (e.g. a headsign with ",") would shift that row's columns. This feed's
# headsigns and stop names contain none; a proper CSV parser would be slow over
# the 148 MB stop_times.txt.

param([switch]$Force)

$ErrorActionPreference = "Stop"
$stops = @("2585", "2587", "2517", "2596", "2514")   # keep in sync with index.html
$outPath = Join-Path (Split-Path $PSScriptRoot -Parent) "schedule.json"
$zipPath = Join-Path $env:TEMP "gtfs_tampere.zip"

# Re-download when forced, missing, or older than 7 days (calendars/lines drift).
if ($Force -or -not (Test-Path $zipPath) -or ((Get-Item $zipPath).LastWriteTime -lt (Get-Date).AddDays(-7))) {
  Invoke-WebRequest -Uri "https://data.itsfactory.fi/journeys/files/gtfs/latest/gtfs_tampere.zip" `
    -OutFile $zipPath -UseBasicParsing -TimeoutSec 300
}

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
function ReadEntry([string]$name) {
  $e = $zip.GetEntry($name)
  if (-not $e) { throw "missing $name in GTFS zip" }
  $sr = New-Object System.IO.StreamReader($e.Open())
  $txt = $sr.ReadToEnd()
  $sr.Close()
  return $txt
}
function ParseHms([string]$s) { # "HH:MM:SS" (may exceed 23:59:59) -> seconds
  $p = $s.Trim('"').Split(':')
  return [int]$p[0] * 3600 + [int]$p[1] * 60 + [int]$p[2]
}
# Resolve column positions from a CSV header row instead of hardcoding order
# (this feed's trips.txt is not in standard GTFS column order).
function ColumnMap([string]$headerLine) {
  $fields = $headerLine.Split(',')
  $map = @{}
  for ($i = 0; $i -lt $fields.Count; $i++) { $map[$fields[$i].Trim('"')] = $i }
  return $map
}
function RequireCols($map, [string[]]$names, [string]$file) {
  foreach ($n in $names) { if (-not $map.ContainsKey($n)) { throw "$file : missing column $n" } }
}

# ---- Pass 1: trips that touch a tracked stop + their times there ----
$stLines = (ReadEntry "stop_times.txt") -split "`r?`n"
$stCol = ColumnMap $stLines[0]
RequireCols $stCol @("trip_id", "arrival_time", "stop_id", "stop_sequence") "stop_times.txt"
$rel = @{}      # tripId -> @{times = @{stopId -> sec}; seq = int; }
$stopSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$stops)
foreach ($l in $stLines) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $sid = $f[$stCol["stop_id"]].Trim('"')
  if (-not $stopSet.Contains($sid)) { continue }
  $tid = $f[$stCol["trip_id"]].Trim('"')
  if (-not $rel.ContainsKey($tid)) { $rel[$tid] = @{ times = @{} } }
  if (-not $rel[$tid].times.ContainsKey($sid)) { $rel[$tid].times[$sid] = ParseHms $f[$stCol["arrival_time"]] }
}

# ---- Pass 2: origin (lowest stop_sequence) per relevant trip ----
# (kept for trip diagnostics only; index.html matches by route + time proximity)
foreach ($l in $stLines) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $tid = $f[$stCol["trip_id"]].Trim('"')
  if (-not $rel.ContainsKey($tid)) { continue }
  $seq = [int]$f[$stCol["stop_sequence"]].Trim('"')
  $rec = $rel[$tid]
  if (-not $rec.Contains("seq") -or $seq -lt $rec["seq"]) { $rec["seq"] = $seq }
}
$stLines = $null # free the 148 MB line array before loading the other files

# ---- Routes: route_id -> route_short_name ----
$rtLines = (ReadEntry "routes.txt") -split "`r?`n"
$rtCol = ColumnMap $rtLines[0]
RequireCols $rtCol @("route_id", "route_short_name") "routes.txt"
$routeShort = @{}
foreach ($l in $rtLines) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $routeShort[$f[$rtCol["route_id"]].Trim('"')] = $f[$rtCol["route_short_name"]].Trim('"')
}
$rtLines = $null

# ---- Trips metadata ----
$trLines = (ReadEntry "trips.txt") -split "`r?`n"
$trCol = ColumnMap $trLines[0]
RequireCols $trCol @("route_id", "service_id", "trip_id", "trip_headsign", "direction_id") "trips.txt"
$heads = @()          # unique headsign strings
$headIdx = @{}
$tripJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in $trLines) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $tid = $f[$trCol["trip_id"]].Trim('"')
  if (-not $rel.ContainsKey($tid)) { continue }
  $route = $routeShort[$f[$trCol["route_id"]].Trim('"')]
  if (-not $route) { continue } # route missing from routes.txt: skip defensively
  $head = $f[$trCol["trip_headsign"]].Trim('"')
  if (-not $headIdx.ContainsKey($head)) { $headIdx[$head] = $heads.Count; $heads += $head }
  $dir = [int]$f[$trCol["direction_id"]].Trim('"')
  $times = [string]::Join(",", ($rel[$tid].times.GetEnumerator() | ForEach-Object { '"' + $_.Key + '":' + $_.Value }))
  $tripJson.Add('{"r":"' + $route + '","d":' + $dir + ',"h":' + $headIdx[$head] +
    ',"s":"' + $f[$trCol["service_id"]].Trim('"') + '","t":{' + $times + '}}')
}
$trLines = $null

# ---- Calendar ----
$calLines = (ReadEntry "calendar.txt") -split "`r?`n"
$calCol = ColumnMap $calLines[0]
RequireCols $calCol (@("service_id", "start_date", "end_date") + @("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")) "calendar.txt"
$svcJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in $calLines) {
  if ($l.Length -lt 3 -or $l -match '^service_id') { continue }
  $f = $l -split ','
  $dows = [string]::Join(",", $(foreach ($d in @("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")) { $f[$calCol[$d]].Trim('"') }))
  $svcJson.Add('{"id":"' + $f[$calCol["service_id"]].Trim('"') + '","start":"' + $f[$calCol["start_date"]].Trim('"') + '","end":"' + $f[$calCol["end_date"]].Trim('"') + '","dows":[' + $dows + ']}')
}
$calLines = $null
$cdLines = (ReadEntry "calendar_dates.txt") -split "`r?`n"
$cdCol = ColumnMap $cdLines[0]
RequireCols $cdCol @("service_id", "date", "exception_type") "calendar_dates.txt"
$excJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in $cdLines) {
  if ($l.Length -lt 3 -or $l -match '^service_id') { continue }
  $f = $l -split ','
  $excJson.Add('{"id":"' + $f[$cdCol["service_id"]].Trim('"') + '","date":"' + $f[$cdCol["date"]].Trim('"') + '","type":' + $f[$cdCol["exception_type"]].Trim('"') + '}')
}
$cdLines = $null

$zip.Dispose()

$json = '{"version":"' + (Get-Date -Format "yyyy-MM-dd HH:mm") + ' (gtfs_tampere.zip, data.itsfactory.fi)",' +
  '"stops":[' + ([string]::Join(",", ($stops | ForEach-Object { '"' + $_ + '"' }))) + '],' +
  '"heads":[' + ([string]::Join(",", ($heads | ForEach-Object { $_ | ConvertTo-Json }))) + '],' +
  '"services":[' + [string]::Join(",", $svcJson) + '],' +
  '"serviceDates":[' + [string]::Join(",", $excJson) + '],' +
  '"trips":[' + [string]::Join(",", $tripJson) + ']}'

[System.IO.File]::WriteAllText($outPath, $json, [System.Text.UTF8Encoding]::new($false))
"trips: " + $tripJson.Count + "  heads: " + $heads.Count + "  services: " + $svcJson.Count + "  dates: " + $excJson.Count
"written: " + $outPath + " (" + [math]::Round((Get-Item $outPath).Length / 1KB) + " KB)"