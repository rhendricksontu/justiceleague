// Fan out a new chat message to every other member's devices via APNs.
// Invoked by the `on_message_created` trigger (pg_net) with { message_id }.
//
// Required function secrets:
//   APNS_KEY_ID       – the 10-char Key ID of your APNs auth key (.p8)
//   APNS_TEAM_ID      – your 10-char Apple Developer Team ID
//   APNS_PRIVATE_KEY  – the full PEM contents of the .p8 auth key
//   APNS_BUNDLE_ID    – com.justiceleagueok.app
//   APNS_ENV          – "sandbox" (dev builds) or "production" (App Store/TestFlight)
//   PUSH_TRIGGER_SECRET – shared secret matching the trigger's x-webhook-secret
// SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are injected automatically.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.45.0";

const SUPABASE_URL = Deno.env.get("SUPABASE_URL")!;
const SERVICE_ROLE = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const APNS_KEY_ID = Deno.env.get("APNS_KEY_ID") ?? "";
const APNS_TEAM_ID = Deno.env.get("APNS_TEAM_ID") ?? "";
const APNS_PRIVATE_KEY = Deno.env.get("APNS_PRIVATE_KEY") ?? "";
const APNS_BUNDLE_ID = Deno.env.get("APNS_BUNDLE_ID") ?? "com.justiceleagueok.app";
const APNS_ENV = Deno.env.get("APNS_ENV") ?? "sandbox";
const TRIGGER_SECRET = Deno.env.get("PUSH_TRIGGER_SECRET") ?? "";

const APNS_HOST = APNS_ENV === "production"
  ? "https://api.push.apple.com"
  : "https://api.sandbox.push.apple.com";

