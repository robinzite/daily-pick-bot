<#
  Daily Pick Bot
  Ranks the top 5 short-priced favourites (default 1.08 - 1.23) for today and
  tomorrow using bookmaker odds, form, home/away record and injuries.
  Today's picks are posted to Discord and logged to picks.csv; earlier picks are
  graded so the running record shows whether they actually win often enough.
  docs/pick.json feeds the website in docs/index.html.

  Data: ESPN public scoreboard/injury feeds. Odds shown are DraftKings (via ESPN),
  so the price at your bookmaker will differ slightly.

  Usage:  powershell -ExecutionPolicy Bypass -File daily-pick.ps1 [-DryRun] [-Top 5]
#>
param([switch]$DryRun, [int]$Top = 5)

$ErrorActionPreference = 'Stop'
$Root   = $PSScriptRoot
$Base   = 'https://site.api.espn.com/apis/site/v2/sports'
$Log    = Join-Path $Root 'picks.csv'
$cfgPath = Join-Path $Root 'config.json'
if (-not (Test-Path $cfgPath)) { $cfgPath = Join-Path $Root 'config.example.json' }
$Cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
# on GitHub the webhook comes from a secret instead of config.json
if ($env:DISCORD_WEBHOOK_URL) { $Cfg.discordWebhookUrl = $env:DISCORD_WEBHOOK_URL }
$JsonOut = Join-Path (Join-Path $Root 'docs') 'pick.json'

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-Json($url) {
    try { return Invoke-RestMethod -Uri $url -TimeoutSec 20 }
    catch { Write-Verbose "fetch failed: $url"; return $null }
}

# ---------- odds helpers ----------
function Convert-AmericanToDecimal($a) {
    $a = @($a) | Where-Object { $null -ne $_ -and "$_" -ne '' } | Select-Object -First 1
    if ($null -eq $a) { return $null }
    if ("$a" -eq 'EVEN') { return [double]2.0 }
    $n = 0.0
    if (-not [double]::TryParse(("$a" -replace '\+', ''), [ref]$n) -or $n -eq 0) { return $null }
    if ($n -gt 0) { return [double](1 + $n / 100) } else { return [double](1 + 100 / [math]::Abs($n)) }
}

function Get-GameOdds($comp) {
    $o = $comp.odds | Select-Object -First 1
    if (-not $o) { return $null }
    $h = $null; $a = $null; $d = $null
    if ($o.moneyline) { $h = $o.moneyline.home.close.odds; $a = $o.moneyline.away.close.odds }
    if (-not $h -and $o.homeTeamOdds) { $h = $o.homeTeamOdds.moneyLine }
    if (-not $a -and $o.awayTeamOdds) { $a = $o.awayTeamOdds.moneyLine }
    if ($o.drawOdds) { $d = $o.drawOdds.moneyLine }
    $hd = Convert-AmericanToDecimal $h; $ad = Convert-AmericanToDecimal $a
    if (-not $hd -or -not $ad) { return $null }
    $hd = [double]$hd; $ad = [double]$ad
    $dd = Convert-AmericanToDecimal $d; if ($dd) { $dd = [double]$dd }
    # remove bookmaker margin to get fair probabilities
    $inv = @((1 / $hd), (1 / $ad)); if ($dd) { $inv += (1 / $dd) }
    $sum = ($inv | Measure-Object -Sum).Sum
    return [pscustomobject]@{ HomeDec = $hd; AwayDec = $ad; HomeProb = (1 / $hd) / $sum; AwayProb = (1 / $ad) / $sum; Provider = $o.provider.name }
}

# ---------- form ----------
$FormCache = @{}
function Get-Form($path, $competitor) {
    # soccer feeds include a ready-made form string like "WWDLW"
    if ($competitor.form) {
        $chars = $competitor.form.ToCharArray() | Where-Object { 'WDL'.Contains($_) }
        if ($chars.Count -gt 0) {
            $pts = ($chars | ForEach-Object { switch ($_) { 'W' { 1 } 'D' { 0.5 } default { 0 } } } | Measure-Object -Sum).Sum
            return [pscustomobject]@{ Rate = $pts / $chars.Count; Text = $competitor.form }
        }
    }
    $id = $competitor.team.id; $key = "$path/$id"
    if ($FormCache.ContainsKey($key)) { return $FormCache[$key] }
    $s = Get-Json "$Base/$path/teams/$id/schedule"
    $res = $null
    if ($s) {
        $done = @($s.events | Where-Object { $_.competitions[0].status.type.completed } | Sort-Object { [datetime]$_.date } | Select-Object -Last 5)
        if ($done.Count -gt 0) {
            $txt = ($done | ForEach-Object {
                $me = $_.competitions[0].competitors | Where-Object { $_.team.id -eq $id }
                if ($me.winner) { 'W' } else { 'L' } }) -join ''
            $w = ($txt.ToCharArray() | Where-Object { $_ -eq 'W' }).Count
            $res = [pscustomobject]@{ Rate = $w / $txt.Length; Text = $txt }
        }
    }
    $FormCache[$key] = $res
    return $res
}

