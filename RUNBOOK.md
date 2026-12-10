# Chaos Doctor: build + demo in 1 hour

**One line:** A live sticker shop whose database heals itself. A judge breaks it, the database notices, an AI finds the cause, fixes it, proves the fix with the query plan, and writes a report. No human touches anything.

---

## 1. Project summary (simple)

**Split screen.** Left: **STICKR**, a funny WhatsApp sticker shop (the patient). Right: **Chaos Doctor**, the AI that keeps it alive.

**The shop (left):**
- Sticker cards with a price and likes. Tabs: Desi, Office, Mood, and **"From the hackathon"**.
- **+ Add your sticker:** attendees upload their own sticker image. It's saved in Supabase Storage and appears on everyone's screen instantly.
- 🖼 button on each card to swap in a real image (placeholders are made automatically on first login).
- Live ticker: "Ayesha K. bought 'Seen at 2:14 AM'". The database makes fake shoppers buy and like stickers every 2 seconds.
- One **limited sticker** ("Chai break?", 2,000 copies) counts down live and hits **SOLD OUT** during the demo.
- **Friends' picks** strip shows how fast it loaded ("⚡ 7 ms").
- **Buyer list box:** shows what a logged-out stranger can see (normally nothing).

**What the judge can break, and what you SEE on the shop:**

| Break | On the shop | Fix the AI can use | Undo? |
|---|---|---|---|
| Delete index | Friends' picks goes "🐢 1,000+ ms" | `fix_create_index` | Yes |
| Freeze shop | Grid shows "shop not responding", buy/like stuck, ticker stops (red) | `fix_kill_blocker` | No |
| Open privacy hole | Red box with 2,000 buyers' names, emails, phones | `fix_restore_policy` | Yes |

**What happens next (all automatic, dashboard can even be closed):**
1. Every 2 seconds the **database checks itself** (pg_cron runs `heartbeat()`).
2. If it's sick, the **database calls the AI doctor** itself (pg_net). It reads the address and password from **Vault**.
3. The doctor reads the health stats: query stats, locks, query plan, security rules.
4. **Memory:** it turns the symptoms into an embedding (OpenAI) and searches past incidents (**pgvector**). Example: "Seen this 2 times before, last fix took 4.1s."
5. **The AI (OpenAI) picks ONE fix** from our short list. A safety check makes sure the choice matches the evidence. If OpenAI is down or wrong, simple rules decide instead.
6. It applies the fix, then **proves it** with a real query plan, for example "Parallel Seq Scan 45 ms → Index Scan 0.2 ms".
7. It **writes a report file to Storage**, and the dashboard saves a **chart picture** next to it.
8. Every step streams live to the dashboard (**Realtime**). The dashboard also shows how many people are watching (**Presence**).
9. Each fix has an **Undo** link. Undo pauses auto-heal so the problem stays visible.

**Supabase features used, and where:**

| Feature | Used for |
|---|---|
| Postgres | Shop data (1M purchases) + health stats (pg_stat_statements, pg_locks, EXPLAIN) |
| Row Level Security | Customer privacy; one of the breaks attacks it |
| Auth | Shoppers sign in (email/password or guest). Needed to like, buy, upload, sabotage or undo |
| Edge Functions | The AI doctor (backend logic) |
| pg_cron + pg_net + Vault | Database checks itself and calls the doctor on its own |
| pgvector | Doctor's memory + "search past incidents" box |
| Storage | Sticker images + attendee uploads (public bucket), incident reports + chart pictures (private bucket) |
| Realtime | Live likes, sales ticker, new stickers, live chart, live notes, presence ("3 watching") |
| OpenAI | Diagnosis (structured JSON output) + embeddings (`text-embedding-3-small`, 768 dims) |

Honest note: Supabase doesn't host web pages, so the dashboard goes on Netlify Drop (free, drag and drop).

---

## 2. What you need (keys and settings)

| # | Thing | Where to get it | Where it goes |
|---|---|---|---|
| 1 | **OpenAI API key** | platform.openai.com/api-keys → Create new secret key (account needs a little credit) | Supabase → Edge Functions → Secrets → `OPENAI_API_KEY`. Never paste it in chat or in the page. |
| 2 | **CRON_SECRET** | You invent it: any long random text, e.g. `chaos-7f3k29xq-2026` | Edge Function secret `CRON_SECRET` **and** in `vault.sql` (same value) |
| 3 | **Project URL** | Project Settings → API / Data API | In `vault.sql` and in the dashboard popup |
| 4 | **anon / publishable key** | Project Settings → API keys | Dashboard popup only (safe in the browser) |
| - | service_role key | Nothing to do. Edge Functions get it automatically | Never paste it anywhere |

**Settings to flip in Supabase:**
- Authentication → Sign In / Providers → **Email: ON**, **Confirm email: OFF**, **Allow anonymous sign-ins: ON**.
- Edge Functions → doctor → **Verify JWT: OFF**. (The function checks the user itself. It also needs to accept calls from the database.)

---

## 3. Minute-by-minute build (about 25 minutes, then rehearse)

**Min 0-4 · Project + OpenAI key**
1. supabase.com → New project → wait till ready.
2. Meanwhile: create the OpenAI key (table above).

