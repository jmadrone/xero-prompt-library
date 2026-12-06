# Xero API production gotchas (Lovable Cloud, multi-account)

Read before writing any code that creates invoices, payments or contacts. These calls go
through `fetch` from server functions, so dates arrive in Xero's raw format. Rate-limit and
tier numbers are in `limits.md`.

## Date + money + tax normalisation

- **Dates.** Calling REST directly, responses contain Xero's Microsoft-JSON date
  form (`/Date(1518685950940+0000)/`), which `new Date()` can't parse. Normalise
  incoming dates and emit ISO 8601; send dates as `YYYY-MM-DD`.

  ```ts
  export function normalizeXeroDate(v: unknown): Date | null {
    if (v == null) return null;
    if (v instanceof Date) return isNaN(v.getTime()) ? null : v;
    if (typeof v === "string") {
      const m = v.match(/\/Date\((-?\d+)([+-]\d{4})?\)\//);
      const d = m ? new Date(Number(m[1])) : new Date(v);
      return isNaN(d.getTime()) ? null : d;
    }
    return null;
  }
  ```

- **Money.** Send numbers, not formatted currency strings. Control rounding with
  the `unitdp` query param (up to 4). Postgres `numeric` comes back as strings via the
  Supabase client — convert to numbers before any client-side parse. `AmountDue` is a
  number.

- **Tax is the org's, not yours.** Each connected organisation applies **its own**
  tax config, so `AmountDue` / `Total` may exceed the sum of your line amounts
  (e.g. 15% GST turns a 2495 line into 2869.25). The `UnitAmount` you posted is
  still correct — don't "fix" the discrepancy. Set `LineAmountTypes` (`Exclusive`,
  `Inclusive`, `NoTax`) deliberately if you need control. **In multi-tenant this
  varies per customer** — never hard-code a tax assumption; whatever each org
  returns is correct for that org.

## Idempotency (avoid duplicate writes)

Defend at two layers.

**Layer 1 — app level:** dedup the logical action (a stable order id, a unique
constraint) so a double-submit never reaches Xero twice; upsert contacts by email
(see below).

**Layer 2 — Xero idempotency:** pass an `Idempotency-Key` header on mutating calls.
Xero caches the first response and replays it for repeats with the same key.

Rules that bite:
- **Only POST/PUT/PATCH** honour the key; ignored on GET.
- **Max 128 chars.** A single `crypto.randomUUID()` (36) is plenty.
- **Keys expire after ~6 minutes** — they protect transient retries, not long-term
  dedup (that's Layer 1).
- **Same key + a different request → `400`.** Persist the key with the record and
  reuse the identical request when retrying.
- **Errors are cached too.** A keyed request that errored replays the cached error
  on retry; to recover, GET to check whether the resource was actually created,
  and if not, retry with a **new** key.

When a user *re-submits* a previously **failed** order later, mint a **new** key —
but first GET to confirm no invoice was actually created, so you don't duplicate
one that silently succeeded.

## Other Xero gotchas (these bite in production)

- **`offline_access` is mandatory for refresh.** Omit it and the access token dies
  in ~30 min with no way to refresh — the user must re-consent.
- **Token lifetimes:** access token ~30 min; refresh token ~60 days and **rotates
  on every refresh**. Persist the new refresh token each time or the next refresh
  fails. A refresh token also dies if unused for 60 days — low-traffic customers
  hit this; consider a scheduled keep-alive refresh per connection.
- **Always send `Xero-Tenant-Id`** on every API call. There is no implicit "current
  org." With multiple connected orgs, the wrong id silently writes to the wrong
  company's books.
- **Re-fetch `/connections` periodically**, not just at callback — the connected
  org list can change as users add/remove orgs.
- **Contacts aren't deduplicated by email.** Posting an invoice with a new contact
  name creates a NEW contact each time. Look up by email/`ContactID` via
  `GET /Contacts` and reuse the id; otherwise you litter the org with duplicates.
- **Invoice status flow:** `DRAFT` → `SUBMITTED` → `AUTHORISED`; only `AUTHORISED`
  are real receivables and expose an online payment URL. Use `ACCREC` (sales) vs
  `ACCPAY` (bills) correctly.
- **Rate limits:** per-tenant minute and day caps (the day cap is lower on the
  Starter tier), ~5 concurrent requests, and an app-wide cap — numbers in
  `limits.md`. On **429** read `Retry-After` and back off; queue calls per tenant
  instead of looping over every org at once.
- **`summarizeErrors=false`** on batch creates returns per-item validation errors.