# ---------- home/away split ----------
function Get-SplitRate($competitor, $type) {
    $r = $competitor.records | Where-Object { $_.type -eq $type } | Select-Object -First 1
    if (-not $r -or -not $r.summary) { return $null }
    $parts = $r.summary -split '-' | ForEach-Object { [int]$_ }
    if ($parts.Count -eq 2) { $g = $parts[0] + $parts[1]; if ($g -lt 3) { return $null }; return [pscustomobject]@{ Rate = $parts[0] / $g; Text = $r.summary } }
    if ($parts.Count -eq 3) { $g = $parts[0] + $parts[1] + $parts[2]; if ($g -lt 3) { return $null }; return [pscustomobject]@{ Rate = ($parts[0] + 0.5 * $parts[1]) / $g; Text = $r.summary } }
    return $null
}

# ---------- injuries ----------
$InjCache = @{}
function Get-Injuries($path) {
    if ($InjCache.ContainsKey($path)) { return $InjCache[$path] }
    $map = @{}
    $j = Get-Json "$Base/$path/injuries"
    if ($j -and $j.injuries) {
        foreach ($t in $j.injuries) {
            $list = @($t.injuries | Where-Object { $_.status -in @('Out', 'Doubtful', 'Injured Reserve') } |
                ForEach-Object { [pscustomobject]@{ Name = $_.athlete.displayName; Status = $_.status } })
            $map["$($t.id)"] = $list
        }
    }
    $InjCache[$path] = $map
    return $map
}

function Get-LeaderNames($competitor) {
    $names = @()
    foreach ($cat in @($competitor.leaders)) { foreach ($l in @($cat.leaders)) { if ($l.athlete.displayName) { $names += $l.athlete.displayName } } }
    return $names | Select-Object -Unique
}

function Get-InjuryPenalty($injMap, $competitor) {
    $out = @($injMap["$($competitor.team.id)"])
    if ($out.Count -eq 0) { return [pscustomobject]@{ Penalty = 0.0; Key = @(); Count = 0 } }
    $leaders = Get-LeaderNames $competitor
    $key = @($out | Where-Object { $leaders -contains $_.Name })
    $pen = [math]::Min(0.08, 0.04 * $key.Count + 0.005 * ($out.Count - $key.Count))
    return [pscustomobject]@{ Penalty = $pen; Key = $key; Count = $out.Count }
}

# ---------- evaluate one game ----------
# config "alwaysInclude": "Team Name" = every game, { "team": "Team Name", "date": "yyyy-MM-dd" } = that betting day only
function Get-ManualTeams([datetime]$betDay) {
    $day = $betDay.ToString('yyyy-MM-dd')
    @($Cfg.alwaysInclude) | ForEach-Object {
        if ($_ -is [string]) { $_ } elseif ($_.team -and "$($_.date)" -eq $day) { $_.team }
    }
}

function Test-ManualGame($ev) {
    $teams = @(Get-ManualTeams (Get-BetDay ([datetime]$ev.date)))
    if (-not $teams.Count) { return $false }
    return @($ev.competitions[0].competitors | Where-Object { $teams -contains $_.team.displayName }).Count -gt 0
}

