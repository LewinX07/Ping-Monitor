# CS2 Ping Monitor — checks CS2 servers for ping spikes, jitter and packet loss
# To run: double-click Ping-Start.bat (no administrator rights needed)

$Url        = 'https://api.steampowered.com/ISteamApps/GetSDRConfig/v1/?appid=730'
$IntervalMs = 500    # how often to ping
$TimeoutMs  = 1000   # a reply slower than this counts as lost
$SpikeMs    = 20     # spike = above the median by at least this many ms...
$SpikePart  = 0.3    # ...and by at least this fraction of the median (0.3 = 30%)
$Lost       = -1
$Pending    = -2

try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
try { $Host.UI.RawUI.WindowTitle = 'CS2 Ping Monitor' } catch {}

function Get-Pops {
    Write-Host 'Loading the Valve server list...' -ForegroundColor Cyan
    $cfg = Invoke-RestMethod -Uri $Url -UseBasicParsing
    $list = foreach ($p in $cfg.pops.PSObject.Properties) {
        $ips = @($p.Value.relays | ForEach-Object { $_.ipv4 } | Where-Object { $_ })
        if ($ips.Count -gt 0) {
            $name = $p.Value.desc
            if (-not $name) { $name = $p.Name }
            [pscustomobject]@{ Code = $p.Name; Name = $name; Ips = $ips; Ip = $ips[0]; Ping = $null }
        }
    }
    @($list | Sort-Object Name)
}

function Send-Ping($ip) {
    $pinger = New-Object System.Net.NetworkInformation.Ping
    try { $task = $pinger.SendPingAsync($ip, $TimeoutMs) } catch { $task = $null }
    [pscustomobject]@{ Pinger = $pinger; Task = $task }
}

# Ping in ms, or $Lost
function Read-Ping($job) {
    $ms = $Lost
    try {
        if ($job.Task -and $job.Task.Result.Status -eq 'Success') { $ms = [int]$job.Task.Result.RoundtripTime }
    } catch {}
    $job.Pinger.Dispose()
    $ms
}

# Tries up to 3 addresses per server and keeps the fastest one that replied
function Measure-Pops($pops) {
    Write-Host 'Measuring ping...' -ForegroundColor Cyan
    $jobs = foreach ($p in $pops) {
        foreach ($ip in ($p.Ips | Select-Object -First 3)) {
            [pscustomobject]@{ Pop = $p; Ip = $ip; Job = (Send-Ping $ip) }
        }
    }
    foreach ($j in $jobs) {
        $ms = Read-Ping $j.Job
        if ($ms -ge 0 -and ($null -eq $j.Pop.Ping -or $ms -lt $j.Pop.Ping)) {
            $j.Pop.Ping = $ms; $j.Pop.Ip = $j.Ip
        }
    }
}

function Get-Gateway {
    try {
        $r = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Where-Object { $_.NextHop -ne '0.0.0.0' } |
            Sort-Object { $_.RouteMetric + $_.InterfaceMetric } | Select-Object -First 1
        $r.NextHop
    } catch { $null }
}

function Find-Pops($pops, $tok) {
    $n = 0
    if ([int]::TryParse($tok, [ref]$n)) {
        if ($n -ge 1 -and $n -le $pops.Count) { $pops[$n - 1] }
        return
    }
    if ($tok -match '^\d{1,3}(\.\d{1,3}){3}$') {
        $addr = $null
        if ([Net.IPAddress]::TryParse($tok, [ref]$addr)) {
            return [pscustomobject]@{ Code = $tok; Name = $tok; Ips = @($tok); Ip = $tok; Ping = $null }
        }
        return
    }
    $byCode = @($pops | Where-Object { $_.Code -eq $tok })
    if ($byCode.Count -gt 0) { return $byCode }
    $pops | Where-Object { $_.Name.IndexOf($tok, [StringComparison]::OrdinalIgnoreCase) -ge 0 }
}