**Min 4-8 · Database**
1. SQL Editor → New query → paste ALL of `supabase/setup.sql` → Run. Takes about 30-60 s. Last line shows `orders_created 1000000`.
2. New query → paste `supabase/vault.sql` → **change the 2 values** (your Project URL, your CRON_SECRET) → Run.

**Min 8-10 · Auth**
1. Authentication → Sign In / Providers: Email ON, Confirm email OFF, Anonymous sign-ins ON. Save.

**Min 10-15 · AI doctor**
1. Edge Functions → Secrets → add `OPENAI_API_KEY` and `CRON_SECRET`.
2. Edge Functions → Deploy a new function → Via Editor → name it exactly `doctor` → paste ALL of `supabase/functions/doctor/index.ts` → Deploy.
3. Open the function's settings → **Verify JWT OFF** → Save.

**Min 15-18 · Dashboard**
1. app.netlify.com/drop → drag the `web` folder in → open the link.
2. Paste the Project URL + anon key in the popup.
3. Create an account (or "Continue as guest judge").

**Min 18-25 · Test everything once**
1. Stickers appear with placeholder images, the ticker moves, the right-side chart moves every 2 s.
2. Like and buy a sticker. Upload one with **+ Add your sticker**. It shows up in "From the hackathon".
3. **Delete index** → Friends' picks turns 🐢 slow, right side red → notes stream → green. Check the proof line and click **report**.
4. **Freeze shop** → grid freezes, ticker goes red → heals, shop comes back.
5. **Open privacy hole** → red buyer list on the left → heals, box goes back to 🔒.
6. Delete index again → notes say **"I've seen this before"**.
7. Search "why were stickers slow" → finds the incidents.
8. Click **undo** on an index fix → stays red (auto-heal paused). Tick Auto-heal → heals.
9. **Wow test:** close the page, run `select sabotage('index');` in the SQL Editor, wait 10 s, reopen: already healed, "called by the database heartbeat".
10. Press **Reset** before your turn (restocks the limited sticker, keeps the AI's memory).

**Swapping in attendees' stickers:** either they use "+ Add your sticker" themselves, or you click 🖼 on any card and pick their image.

---

## 4. If something breaks

| You see | Fix |
|---|---|
| "Waiting for the database heartbeat" | pg_cron isn't running the job. Database → Extensions: make sure `pg_cron` is on, then re-run setup.sql. |
| Goes red but only heals after ~15 s, note says "Backup trigger" | The database can't call the doctor. Check vault.sql values and that `CRON_SECRET` matches exactly. The page's backup trigger keeps the demo working anyway. |
| "doctor 401" | Verify JWT is still ON, or you're signed out. |
| "doctor 404" | Function isn't named exactly `doctor`. |
| "AI unavailable" in notes | Demo still works (rules decide). Check `OPENAI_API_KEY` and that the account has credit (429 = no credit / rate limit). To change model, add secret `OPENAI_MODEL` (default `gpt-5.4-mini`). |
| Memory never says "seen before" | Embeddings need the OpenAI key. Check it. Memory only uses healed incidents. |
| Sign up says "check your email" | Turn OFF Confirm email. |
| Guest button errors | Turn ON anonymous sign-ins. |
| "report" link says not ready | Storage bucket missing: re-run setup.sql. |
| Sticker images don't show | Bucket `stickers` must be public (setup.sql makes it). Or re-login so placeholders are made. |
| Shop grid empty | Reload. If the shop was frozen, wait for heal or press Reset. |
| Slowdown not dramatic | Re-run setup.sql with `2000000` orders. |
| Anything weird before your slot | **Reset**. |

Logs: Edge Functions → doctor → Logs. Heartbeat calls: `select * from net._http_response order by id desc limit 5;`

---

## 5. 60-second pitch

> "When an app breaks at 3 AM, someone gets woken up and customers leave.
>
> On the left is STICKR, a sticker shop built on Supabase. Some of these stickers were uploaded by people in this room a minute ago. Sales are flowing live, and the limited chai sticker is about to sell out.
>
> On the right is Chaos Doctor. Please press the red button. *(judge presses SABOTAGE)*
>
> The shop just broke. *(point at the left: slow / frozen / buyer data leaking)* Nobody told anyone. The database checks itself every two seconds with pg_cron, and it has already called the AI on its own through pg_net.
>
> It reads Postgres's own health stats, checks its memory with pgvector (it has seen this before), and the AI picks one fix from a list we approved. It never writes its own SQL.
>
> Green. Sales are flowing again. And here's the proof: full table scan to index scan. The report is saved in Storage, and one click undoes the fix.
>
> Auth, Postgres, RLS, Storage, Edge Functions, cron, Vault, pgvector and Realtime, with OpenAI as the brain. Your app shouldn't need a human at 3 AM."

**Likely judge questions:**
- *Is it scripted?* No. The breaks are real SQL and the stats are live. Press it as many times as you like.
- *What if the AI is wrong?* Its choice must match the evidence, or the rules decide. Every fix is measured after, and can be undone.
- *What if I close the dashboard?* It still heals. The database calls the doctor itself.
- *What's next?* More problem types, a "ask a human first" mode for risky fixes, and connecting it to real projects.