function Measure-Game($league, $ev) {
    $comp = $ev.competitions[0]
    $state = $comp.status.type.state
    $mt = @(Get-ManualTeams (Get-BetDay ([datetime]$ev.date)))
    $homeTeam = $comp.competitors | Where-Object { $_.homeAway -eq 'home' }
    $awayTeam = $comp.competitors | Where-Object { $_.homeAway -eq 'away' }
    $homeManual = $mt -contains $homeTeam.team.displayName; $awayManual = $mt -contains $awayTeam.team.displayName
    $manual = $homeManual -or $awayManual
    # finished games never count; games already under way only when picked by hand
    if ($state -eq 'post' -or ($state -ne 'pre' -and -not $manual)) { return $null }
    $odds = Get-GameOdds $comp
    if (-not $odds) { return $null }
    # a hand-picked team is backed itself; otherwise the bookmaker favourite
    $backHome = if ($homeManual) { $true } elseif ($awayManual) { $false } else { $odds.HomeProb -ge $odds.AwayProb }
    if ($backHome) { $fav = $homeTeam; $opp = $awayTeam; $p = $odds.HomeProb; $dec = $odds.HomeDec; $favSplit = 'home'; $oppSplit = 'road' }
    else { $fav = $awayTeam; $opp = $homeTeam; $p = $odds.AwayProb; $dec = $odds.AwayDec; $favSplit = 'road'; $oppSplit = 'home' }

    if (($dec -lt $Cfg.minOdds -or $dec -gt $Cfg.maxOdds) -and -not $manual) { return $null }

    $reasons = @(); $flags = @(); $adj = 0.0
    $fn = $fav.team.shortDisplayName; $on = $opp.team.shortDisplayName
    $where = @{ home = 'hjemme'; road = 'ude' }

    # form (last 5)
    $ff = Get-Form $league.path $fav; $of = Get-Form $league.path $opp
    if ($ff -and $of) {
        $d = $ff.Rate - $of.Rate; $adj += 0.04 * $d
        $line = "Form (seneste 5): $fn $($ff.Text) mod $on $($of.Text)"
        if ($d -lt 0) { $flags += "D$([char]0xE5)rligere form end modstanderen: $fn $($ff.Text) mod $on $($of.Text)" } else { $reasons += $line }
    }

    # home / away record
    $fs = Get-SplitRate $fav $favSplit; $os = Get-SplitRate $opp $oppSplit
    if ($fs -and $os) {
        $d = $fs.Rate - $os.Rate; $adj += 0.03 * $d
        $line = "$fn $($where[$favSplit]): $($fs.Text), $on $($where[$oppSplit]): $($os.Text)"
        if ($d -lt 0) { $flags += "Svagere $($where[$favSplit])-rekord: $line" } else { $reasons += $line }
    }
    elseif ($favSplit -eq 'home') { $reasons += "$fn spiller hjemme" }

    # injuries
    $inj = Get-Injuries $league.path
    $fi = Get-InjuryPenalty $inj $fav; $oi = Get-InjuryPenalty $inj $opp
    $adj += $oi.Penalty - $fi.Penalty
    if ($fi.Key.Count -gt 0) { $flags += "N$([char]0xF8)glespiller(e) ude for ${fn}: " + (($fi.Key | ForEach-Object { "$($_.Name) ($($_.Status))" }) -join ', ') }
    elseif ($fi.Count -gt 0) { $reasons += "${fn}: $($fi.Count) mindre frav$([char]0xE6)r, ingen n$([char]0xF8)glespillere" }
    else { $reasons += "${fn}: ingen skader meldt" }
    if ($oi.Key.Count -gt 0) { $reasons += "$on mangler: " + (($oi.Key | ForEach-Object { $_.Name }) -join ', ') }

    $conf = [math]::Min(0.99, [math]::Max(0.01, $p + $adj))
    [pscustomobject]@{
        League = $league.name; Path = $league.path; EventId = $ev.id; Start = [datetime]$ev.date
        Match = $ev.name; Pick = $fav.team.displayName; PickId = $fav.team.id; Odds = [math]::Round($dec, 2)
        MarketProb = $p; Confidence = $conf; Reasons = $reasons; Flags = $flags; Provider = $odds.Provider; Manual = $manual
    }
}

# ---------- Discord ----------
function Send-Discord($text) {
    Write-Host "`n$text`n"
    if ($DryRun -or -not $Cfg.discordWebhookUrl) { return }
    $body = @{ content = $text } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri $Cfg.discordWebhookUrl -Method Post -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) | Out-Null
}

