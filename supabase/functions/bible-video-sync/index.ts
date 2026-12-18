// One-time (re-runnable) sync: match every Bible Recap plan day to its YouTube video on
// The Bible Recap channel and store the id in bible_plan_days.video_id, so Watch can
// play the exact video in-app. Uses the official YouTube Data API (a few dozen quota
// units per run). Admin-only.
//
// Request (POST, member JWT — default function JWT verification):
//   { "dryRun": true }   → report what would be stored, change nothing
//   { "dryRun": false }  → store the matched ids
//
// Required function secret: YOUTUBE_API_KEY
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected automatically.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";

const YT = "https://www.googleapis.com/youtube/v3";
const KEY = Deno.env.get("YOUTUBE_API_KEY") ?? "";
const CHANNEL_ID = "UCtCEoFMIllD5aOYneLrP4Vw";   // The Bible Recap
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

// deno-lint-ignore no-explicit-any
type Any = any;

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

async function yt(path: string, params: Record<string, string>): Promise<Any> {
  const q = new URLSearchParams({ ...params, key: KEY });
  const res = await fetch(`${YT}/${path}?${q}`);
  if (!res.ok) throw new Error(`youtube ${path} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  return await res.json();
}

// Compare passages loosely: "Matthew 27; Mark 15" == "Matthew 27, Mark 15".
const norm = (s: string) => s.toLowerCase().replace(/[;,]/g, ",").replace(/\s+/g, " ").replace(/\s*,\s*/g, ",").trim();

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  if (!KEY) return json({ error: "not_configured", detail: "YOUTUBE_API_KEY not set" }, 503);

  // The gateway has verified the JWT; read the member id from its claims (same source
  // as public.current_member_id()) and require an admin.
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  let memberId = "";
  try {
    const payload = JSON.parse(atob(token.split(".")[1].replace(/-/g, "+").replace(/_/g, "/")));
    memberId = String(payload?.app_metadata?.member_id ?? "");
  } catch { /* fall through */ }
  const admin = createClient(SUPABASE_URL, SERVICE_ROLE, { auth: { autoRefreshToken: false, persistSession: false } });
  if (!memberId) return json({ error: "forbidden" }, 403);
  const { data: me } = await admin.from("members").select("is_admin").eq("id", memberId).maybeSingle();
  if (!me?.is_admin) return json({ error: "forbidden" }, 403);

  let dryRun = true;
  let inspect: number[] = [];
  try {
    const b = await req.json();
    dryRun = b?.dryRun !== false;
    if (Array.isArray(b?.inspectDays)) inspect = b.inspectDays.map(Number);
  } catch { /* default dry run */ }

  try {
    // 1) The channel's uploads playlist, then every upload in it.
    const ch = await yt("channels", { part: "contentDetails", id: CHANNEL_ID });
    const uploads = ch?.items?.[0]?.contentDetails?.relatedPlaylists?.uploads;
    if (!uploads) return json({ error: "no_uploads_playlist" }, 502);

    const videos: { id: string; title: string; published: string }[] = [];
    let pageToken = "";
    let pages = 0;
    do {
      const r = await yt("playlistItems", {
        part: "snippet", playlistId: uploads, maxResults: "50", ...(pageToken ? { pageToken } : {}),
      });
      for (const it of r?.items ?? []) {
        const id = it?.snippet?.resourceId?.videoId;
        const title = String(it?.snippet?.title ?? "");
        if (id && title !== "Private video" && title !== "Deleted video") {
          videos.push({ id, title, published: String(it?.snippet?.publishedAt ?? "") });
        }
      }
      pageToken = r?.nextPageToken ?? "";
      pages++;
    } while (pageToken && pages < 100);

    // 2) Match "Day 143 (2 Samuel 24, …)" titles to plan days.
    const { data: days } = await admin.from("bible_plan_days").select("day, passages").order("day");
    const byDay = new Map<number, { id: string; title: string; published: string }[]>();
    const dayRe = /^Day\s+0*(\d{1,3})\s*\((.+)\)\s*$/;
    for (const v of videos) {
      const m = v.title.match(dayRe);
      if (!m) continue;
      const d = Number(m[1]);
      if (!byDay.has(d)) byDay.set(d, []);
      byDay.get(d)!.push(v);
    }

    // Inspection: every upload for the requested days (no matching, no writes).
    if (inspect.length) {
      const ids = inspect.flatMap((d) => (byDay.get(d) ?? []).map((v) => v.id));
      const details = new Map<string, Any>();
      for (let i = 0; i < ids.length; i += 50) {
        const r = await yt("videos", { part: "contentDetails,statistics", id: ids.slice(i, i + 50).join(",") });
        for (const v of r?.items ?? []) details.set(v.id, v);
      }
      return json({
        inspect: inspect.map((d) => ({
          day: d,
          uploads: (byDay.get(d) ?? []).sort((a, b) => a.published.localeCompare(b.published)).map((v) => ({
            id: v.id, title: v.title, published: v.published.slice(0, 10),
            duration: details.get(v.id)?.contentDetails?.duration,
            views: details.get(v.id)?.statistics?.viewCount,
          })),
        })),
      });
    }

    // View counts for every candidate (to break ties / fall back to the most-watched).
    const views = new Map<string, number>();
    const allIds = [...byDay.values()].flat().map((v) => v.id);
    for (let i = 0; i < allIds.length; i += 50) {
      const r = await yt("videos", { part: "statistics", id: allIds.slice(i, i + 50).join(",") });
      for (const v of r?.items ?? []) views.set(v.id, Number(v?.statistics?.viewCount ?? 0));
    }

    // Each day has a 2021, a 2023 and a 2025–26 upload. Use the 2023 full-length series
    // (chosen by the group); if a day has no 2023 upload, take its most-watched video.
    const PREFERRED_YEAR = "2023";
    const chosen: { day: number; video_id: string; title: string; exact: boolean }[] = [];
    const missing: number[] = [];
    const mismatched: { day: number; plan: string; title: string }[] = [];
    const fallback: { day: number; title: string; published: string }[] = [];
    let multiples = 0;
    const passagesOf = (t: string) => (t.match(dayRe)?.[2] ?? "");
    const byViews = (a: { id: string }, b: { id: string }) => (views.get(b.id) ?? 0) - (views.get(a.id) ?? 0);
    for (const row of days ?? []) {
      const cands = byDay.get(row.day) ?? [];
      if (cands.length === 0) { missing.push(row.day); continue; }
      if (cands.length > 1) multiples++;
      const preferred = cands.filter((c) => c.published.startsWith(PREFERRED_YEAR)).sort(byViews);
      const pick = preferred[0] ?? [...cands].sort(byViews)[0];
      if (!preferred.length) fallback.push({ day: row.day, title: pick.title, published: pick.published.slice(0, 10) });
      const exact = norm(passagesOf(pick.title)) === norm(row.passages);
      chosen.push({ day: row.day, video_id: pick.id, title: pick.title, exact });
      if (!exact) mismatched.push({ day: row.day, plan: row.passages, title: pick.title });
    }

    // 3) Confirm the chosen videos allow embedding (50 ids per call).
    const notEmbeddable: number[] = [];
    for (let i = 0; i < chosen.length; i += 50) {
      const batch = chosen.slice(i, i + 50);
      const r = await yt("videos", { part: "status", id: batch.map((c) => c.video_id).join(",") });
      const ok = new Map<string, boolean>((r?.items ?? []).map((v: Any) => [v.id, v?.status?.embeddable === true]));
      for (const c of batch) if (!ok.get(c.video_id)) notEmbeddable.push(c.day);
    }

    // 4) Store (unless dry run). Only embeddable matches are stored.
    let stored = 0;
    if (!dryRun) {
      for (const c of chosen) {
        if (notEmbeddable.includes(c.day)) continue;
        const { error } = await admin.from("bible_plan_days").update({ video_id: c.video_id }).eq("day", c.day);
        if (!error) stored++;
      }
    }

    return json({
      dryRun,
      channelUploadsScanned: videos.length,
      planDays: days?.length ?? 0,
      matched: chosen.length,
      exactPassageMatches: chosen.filter((c) => c.exact).length,
      daysWithMultipleUploads: multiples,
      missing,
      fallback,
      mismatched,
      notEmbeddable,
      stored,
      sample: chosen.filter((c) => [1, 2, 50, 143, 200, 331, 365].includes(c.day))
        .map((c) => ({ day: c.day, video_id: c.video_id, title: c.title })),
    });
  } catch (e) {
    return json({ error: "upstream", detail: String(e) }, 502);
  }
});
