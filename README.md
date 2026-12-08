# Daily Pick Bot

Posts one bet a day to Discord: the favourite priced **1.08–1.23** where form, home/away record and injuries all favour them.

Covers NFL, NBA, Premier League, LaLiga, Serie A, Bundesliga, Ligue 1 and Champions League, using ESPN's free data (no API keys needed).
Esports (LoL, CS2) isn't included because ESPN doesn't cover them.

## How it picks
1. Collects every game starting in the next 24 hours that has a favourite priced 1.08–1.23. Odds are DraftKings prices taken from ESPN.
2. Starts from the bookmaker's implied chance with the margin removed. Then it adjusts that chance:
   - **Form:** last 5 results for both teams.
   - **Home/away:** the favourite's home (or road) record against the opponent's record in the opposite setting.
   - **Injuries:** players listed Out or Doubtful. A team's statistical leaders count much more than other players.
   - **Standings and motivation:** where both teams stand in the table. A favourite in a close race (title, Europe, top 8 in the Champions League, promotion, relegation, playoff spots) gets a small boost. An opponent in a close race, or a favourite with nothing left to play for, shows as a warning.
3. Ranks the top 5 for **today** and for **tomorrow**. Games where nothing points against the favourite rank first. Any factor against a pick shows as a warning.
4. Posts today's top 5 to Discord and writes `docs/pick.json` for the website. The site has tabs for today and tomorrow, plus a sidebar with the record and earlier picks.
5. Logs today's picks to `picks.csv`. On the next run it grades them. The record is shown for all picks and for #1 picks only.

## Setup
1. Create a Discord webhook: Server Settings → Integrations → Webhooks → New Webhook → Copy URL.
2. Paste that URL into `discordWebhookUrl` in `config.json`.
3. Test it (prints the pick without posting):
   `powershell -ExecutionPolicy Bypass -File daily-pick.ps1 -DryRun`
4. Run it for real once. Then schedule it to run daily:
   `powershell -ExecutionPolicy Bypass -File install-daily-task.ps1 -At 11:00`

## Honest limits
- The bookmaker's odds already account for injuries and form, so the bot's adjustments are small. It's a filter, not an edge.
- Shuffle's price will be slightly different from DraftKings'. Check it before you bet.
- At 1.15, you need to win at least 87% of picks just to break even. Watch the record in Discord for a month before you trust it with real money.