# ---------- grade old picks ----------
function Update-Results {
    if (-not (Test-Path $Log)) { return $null }
    $rows = @(Import-Csv $Log)
    $graded = @()
    foreach ($r in $rows | Where-Object { $_.Result -eq 'pending' }) {
        $s = Get-Json "$Base/$($r.Path)/summary?event=$($r.EventId)"
        $c = $s.header.competitions | Select-Object -First 1
        if (-not $c -or -not $c.status.type.completed) { continue }
        $me = $c.competitors | Where-Object { "$($_.team.id)" -eq "$($r.PickId)" }
        $r.Result = if ($me.winner -eq $true) { 'won' } else { 'lost' }
        $graded += $r
    }
    if ($graded.Count -gt 0 -and -not $DryRun) { $rows | Export-Csv $Log -NoTypeInformation }
    $won = @($rows | Where-Object Result -eq 'won').Count
    $lost = @($rows | Where-Object Result -eq 'lost').Count
    # profit if 1 unit was staked on every graded pick
    $units = 0.0; foreach ($r in $rows) { if ($r.Result -eq 'won') { $units += [double]$r.Odds - 1 } elseif ($r.Result -eq 'lost') { $units -= 1 } }
    return [pscustomobject]@{ Graded = $graded; Won = $won; Lost = $lost; Units = [math]::Round($units, 2) }
}

# ================= main =================
$now      = [datetime]::UtcNow
# a "betting day" runs 06:00-06:00 local time, so US night games count as the evening before
$DayShift = 6
function Get-BetDay([datetime]$t) { return $t.ToLocalTime().AddHours(-$DayShift).Date }
$today    = (Get-Date).AddHours(-$DayShift).Date  # local (Copenhagen on GitHub via TZ)
$tomorrow = $today.AddDays(1)
$until    = $today.AddDays(2).AddHours($DayShift).ToUniversalTime() # end of tomorrow's betting day
$dates = @(); for ($d = $now.Date.AddDays(-1); $d -le $until.Date; $d = $d.AddDays(1)) { $dates += $d.ToString('yyyyMMdd') }

$candidates = @()
foreach ($lg in $Cfg.leagues) {
    $seen = @{}
    foreach ($d in $dates) {
        $sb = Get-Json "$Base/$($lg.path)/scoreboard?dates=$d"
        foreach ($ev in @($sb.events)) {
            if (-not $ev -or $seen.ContainsKey($ev.id)) { continue }; $seen[$ev.id] = 1
            $t = ([datetime]$ev.date).ToUniversalTime()
            if ($t -ge $until) { continue }
            if ($t -lt $now -and -not ((Get-BetDay $t) -eq $today -and (Test-ManualGame $ev))) { continue }
            $g = Measure-Game $lg $ev
            if ($g) { $candidates += $g }
        }
    }
}

# rank: games with nothing against the favourite first, then by the bot's estimate
function Get-Ranked($day) {
    $list = @($candidates | Where-Object { (Get-BetDay $_.Start) -eq $day } |
        Sort-Object @{ Expression = { $_.Flags.Count } }, @{ Expression = { $_.Confidence }; Descending = $true } |
        Select-Object -First $Top)
    for ($i = 0; $i -lt $list.Count; $i++) { $list[$i] | Add-Member -NotePropertyName Rank -NotePropertyValue ($i + 1) -Force }
    return , $list
}
$todayPicks    = Get-Ranked $today
$tomorrowPicks = Get-Ranked $tomorrow

# grade earlier picks, then log today's (each game only once)
$graded = @(); $u = Update-Results; if ($u) { $graded = @($u.Graded) }
if (-not $DryRun -and $todayPicks.Count) {
    $logged = @{}; if (Test-Path $Log) { Import-Csv $Log | ForEach-Object { $logged[$_.EventId] = 1 } }
    $new = @($todayPicks | Where-Object { -not $logged.ContainsKey("$($_.EventId)") } | ForEach-Object {
        [pscustomobject]@{ Date = $today.ToString('yyyy-MM-dd'); Rank = $_.Rank; League = $_.League; Path = $_.Path; EventId = $_.EventId
            Match = $_.Match; Pick = $_.Pick; PickId = $_.PickId; Odds = $_.Odds; Confidence = [math]::Round($_.Confidence, 3); Result = 'pending' } })
    if ($new.Count) { $new | Export-Csv $Log -NoTypeInformation -Append }
}