function Get-Stats([int[]]$samples) {
    $done = @($samples | Where-Object { $_ -ne $Pending })
    $ok   = [int[]]@($done | Where-Object { $_ -ge 0 })
    $s = [pscustomobject]@{ Total = $done.Count; Lost = $done.Count - $ok.Count; LossPct = 0.0; Min = $null; Avg = $null
        Median = $null; P99 = $null; Max = $null; Jitter = 0.0; Spikes = 0; SpikePct = 0.0; Limit = $null }
    if ($done.Count -gt 0) { $s.LossPct = 100.0 * $s.Lost / $done.Count }
    if ($ok.Count -eq 0) { return $s }

    # jitter = average difference between consecutive replies (pairs broken by a loss are skipped)
    $sum = 0.0; $cnt = 0; $prev = $Lost
    foreach ($v in $done) {
        if ($v -ge 0 -and $prev -ge 0) { $sum += [Math]::Abs($v - $prev); $cnt++ }
        $prev = $v
    }
    if ($cnt -gt 0) { $s.Jitter = $sum / $cnt }

    $sorted = [int[]]$ok.Clone(); [Array]::Sort($sorted)
    $s.Min    = $sorted[0]
    $s.Max    = $sorted[$sorted.Count - 1]
    $s.Median = $sorted[[int][Math]::Floor(($sorted.Count - 1) / 2)]
    $s.P99    = $sorted[[int][Math]::Ceiling($sorted.Count * 0.99) - 1]
    $s.Avg    = ($ok | Measure-Object -Average).Average
    $s.Limit  = $s.Median + [Math]::Max($SpikeMs, $s.Median * $SpikePart)
    $s.Spikes = @($ok | Where-Object { $_ -ge $s.Limit }).Count
    $s.SpikePct = 100.0 * $s.Spikes / $done.Count
    $s
}

# Indexes of samples with a spike or a loss
function Get-BadTicks([int[]]$samples, $stats) {
    for ($i = 0; $i -lt $samples.Count; $i++) {
        $v = $samples[$i]
        if ($v -eq $Lost -or ($v -ge 0 -and $v -ge $stats.Limit)) { $i }
    }
}

# How many bad samples coincide in time (±1 sample) with another target's
function Get-Overlap($mine, $other) {
    $set = @{}
    foreach ($i in $other) { $set[$i - 1] = 1; $set[$i] = 1; $set[$i + 1] = 1 }
    @($mine | Where-Object { $set.ContainsKey($_) }).Count
}

function Get-Verdict($s) {
    if ($s.Total -eq 0 -or $s.Lost -eq $s.Total) { return @('NO REPLY', 'DarkGray') }
    if ($s.LossPct -ge 2 -or $s.SpikePct -ge 3 -or $s.Jitter -ge 10) { return @('BAD', 'Red') }
    if ($s.LossPct -ge 0.5 -or $s.SpikePct -ge 1 -or $s.Jitter -ge 5) { return @('FAIR', 'Yellow') }
    @('EXCELLENT', 'Green')
}

$RowFmt = '{0,-30} {1,7} {2,7} {3,7} {4,7} {5,9} {6,8} {7,8}'

function Get-Row($name, $first, $s) {
    if ($name.Length -gt 30) { $name = $name.Substring(0, 30) }
    if ($null -eq $s.Avg) { return $RowFmt -f $name, $first, '—', '—', '—', '—', $s.Spikes, ('{0:0.0}%' -f $s.LossPct) }
    $RowFmt -f $name, $first, ('{0:0}' -f $s.Avg), $s.Min, $s.Max, ('{0:0.0}' -f $s.Jitter), $s.Spikes, ('{0:0.0}%' -f $s.LossPct)
}

function Test-StopKey {
    try {
        while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'Q') { return $true } }
    } catch {}
    $false
}

function Show-Live($targets, $elapsed, $total) {
    try { [Console]::SetCursorPosition(0, 0) } catch {}
    $w = 92
    Write-Host ("=== Testing: {0:hh\:mm\:ss} of {1:hh\:mm\:ss} ===   Q — finish now" -f $elapsed, $total).PadRight($w) -ForegroundColor Green
    Write-Host 'Stats for the last minute, ping in ms'.PadRight($w)
    Write-Host ''.PadRight($w)
    Write-Host ($RowFmt -f 'Server', 'now', 'avg', 'min', 'max', 'jitter', 'spikes', 'loss').PadRight($w) -ForegroundColor Cyan
    foreach ($t in $targets) {
        $take = [Math]::Min([int](60000 / $IntervalMs), $t.Samples.Count)
        $win  = [int[]]$t.Samples.GetRange($t.Samples.Count - $take, $take).ToArray()
        $s = Get-Stats $win
        $now = '...'
        for ($i = $win.Count - 1; $i -ge 0; $i--) {
            if ($win[$i] -ne $Pending) { if ($win[$i] -eq $Lost) { $now = 'lost' } else { $now = $win[$i] }; break }
        }
        $color = (Get-Verdict $s)[1]
        Write-Host (Get-Row $t.Name $now $s).PadRight($w) -ForegroundColor $color
    }
}

