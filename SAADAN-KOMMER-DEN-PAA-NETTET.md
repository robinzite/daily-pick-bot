# Sådan kommer botten på din one.com-side

**Sådan hænger det sammen:**
- **GitHub** kører botten gratis hver dag kl. 11 og gemmer dagens picks. one.com's webhotel kan ikke køre botten selv.
- **one.com** viser siden på dit domæne og henter de nyeste picks fra GitHub, hver gang nogen åbner den.

Din PC behøver ikke være tændt.

---

## Del 1: GitHub (ca. 10 min)

1. Gå til **github.com** og opret en gratis konto. Skriv dit **brugernavn** ned, for du skal bruge det i del 2.
2. Klik **+** øverst til højre → **New repository**.
   - Repository name: `daily-pick-bot`
   - Vælg **Public**.
   - Klik **Create repository**.
3. Klik linket **"uploading an existing file"** på den nye side.
4. Åbn mappen `C:\Users\robin\Desktop\daily-pick-bot` i Stifinder.
   - Vælg **Vis → Vis → Skjulte elementer**, så mappen `.github` kan ses.
   - Markér alt **undtagen `config.json`**, og træk det ind i browseren. `config.json` indeholder dit Discord-link og må ikke være offentligt.
   - Tjek at disse kom med: `.github`, `docs`, `daily-pick.ps1`, `config.example.json`, `picks.csv`.
5. Klik **Commit changes**.
6. Discord (valgfrit): Gå til **Settings → Secrets and variables → Actions → New repository secret**.
   - Name: `DISCORD_WEBHOOK_URL`
   - Secret: dit webhook-link
   - Klik **Add secret**.
7. Gå til fanen **Actions**. Hvis der står en knap om at slå workflows til, så klik på den. Klik derefter **Daily pick → Run workflow → Run workflow**.
   Efter 1–2 minutter skal der være et grønt flueben. Er der et rødt kryds, så send mig et skærmbillede.

---

## Del 2: one.com (ca. 5 min)

1. Åbn `docs\index.html` i Notesblok. Højreklik → Åbn med → Notesblok.
2. Find linjen med `DIT-BRUGERNAVN`. Skift ordet ud med dit GitHub-brugernavn, og gem filen.
   Eksempel: `https://raw.githubusercontent.com/robin123/daily-pick-bot/main/docs/pick.json`
3. Log ind på **one.com** og åbn **Kontrolpanelet**.
4. Vælg den måde, der passer til din side.

### A) Du har webhotel, dvs. du uploader selv filer
1. Åbn **Filhåndtering** (File Manager) i kontrolpanelet.
2. Gå ind i mappen for dit domæne. Det er den mappe, hvor din nuværende forside-fil ligger.
3. Opret en ny mappe, der hedder **`tips`**.
4. Upload **`index.html`** (den du lige har rettet) til mappen `tips`.
5. Åbn **`https://ditdomæne.dk/tips/`**. Så skulle siden være der.

### B) Du bruger one.com Website Builder, dvs. du trækker blokke rundt
1. Lav først **del A**. Hjemmesidebyggeren kan nemlig ikke selv rumme filen.
   Kan du ikke finde Filhåndtering, så brug **én** af disse to løsninger:
   - Slå **GitHub Pages** til: GitHub-repo → **Settings → Pages** → Branch `main`, mappe `/docs` → **Save**. Siden ligger så på `https://DIT-BRUGERNAVN.github.io/daily-pick-bot/`.
   - Opret en **CNAME**-post i one.com's **DNS-indstillinger**: navn `tips`, værdi `DIT-BRUGERNAVN.github.io`. Skriv derefter `tips.ditdomæne.dk` under GitHub → Settings → Pages → Custom domain. Så ligger siden på `tips.ditdomæne.dk`.
2. Åbn den side i Website Builder, hvor picks skal vises, og tilføj en **HTML/Embed**-blok.
3. Indsæt følgende, og ret adressen til den, du fik i trin 1:

```html
<iframe src="https://ditdomæne.dk/tips/"
        style="width:100%;height:1100px;border:0"
        title="Dagens picks"></iframe>
```

4. Klik **Udgiv**.

---

## Ændringer senere
- **Ligaer, odds-interval og `alwaysInclude`:** ret `config.example.json` direkte på GitHub. Klik på filen, så på blyant-ikonet og til sidst **Commit changes**.
- **Udseende:** ret `index.html`, og upload den igen til one.com.

## Husk
Lav ikke links til eller reklame for spiludbydere uden dansk licens, fx Shuffle, på siden. Det er ulovligt efter spilleloven.
