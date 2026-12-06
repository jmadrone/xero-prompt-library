# Xero API production gotchas (Lovable Cloud, single account)

Read before writing any code that creates invoices, payments or contacts. These calls go
through `fetch` from server functions, so dates arrive in Xero's raw format. Rate-limit and
tier numbers are in `limits.md`.

## Date + money + tax normalisation

- **Dates.** REST returns `/Date(1518685950940+0000)/`. Normalise to ISO; send
  dates as `YYYY-MM-DD`.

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

- **Money.** Numbers, not formatted strings. Control rounding with `unitdp` (≤4).
  Postgres `numeric` comes back as strings via the Supabase client — convert before parse.

- **Tax is your org's.** Your org's tax config is applied to invoices, so
  `AmountDue` / `Total` may exceed line amounts (e.g. 15% GST turns 2495 into
  2869.25). The `UnitAmount` you posted is still correct — don't "fix" the
  discrepancy. Set `LineAmountTypes` (`Exclusive`/`Inclusive`/`NoTax`) deliberately.

## Idempotency (avoid duplicate writes)

Two layers.

**Layer 1 — app level:** dedup the logical action (stable order id, unique
constraint) so a double-submit never reaches Xero twice; upsert contacts by email.

**Layer 2 — Xero idempotency:** `Idempotency-Key` header on mutating calls.

Rules that bite:
- Only POST/PUT/PATCH honour the key; ignored on GET.
- Max 128 chars. A `crypto.randomUUID()` (36) is plenty.
- Keys expire after ~6 minutes — protects retries, not long-term dedup.
- Same key + different request → `400`. Persist the key and replay identically.
- Errors are cached too. To recover after an errored keyed request, GET to check
  whether the resource was created, then retry with a **new** key.

## Other Xero gotchas

- **`offline_access` is mandatory for refresh.** Omit it → access token dies in
  ~30 min with no recovery.
- **Token lifetimes:** access ~30 min; refresh ~60 days and **rotates on every
  refresh** — persist or break. Refresh dies if unused for 60 days.
- **Always send `Xero-Tenant-Id`** on every API call — there is no implicit org.
- **Contacts aren't deduplicated by email.** Look up by email/`ContactID` via
  `GET /Contacts` and reuse the id.
- **Invoice status flow:** `DRAFT` → `SUBMITTED` → `AUTHORISED`; only
  `AUTHORISED` are real receivables and expose `OnlineInvoiceUrl`. Use `ACCREC`
  (sales) vs `ACCPAY` (bills) correctly.
- **Rate limits:** per-tenant minute and day caps (the day cap is lower on the
  Starter tier), ~5 concurrent requests, and an app-wide cap — numbers in
  `limits.md`. On **429** read `Retry-After` and back off; queue calls per tenant
  instead of looping over every org at once.
- **`summarizeErrors=false`** on batch creates returns per-item errors.
