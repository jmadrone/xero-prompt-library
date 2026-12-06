<!-- Generated from shared/references/limits.md. Edit that file, then run scripts/sync-shared-references.sh. -->

# Xero tiers, connection limits, egress and rate limits

These decide whether a product is viable at all, so raise them with the user **before**
building. Numbers change — verify at https://developer.xero.com/pricing and
https://developer.xero.com/documentation/guides/oauth2/limits/.

## Tiers and connection limits (pricing model since 2 March 2026)

- **Starter tier (free) is capped at 5 connected organisations.** Every new app starts
  here. To connect more, the app moves to a paid tier (Core / Plus / Advanced / Enterprise)
  and goes through **App Partner certification**. Certification takes weeks to months and
  has technical checkpoints (Sign in with Xero, error handling, rate-limit handling, etc.).
- End users can only install a limited number of **uncertified** apps per org.
- A **single-org** app (one Xero org you own) is priced separately — see
  https://developer.xero.com/single-org-app-pricing. The 5-connection cap is not the
  constraint there, but premium endpoints and egress still are.
- Disconnecting stale connections (`DELETE /connections/{id}`) reduces the connection count
  that drives your tier. Build the disconnect path and encourage users to use it.

## Premium endpoints

- **Journals** (`GET /Journals`, scope `accounting.journals.read`) and the **XPM** API are
  premium: **Advanced tier and above**, plus Xero approval of the use case. Calling them on a
  lower tier returns **403**. Don't build around them unless the user has confirmed the tier.

## Data egress

- Tiers meter **data egress** (data downloaded from Xero per month) with overage charges. A
  poll-everything sync architecture gets expensive fast. Prefer **webhooks** for change
  notification, and `If-Modified-Since` / `where` filters for delta reads.

## Rate limits

Per **tenant** (connection):

- **60 calls/minute**.
- **5,000 calls/day** on paid tiers; **1,000 calls/day** on the Starter tier.
- **5 concurrent requests**.

App-wide there is an additional per-minute cap across all tenants, so apps that loop over
many orgs hit it fast.

- On **429**, read the `Retry-After` header (seconds) and back off.
- Read `X-DayLimit-Remaining`, `X-MinLimit-Remaining` and `X-AppMinLimit-Remaining` response
  headers to throttle *before* you are rejected.
- Queue calls **per tenant** (concurrency 1 per tenant) instead of firing a loop over all
  tenants at once. Batch where the API allows it (e.g. many invoices per create call).
