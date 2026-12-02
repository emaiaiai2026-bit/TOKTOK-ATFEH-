# خدماتنا (TOKTOK-ATFEH-)

Arabic multi-service app: rides (توكتوك), restaurants and grocery, doctor booking, admin panel.
Static HTML pages + Supabase (auth, Postgres, edge functions). No build step, no package.json.

## Layout
- `preview/` is the site. Cloudflare Pages serves this folder as the root of https://toktok-atfeh-preview.pages.dev (branch `unified-google-auth`).
- Pages: `index.html` (home), `rider-unified.html`, `driver-v22.html`, `admin-v7.html` («الإدارة»), `store-dashboard.html` («الخدمات» / vendors), `food.html`, `medical.html`, `doctors.html`, `doctor-clinic.html`, `notifications.html`, `terms.html`.
- `preview/_redirects` sends every old page name to the current page. `preview/_headers` sets security headers.
- `supabase/migrations/` real migrations. `supabase/rebuild/` full from-scratch schema (partly reconstructed, see its README).
- `supabase/functions/` sources of the three live edge functions: `notify-drivers`, `notify-user-push`, `notify-customer` (copied from the live project on 2026-12-02; the live project is the source of truth). Do not run `supabase functions deploy` from here before comparing both the code and the `verify_jwt` setting with the live function.
- Live `verify_jwt` ("Verify JWT with legacy secret" in the Supabase dashboard, read on 2026-12-02): `notify-customer` ON, `notify-drivers` OFF, `notify-user-push` ON. `supabase/config.toml` sets `verify_jwt = false` for `notify-user-push` only, which does not match the live state. A deploy from this repo would therefore change `notify-user-push` from ON to OFF, and `notify-drivers` from OFF to ON (the CLI default when config.toml has no entry).
- `supabase/migrations_pending/` SQL moved here from `preview/` (`202611220001_*`). It is outside the official migration order. Whether it has been applied to the live database has not been verified yet. `supabase/rebuild/build.sh` reads it from here.
- `_archive/2026-12-cleanup/` old page copies moved out of the way (list in `MOVED.txt`). Not served.
- Repo-root `index.html` / `rider-v25.html` are redirect stubs to the live site (GitHub Pages also serves the root).

## Run it locally
1. `cd preview && python3 -m http.server 8000`, open http://localhost:8000. (Pages load Supabase JS, Leaflet and fonts from CDNs, so internet is needed.)
2. The pages point at the production Supabase project (URL and publishable key are inside the HTML). For a safe copy, create a new Supabase project, run `supabase/rebuild/full_schema.sql`, and replace the URL and key in the pages.
3. Google sign-in needs the site URL listed under Supabase Auth > URL configuration and the Google OAuth redirect list.
4. Edge functions need secrets: `WEBHOOK_SECRET`, `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT`; and a row `webhook_secret` in `public.app_secrets` with the same value.
5. Admin access: the profile must have `role = 'admin'`. `admin-v7.html` also hardcodes the one allowed admin user id, then asks for a 6-digit PIN.

## Still missing before launch
- The database has no committed base schema (core tables, stores/orders, ride RPCs, admin RPCs). `supabase/rebuild` is a reconstruction and must be diffed against the live project.
- Two migration files share version `202611130004` (Supabase CLI will reject the second). `202611220001_*.sql`, `notify-drivers` and `notify-user-push` copies sit inside `preview/`, so they are downloadable from the live site. Move them out of `preview/` in a reviewed change.
- No staging project: the pages talk to production data. No tests or CI.
- Domain is a `*.pages.dev` preview URL. `admin-v7.html` has the single admin id hardcoded.
- Request timeout handling (`cancel_reason='timeout'`) has no job in git. Unknown how it runs.
- Store/restaurant orders send no notifications yet (only rides, doctors, drivers do).
- Terms page exists; no privacy policy page. Not tested on real phones (only headless Chrome).
- Old `/driver-v22.html` style names are version-numbered URLs; consider stable names once old links are retired.
