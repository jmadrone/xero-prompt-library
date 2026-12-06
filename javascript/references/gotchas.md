# Xero API production gotchas (xero-node, multi-tenant)

Read before writing any code that creates invoices, payments or contacts. Rate-limit and
tier numbers are in `limits.md`.

## Date + money + tax normalisation

- **Dates.** The `xero-node` SDK parses Xero's Microsoft-JSON date form
  (`/Date(1518685950940+0000)/`) into JS `Date` for you. If you ever drop to raw REST
  (e.g. a paged report endpoint), `new Date()` **cannot** parse that string — run it
  through a normaliser and emit ISO 8601:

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

  When **sending** dates, use `YYYY-MM-DD`.

- **Money.** Pass numbers, not pre-formatted currency strings. Control rounding with
  the `unitdp` (unit decimal places, up to 4) argument on create calls. If you store
  money in Postgres `numeric` (returned as strings by Drizzle), convert back to
  numbers before any response validation/parse. Amounts like `AmountDue` come back as
  numbers.

- **Tax is the org's, not yours.** Each connected organisation applies **its own** tax
  config to the invoice, so `AmountDue` / `Total` may exceed the sum of your line
  amounts — e.g. a 15% GST org turns a 2495 line into 2869.25. The `UnitAmount` you
  posted is still correct; do **not** "fix" this discrepancy. Set `lineAmountTypes`
  (`Exclusive`, `Inclusive`, `NoTax`) deliberately if you need control. **In
  multi-tenant this varies per customer** — never hard-code a tax assumption; whatever
  each org returns is correct for that org.

## Idempotency (avoid duplicate writes)

Writes can be duplicated by retries and double-clicks. Defend at two layers.

**Layer 1 — app level (cheapest):** don't call Xero twice for the same logical
action. Upsert contacts by email (see below) and dedup the order itself on a stable
identifier (client-supplied token, or a DB unique constraint) so a double-submitted
form never reaches Xero twice.

**Layer 2 — Xero idempotency (the safety net):** pass an idempotency key on the
mutating call (`xero-node`: the `{ idempotencyKey }` options argument; raw REST: the
`Idempotency-Key` header). Xero caches the first response and returns it for any
repeat with the same key, so a network-timeout retry can't create a second invoice.

Rules that bite (from Xero's idempotency guide):

- **Only POST/PUT/PATCH** honour the key; it is ignored on GET.
- **Max 128 characters.** A single `crypto.randomUUID()` (36 chars) is plenty unique —
  use that as the default. Xero's "concatenate four UUIDs" advice is for extreme
  volume; if you do that, strip hyphens (4 × 32 = 128) to stay in limit.
- **Keys expire after ~6 minutes.** They protect transient retries, not long-term
  dedup. Long-term dedup is Layer 1's job.
- **Same key + a *different* request → `400` "used with a different request".** A
  request differs if the URL, body, or method changes. Persist the key alongside the
  record and reuse the *identical* request when retrying.
- **Errors are cached too.** If the keyed request errored internally, retrying with the
  *same* key returns the *same cached error* even after the underlying problem is
  fixed. To recover, **GET to check whether the resource was actually created**; if
  not, create again with a **new** key.

When a user *re-submits* a previously **failed** order later, mint a **new** key (the
old one has expired, and if it hasn't, a cached error would block you) — but first GET
to confirm no invoice was actually created, so you don't duplicate one that silently
succeeded.

## Other Xero gotchas (these bite in production)

- **`offline_access` is mandatory for refresh.** Omit it and you get an access token
  that dies in ~30 min with no way to refresh — the user must re-consent.
- **Token lifetimes:** access token ~30 min; refresh token ~60 days and **rotates on
  every refresh**. You MUST persist the new refresh token each time or the next
  refresh fails. A refresh token also dies if unused for 60 days.
- **Always pass `tenantId` explicitly** to every `accountingApi.*` call. There is no
  implicit "current org." With multiple connected orgs, the wrong tenantId silently
  writes to the wrong company's books.
- **`updateTenants()` is required** after callback (and worth re-running periodically)
  — the connected-org list can change as users add/remove orgs.
- **Contacts are not auto-deduplicated by email.** Posting an invoice with a new
  contact name creates a NEW contact every time. Upsert yourself: look up by email (or
  `ContactID`) via `getContacts` and reuse the id; otherwise you litter the org with
  duplicates.
- **Invoice status flow:** `DRAFT` → `SUBMITTED` → `AUTHORISED`. Only `AUTHORISED`
  invoices are real receivables and expose an online payment URL (`getOnlineInvoice`).
  Use `ACCREC` (sales) vs `ACCPAY` (bills) correctly.
- **Rate limits:** per-tenant minute and day caps (the day cap is lower on the
  Starter tier), ~5 concurrent requests, and an app-wide cap — numbers in
  `limits.md`. On **429** read `Retry-After` and back off; queue calls per tenant
  instead of looping over every org at once.
- **`summarizeErrors`:** pass `false` on batch create calls to get per-item validation
  errors back instead of one opaque failure.
