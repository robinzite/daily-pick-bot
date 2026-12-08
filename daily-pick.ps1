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
    $drawProb = if ($dd) { (1 / $dd) / $sum } else { $null }
    # over/under goals line (fair probability of "over"), used for "over 0.5 goals"
    $line = $null; $overProb = $null
    if ($o.overUnder -and $o.total) {
        $od = Convert-AmericanToDecimal $o.total.over.close.odds; $ud = Convert-AmericanToDecimal $o.total.under.close.odds
        if ($od -and $ud) { $line = [double]$o.overUnder; $overProb = (1 / [double]$od) / ((1 / [double]$od) + (1 / [double]$ud)) }
    }
    return [pscustomobject]@{ HomeDec = $hd; AwayDec = $ad; HomeProb = (1 / $hd) / $sum; AwayProb = (1 / $ad) / $sum; DrawProb = $drawProb
        GoalLine = $line; OverProb = $overProb; Provider = $o.provider.name }
}

# Bookmakers rarely give double chance / over 0.5 via ESPN, so those prices are estimated from
# the fair probability with a typical 5 % bookmaker margin. The site marks them as estimates.
$EstMargin = 1.05
function Get-EstOdds([double]$p) { return [math]::Round(1 / ($p * $EstMargin), 2) }

# expected goals (Poisson mean) that matches the bookmaker's over/under line
function Get-GoalMean([double]$line, [double]$pOver) {
    $lo = 0.05; $hi = 8.0; $k = [math]::Floor($line)
    for ($i = 0; $i -lt 40; $i++) {
        $m = ($lo + $hi) / 2; $cdf = 0.0; $term = [math]::Exp(-$m)
        for ($n = 0; $n -le $k; $n++) { if ($n -gt 0) { $term *= $m / $n }; $cdf += $term }
        if ((1 - $cdf) -lt $pOver) { $lo = $m } else { $hi = $m }
    }
    return ($lo + $hi) / 2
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

# ---------- standings / motivation ----------
# ESPN standings live under /apis/v2 (not /apis/site/v2)
$StandBase = 'https://site.api.espn.com/apis/v2/sports'
$StandCache = @{}

function Get-StatVal($entry, $name) {
    $s = @($entry.stats) | Where-Object { $_.name -eq $name } | Select-Object -First 1
    if ($s -and $null -ne $s.value -and "$($s.value)" -ne '') { return [double]$s.value }
    return $null
}

function Get-ZoneName([string]$d) {
    if (-not $d) { return $null }
    switch -Regex ($d) {
        'Relegation' { return 'nedrykning' }
        'Promotion Play' { return 'oprykningsslutspillet' }
        'Promotion' { return 'direkte oprykning' }
        'Round of 16|Last 16' { return 'top 8 (direkte videre)' }
        'Knockout|Playoff' { return 'playoff-pladserne' }
        'Champions League' { return 'Champions League-pladserne' }
        'Europa League' { return 'Europa League-pladserne' }
        'Conference League' { return 'Conference League-pladserne' }
        'Championship Round|Champion' { return 'mesterskabsspillet' }
        default { return $d }
    }
}

# one table per group (conference, league phase, ...): teams with rank, points, games left and the zone lines
function Get-Standings($path) {
    if ($StandCache.ContainsKey($path)) { return $StandCache[$path] }
    $tables = @()
    try {
        $j = Get-Json "$StandBase/$path/standings"
        $groups = @()
        if ($j) {
            $stack = [System.Collections.Generic.List[object]]::new(); $stack.Add($j)
            while ($stack.Count) {
                $n = $stack[0]; $stack.RemoveAt(0)
                if ($n.standings -and $n.standings.entries) { $groups += , @($n.standings.entries) }
                foreach ($c in @($n.children)) { if ($c) { $stack.Add($c) } }
            }
        }
        $soccer = $path -like 'soccer/*'; $uefa = $path -like 'soccer/uefa.*'
        foreach ($g in $groups) {
            $rows = @(foreach ($e in $g) {
                if (-not $e.team) { continue }
                if ($soccer) {
                    $pts = Get-StatVal $e 'points'; $gp = Get-StatVal $e 'gamesPlayed'; $rk = Get-StatVal $e 'rank'
                } else {
                    $w = Get-StatVal $e 'wins'; $l = Get-StatVal $e 'losses'; $t = Get-StatVal $e 'ties'; if ($null -eq $t) { $t = 0 }
                    if ($null -eq $w -or $null -eq $l) { continue }
                    $pts = $w + 0.5 * $t; $gp = $w + $l + $t; $rk = Get-StatVal $e 'playoffSeed'
                }
                if ($null -eq $pts -or $null -eq $gp) { continue }
                [pscustomobject]@{ Id = "$($e.team.id)"; Name = $e.team.shortDisplayName; Pts = $pts; GP = $gp; Rank = $rk; Note = $e.note.description }
            })
            if ($rows.Count -lt 4) { continue }
            # order by the feed's own rank, else by points
            if (@($rows | Where-Object { $null -eq $_.Rank }).Count) { $rows = @($rows | Sort-Object Pts -Descending) } else { $rows = @($rows | Sort-Object Rank) }
            for ($i = 0; $i -lt $rows.Count; $i++) { $rows[$i].Rank = $i + 1 }
            $n = $rows.Count

            if ($soccer) { $unit = 3; $close = 3; $total = if ($uefa) { 8 } else { 2 * ($n - 1) } }
            elseif ($path -like 'football/*') { $unit = 1; $close = 1; $total = 17 }
            else { $unit = 1; $close = 2; $total = 82 }

            # zone lines: K = last rank inside the zone above the line
            $lines = [System.Collections.Generic.List[object]]::new()
            if (-not $uefa) { $lines.Add(@{ K = 1; Goal = 'titlen' }) }
            if ($path -like 'football/*') { $lines.Clear(); $lines.Add(@{ K = 1; Goal = '1.-seedet' }); $lines.Add(@{ K = 7; Goal = 'slutspillet' }) }
            elseif (-not $soccer) { $lines.Clear(); $lines.Add(@{ K = 1; Goal = '1.-seedet' }); $lines.Add(@{ K = 6; Goal = 'en direkte slutspilsplads' }); $lines.Add(@{ K = 10; Goal = 'play-in' }) }
            elseif (@($rows | Where-Object { $_.Note }).Count) {
                for ($i = 0; $i -lt $n - 1; $i++) {
                    $a = $rows[$i].Note; $b = $rows[$i + 1].Note
                    if ("$a" -eq "$b") { continue }
                    if ($b -match 'Relegation') { $goal = 'at undg' + [char]0xE5 + ' nedrykning' }
                    elseif ($a) { $goal = Get-ZoneName $a } else { continue }
                    if ($b -and (Get-ZoneName $b) -eq $goal) { continue }   # e.g. seeded / unseeded playoff spots
                    if ($i + 1 -eq 1) { [void]$lines.RemoveAll([Predicate[object]]{ param($x) $x.K -eq 1 }) }
                    $lines.Add(@{ K = $i + 1; Goal = $goal })
                }
            }
            elseif ($uefa) { $lines.Add(@{ K = 8; Goal = 'top 8 (direkte videre)' }); $lines.Add(@{ K = 24; Goal = 'playoff-pladserne' }) }
            elseif ($n -ge 16) { $lines.Add(@{ K = $n - 3; Goal = 'at undg' + [char]0xE5 + ' nedrykning' }) }
            $lines = @($lines | Where-Object { $_.K -ge 1 -and $_.K -lt $n } | Sort-Object { $_.K })

            $tables += [pscustomobject]@{ Rows = $rows; Lines = $lines; Unit = $unit; Close = $close; Total = $total; Soccer = $soccer }
        }
    } catch { Write-Warning "standings failed: $path $_ $($_.InvocationInfo.PositionMessage)"; $tables = @() }
    $StandCache[$path] = $tables
    return $tables
}

# what a team has to play for: State = must | none | normal, plus a Danish line explaining it
function Get-Motivation($path, $competitor) {
    $id = "$($competitor.team.id)"
    $tab = Get-Standings $path | Where-Object { $_.Rows.Id -contains $id } | Select-Object -First 1
    if (-not $tab) { return $null }
    $rows = $tab.Rows; $me = $rows | Where-Object { $_.Id -eq $id } | Select-Object -First 1
    $r = $me.Rank; $left = [math]::Max(0, $tab.Total - $me.GP); $maxGain = $tab.Unit * $left
    $u = if ($tab.Soccer) { 'point' } else { 'sejre' }
    $fmt = { param($x) if ($x -eq [math]::Floor($x)) { "$x" } else { "$x" -replace '\.', ',' } }
    $res = [pscustomobject]@{ State = 'normal'; Text = $null; Rank = $r; Pts = $me.Pts; Size = $rows.Count; Left = $left }
    if ($left -eq 0) { return $res }

    $above = $tab.Lines | Where-Object { $_.K -lt $r } | Select-Object -Last 1     # line the team is chasing
    $below = $tab.Lines | Where-Object { $_.K -ge $r } | Select-Object -First 1    # line the team is defending
    $decided = 0; $checked = 0
    if ($below) {
        $checked++
        $nextPts = $rows[$below.K].Pts   # team just below the line
        $cushion = $me.Pts - $nextPts
        $chaserLeft = [math]::Max(0, $tab.Total - $rows[$below.K].GP)
        if ($cushion -le $tab.Close) {
            $res.State = 'must'
            $gap = if ($cushion -le 0) { "lige p$([char]0xE5) point med" } else { "kun $(& $fmt $cushion) $u foran" }
            $res.Text = "$($me.Name) nr. $r, $gap nr. $($below.K + 1) i kampen om $($below.Goal)"
            return $res
        }
        if ($cushion -gt $tab.Unit * $chaserLeft) { $decided++ }
    }
    if ($above) {
        $checked++
        $deficit = $rows[$above.K - 1].Pts - $me.Pts
        if ($deficit -le $tab.Close) {
            $res.State = 'must'
            $res.Text = "$($me.Name) nr. $r, $(& $fmt $deficit) $u efter nr. $($above.K) i kampen om $($above.Goal)"
            return $res
        }
        if ($deficit -gt $maxGain) { $decided++ }
    }
    if ($checked -gt 0 -and $decided -eq $checked) {
        $res.State = 'none'
        $res.Text = "$($me.Name) nr. $r har intet at spille for: placeringen er afgjort"
    }
    return $res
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

    # possible bets on this game: win, double chance (soccer) and over 0.5 goals (soccer)
    $inRange = { param($x) $x -ge $Cfg.minOdds -and $x -le $Cfg.maxOdds }
    $markets = @([pscustomobject]@{ Market = 'ml'; P = $p; Dec = [math]::Round($dec, 2); Est = $false })
    $soccer = $league.path -like 'soccer/*'
    if ($soccer -and $odds.DrawProb) {
        $pdc = $p + $odds.DrawProb
        $markets += [pscustomobject]@{ Market = 'dc'; P = $pdc; Dec = (Get-EstOdds $pdc); Est = $true }
    }
    $goalMean = $null
    if ($soccer -and $odds.GoalLine -and $odds.OverProb) {
        $goalMean = Get-GoalMean $odds.GoalLine $odds.OverProb
        $po = 1 - [math]::Exp(-$goalMean)
        $markets += [pscustomobject]@{ Market = 'o05'; P = $po; Dec = (Get-EstOdds $po); Est = $true }
    }
    # a hand-picked team is always backed to win; otherwise the safest bet inside the odds range
    if ($manual) { $bet = $markets[0] }
    else { $bet = @($markets | Where-Object { & $inRange $_.Dec } | Sort-Object P -Descending) | Select-Object -First 1 }
    if (-not $bet) { return $null }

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

    # standings: who needs the win (cups and leagues without a table are skipped)
    try {
        $fm = Get-Motivation $league.path $fav; $om = Get-Motivation $league.path $opp
        if ($fm -and $om) {
            $pu = if ($league.path -like 'soccer/*') { 'p' } else { 'sejre' }
            $reasons += "Tabel: $fn nr. $($fm.Rank) ($($fm.Pts) $pu) mod $on nr. $($om.Rank) ($($om.Pts) $pu)"
            switch ($fm.State) {
                'must' { $adj += 0.015; $reasons += "Skal vinde: $($fm.Text)" }
                'none' { $adj -= 0.02; $flags += "Kan rotere: $($fm.Text)" }
            }
            switch ($om.State) {
                'must' { $adj -= 0.015; $flags += "Modstanderen k$([char]0xE6)mper: $($om.Text)" }
                'none' { $adj += 0.01; $reasons += "Modstanderen har intet at spille for: $($om.Text)" }
            }
        }
    } catch { Write-Warning "motivation failed: $_ $($_.InvocationInfo.PositionMessage)" }

    $pick = $fav.team.displayName; $provider = $odds.Provider
    switch ($bet.Market) {
        'dc' {
            $pick = "$($fav.team.displayName) eller uafgjort"
            $adj = $adj / 2   # a draw also wins, so team news matters less
            $reasons = @("Dobbeltchance: $fn vinder eller uafgjort ($([math]::Round($p*100))% + $([math]::Round($odds.DrawProb*100))% uafgjort)") + $reasons
        }
        'o05' {
            $pick = "Over 0,5 m$([char]0xE5)l"
            $adj = 0.0; $flags = @()   # team form/injuries say little about whether one goal is scored
            $reasons = @("Forventet ca. $([math]::Round($goalMean, 1)) m$([char]0xE5)l i kampen (ud fra over/under $($odds.GoalLine))",
                         "Chance for mindst 1 m$([char]0xE5)l: $([math]::Round($bet.P*100))%")
        }
    }
    if ($bet.Est) { $provider = "Beregnet ud fra $($odds.Provider)" }
    $conf = [math]::Min(0.99, [math]::Max(0.01, $bet.P + $adj))
    [pscustomobject]@{
        League = $league.name; Path = $league.path; EventId = $ev.id; Start = [datetime]$ev.date
        Match = $ev.name; Market = $bet.Market; Pick = $pick; PickId = $fav.team.id; Odds = $bet.Dec; Estimated = $bet.Est
        MarketProb = $bet.P; Confidence = $conf; Reasons = $reasons; Flags = $flags; Provider = $provider; Manual = $manual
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
    $rows = @(Import-Csv $Log | ForEach-Object { if (-not $_.PSObject.Properties['Market']) { $_ | Add-Member Market 'ml' }; $_ })
    $graded = @()
    foreach ($r in $rows | Where-Object { $_.Result -eq 'pending' }) {
        $s = Get-Json "$Base/$($r.Path)/summary?event=$($r.EventId)"
        $c = $s.header.competitions | Select-Object -First 1
        if (-not $c -or -not $c.status.type.completed) { continue }
        $me = $c.competitors | Where-Object { "$($_.team.id)" -eq "$($r.PickId)" }
        $goals = @($c.competitors | ForEach-Object { [int]$_.score })
        $draw = $goals.Count -eq 2 -and $goals[0] -eq $goals[1]
        $ok = switch ($r.Market) {
            'dc'    { $me.winner -eq $true -or $draw }
            'o05'   { ($goals | Measure-Object -Sum).Sum -ge 1 }
            default { $me.winner -eq $true }
        }
        $r.Result = if ($ok) { 'won' } else { 'lost' }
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
            Match = $_.Match; Pick = $_.Pick; PickId = $_.PickId; Odds = $_.Odds; Confidence = [math]::Round($_.Confidence, 3); Result = 'pending'; Market = $_.Market } })
    if ($new.Count) {
        # rewrite the whole file, so older rows get the Market column too
        $old = @(); if (Test-Path $Log) { $old = @(Import-Csv $Log | ForEach-Object { if (-not $_.PSObject.Properties['Market']) { $_ | Add-Member Market 'ml' }; $_ }) }
        @($old) + @($new) | Select-Object Date, Rank, League, Path, EventId, Match, Pick, PickId, Odds, Confidence, Result, Market | Export-Csv $Log -NoTypeInformation
    }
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
else { $msg += "**Ingen picks i dag** - ingen bets med odds $($Cfg.minOdds)-$($Cfg.maxOdds)." }
if ($tomorrowPicks.Count) { $msg += ''; $msg += "I morgen: $($tomorrowPicks.Count) kandidater - top: $($tomorrowPicks[0].Pick) @ $($tomorrowPicks[0].Odds)" }
$msg += ''; $msg += "_Ingen bet er sikkert. Odds er DraftKings' - tjek din bookmakers._"
Send-Discord ($msg -join "`n")

# ---------- website data (docs/pick.json) ----------
function ConvertTo-PickObj($g) {
    [ordered]@{
        rank = $g.Rank; league = $g.League; match = $g.Match; start = $g.Start.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        eventId = "$($g.EventId)"; path = $g.Path; pickId = "$($g.PickId)"; market = $g.Market; estimated = [bool]$g.Estimated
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
