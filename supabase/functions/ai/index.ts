// Supabase Edge Function "ai" — psychiatry ward AI intake & batch round (Claude API).
// Secret required: ANTHROPIC_API_KEY (Edge Functions → Secrets). Only active ward doctors can call it.
import Anthropic from "npm:@anthropic-ai/sdk";
import { betaStandardSchemaOutputFormat } from "npm:@anthropic-ai/sdk/helpers/beta/standard-schema";
import { z } from "npm:zod@3";
import { createClient } from "npm:@supabase/supabase-js@2";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });

const FREQS = ["OD","OD (morning)","ON (night)","BID","TID","QID","Every 12 h","Every 8 h","Every 6 h","PRN","STAT","Twice weekly","Weekly","Every 2 weeks","Every 3 weeks","Every 4 weeks","Every 3 months"];
const ROUTES = ["PO","SL","IM","IV","SC","PR (suppository)","Enema","Nasal","Transdermal","Topical","Oral solution"];
const RISK = z.enum(["None", "Low", "Moderate", "High"]);
const SPECS = ["", "IM", "OBG", "PED", "NEU", "SUR", "ORT", "CAR", "CHE", "ENT", "OPH", "DER", "URO", "TOX", "ANE", "DEN", "OTH"] as const;

const Med = z.object({
  name: z.string().describe("Generic (INN) drug name in English; convert Egyptian brand names to generic"),
  strength: z.string().describe("Strength per tablet/ampoule as a number string, e.g. '5'"),
  unit: z.string().describe("mg, mcg, g, mL, IU…"),
  perDose: z.number().describe("Number of tablets/ampoules per dose; 1 if not stated"),
  frequency: z.string().describe("One of: " + FREQS.join(", ")),
  route: z.string().describe("One of: " + ROUTES.join(", ")),
  beforeAdmission: z.boolean().describe("true if the patient was taking it before admission (home medication)"),
  note: z.string(),
});
const Intake = z.object({
  name: z.string(), age: z.string(), sex: z.enum(["", "Male", "Female"]), bed: z.string(), fileNo: z.string(),
  admissionType: z.enum(["", "Voluntary", "Involuntary (MHA)", "Emergency / observation", "Court / forensic referral"]),
  diagnosis: z.string().describe("Working diagnosis in English, ICD-11 / DSM-5-TR wording"),
  comorbidities: z.string(), allergies: z.string(),
  currentSymptoms: z.string().describe("History of presenting illness / current symptoms, concise English"),
  summary: z.string().describe("One-line current status for the ward board"),
  labs: z.string().describe("Vitals, labs and imaging found, with values"),
  risk: z.object({ suicide: RISK, violence: RISK, abscond: RISK }),
  meds: z.array(Med),
  redFlags: z.array(z.string()).describe("Urgent safety issues (e.g. suicidal plan, NMS signs, withdrawal seizures, abnormal labs)"),
  missing: z.array(z.string()).describe("Important data still missing for a psychiatric admission"),
});
const Batch = z.object({
  updates: z.array(z.object({
    caseId: z.string().describe("id of the matching case from the case list; empty if unsure"),
    patient: z.string().describe("patient as mentioned in the input"),
    summary: z.string().describe("Today's one-line status"),
    status: z.enum(["", "worse", "static", "stable", "improving", "discharged"]),
    plan: z.string(), vitalsLabs: z.string(),
    medChanges: z.array(z.object({
      action: z.enum(["start", "stop", "change"]),
      name: z.string(), strength: z.string(), unit: z.string(), perDose: z.number(),
      frequency: z.string(), route: z.string(), note: z.string(),
    })),
    consult: z.object({ specialty: z.enum(SPECS), reason: z.string() }),
  })),
  unmatched: z.array(z.string()).describe("Input items that could not be matched to a case"),
});

