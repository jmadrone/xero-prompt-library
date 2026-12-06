<!-- Generated from shared/references/scopes.md. Edit that file, then run scripts/sync-shared-references.sh. -->

# Xero OAuth2 scopes for the Accounting API

Source of truth (re-check — assignments and dates change):
https://developer.xero.com/documentation/guides/oauth2/scopes

## Rules

- Scopes are **additive** — request the minimum needed. You **cannot** widen scope on an
  existing token; the user must **re-consent** to add more, so decide scopes up front.
- **`offline_access` is mandatory** for a refresh token. Without it the access token dies in
  ~30 minutes with no way to refresh.
- Calling an endpoint the token lacks scope for returns **401/403 `insufficient_scope`**
  (not a 200 with empty data), so scope bugs surface loudly — but only in the path that hits
  them. Test every endpoint you call.

## Identity / OpenID scopes

| Scope | Description |
| --- | --- |
| `offline_access` | required for a refresh token |
| `openid` | use the user's identity |
| `profile` | first name, last name, full name, Xero user id |
| `email` | email address |

## Granular scopes replaced the broad ones — always prefer granular

Xero is replacing the **broad** Accounting scopes with **granular** ones:

- **Web and mobile/desktop apps created on or after 2 March 2026** only have granular
  scopes. Requesting a broad scope returns an `invalid scope` error.
- **Apps created before 2 March 2026** were also assigned the granular scopes, and can keep
  using broad scopes that are already in their configuration until **13 September 2027**.
  After that date broad scopes stop working.
- **Custom Connections** created from **29 April 2026** use granular scopes. From
  **1 December 2026** Xero no longer lets you create new Custom Connection apps or buy new
  Custom Connection subscriptions.
- Granular scopes are **not** applied to existing tokens. Each user must re-authorise with
  an updated consent URL before their token carries the new scopes.

Use `accounting.invoices`, **not** `accounting.transactions`.

| Deprecated (broad) | Granular replacements |
| --- | --- |
| `accounting.transactions` | `accounting.invoices`, `accounting.payments`, `accounting.banktransactions`, `accounting.manualjournals` |
| `accounting.transactions.read` | the `.read` variants of the four above |
| `accounting.reports.read` | `accounting.reports.aged.read`, `.balancesheet.read`, `.banksummary.read`, `.budgetsummary.read`, `.executivesummary.read`, `.profitandloss.read`, `.trialbalance.read`, `.taxreports.read` |

What each granular scope covers (`.read` variants are the same but GET-only):

| Scope | Grants |
| --- | --- |
| `accounting.invoices` | Invoices, CreditNotes, Quotes, PurchaseOrders, RepeatingInvoices, LinkedTransactions, Items |
| `accounting.payments` | Payments, BatchPayments, Overpayments, Prepayments |
| `accounting.banktransactions` | BankTransactions, BankTransfers |
| `accounting.manualjournals` | ManualJournals |
| `accounting.reports.*.read` | the matching report only (`taxreports` = GSTReport / BASReport) |

## Scopes that were never broad (use as-is)

| Scope | Grants |
| --- | --- |
| `accounting.settings` / `.read` | Accounts, BrandingThemes, Currencies, Items, InvoiceReminders, Organisation, TaxRates, TrackingCategories, Users |
| `accounting.contacts` / `.read` | Contacts, ContactGroups |
| `accounting.attachments` / `.read` | attachments across most resources |
| `accounting.budgets.read` | Budgets |
| `accounting.journals.read` | Journals (general ledger) — **premium, see below** |

### `accounting.journals.read` is premium

The Journals endpoint (`GET /Journals`) is a **premium** endpoint: it is only available to
apps on the **Advanced tier and above**, and needs Xero to approve the use case. Don't design
a product around Journals unless the user has confirmed they are on (or budgeting for) that
tier — see `limits.md`. For most ledger-level needs, the `accounting.reports.*.read` scopes
or `accounting.manualjournals.read` are the accessible route.

## Typical scope sets

Invoicing app:
```
openid profile email offline_access accounting.contacts accounting.invoices
```

Read-only reporting dashboard:
```
openid profile email offline_access accounting.settings.read accounting.contacts.read
accounting.invoices.read accounting.reports.profitandloss.read
accounting.reports.balancesheet.read
```

Payments reconciliation:
```
openid profile email offline_access accounting.contacts.read accounting.invoices
accounting.payments accounting.banktransactions.read
```

Prefer `.read` wherever the app never writes — users see the scope list on the consent
screen, and narrower requests convert better.