function b64url(bytes: Uint8Array): string {
  let bin = "";
  for (const b of bytes) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
function b64urlStr(s: string): string {
  return b64url(new TextEncoder().encode(s));
}

// Import the .p8 (PKCS#8 EC P-256) private key for ES256 signing.
async function importKey(pem: string): Promise<CryptoKey> {
  const body = pem
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  const der = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
  return await crypto.subtle.importKey(
    "pkcs8",
    der.buffer,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
}

// A short-lived APNs provider JWT (valid ~1h; we mint one per invocation).
async function makeProviderToken(key: CryptoKey): Promise<string> {
  const header = { alg: "ES256", kid: APNS_KEY_ID };
  const payload = { iss: APNS_TEAM_ID, iat: Math.floor(Date.now() / 1000) };
  const signingInput = `${b64urlStr(JSON.stringify(header))}.${b64urlStr(JSON.stringify(payload))}`;
  const sig = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new TextEncoder().encode(signingInput),
  );
  return `${signingInput}.${b64url(new Uint8Array(sig))}`;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method", { status: 405 });
  if (!TRIGGER_SECRET || req.headers.get("x-webhook-secret") !== TRIGGER_SECRET) {
    return new Response("forbidden", { status: 403 });
  }

  let messageId = "";
  let eventId = "";
  let questionId = "";
  let responseId = "";
  let recipeId = "";
  let championMonth = "";
  let kind = "";
  let evTitle = "";
  let evStart = "";
  let evEnd = "";
  let payloadExclude = "";
  let payloadOnlyMembers: string[] | null = null;
  let bibleDay = "";
  let biblePassages = "";
  let bibleDate = "";   // "2027-01-01"
  let pushTitle = "";   // Better Half sign-ups: text written by the database trigger
  let pushBody = "";
  let tripEventId = "";  // trip details changed on this event
  try {
    const body = await req.json();
    messageId = String(body?.message_id ?? "");
    eventId = String(body?.event_id ?? "");
    questionId = String(body?.question_id ?? "");
    responseId = String(body?.response_id ?? "");
    recipeId = String(body?.recipe_id ?? "");
    championMonth = String(body?.champion_month ?? "");
    kind = String(body?.kind ?? "");
    evTitle = String(body?.event_title ?? "");
    evStart = String(body?.starts_at ?? "");
    evEnd = String(body?.ends_at ?? "");
    payloadExclude = String(body?.exclude_member ?? "");
    payloadOnlyMembers = Array.isArray(body?.only_members) ? body.only_members.map(String) : null;
    bibleDay = String(body?.bible_day ?? "");
    biblePassages = String(body?.passages ?? "");
    bibleDate = String(body?.reading_date ?? "");
    pushTitle = String(body?.push_title ?? "");
    pushBody = String(body?.push_body ?? "");
    tripEventId = String(body?.trip_event_id ?? "");
  } catch {
    return new Response("bad_request", { status: 400 });
  }
  const isBible = kind === "bible_morning" || kind === "bible_nudge";
  if (!messageId && !eventId && !questionId && !responseId && !championMonth && !recipeId &&
      kind !== "deleted" && kind !== "pickem_slate" && !isBible && kind !== "signup" && kind !== "trip") {
    return new Response("no_id", { status: 400 });
  }

  const admin = createClient(SUPABASE_URL, SERVICE_ROLE, {
    auth: { autoRefreshToken: false, persistSession: false },
  });

  // Global kill switch — pause all pushes without an app update. Fail-open: if the
  // flag can't be read, pushes go out as normal.
  const { data: cfg } = await admin.from("app_config").select("pushes_paused").maybeSingle();
  if (cfg?.pushes_paused) {
    return new Response(JSON.stringify({ paused: true }), { status: 200 });
  }

  // Event date line (Central): "Mon D · 6:00 PM", or "Mon D – Mon D" for multi-day.
  const TZ = "America/Chicago";
  function eventDates(startISO: string, endISO?: string): string {
    const start = new Date(startISO);
    const dayOf = (d: Date) => d.toLocaleString("en-US", { timeZone: TZ, weekday: "short", month: "short", day: "numeric" });
    const timeOf = (d: Date) => d.toLocaleString("en-US", { timeZone: TZ, hour: "numeric", minute: "2-digit" });
    if (endISO) {
      const end = new Date(endISO);
      const sameDay = start.toLocaleDateString("en-US", { timeZone: TZ }) === end.toLocaleDateString("en-US", { timeZone: TZ });
      if (!sameDay) return `${dayOf(start)} to ${dayOf(end)}`;
    }
    return `${dayOf(start)} at ${timeOf(start)}`;
  }

  let title = "Justice League";
  let preview = "";
  let excludeMember: string | null = null;
  let onlyMember: string | null = null;   // when set, deliver ONLY to this member
  let onlyMembers: string[] | null = null;   // when set, deliver ONLY to these members
  let tapRoute: string | null = null;     // tab to open when the notification is tapped
  let threadId = "league-comms";
  // Comms messages get the branded "comms signal" tone so a chat message is
  // recognizable by ear; trivia/events stay on the default sound. Falls back to
  // the system default automatically on any build that lacks the bundled file.
  let sound = "default";

  if (championMonth) {
    const { data: winners } = await admin
      .from("v_monthly_winners")
      .select("display_name")
      .eq("month", championMonth);
    if (!winners || winners.length === 0) return new Response("no_champion", { status: 200 });
    const names = (winners as { display_name: string }[]).map((w) => w.display_name).sort().join(" & ");
    const monthLabel = new Date(`${championMonth}T12:00:00Z`).toLocaleString("en-US", { timeZone: TZ, month: "long", year: "numeric" });
    title = "Champion Crowned";
    preview = `${names}, ${monthLabel} champion`;
    threadId = "league-intel";           // everyone hears, including the champion
    tapRoute = "intel";
  } else if (questionId) {
    const { data: q } = await admin
      .from("trivia_questions")
      .select("id, prompt, created_by")
      .eq("id", questionId)
      .maybeSingle();
    if (!q) return new Response("question_not_found", { status: 404 });
    if (kind === "revealed") {
      title = "Trivia Answers Revealed";
      preview = "See how you did.";
    } else {
      title = "New Trivia Question";
      preview = "Get your answer in.";
    }
    excludeMember = q.created_by as string | null;   // the master who posted it
    threadId = "league-intel";
    tapRoute = "intel";
  } else if (kind === "deleted") {
    // The row is gone, so the trigger passes the details in the payload.
    title = `Event Cancelled: ${evTitle || "Event"}`;
    preview = evStart ? eventDates(evStart, evEnd || undefined) : "This event was cancelled.";
    threadId = "league-events";          // everyone hears, including the creator
    tapRoute = "ops";
  } else if (kind === "trip") {
    // Trip details added or changed on an event (flight, lodging, reservation...).
    // Text comes from the database trigger; tapping opens that event.
    if (!pushTitle) return new Response("no_title", { status: 400 });
    title = pushTitle;
    preview = pushBody;
    excludeMember = payloadExclude || null;
    threadId = "trips";
    tapRoute = tripEventId ? `ops:${tripEventId}` : "ops";
  } else if (eventId) {
    const { data: ev } = await admin
      .from("events")
      .select("id, title, starts_at, ends_at, created_by")
      .eq("id", eventId)
      .maybeSingle();
    if (!ev) return new Response("event_not_found", { status: 404 });
    title = (kind === "updated" ? "Event Updated: " : "New Event: ") + (ev.title as string);
    preview = eventDates(ev.starts_at as string, ev.ends_at as string | undefined);
    excludeMember = ev.created_by as string | null;
    threadId = "league-events";
    tapRoute = "ops";
  } else if (kind === "pickem_slate") {
    // Bookie manually notifying the group that new pick 'ems are up. The RPC only
    // includes members who still have an open pick to make (and not the sender).
    title = "Get your picks in.";
    preview = "";   // title says it all — everyone knows where to pick
    onlyMembers = payloadOnlyMembers ?? [];
    threadId = "league-comms";
    tapRoute = "mwr";   // tapping opens the MWR tab
  } else if (isBible) {
    // Bible Recap reminders (from the hourly bible_push_tick cron). References only —
    // API.Bible's terms don't allow copyrighted Scripture text in a push.
    // "Friday, January 1" (a calendar date, so format it at noon UTC to avoid shifting).
    const dateLabel = /^\d{4}-\d{2}-\d{2}$/.test(bibleDate)
      ? new Date(`${bibleDate}T12:00:00Z`).toLocaleString("en-US",
          { timeZone: "UTC", weekday: "long", month: "long", day: "numeric" })
      : "";
    if (kind === "bible_morning") {
      title = dateLabel ? `Day ${bibleDay}: ${dateLabel}` : `Day ${bibleDay}: Today's Reading`;
      preview = biblePassages;
    } else {
      title = "Don't forget today's reading";
      preview = dateLabel
        ? `${dateLabel}. Day ${bibleDay}: ${biblePassages}`
        : `Day ${bibleDay}: ${biblePassages}`;
    }
    onlyMembers = payloadOnlyMembers ?? [];
    threadId = "league-bible";
    tapRoute = "bible";
  } else if (kind === "signup") {
    // Better Half: a new sign-up sheet (to everyone but the organizer), or someone
    // signing up for / dropping out of a spot (to the organizer only).
    if (!pushTitle) return new Response("no_title", { status: 400 });
    title = pushTitle;
    preview = pushBody;
    onlyMembers = payloadOnlyMembers;
    excludeMember = payloadExclude || null;
    threadId = "betterhalf-signups";
    tapRoute = "signups";
  } else if (recipeId) {
    // Better Half: a member shared a recipe (the Front Porch card is posted by the trigger).
    const { data: r } = await admin
      .from("recipes")
      .select("id, title, member_id, members!recipes_member_id_fkey(display_name)")
      .eq("id", recipeId)
      .maybeSingle();
    if (!r) return new Response("recipe_not_found", { status: 404 });
    const who = (r.members as { display_name?: string } | null)?.display_name ?? "Someone";
    title = `${who} shared a recipe`;
    preview = r.title as string;
    excludeMember = r.member_id as string;
    threadId = "betterhalf-recipes";
    tapRoute = "kitchen";
  } else if (responseId) {
    const { data: resp } = await admin
      .from("trivia_responses")
      .select("id, member_id, members!trivia_responses_member_id_fkey(display_name)")
      .eq("id", responseId)
      .maybeSingle();
    if (!resp) return new Response("response_not_found", { status: 404 });
    title = (resp.members as { display_name?: string } | null)?.display_name ?? "Someone";
    preview = "Trivia Answer Submitted";
    excludeMember = resp.member_id as string;   // the member who answered
    threadId = "league-intel";
    tapRoute = "intel";
  } else {
    const { data: msg } = await admin
      .from("messages")
      .select("id, member_id, members!messages_member_id_fkey(display_name)")
      .eq("id", messageId)
      .maybeSingle();
    if (!msg) return new Response("message_not_found", { status: 404 });
    title = (msg.members as { display_name?: string } | null)?.display_name ?? "Someone";
    preview = "New Message";
    excludeMember = msg.member_id as string;
    sound = "comms.caf";
    tapRoute = "comms";
  }

  // Everyone else's devices, tagged with the member so we can badge per person.
  let query = admin.from("device_tokens").select("token, member_id");
  if (onlyMembers) {
    // Explicit recipient list (e.g. pick 'em: only members with missing picks).
    if (onlyMembers.length === 0) return new Response(JSON.stringify({ sent: 0, no_targets: true }), { status: 200 });
    query = query.in("member_id", onlyMembers);
  } else if (onlyMember) query = query.eq("member_id", onlyMember);
  else if (excludeMember) query = query.neq("member_id", excludeMember);
  const { data: tokens } = await query;
  if (!tokens || tokens.length === 0) return new Response("no_devices", { status: 200 });

  if (!APNS_PRIVATE_KEY || !APNS_KEY_ID || !APNS_TEAM_ID) {
    return new Response("apns_not_configured", { status: 500 });
  }

  const key = await importKey(APNS_PRIVATE_KEY);
  const jwt = await makeProviderToken(key);

  // Each recipient's real unread total (Comms + Ops + Intel) for the app icon.
  const badgeByMember = new Map<string, number>();
  const memberIds = [...new Set(tokens.map((t) => t.member_id as string).filter(Boolean))];
  await Promise.all(memberIds.map(async (mid) => {
    const { data } = await admin.rpc("unread_badge_for", { p_member: mid });
    badgeByMember.set(mid, typeof data === "number" ? data : 0);
  }));

  let sent = 0;
  const stale: string[] = [];
  await Promise.all(tokens.map(async ({ token, member_id }) => {
    const payload = JSON.stringify({
      aps: {
        alert: { title, body: preview },
        sound,
        badge: badgeByMember.get(member_id as string) ?? 0,
        "thread-id": threadId,
      },
      ...(tapRoute ? { route: tapRoute } : {}),
    });
    const res = await fetch(`${APNS_HOST}/3/device/${token}`, {
      method: "POST",
      headers: {
        authorization: `bearer ${jwt}`,
        "apns-topic": APNS_BUNDLE_ID,
        "apns-push-type": "alert",
        "apns-priority": "10",
      },
      body: payload,
    });
    if (res.status === 200) { sent++; return; }
    // 410 Unregistered or 400 BadDeviceToken => the token is dead, prune it.
    if (res.status === 410) { stale.push(token); return; }
    if (res.status === 400) {
      const reason = await res.text().catch(() => "");
      if (reason.includes("BadDeviceToken")) stale.push(token);
    }
  }));

  // Prune tokens Apple says are gone.
  if (stale.length) await admin.from("device_tokens").delete().in("token", stale);

  return new Response(JSON.stringify({ sent, pruned: stale.length }), {
    status: 200,
    headers: { "Content-Type": "application/json" },
  });
});
