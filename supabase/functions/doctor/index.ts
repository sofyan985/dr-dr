// Edge Function "doctor"
//  POST {}                         -> run one round: vitals -> memory -> Gemini -> fix -> verify + plan proof -> report
//  POST {action:"search", q:"..."} -> semantic search over past incidents (pgvector)
// Who may call it: the database itself (x-cron-secret header) or a signed-in engineer (Supabase Auth JWT).
// If Gemini is slow/down/wrong, a rule-based doctor decides. The demo never breaks.
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const GEMINI_KEY = Deno.env.get("GEMINI_API_KEY") ?? "";
const MODEL = Deno.env.get("GEMINI_MODEL") ?? "gemini-2.5-flash";
const BACKUP_MODEL = "gemini-flash-latest";
const EMBED_MODEL = Deno.env.get("GEMINI_EMBED_MODEL") ?? "gemini-embedding-001";
const GEMINI_TIMEOUT_MS = Number(Deno.env.get("GEMINI_TIMEOUT_MS") ?? "12000");
const CRON_SECRET = Deno.env.get("CRON_SECRET") ?? "";
const G = "https://generativelanguage.googleapis.com/v1beta/models/";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false },
});

// The medicine cabinet. The AI can only name one of these. It never writes SQL.
const FIXES: Record<string, { rpc: string; problem: string }> = {
  kill_blocker: { rpc: "fix_kill_blocker", problem: "Database frozen by a session locking the orders table" },
  restore_policy: { rpc: "fix_restore_policy", problem: "Security hole: customer privacy rule was replaced" },
  create_index: { rpc: "fix_create_index", problem: "Slow queries: index on orders.user_id is missing" },
};
type Action = keyof typeof FIXES | "none";
// deno-lint-ignore no-explicit-any
type Snap = any;

// What the evidence supports (most urgent first: outage > data leak > slowness)
function evidence(s: Snap, drift: boolean): Action[] {
  const out: Action[] = [];
  if ((s.lock_holders_on_orders?.length ?? 0) > 0 || s.recent_health?.[0]?.status === "frozen") out.push("kill_blocker");
  if (drift) out.push("restore_policy");
  if (s.index_on_orders_user_id === false) out.push("create_index");
  return out;
}

// Plain-text vital signs. This is what gets embedded into the doctor's memory.
function symptoms(s: Snap, before: { avg_ms: number; status: string; policy_drift: boolean }) {
  const plan = String(s.explain_top_query ?? "");
  return [
    `status ${before.status}`,
    `order query ${before.avg_ms} ms`,
    s.index_on_orders_user_id ? "index on orders.user_id present" : "index on orders.user_id missing",
    plan.includes("Seq Scan") ? "query plan uses sequential scan on orders" : "",
    plan.includes("blocked") ? "orders table locked, explain blocked" : "",
    (s.lock_holders_on_orders?.length ?? 0) > 0 ? `exclusive lock on orders held by ${s.lock_holders_on_orders[0].query}` : "",
    `sessions waiting on locks ${s.sessions_waiting_on_locks}`,
    before.policy_drift ? `customers privacy policy changed to ${JSON.stringify(s.customers_policies_now)}` : "customers privacy policy ok",
  ].filter(Boolean).join("; ");
}

async function gfetch(path: string, body: unknown, timeout = GEMINI_TIMEOUT_MS) {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), timeout);
  try {
    const r = await fetch(G + path, {
      method: "POST", signal: ctrl.signal,
      headers: { "content-type": "application/json", "x-goog-api-key": GEMINI_KEY },
      body: JSON.stringify(body),
    });
    if (!r.ok) throw new Error(`Gemini ${r.status}`);
    return await r.json();
  } finally { clearTimeout(t); }
}

async function embed(text: string): Promise<number[] | null> {
  if (!GEMINI_KEY) return null;
  try {
    const j = await gfetch(`${EMBED_MODEL}:embedContent`, {
      model: `models/${EMBED_MODEL}`, content: { parts: [{ text }] },
      taskType: "SEMANTIC_SIMILARITY", outputDimensionality: 768,
    }, 8000);
    return j.embedding.values;
  } catch { return null; }
}