# Pings all targets at once and stores results in Samples; returns the time of each sample
function Start-Monitor($targets, [double]$minutes) {
    $total   = [TimeSpan]::FromMinutes($minutes)
    $times   = New-Object 'System.Collections.Generic.List[datetime]'
    $pendingJobs = New-Object 'System.Collections.Generic.List[object]'
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $nextShow = 0
    Clear-Host
    for ($tick = 0; $watch.Elapsed -lt $total; $tick++) {
        $times.Add([datetime]::Now)
        foreach ($t in $targets) {
            $t.Samples.Add($Pending)
            $pendingJobs.Add([pscustomobject]@{ Target = $t; Tick = $tick; Job = (Send-Ping $t.Ip) })
        }
        if ($watch.ElapsedMilliseconds -ge $nextShow) {
            Show-Live $targets $watch.Elapsed $total
            $nextShow = $watch.ElapsedMilliseconds + 1000
        }
        if (Test-StopKey) { break }
        $sleep = ($tick + 1) * $IntervalMs - $watch.ElapsedMilliseconds
        if ($sleep -gt 0) { Start-Sleep -Milliseconds $sleep }
        for ($i = $pendingJobs.Count - 1; $i -ge 0; $i--) {
            $j = $pendingJobs[$i]
            if ($null -eq $j.Job.Task -or $j.Job.Task.IsCompleted) {
                $j.Target.Samples[$j.Tick] = Read-Ping $j.Job
                $pendingJobs.RemoveAt($i)
            }
        }
    }
    foreach ($j in $pendingJobs) { $j.Target.Samples[$j.Tick] = Read-Ping $j.Job }
    , $times.ToArray()
}

function Get-Cause($t, $targets) {
    if ($null -eq $t.Stats.Avg) { return 'The server does not reply to ping. It may be blocked by Server Picker.' }
    if ($t.Bad.Count -lt 3) { return $null }
    $router = $targets | Where-Object { $_.IsRouter } | Select-Object -First 1
    $routerOk = $router -and $null -ne $router.Stats.Avg
    if ($routerOk -and (Get-Overlap $t.Bad $router.Bad) -ge $t.Bad.Count / 2) {
        return 'The problem looks local: your router has trouble at the same moments (Wi-Fi, cable, downloads).'
    }
    $others = @($targets | Where-Object { -not $_.IsRouter -and $_ -ne $t -and $null -ne $_.Stats.Avg })
    if ($others.Count -eq 0) {
        if ($routerOk) { return 'Your router is fine at those moments, so it is likely your ISP or the route to the server. Test 2-3 servers at once to narrow it down.' }
        return $null
    }
    $common = @($others | Where-Object { (Get-Overlap $t.Bad $_.Bad) -ge $t.Bad.Count / 2 })
    if ($common.Count -ge $others.Count / 2) {
        if ($routerOk) { return 'The problem looks like your ISP: other servers have trouble at the same moments, but your router does not.' }
        return 'Other servers have trouble at the same moments: the problem is likely at home or with your ISP.'
    }
    'The problem looks like the route to this server: the others are fine at those moments.'
}

function Show-Report($targets, $times) {
    foreach ($t in $targets) {
        $arr = [int[]]$t.Samples.ToArray()
        $t.Stats = Get-Stats $arr
        $t.Bad = @()
        if ($null -ne $t.Stats.Avg) { $t.Bad = @(Get-BadTicks $arr $t.Stats) }
    }
    Clear-Host
    Write-Host '=== RESULTS ===' -ForegroundColor Green
    Write-Host "Samples per server: $($times.Count), ping in ms"
    Write-Host ''
    Write-Host ($RowFmt -f 'Server', 'median', 'avg', 'min', 'max', 'jitter', 'spikes', 'loss') -ForegroundColor Cyan
    foreach ($t in $targets) {
        $v = Get-Verdict $t.Stats
        $med = $t.Stats.Median; if ($null -eq $med) { $med = '—' }
        Write-Host ((Get-Row $t.Name $med $t.Stats) + '  ' + $v[0]) -ForegroundColor $v[1]
    }
    foreach ($t in $targets) {
        if ($t.IsRouter) { continue }
        $cause = Get-Cause $t $targets
        $worst = @($t.Bad | Where-Object { $t.Samples[$_] -ge 0 } | Sort-Object { $t.Samples[$_] } -Descending | Select-Object -First 5 | Sort-Object)
        if (-not $cause -and $worst.Count -eq 0) { continue }
        Write-Host ''
        Write-Host $t.Name -ForegroundColor Cyan
        if ($worst.Count -gt 0) {
            $txt = @($worst | ForEach-Object { '{0:HH:mm:ss} — {1} ms' -f $times[$_], $t.Samples[$_] }) -join ';  '
            Write-Host "  Worst spikes: $txt"
            Write-Host "  99% of replies were $($t.Stats.P99) ms or better"
        }
        if ($cause) { Write-Host "  $cause" -ForegroundColor Yellow }
    }
    $ranked = @($targets | Where-Object { -not $_.IsRouter -and $null -ne $_.Stats.Avg } |
        Sort-Object { $_.Stats.LossPct * 2 + $_.Stats.SpikePct + $_.Stats.Jitter }, { $_.Stats.Median })
    if ($ranked.Count -gt 1) {
        Write-Host ''
        Write-Host "Most stable of those tested: $($ranked[0].Name)" -ForegroundColor Green
    }
}

