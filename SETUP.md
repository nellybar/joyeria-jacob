# Joyería app: setup

## Files
- `index.html` — the whole app (Spanish UI). Works offline on one device until Supabase is connected.
- `supabase.sql` — run once in Supabase to create the database.
- `manifest.webmanifest`, `sw.js`, `icon*.png/svg` — make it installable as an app.

## 1. Supabase (Nelly)
1. Create a free account at supabase.com and a new project (region: closest to Mexico, e.g. US East).
2. SQL Editor → New query → paste all of `supabase.sql` → Run.
3. Authentication → Sign In / Providers: turn **off** "Allow new users to sign up".
4. Authentication → Users → Add user: create one store account per location (e.g. tienda1@…, tienda2@…, personal@…) with strong passwords. Employees still use their own 4-digit PIN inside the app.
5. Project Settings → API: copy the **Project URL** and the **anon / publishable key** (never the service_role / secret key).

## 2. Hosting (pick one)
- GitHub Pages (recommended, free): lets Claude push updates directly once GitHub is connected.
- Netlify Drop (free): drag this folder onto app.netlify.com/drop.

## 3. Each device
Open the app link → sign in as owner (PIN 1234 the first time, change it) → Ajustes → Sincronización → paste URL, key, store email and password → Conectar. Then Ajustes → Este dispositivo to set which store it is in. Install: iPhone/iPad Safari → Share → Add to Home Screen; computer Chrome/Edge → Install icon.

## How sync works
- Every piece, sale, employee and the settings are rows in `docs`; changes upload within a second and arrive on other devices live.
- Item codes and receipt numbers come from `next_number`, so two devices never repeat a number.
- Sales go through `commit_sale`, which refuses a piece that another device already sold.
- Offline: the app keeps working and uploads when the connection returns (offline sales skip the double-sale check).

## Placeholders to replace
Fine gold/silver price (placeholder 2,700 MXN / 135 USD per gram), 18k/22k/24k factors, default línea (0), Mexico profit % (40 menudeo / 20 mayoreo), US business name, logo, IVA (0% until confirmed), label size (2 × 22 mm sides, 12 mm tail, 13 mm tall).
