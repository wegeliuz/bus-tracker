# Build schedule.json from the Tampere GTFS feed for the stops shown in index.html.
#
# Source: https://data.itsfactory.fi/journeys/files/gtfs/latest/gtfs_tampere.zip
# Run:    pwsh -ExecutionPolicy Bypass -File tools\build-schedule.ps1
#
# Output shape (consumed by index.html):
#   { "version", "generatedAt", "stops": [...],
#     "heads": ["..."],                       # destination headsign strings
#     "services": [{"id","start","end","dows":[mo..su 0/1]}],
#     "serviceDates": [{"id","date","type"}], # 1 = added service, 2 = removed
#     "trips": [{"r","d","os","o","h","s","t":{"<stopId>": sec}}] }
#   r = route short name, d = GTFS direction_id, os = origin stop id,
#   o = origin departure seconds from midnight (may exceed 86400),
#   h = index into heads, s = service id, t = seconds at each tracked stop.
#
# The live vehicle feed identifies trips as "<line>_<aimedOriginHHMM>_<originStop>_<dest>",
# so r/os/o are what index.html matches live vehicles against.

$ErrorActionPreference = "Stop"
$stops = @("2585", "2587", "2517", "2596", "2514")   # keep in sync with index.html
$outPath = Join-Path (Split-Path $PSScriptRoot -Parent) "schedule.json"
$zipPath = Join-Path $env:TEMP "gtfs_tampere.zip"

if (-not (Test-Path $zipPath)) {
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

# ---- Pass 1: trips that touch a tracked stop + their times there ----
$rel = @{}      # tripId -> @{times = @{stopId -> sec}}
$stopSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$stops)
foreach ($l in ((ReadEntry "stop_times.txt") -split "`r?`n")) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $sid = $f[3].Trim('"')
  if (-not $stopSet.Contains($sid)) { continue }
  $tid = $f[0].Trim('"')
  if (-not $rel.ContainsKey($tid)) { $rel[$tid] = @{ times = @{} } }
  if (-not $rel[$tid].times.ContainsKey($sid)) { $rel[$tid].times[$sid] = ParseHms $f[1] }
}

# ---- Pass 2: origin (lowest stop_sequence) per relevant trip ----
foreach ($l in ((ReadEntry "stop_times.txt") -split "`r?`n")) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $tid = $f[0].Trim('"')
  if (-not $rel.ContainsKey($tid)) { continue }
  $seq = [int]$f[4].Trim('"')
  $rec = $rel[$tid]
  if (-not $rec.Contains("seq") -or $seq -lt $rec["seq"]) {
    $rec["seq"] = $seq
    $rec["os"] = $f[3].Trim('"')
    $rec["o"] = ParseHms $f[1]
  }
}

# ---- Routes: route_id -> short name ----
$routeShort = @{}
foreach ($l in ((ReadEntry "routes.txt") -split "`r?`n")) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $routeShort[$f[0].Trim('"')] = $f[2].Trim('"')
}

# ---- Trips metadata ----
$heads = @()          # unique headsign strings
$headIdx = @{}
$tripJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in ((ReadEntry "trips.txt") -split "`r?`n")) {
  if ($l.Length -lt 3) { continue }
  $f = $l -split ','
  $tid = $f[2].Trim('"')
  if (-not $rel.ContainsKey($tid)) { continue }
  $rec = $rel[$tid]
  $route = $routeShort[$f[0].Trim('"')]
  if (-not $route) { continue } # route missing from routes.txt: skip defensively
  $head = $f[3].Trim('"')
  if (-not $headIdx.ContainsKey($head)) { $headIdx[$head] = $heads.Count; $heads += $head }
  $times = [string]::Join(",", ($rec.times.GetEnumerator() | ForEach-Object { '"' + $_.Key + '":' + $_.Value }))
  $tripJson.Add('{"r":"' + $route + '","d":' + $f[4] + ',"os":"' + $rec["os"] + '","o":' + $rec["o"] +
    ',"h":' + $headIdx[$head] + ',"s":"' + $f[1].Trim('"') + '","t":{' + $times + '}}')
}

# ---- Calendar ----
$svcJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in ((ReadEntry "calendar.txt") -split "`r?`n")) {
  if ($l.Length -lt 3 -or $l -match '^service_id') { continue }
  $f = $l -split ','
  $dows = [string]::Join(",", ($f[1..7] | ForEach-Object { $_.Trim('"') }))
  $svcJson.Add('{"id":"' + $f[0].Trim('"') + '","start":"' + $f[8].Trim('"') + '","end":"' + $f[9].Trim('"') + '","dows":[' + $dows + ']}')
}
$excJson = [System.Collections.Generic.List[string]]::new()
foreach ($l in ((ReadEntry "calendar_dates.txt") -split "`r?`n")) {
  if ($l.Length -lt 3 -or $l -match '^service_id') { continue }
  $f = $l -split ','
  $excJson.Add('{"id":"' + $f[0].Trim('"') + '","date":"' + $f[1].Trim('"') + '","type":' + $f[2] + '}')
}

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