# Psychiatry Ward — open-source ward app

A free, installable web app (PWA) for psychiatry departments: residents, consultants and nurses share one live ward board from their phones.

![Screens](docs/showcase.png)

**➡️ دليل التشغيل بالعربي خطوة بخطوة: [SETUP-AR.md](SETUP-AR.md)**

## What it does
- **Ward board** — every inpatient with current status first (worsening / static / improving), risk flags, units, counted filters, offline mode.
- **Daily progress notes** by date (MSE, risk, side effects, plan) and **WhatsApp sharing** (initials-only by default).
- **Medications** from a built-in psychotropic database (doses, brands, routes, home vs new), with a change log.
- **Consultations** — request, track and record other specialties' opinions, with reminders.
- **Guideline decision support** — options by diagnosis, phase and line (first episode, relapse, treatment-resistant…), monitoring and side-effect management. Summaries of CANMAT/ISBD, NICE, APA and Maudsley; always check the source.
- **Rating scales** — CIWA-Ar, COWS, C-SSRS, BPRS, HAM-D, YMRS, Bush-Francis, NMS, serotonin syndrome, DASA.
- **Nursing interface** — medication round (given / refused / held), PRN with RASS, shift ratings, Brøset violence checklist, observation level, vitals with automatic NEWS2; alerts reach the doctors.
- **On-call rota**, team management with admin approval, phone-number login, app lock (passcode + Face ID / fingerprint), day/night theme.
- **Optional AI** (Claude API): fill a new case from dictation or photos of the sheet; dictated ward round updates every case. Arabic–English medical code-switching supported.

## How it is built
- One static `index.html` (no build step) + [Supabase](https://supabase.com) (Postgres + auth + row-level security).
- Each department runs **its own** Supabase project and hosting, so patient data never leaves the department's account.
- Optional Supabase Edge Function `ai` for the AI features.

## Quick setup
1. Supabase → new project → SQL Editor → run `schema.sql`.
   Already running an older version? Run the three files in `supabase/migrations/` in order **before** you update `index.html`.
2. Authentication → Email → turn **off** "Confirm email".
3. Put your Project URL, anon key, department name and units in `config.js`.
4. Upload the folder to Cloudflare Pages / Netlify / GitHub Pages.
5. Open the link and "Request to join" — the **first** account becomes admin.

Full Arabic guide with screenshots-level detail: [SETUP-AR.md](SETUP-AR.md).

## Disclaimer
A documentation and decision-support tool, not a substitute for clinical judgement. Each department is responsible for its own data, approvals and compliance with local law (Egypt: Personal Data Protection Law 151/2020).

## License
MIT — see [LICENSE](LICENSE). Developed by **Mohamed Elemam** for a university psychiatry & addiction department in Egypt. Please keep the credit when you reuse it.
