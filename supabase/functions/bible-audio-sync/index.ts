// Store a podcast audio link for every Bible Recap day (bible_plan_days.audio_url), so
// Listen always has something to play: the current year's episode when it's out (found
// live in the app), otherwise this stored one. Reads The Bible Recap's public podcast
// RSS feed and keeps, per day, the episode from the most recent year. Re-runnable
// (e.g. each January, to move to the newest complete year). Admin-only.
//
// Request (POST, member JWT): { "dryRun": true } to report only, { "dryRun": false } to store.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";

const FEED = "https://feed.podbean.com/thebiblerecap/feed.xml";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

const decode = (s: string) =>
  s.replace(/<!\[CDATA\[([\s\S]*?)\]\]>/g, "$1")
    .replace(/&amp;/g, "&").replace(/&lt;/g, "<").replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"').replace(/&#39;/g, "'").trim();

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);

  // Admin check from the (gateway-verified) JWT, same source as current_member_id().
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  let memberId = "";
  try {
    const p = JSON.parse(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/")));
    memberId = String(p?.app_metadata?.member_id ?? "");
  } catch { /* fall through */ }
  const admin = createClient(SUPABASE_URL, SERVICE_ROLE, { auth: { autoRefreshToken: false, persistSession: false } });
  if (!memberId) return json({ error: "forbidden" }, 403);
  const { data: me } = await admin.from("members").select("is_admin").eq("id", memberId).maybeSingle();
  if (!me?.is_admin) return json({ error: "forbidden" }, 403);

  let dryRun = true;
  try { dryRun = (await req.json())?.dryRun !== false; } catch { /* default dry run */ }

  try {
    const res = await fetch(FEED);
    if (!res.ok) return json({ error: "feed", status: res.status }, 502);
    const xml = await res.text();

    // day → { year, url } keeping the most recent year
    const best = new Map<number, { year: number; url: string; title: string }>();
    const dayRe = /^Day\s+0*(\d{1,3})\s*\((.+)\)\s*-\s*Year\s+(\d+)\s*$/;
    for (const item of xml.split("<item>").slice(1)) {
      const title = decode(item.match(/<title>([\s\S]*?)<\/title>/)?.[1] ?? "");
      const url = item.match(/<enclosure[^>]*\burl="([^"]+)"/)?.[1];
      const m = title.match(dayRe);
      if (!m || !url) continue;
      const day = Number(m[1]), year = Number(m[3]);
      const cur = best.get(day);
      if (!cur || year > cur.year) best.set(day, { year, url: decode(url), title });
    }

    const { data: days } = await admin.from("bible_plan_days").select("day").order("day");
    const missing = (days ?? []).map((d) => d.day).filter((d) => !best.has(d));
    const byYear: Record<string, number> = {};
    for (const v of best.values()) byYear[`Year ${v.year}`] = (byYear[`Year ${v.year}`] ?? 0) + 1;

    let stored = 0;
    if (!dryRun) {
      for (const [day, v] of best) {
        const { error } = await admin.from("bible_plan_days").update({ audio_url: v.url }).eq("day", day);
        if (!error) stored++;
      }
    }
    return json({
      dryRun, daysFound: best.size, byYear, missing, stored,
      sample: [1, 143, 352, 353, 365].map((d) => ({ day: d, ...best.get(d) })),
    });
  } catch (e) {
    return json({ error: "upstream", detail: String(e) }, 502);
  }
});