function Save-Csv($targets, $times, $dir) {
    $lines = New-Object 'System.Collections.Generic.List[string]'
    $lines.Add('Time;' + (@($targets | ForEach-Object { $_.Name.Replace(';', ',') }) -join ';'))
    for ($i = 0; $i -lt $times.Count; $i++) {
        $vals = foreach ($t in $targets) { if ($t.Samples[$i] -eq $Lost) { 'lost' } else { $t.Samples[$i] } }
        $lines.Add($times[$i].ToString('HH:mm:ss.fff') + ';' + (@($vals) -join ';'))
    }
    $path = Join-Path $dir ('ping_{0:yyyy-MM-dd_HH-mm-ss}.csv' -f $times[0])
    [IO.File]::WriteAllLines($path, $lines, (New-Object Text.UTF8Encoding $true))
    $path
}

# --- start ---
try { $pops = @(Get-Pops) } catch {
    Write-Host "Could not download the server list: $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host 'You can still test a server by IP address.' -ForegroundColor Yellow
    Read-Host 'Enter — continue' | Out-Null
    $pops = @()
}
if ($pops.Count -gt 0) { Measure-Pops $pops }

while ($true) {
    Clear-Host
    Write-Host '=== CS2 Ping Monitor ===' -ForegroundColor Green
    Write-Host ''
    for ($i = 0; $i -lt $pops.Count; $i++) {
        $p = $pops[$i]
        if ($null -ne $p.Ping) { $ping = "$($p.Ping) ms" } else { $ping = '—' }
        Write-Host ('{0,3}. {1,-6} {2,-38} {3,8}' -f ($i + 1), $p.Code, $p.Name, $ping)
    }
    Write-Host ''
    Write-Host 'What to test: numbers, codes, names or IPs separated by spaces (e.g. 5 sto Warsaw)' -ForegroundColor Cyan
    Write-Host 'Q — quit' -ForegroundColor Cyan
    $text = "$(Read-Host '>')".Trim()
    if ($text -match '^[qQйЙ]$') { break }

    $chosen = @(); $bad = @()
    foreach ($tok in ($text -split '[\s,;]+' | Where-Object { $_ })) {
        $found = @(Find-Pops $pops $tok)
        if ($found.Count -gt 0) { $chosen += $found } else { $bad += $tok }
    }
    if ($bad.Count -gt 0) { Write-Host "Not found: $($bad -join ', ')" -ForegroundColor Yellow; Start-Sleep 2; continue }
    $chosen = @($chosen | Sort-Object Name, Code -Unique)
    if ($chosen.Count -eq 0) { continue }
    if ($chosen.Count -gt 10) { Write-Host 'You can test at most 10 servers at a time.' -ForegroundColor Yellow; Start-Sleep 2; continue }

    $minutes = 5.0
    $ans = "$(Read-Host 'How many minutes to test (Enter — 5)')".Trim().Replace(',', '.')
    if ($ans) {
        $ok = [double]::TryParse($ans, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$minutes)
        if (-not $ok -or $minutes -le 0 -or $minutes -gt 180) {
            Write-Host 'Enter a number greater than 0 and up to 180.' -ForegroundColor Yellow; Start-Sleep 2; continue
        }
    }

    $targets = @()
    $gw = Get-Gateway
    if ($gw) { $targets += [pscustomobject]@{ Name = 'Your router'; Ip = $gw; IsRouter = $true; Samples = (New-Object 'System.Collections.Generic.List[int]'); Stats = $null; Bad = @() } }
    foreach ($p in $chosen) {
        $name = $p.Name
        if (@($chosen | Where-Object { $_.Name -eq $p.Name }).Count -gt 1) { $name = "$($p.Code) $($p.Name)" }
        $targets += [pscustomobject]@{ Name = $name; Ip = $p.Ip; IsRouter = $false; Samples = (New-Object 'System.Collections.Generic.List[int]'); Stats = $null; Bad = @() }
    }

    $times = Start-Monitor $targets $minutes
    Show-Report $targets $times
    Write-Host ''
    try { Write-Host "All samples saved to: $(Save-Csv $targets $times $PSScriptRoot)" }
    catch { Write-Host "Could not save the file: $($_.Exception.Message)" -ForegroundColor Yellow }
    Read-Host 'Enter — back to menu' | Out-Null
}