const decisionSchema = {
  type: "OBJECT",
  properties: {
    action: { type: "STRING", enum: ["kill_blocker", "restore_policy", "create_index", "none"] },
    diagnosis: { type: "STRING" }, evidence: { type: "STRING" }, narration: { type: "STRING" },
  },
  required: ["action", "diagnosis", "evidence", "narration"],
};
async function askGemini(s: Snap, drift: boolean, pastCases: unknown[]) {
  const prompt = `You are an on-call Postgres doctor for a live WhatsApp sticker shop on Supabase (tables: orders = 1M sticker purchases, stickers = catalog, customers = private buyer data).
Read these vitals and pick exactly ONE treatment.
Treatments you may choose (you cannot run anything else):
- kill_blocker: stop sessions holding an exclusive lock on the orders or stickers table (fixes a frozen shop)
- restore_policy: restore the customers Row Level Security policy to the expected version (fixes a data leak)
- create_index: rebuild the index on orders(user_id) (fixes slow order lookups / sequential scans)
- none: nothing is wrong
If several problems exist, fix the most urgent first: frozen > data leak > slow.
policy_drift=${drift} means the customers policies differ from the expected ones.
Similar past incidents from your memory (may be empty): ${JSON.stringify(pastCases)}
Write "diagnosis" and "narration" in plain simple English, calm and clear, no jokes, max 25 words each.
"evidence" = the exact vital signs that prove it, max 25 words.

VITALS:
${JSON.stringify(s, null, 1)}`;
  const body = {
    contents: [{ parts: [{ text: prompt }] }],
    generationConfig: { temperature: 0.2, responseMimeType: "application/json", responseSchema: decisionSchema },
  };
  let j;
  try { j = await gfetch(`${MODEL}:generateContent`, body); }
  catch (e) {
    if (!String(e).includes("404")) throw e;
    j = await gfetch(`${BACKUP_MODEL}:generateContent`, body);
  }
  return JSON.parse(j.candidates[0].content.parts[0].text);
}