$rows = @(); if (Test-Path $Log) { $rows = @(Import-Csv $Log) }
function Get-Record($set) {
    $w = @($set | Where-Object Result -eq 'won').Count; $l = @($set | Where-Object Result -eq 'lost').Count
    $units = 0.0; foreach ($r in $set) { if ($r.Result -eq 'won') { $units += [double]$r.Odds - 1 } elseif ($r.Result -eq 'lost') { $units -= 1 } }
    [ordered]@{ won = $w; lost = $l; units = [math]::Round($units, 2) }
}
$recAll = Get-Record $rows
$recTop = Get-Record @($rows | Where-Object { $_.Rank -eq '1' })

# ---------- Discord ----------
$msg = @()
foreach ($g in $graded) { $res = if ($g.Result -eq 'won') { 'VUNDET' } else { 'TABT' }; $msg += "Resultat: $($g.Pick) @ $($g.Odds) ($($g.Match)) -> **$res**" }
if ($recAll.won + $recAll.lost -gt 0) {
    $msg += "Rekord alle picks: $($recAll.won)V-$($recAll.lost)T ($($recAll.units) units) | Kun #1: $($recTop.won)V-$($recTop.lost)T ($($recTop.units) units)"; $msg += ''
}
if ($todayPicks.Count) {
    $msg += "**Dagens top $($todayPicks.Count)** (odds $($Cfg.minOdds)-$($Cfg.maxOdds))"
    foreach ($p in $todayPicks) {
        $warn = if ($p.Flags.Count) { " [!] $($p.Flags.Count) faktor imod" } else { '' }
        if ($p.Manual) { $warn += ' (manuelt valgt)' }
        $msg += "**#$($p.Rank) $($p.Pick)** @ $($p.Odds) - $($p.Match), $($p.Start.ToLocalTime().ToString('HH:mm')) ($($p.League)) - $([math]::Round($p.Confidence*100))%$warn"
    }
}
else { $msg += "**Ingen picks i dag** - ingen favoritter med odds $($Cfg.minOdds)-$($Cfg.maxOdds)." }
if ($tomorrowPicks.Count) { $msg += ''; $msg += "I morgen: $($tomorrowPicks.Count) kandidater - top: $($tomorrowPicks[0].Pick) @ $($tomorrowPicks[0].Odds)" }
$msg += ''; $msg += "_Ingen bet er sikkert. Odds er DraftKings' - tjek din bookmakers._"
Send-Discord ($msg -join "`n")

# ---------- website data (docs/pick.json) ----------
function ConvertTo-PickObj($g) {
    [ordered]@{
        rank = $g.Rank; league = $g.League; match = $g.Match; start = $g.Start.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        eventId = "$($g.EventId)"; path = $g.Path; pickId = "$($g.PickId)"
        pick = $g.Pick; odds = $g.Odds; provider = $g.Provider
        marketProb = [math]::Round($g.MarketProb * 100); confidence = [math]::Round($g.Confidence * 100)
        reasons = @($g.Reasons); warnings = @($g.Flags); manual = [bool]$g.Manual
    }
}
$history = @($rows | Group-Object Date | Sort-Object Name -Descending | Select-Object -First 30 | ForEach-Object {
    [ordered]@{ date = $_.Name; picks = @($_.Group | Sort-Object { [int]$_.Rank } | ForEach-Object {
        [ordered]@{ rank = [int]$_.Rank; league = $_.League; match = $_.Match; pick = $_.Pick; odds = [double]$_.Odds; result = $_.Result } }) } })
$data = [ordered]@{
    updated = $now.ToString('yyyy-MM-ddTHH:mm:ssZ'); minOdds = $Cfg.minOdds; maxOdds = $Cfg.maxOdds
    days    = @(
        [ordered]@{ key = 'today';    date = $today.ToString('yyyy-MM-dd');    picks = @($todayPicks    | ForEach-Object { ConvertTo-PickObj $_ }) },
        [ordered]@{ key = 'tomorrow'; date = $tomorrow.ToString('yyyy-MM-dd'); picks = @($tomorrowPicks | ForEach-Object { ConvertTo-PickObj $_ }) })
    record  = [ordered]@{ all = $recAll; top = $recTop }
    history = $history
}
New-Item -ItemType Directory -Force (Split-Path $JsonOut) | Out-Null
[IO.File]::WriteAllText($JsonOut, ($data | ConvertTo-Json -Depth 8), (New-Object Text.UTF8Encoding $false))
