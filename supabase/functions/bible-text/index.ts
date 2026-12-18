// Serves Bible chapter text (NASB 1995) from API.Bible to signed-in members, for the
// Bible Recap reading plan. The API key never leaves the server.
//
// Request (POST, JSON, member JWT required — default function JWT verification):
//   { "chapters": ["GEN.1", "GEN.2"] }   → text for up to 12 chapters
//   { "action": "bibles" }               → English Bible ids/names on this key (setup)
//
// Caching (API.Bible terms: cached content must be refreshed at least every 30 days):
// chapters are kept in public.bible_chapter_cache and re-fetched once older than 14
// days; a daily cron job deletes anything older than 25 days.
//
// Required function secrets:
//   API_BIBLE_KEY       – the API.Bible key
//   API_BIBLE_BIBLE_ID  – the NASB 1995 Bible id on that key (see action "bibles")
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected automatically.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";

const API = "https://rest.api.bible/v1";
const KEY = Deno.env.get("API_BIBLE_KEY") ?? "";
const BIBLE_ID = Deno.env.get("API_BIBLE_BIBLE_ID") ?? "";
const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const FRESH_MS = 14 * 24 * 60 * 60 * 1000;
const MAX_CHAPTERS = 12;
const CHAPTER_RE = /^[1-3A-Z]{3}\.\d{1,3}$/;

// Compact, render-ready shape for the app:
//   block kinds: "h" section heading, "d" psalm title, "p" prose, "q" poetry line
//   segments: { v?: verse number that starts here, t: text, j?: true when the text is
//               marked by the publisher as words of Jesus (USFM \wj) — red letter }
type Seg = { v?: string; t: string; j?: true };

// Bump when the parsed shape changes so stale cached parses are ignored (they age out
// via the daily prune) instead of needing to be deleted.
const PARSE_VERSION = 2;
const CACHE_ID = `${BIBLE_ID}#v${PARSE_VERSION}`;   // cache key: Bible + parse version
type Block = { k: "h" | "d" | "p" | "q"; s: Seg[] };

// deno-lint-ignore no-explicit-any
type Node = any;

function kindFor(style: string): Block["k"] | null {
  if (style === "b") return null;                                  // blank line
  if (/^(s\d?|ms\d?|mr|r|sp|sr|cl)$/.test(style)) return "h";       // headings
  if (style === "d") return "d";                                   // psalm superscription
  if (/^(q\d?|qr|qc|qm\d?|qa|li\d?)$/.test(style)) return "q";      // poetry / list
  return "p";
}

// Flatten an API.Bible JSON chapter (content-type=json) into blocks.
function toBlocks(content: Node[]): Block[] {
  const blocks: Block[] = [];
  for (const para of content ?? []) {
    const style = String(para?.attrs?.style ?? "p");
    const k = kindFor(style);
    if (!k) continue;
    const segs: Seg[] = [];
    let cur: Seg = { t: "" };
    // Append text, starting a new segment whenever red-letter status changes so the
    // app can color exactly the publisher-marked words of Jesus — nothing inferred.
    const add = (text: string, wj: boolean) => {
      if (!text) return;
      if (cur.t === "") {
        if (wj) cur.j = true; else delete cur.j;
      } else if (!!cur.j !== wj) {
        segs.push(cur);
        cur = wj ? { t: "", j: true } : { t: "" };
      }
      cur.t += text;
    };
    const walk = (items: Node[], wj: boolean) => {
      for (const it of items ?? []) {
        if (it?.type === "text") {
          add(String(it.text ?? ""), wj);
        } else if (it?.name === "verse") {
          if (cur.t || cur.v) segs.push(cur);
          cur = { v: String(it?.attrs?.number ?? ""), t: "" };
        } else if (it?.name === "note") {
          // footnotes are not requested; skip if present
        } else if (Array.isArray(it?.items)) {
          // char styles (add, nd, …); "wj" marks the words of Jesus
          walk(it.items, wj || it?.attrs?.style === "wj");
        }
      }
    };
    walk(para?.items ?? [], false);
    if (cur.t || cur.v) segs.push(cur);
    const cleaned = segs
      .map((s) => ({ ...s, t: s.t.replace(/\s+/g, " ") }))
      // keep whitespace-only runs between red/black text so words don't merge
      .filter((s) => s.v || s.t.length > 0);
    if (cleaned.length) blocks.push({ k, s: cleaned });
  }
  return blocks;
}