const SYSTEM = `You are a documentation assistant for a psychiatry & addiction inpatient ward in Egypt.
Doctors give you dictation, WhatsApp text, or photos of notes, drug charts, lab reports and scans, in Egyptian Arabic, English, or a mix.
Extract only what the input actually states. Never invent values; leave a field empty ("") or the list empty when it is not stated.
Egyptian doctors code-switch: they speak Arabic with English medical terms, and dictation often writes those English terms in Arabic letters (هيماتوريا = hematuria, ديليوجن = delusion, سوسايدال = suicidal, اوديتوري هالوسينيشن = auditory hallucination). Read them as the English terms. Keep every medical term, drug name, dose and number exactly as the doctor meant it; never paraphrase, re-translate or "correct" a clinical term. If a word is ambiguous, keep it as written and add it to "missing" as a question.
Write clinical text in concise English, but keep the patient's own quoted words in Arabic between quotes. Convert Egyptian trade names to generic names (e.g. Depakine → sodium valproate, Zolam → alprazolam, Parkinol → trihexyphenidyl).
Use frequencies exactly from this list: ${FREQS.join(", ")}. Use routes exactly from: ${ROUTES.join(", ")}.
Example: "هالوبيريدول ٥ مللي ٢ قرص كل ١٢ ساعة" → strength "5", unit "mg", perDose 2, frequency "Every 12 h", route "PO".`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  const key = Deno.env.get("ANTHROPIC_API_KEY");
  if (!key) return json({ error: "AI is not set up yet: the admin must add ANTHROPIC_API_KEY in Supabase → Edge Functions → Secrets." }, 503);

  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY") ?? req.headers.get("apikey") ?? "", {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
  });
  const { data: u } = await sb.auth.getUser();
  if (!u?.user) return json({ error: "Not signed in" }, 401);
  const { data: prof } = await sb.from("profiles").select("status").eq("id", u.user.id).maybeSingle();
  if (prof?.status !== "active") return json({ error: "Account not approved" }, 403);

  let body: { mode?: string; text?: string; images?: { media_type: string; data: string }[]; cases?: unknown[] };
  try { body = await req.json(); } catch { return json({ error: "Bad JSON" }, 400); }
  const mode = body.mode === "batch" ? "batch" : "intake";
  const text = String(body.text ?? "").slice(0, 30000);
  const images = (body.images ?? []).slice(0, 8).filter((i) => /^image\/(jpeg|png|webp|gif)$/.test(i.media_type));
  if (!text.trim() && !images.length) return json({ error: "Nothing to analyse" }, 400);

  const content: Anthropic.Beta.BetaContentBlockParam[] = images.map((i) => ({
    type: "image",
    source: { type: "base64", media_type: i.media_type as "image/jpeg", data: i.data },
  }));
  const task = mode === "batch"
    ? `Ward round input for several patients. Match each item to a case from this list (id, name, bed, diagnosis):\n${JSON.stringify(body.cases ?? []).slice(0, 20000)}\nReturn one update per patient mentioned.`
    : "New admission. Extract the case sheet.";
  content.push({ type: "text", text: `${task}\n\nInput:\n${text || "(see images)"}` });

  const client = new Anthropic({ apiKey: key });
  try {
    const res = await client.beta.messages.parse({
      model: "claude-opus-5-5",
      max_tokens: 16000,
      betas: ["server-side-fallback-2026-07-01"],
      fallbacks: "default",
      output_config: { effort: "medium", format: betaStandardSchemaOutputFormat(mode === "batch" ? Batch : Intake) },
      system: SYSTEM,
      messages: [{ role: "user", content }],
    });
    if (res.stop_reason === "refusal") return json({ error: "The AI declined this input." }, 422);
    if (res.stop_reason === "max_tokens" || !res.parsed_output) return json({ error: "The AI reply was incomplete — try a shorter input." }, 502);
    return json({ mode, result: res.parsed_output });
  } catch (e) {
    if (e instanceof Anthropic.RateLimitError) return json({ error: "AI is busy — try again in a minute." }, 429);
    if (e instanceof Anthropic.AuthenticationError) return json({ error: "The AI key is invalid — the admin should check ANTHROPIC_API_KEY." }, 502);
    if (e instanceof Anthropic.APIError) return json({ error: "AI error: " + e.message }, 502);
    return json({ error: "AI request failed: " + String((e as Error)?.message ?? e) }, 500);
  }
});