async function say(incident: number | null, message: string, kind = "info") {
  await db.from("incident_log").insert({ incident_id: incident, message, kind });
}
async function probe() {
  const { data } = await db.rpc("probe");
  return data as { avg_ms: number; status: string; policy_drift: boolean };
}
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const reply = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "content-type": "application/json" } });

  // ---- Who is calling? The database (secret) or a signed-in engineer (Auth) ----
  let caller = "";
  if (CRON_SECRET && req.headers.get("x-cron-secret") === CRON_SECRET) caller = "the database heartbeat (pg_cron + pg_net)";
  else {
    const token = (req.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
    const { data } = token ? await db.auth.getUser(token) : { data: { user: null } };
    if (data?.user) caller = data.user.email || "guest engineer";
  }
  if (!caller) return reply({ error: "Sign in first" }, 401);

  const input = await req.json().catch(() => ({}));

  // ---- Memory search (pgvector) ----
  if (input.action === "search") {
    const v = await embed(String(input.q ?? "").slice(0, 500));
    if (!v) return reply({ results: [], error: "Embedding unavailable" });
    const { data, error } = await db.rpc("match_incidents", { q: v, n: 5 });
    return reply({ results: data ?? [], error: error?.message });
  }

  // ---- One doctor at a time ----
  const { data: busy } = await db.from("incidents").select("id")
    .eq("status", "running").gte("started_at", new Date(Date.now() - 45000).toISOString()).limit(1);
  if (busy?.length) return reply({ busy: true });

  const { data: inc } = await db.from("incidents").insert({ status: "running" }).select("id").single();
  const id = inc!.id as number;
  const t0 = Date.now();
  const report: string[] = [`# Incident #${id}`, `Started: ${new Date().toISOString()}`, `Called by: ${caller}`, ""];
  const note = async (m: string, k = "info") => { report.push(`- ${m}`); await say(id, m, k); };

  try {
    await note(`Doctor called by ${caller}. Taking vital signs...`);
    const before = await probe();
    const { data: snap, error } = await db.rpc("doctor_snapshot");
    if (error) throw new Error("Could not read vitals: " + error.message);
    const supported = evidence(snap, before.policy_drift);
    const sym = symptoms(snap, before);
    await note(`Vitals: ${sym}.`);

    // ---- Memory: have I seen this before? (Gemini embedding + pgvector) ----
    const vec = await embed(sym);
    let past: Snap[] = [];
    if (vec) {
      const { data } = await db.rpc("match_incidents", { q: vec, n: 3 });
      past = (data ?? []).filter((p: Snap) => p.similarity > 0.8);
      if (past.length) {
        const best = past[0];
        await note(`Memory: I've seen this ${past.length} time(s) before (${Math.round(best.similarity * 100)}% similar). ` +
          `Last time: ${best.action}, healed in ${best.heal_seconds ?? "?"}s.`, "say");
      } else await note("Memory: no similar past case. This one is new to me.");
    }

    // ---- Decide: Gemini first, rules as the safety net ----
    let action: Action = supported[0] ?? "none";
    let decidedBy = "rules";
    let narration = "";
    if (GEMINI_KEY) {
      await note("Asking Gemini for a diagnosis...");
      try {
        const g = await askGemini(snap, before.policy_drift,
          past.map((p) => ({ problem: p.problem, action: p.action, summary: p.summary, similarity: p.similarity })));
        const ok = g.action === "none" ? supported.length === 0 : supported.includes(g.action);
        if (ok) {
          action = g.action; decidedBy = "gemini"; narration = g.narration;
          await note(`Gemini: ${g.diagnosis}`, "say");
          await note(`Evidence: ${g.evidence}`);
        } else {
          await note(`Gemini suggested "${g.action}", but the vitals don't back it up. Safety check overrides it.`, "bad");
        }
      } catch (e) {
        await note(`Gemini unavailable (${String(e).slice(0, 60)}). Backup rule-based doctor takes over.`, "bad");
      }
    }

    if (action === "none") {
      await note("No problem found. Patient is healthy.", "ok");
      await db.from("incidents").update({
        status: "nothing_wrong", ended_at: new Date().toISOString(), decided_by: decidedBy, before_ms: before.avg_ms, symptoms: sym,
      }).eq("id", id);
      return reply({ id, action });
    }

    const fix = FIXES[action];
    if (decidedBy === "rules") await note(`Diagnosis: ${fix.problem}.`, "say");
    await db.from("incidents").update({ problem: fix.problem, action, decided_by: decidedBy, before_ms: before.avg_ms })
      .eq("id", id);

    // ---- Proof (before) + what we need for Undo ----
    const { data: planBefore } = await db.rpc("plan_proof");
    const undoData = action === "restore_policy" ? snap.customers_policies_now : null;

    // ---- Treat ----
    await note(`Treatment: ${fix.rpc}() (pre-approved fix, no AI-written SQL).`);
    const { data: result, error: fixErr } = await db.rpc(fix.rpc);
    if (fixErr) throw new Error(`${fix.rpc} failed: ${fixErr.message}`);
    await note(String(result));

    // ---- Verify ----
    await sleep(700);
    let after = await probe();
    if (after.status !== "ok") { await sleep(1200); after = await probe(); }
    const healed = action === "restore_policy" ? !after.policy_drift
      : action === "kill_blocker" ? after.status !== "frozen"
      : after.avg_ms < before.avg_ms;

    const { data: planAfter } = await db.rpc("plan_proof");
    await note(`Proof (EXPLAIN ANALYZE): ${planBefore} → ${planAfter}`, "ok");

    const secs = Number(((Date.now() - t0) / 1000).toFixed(1));
    const summary = healed
      ? `${narration || "Fixed."} Speed ${before.avg_ms} ms → ${after.avg_ms} ms. Healed in ${secs}s.`
      : `Treatment did not help (speed ${after.avg_ms} ms). Calling again may fix the next problem.`;
    await note(summary, healed ? "ok" : "bad");
    if (healed && (after.status !== "ok" || after.policy_drift)) await note("Another problem is still there. Next round coming...", "bad");

    // ---- Report file to Supabase Storage ----
    report.push("", "## Raw vitals", "```json", JSON.stringify(snap, null, 2), "```");
    const path = `incidents/incident-${id}.md`;
    const up = await db.storage.from("reports").upload(path, new Blob([report.join("\n")], { type: "text/markdown" }), { upsert: true });

    await db.from("incidents").update({
      status: healed ? "healed" : "failed", ended_at: new Date().toISOString(), after_ms: after.avg_ms, summary,
      symptoms: sym, embedding: vec, heal_seconds: secs, report_path: up.error ? null : path,
      plan_before: planBefore, plan_after: planAfter, undo_data: undoData,
    }).eq("id", id);
    return reply({ id, action, decidedBy, healed, before, after });
  } catch (e) {
    await say(id, `Doctor error: ${String(e).slice(0, 200)}`, "bad");
    await db.from("incidents").update({ status: "failed", ended_at: new Date().toISOString(), summary: String(e) }).eq("id", id);
    return reply({ id, error: String(e) });
  }
});