function json(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

async function apiGet(path: string): Promise<Node> {
  const res = await fetch(`${API}${path}`, { headers: { "api-key": KEY } });
  if (!res.ok) throw new Error(`api.bible ${res.status}: ${(await res.text()).slice(0, 200)}`);
  return await res.json();
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  if (!KEY) return json({ error: "not_configured", detail: "API_BIBLE_KEY not set" }, 503);

  let body: Node;
  try {
    body = await req.json();
  } catch {
    return json({ error: "bad_request" }, 400);
  }

  // Setup helper: list English Bibles available to this key (metadata only).
  if (body?.action === "bibles") {
    try {
      const r = await apiGet("/bibles?language=eng");
      const list = (r?.data ?? []).map((b: Node) => ({
        id: b.id, abbreviation: b.abbreviation, name: b.name, description: b.description,
      }));
      return json({ bibles: list });
    } catch (e) {
      return json({ error: "upstream", detail: String(e) }, 502);
    }
  }

  // Setup helper: list English audio Bibles available to this key (metadata only).
  if (body?.action === "audioBibles") {
    try {
      const r = await apiGet("/audio-bibles?language=eng");
      const list = (r?.data ?? []).map((b: Node) => ({
        id: b.id, abbreviation: b.abbreviation, name: b.name, dblId: b.dblId,
      }));
      return json({ audioBibles: list });
    } catch (e) {
      return json({ error: "upstream", detail: String(e) }, 502);
    }
  }

  if (!BIBLE_ID) return json({ error: "not_configured", detail: "API_BIBLE_BIBLE_ID not set" }, 503);

  const ids: string[] = Array.isArray(body?.chapters) ? body.chapters.map(String) : [];
  if (ids.length === 0 || ids.length > MAX_CHAPTERS || !ids.every((c) => CHAPTER_RE.test(c))) {
    return json({ error: "bad_chapters" }, 400);
  }

  const admin = createClient(SUPABASE_URL, SERVICE_ROLE, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // Fresh cache hits.
  const { data: cached } = await admin
    .from("bible_chapter_cache")
    .select("chapter_id, reference, blocks, copyright, fetched_at")
    .eq("bible_id", CACHE_ID)
    .in("chapter_id", ids);
  const byId = new Map<string, Node>();
  for (const row of cached ?? []) {
    if (Date.now() - new Date(row.fetched_at).getTime() < FRESH_MS) byId.set(row.chapter_id, row);
  }

  // Fetch the rest from API.Bible and store them.
  const misses = ids.filter((c) => !byId.has(c));
  try {
    const fetched = await Promise.all(misses.map(async (cid) => {
      const r = await apiGet(
        `/bibles/${BIBLE_ID}/chapters/${cid}?content-type=json&include-notes=false` +
        `&include-titles=true&include-chapter-numbers=false&include-verse-numbers=true` +
        `&include-verse-spans=false`,
      );
      return {
        bible_id: CACHE_ID,
        chapter_id: cid,
        reference: String(r?.data?.reference ?? cid),
        blocks: toBlocks(r?.data?.content ?? []),
        copyright: String(r?.data?.copyright ?? ""),
        fetched_at: new Date().toISOString(),
      };
    }));
    if (fetched.length) {
      await admin.from("bible_chapter_cache").upsert(fetched, { onConflict: "bible_id,chapter_id" });
      for (const row of fetched) byId.set(row.chapter_id, row);
    }
  } catch (e) {
    return json({ error: "upstream", detail: String(e) }, 502);
  }

  const chapters = ids.map((cid) => {
    const row = byId.get(cid);
    return { id: cid, reference: row?.reference ?? cid, blocks: row?.blocks ?? [], copyright: row?.copyright ?? "" };
  });
  const copyright = chapters.find((c) => c.copyright)?.copyright ?? "";
  return json({ chapters, copyright });
});
