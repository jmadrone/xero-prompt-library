---
name: xero-integration-multi-tenant-python
description: Build a MULTI-TENANT Xero integration in PYTHON where each end user connects THEIR OWN Xero organisation with their own tokens. Use whenever writing Python (Flask, FastAPI, Django) that talks to Xero for many customers — a SaaS, marketplace app, or anything with a "connect your Xero" button — even if the user just says "add Xero" or "Xero OAuth" without saying multi-tenant. Covers the OAuth2 authorization-code consent flow (Authlib), the `xero-python` SDK, per-user encrypted token storage, the shared-ApiClient token trap, refresh rotation across sibling orgs, tenant selection, disconnect, granular scopes, connection/tier limits, and production gotchas (dates, money, tax, idempotency, rate limits, pagination). Read BEFORE writing any multi-tenant Xero code in Python. If the app talks to ONE Xero org the builder owns, use the single-tenant shortcut at the top instead. For JS/TS use the `xero-integration-multi-tenant` (xero-node) skill.
---

# Multi-tenant Xero in Python (each user connects their own Xero)

This skill is for a **multi-tenant app written in Python**: every customer links **their
own** Xero organisation, and the app reads/writes Xero **as that customer**, with **their**
tokens. That means owning the entire OAuth2 lifecycle yourself.

The official `xero-python` SDK is **not** a full OAuth client. It manages the *token*
(storage hooks, refresh, API calls) but does **not** perform the consent redirect or the
code exchange — bring your own OAuth client (Authlib) for that leg, then hand the resulting
token to `xero-python`. Internalise that split before you start.

**Where to look next**

| Need | Read |
| --- | --- |
| Which scopes to request, broad → granular mapping, what each grants | `references/scopes.md` |
| Tiers, the 5-org Starter cap, premium endpoints (Journals), egress, rate-limit numbers | `references/limits.md` |
| Dates, money, tax, idempotency, rate-limit handling, pagination, errors | `references/gotchas.md` |

Read `references/gotchas.md` before writing any code that creates invoices, payments, or
contacts — several of those gotchas silently corrupt a customer's books rather than error.

## Do you actually need this?

Multi-tenant is real work — a per-user token vault, refresh rotation, request-scoped tenant
context. If the app talks to a **single** Xero that the *builder* owns — an internal tool, a
dashboard over your own books, a single-merchant storefront, a prototype — **stop and use
the single-tenant approach**:

- **A single stored refresh token** (the default for new single-org apps): register a
  normal Web App, run consent **once** yourself, persist the one token dict, and refresh it
  on a schedule so it never sits unused for 60 days.
- **An existing Custom Connection**: a client-credentials app tied to **one** organisation,
  no consent redirect. Since **1 December 2026** Xero no longer lets you create new Custom
  Connection apps or buy new subscriptions, so use this only if the user already has one.
  `xero-python` exchanges the client id/secret directly:
  ```python
  api_client = ApiClient(Configuration(oauth2_token=OAuth2Token(
      client_id=CLIENT_ID, client_secret=CLIENT_SECRET)))
  api_client.get_client_credentials_token()          # no user-facing redirect
  AccountingApi(api_client).get_organisations("")   # tenant id can be "" for custom connections
  ```

Build the full flow below only if **all** of these are true:

- Each customer connects their **own** Xero org (not yours).
- The app acts under **each customer's** Xero identity, not a shared one.
- You can securely store and rotate per-user refresh tokens.

> **Multi-org ≠ multi-tenant.** `GET /connections` returning several *organisations* under
> ONE login is still one principal (one token set). Multi-tenant means many *separate* Xero
> logins, one per customer. You will handle both: each customer may connect several orgs.

## Libraries

```bash
# Match the project's package manager — check for the lockfile first:
#   uv.lock -> uv add …   poetry.lock -> poetry add …   Pipfile.lock -> pipenv install …
pip install xero-python authlib cryptography sqlalchemy
```

- **`xero-python`** — official SDK: API calls, token refresh, tenant discovery. It is
  **synchronous** (`requests` under the hood); in FastAPI/async code run calls in a
  threadpool (`await run_in_threadpool(...)`) rather than blocking the event loop.
- **`authlib`** — the OAuth client for consent + code exchange.
  The official Xero Flask sample uses `flask-oauthlib`, which is **deprecated** — prefer
  Authlib. Framework-agnostic.
- **`cryptography`** — AES-GCM for tokens at rest.
- **`sqlalchemy`** — example token store; swap for the project's existing ORM.

Keep **all** Xero access in one module so tenant handling, refresh, the getter/saver wiring,
and the gotchas live in one place.

## 1. Register your own Xero app

In the developer portal (developer.xero.com) create a **Web App** OAuth2 app:

- Grab the **Client ID** and **Client Secret**.
- Register the redirect URI **exactly** — scheme, host, port, path must match byte-for-byte.
  Register both prod and local dev:
  - prod: `https://your-app.example.com/oauth/xero/callback`
  - local: `http://localhost:8000/oauth/xero/callback` *(match your dev server port)*

  Xero permits `http://localhost` for development only; everything else must be `https`.
  **Tell the user the exact redirect URIs to register** rather than guessing.
- Choose scopes (see `references/scopes.md`). You **must** include `offline_access` or Xero
  returns no refresh token.
- Know the commercial ceiling: new apps start on the **Starter tier, capped at 5 connected
  organisations**. Going beyond that means a paid tier and App Partner certification. Tell
  the user this up front — it shapes whether "multi-tenant" is viable for them. Details in
  `references/limits.md`.

Store **only your app's** Client ID/Secret as environment variables via your secret manager.
Also add a 32-byte **`TOKEN_ENC_KEY`** (base64) for encrypting stored tokens. **Never commit
secrets, and never put per-user tokens in env** — those go in the database, encrypted.

## 2. Per-user token store (database, encrypted)

One row per (user, Xero tenant). The token is an oauthlib-style dict (`access_token`,
`refresh_token`, `expires_at`, `token_type`, `scope`, `id_token`) — store it encrypted as
JSON, plus the `tenant_id` and Xero's `connection_id` (needed to disconnect cleanly).

```python
# models.py
from sqlalchemy import Column, Integer, String, DateTime, UniqueConstraint, func
from sqlalchemy.orm import declarative_base

Base = declarative_base()

class XeroConnection(Base):
    __tablename__ = "xero_connections"
    id = Column(Integer, primary_key=True)
    user_id = Column(String, nullable=False)        # YOUR app's user
    tenant_id = Column(String, nullable=False)       # Xero org id — passed on every API call
    connection_id = Column(String, nullable=False)   # Xero connection id — for DELETE /connections
    tenant_name = Column(String)
    token_set_enc = Column(String, nullable=False)   # ENCRYPTED JSON of the token dict
    expires_at = Column(DateTime(timezone=True), nullable=False)
    status = Column(String, default="active")        # active | needs_reconnect
    created_at = Column(DateTime(timezone=True), server_default=func.now())
    updated_at = Column(DateTime(timezone=True), server_default=func.now(), onupdate=func.now())
    __table_args__ = (UniqueConstraint("user_id", "tenant_id", name="xero_user_tenant"),)
```

AES-256-GCM helpers (key from `TOKEN_ENC_KEY`):

```python
# crypto.py
import os, base64
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

KEY = base64.b64decode(os.environ["TOKEN_ENC_KEY"])  # 32 bytes

def encrypt(plain: str) -> str:
    nonce = os.urandom(12)
    ct = AESGCM(KEY).encrypt(nonce, plain.encode(), None)
    return base64.b64encode(nonce + ct).decode()

def decrypt(blob: str) -> str:
    raw = base64.b64decode(blob)
    return AESGCM(KEY).decrypt(raw[:12], raw[12:], None).decode()
```

Note that AES-GCM uses a random nonce, so encrypting the same token twice yields two
different ciphertexts. Section 5 relies on encrypting **once** and reusing the ciphertext.

## 3. The #1 Python trap: a shared `ApiClient` shares one token

`xero-python` does not take a token per call. Token state lives on the **`ApiClient`**:
you register a **getter** it calls before each request and a **saver** it calls after a
refresh, and `set_oauth2_token()` / `refresh_oauth2_token()` act on the client's own
token. The official sample builds **one module-level client** wired to the Flask
`session`, i.e. **one user**. In multi-tenant, a shared client means concurrent requests
can read — or worse, *refresh with* — each other's tokens, and a ContextVar on the getter
alone doesn't stop the refresh path writing to shared state.

**Build a fresh `ApiClient` per request**, with its getter/saver closed over that one
connection. Construction is cheap, and there is no shared token state left to leak — the
same reason the JS skill makes a new `XeroClient` per request.

```python
# xero.py
import os, json
from dataclasses import dataclass
from xero_python.api_client import ApiClient
from xero_python.api_client.configuration import Configuration
from xero_python.api_client.oauth2 import OAuth2Token
from .crypto import encrypt, decrypt

@dataclass
class ConnCtx:
    user_id: str
    token: dict          # current oauthlib token dict
    token_set_enc: str   # ciphertext as loaded from the DB (used to find sibling rows)

def make_api_client(ctx: ConnCtx) -> ApiClient:
    """A NEW client (and Configuration) per request, bound to exactly one connection."""
    client = ApiClient(
        Configuration(oauth2_token=OAuth2Token(
            client_id=os.environ["XERO_CLIENT_ID"],
            client_secret=os.environ["XERO_CLIENT_SECRET"],
        )),
        pool_threads=1,
    )

    @client.oauth2_token_getter
    def _get_token():
        return ctx.token

    @client.oauth2_token_saver
    def _save_token(token: dict):
        # One consent can authorise several orgs that SHARE one token set. A refresh
        # rotates (and invalidates) the old refresh token, so update EVERY row holding the
        # previous ciphertext — not just this tenant's — or the siblings will hold a dead
        # token and wrongly flip to needs_reconnect on their next call.
        new_enc = encrypt(json.dumps(token))
        update_tokens_for_shared_set(ctx.user_id, old_enc=ctx.token_set_enc,
                                     new_enc=new_enc, expires_at=token["expires_at"])
        ctx.token = token
        ctx.token_set_enc = new_enc

    return client
```

Never cache the returned client on a module, global, session or app object.

## 4. Start consent (per user, persisting state)

A **Web App** uses Xero's standard authorization-code flow: the server holds the client
secret, and `state` is the CSRF defence. Xero documents PKCE only for mobile/desktop apps
that *cannot* hold a secret, so don't add it here (see the security checklist).

The callback is a *separate* HTTP request, so persist `state` (CSRF + link to the
initiating user) server-side, keyed to the user, with a short TTL. Neither Authlib nor the
SDK will remember it for you.

```python
from datetime import datetime, timedelta, timezone
from authlib.integrations.requests_client import OAuth2Session

AUTH_URL = "https://login.xero.com/identity/connect/authorize"
TOKEN_URL = "https://identity.xero.com/connect/token"
SCOPES = os.environ.get("XERO_SCOPES",
    "openid profile email offline_access accounting.contacts accounting.invoices")

def build_consent_url(user_id: str) -> str:
    oauth = OAuth2Session(
        client_id=os.environ["XERO_CLIENT_ID"],
        client_secret=os.environ["XERO_CLIENT_SECRET"],
        scope=SCOPES,
        redirect_uri=os.environ["XERO_REDIRECT_URI"],
    )
    url, state = oauth.create_authorization_url(AUTH_URL)
    save_flow_state(user_id=user_id, state=state,
                    expires_at=datetime.now(timezone.utc) + timedelta(minutes=10))
    return url
```

### Local-dev gotchas

- **Redirect URI must match exactly.** A port or trailing-slash mismatch between
  `XERO_REDIRECT_URI` and the portal registration is the most common local failure
  (`unauthorized_client` / invalid redirect). Run the dev server on the registered port.
- **`http://localhost` only.** Xero accepts `http` solely for `localhost`.
- **Authlib does not block plain-http redirects**, so no special env var is needed for
  local dev. The `OAUTHLIB_INSECURE_TRANSPORT=1` flag only applies if something in the
  stack is `oauthlib`-based (`requests-oauthlib`, `flask-oauthlib`) — and even then, dev
  only, never production.
- **Don't embed the consent page in an iframe.** Xero's login refuses framing
  (`frame-ancestors`) — an embedded preview shows a blank page. Open consent as a
  top-level navigation or new tab.

## 5. Callback — exchange, discover tenants, store

```python
from xero_python.identity import IdentityApi

def handle_callback(request_url: str, state: str):
    flow = load_flow_state(state)                       # must exist, match session, unexpired
    if not flow:
        raise ValueError("Invalid state")

    oauth = OAuth2Session(
        client_id=os.environ["XERO_CLIENT_ID"],
        client_secret=os.environ["XERO_CLIENT_SECRET"],
        redirect_uri=os.environ["XERO_REDIRECT_URI"],
    )
    token = dict(oauth.fetch_token(TOKEN_URL, authorization_response=request_url))

    # Encrypt ONCE. The same ciphertext goes in the context AND every row, so the saver
    # can find siblings by ciphertext if a refresh ever happens mid-flow.
    ctx = ConnCtx(user_id=flow.user_id, token=token,
                  token_set_enc=encrypt(json.dumps(token)))

    # A single consent can authorise MULTIPLE orgs sharing this ONE token set.
    # Don't assume connections[0]: store all, then let the user pick a default.
    connections = IdentityApi(make_api_client(ctx)).get_connections()
    for c in connections:                               # c.id, c.tenant_id, c.tenant_name, c.tenant_type
        if c.tenant_type != "ORGANISATION":
            continue
        upsert_connection(user_id=flow.user_id, tenant_id=c.tenant_id,
                          connection_id=c.id, tenant_name=c.tenant_name,
                          token_set_enc=ctx.token_set_enc, expires_at=ctx.token["expires_at"],
                          status="active")
    delete_flow_state(state)
```

If the user connected more than one org, show a picker rather than silently choosing —
writing to the wrong company's books is the worst failure mode this app has.

## 6. Use it per request (fresh client, refresh, persist rotation)

```python
import time
from contextlib import contextmanager
from xero_python.accounting import AccountingApi, Invoice, Invoices
from xero_python.exceptions import AccountingBadRequestException, HTTPStatusException

@contextmanager
def xero_for(user_id: str, tenant_id: str):
    conn = load_connection(user_id, tenant_id)
    if not conn or conn.status != "active":
        raise LookupError("User has not connected this Xero org (or must reconnect)")
    ctx = ConnCtx(user_id, json.loads(decrypt(conn.token_set_enc)), conn.token_set_enc)
    client = make_api_client(ctx)                       # this request's own client
    # Proactively refresh within ~2 min of expiry. refresh_oauth2_token() calls the
    # saver, which rotates ALL sibling rows (section 3).
    if ctx.token.get("expires_at", 0) - time.time() < 120:
        try:
            client.set_oauth2_token(ctx.token)
            client.refresh_oauth2_token()
        except Exception:
            # Dead/expired/revoked refresh token: mark broken, surface "reconnect".
            # Never loop on failed refreshes.
            mark_needs_reconnect(user_id, conn.token_set_enc)
            raise
    yield client, tenant_id

# Example write — explicit tenant_id, per-item errors, controlled rounding, idempotency:
with xero_for(user_id, tenant_id) as (client, tid):
    accounting = AccountingApi(client)
    try:
        accounting.create_invoices(
            tid, Invoices(invoices=[Invoice(...)]),
            summarize_errors=False,                     # per-item validation errors
            unitdp=4,
            idempotency_key=order.idempotency_key,      # persisted with the order
        )
    except AccountingBadRequestException as e:
        # e.error_data holds Xero's ValidationErrors per element — surface these to the user
        ...
    except HTTPStatusException as e:
        # 401 → token problem, 403 → scope/tier, 429 → back off (see references/gotchas.md), 5xx → retry
        ...
```

## 7. Disconnect (user removes the connection)

When a user disconnects an org in **your** app, also revoke it in Xero so it stops counting
against your connection limit and disappears from their Xero "connected apps" list:

```python
conn = load_connection(user_id, tenant_id)
with xero_for(user_id, tenant_id) as (client, _):
    IdentityApi(client).delete_connection(conn.connection_id)   # DELETE /connections/{id}
delete_connection_row(user_id, tenant_id)
```

To disconnect **everything** for a user at once (account deletion, "remove Xero" button),
`client.revoke_oauth2_token()` (on the client from `xero_for`) revokes the refresh token and removes all of that token
set's connections in one call — then delete every row sharing that ciphertext.

The user can also revoke from inside Xero. You find out when the next refresh fails —
which is why section 6 flips `status` to `needs_reconnect` instead of retrying.

## Security checklist (do not skip)

- **Encrypt** the stored token set at rest; `TOKEN_ENC_KEY` lives in the secret manager and
  is never committed.
- **Verify `state`** on every callback and bind it to the initiating user/session. Expire
  flow state after ~10 minutes.
- **Keep the client secret server-side.** It is what protects the code exchange in a Web
  App. PKCE is for Xero's mobile/desktop app type, which has no secret; if you ever build
  one of those, it needs a different app registration and flow.
- **Never expose tokens to the browser** or any client-readable storage.
- **Always pass `tenant_id` explicitly** on every `AccountingApi` call; never derive it from
  anything but the current request's authenticated user.
- On a failed refresh, **mark the connection broken and prompt re-connect** — don't retry.
- Keep all Xero access in **one module**; build a fresh `ApiClient` per request with
  `make_api_client`, never a shared module/global/session client.
- Add `.env` (and any local token dumps) to `.gitignore`.

## Don't want to hand-roll it?

Managed token-vault platforms (**Nango**, **Composio**, etc.) implement per-user OAuth +
refresh + encryption for Xero and many providers. For a multi-provider SaaS this is often the
pragmatic choice — you still call the Xero API the same way, but the vault and rotation are
managed for you.

## Verify

1. Two app users each connect a **different** Xero org; confirm two distinct token rows and
   that each user's writes land in their own org (check `tenant_id`), with no context bleed
   between **concurrent** requests (hit both endpoints in parallel).
2. One user connects **two** orgs in a single consent; confirm both rows share a ciphertext,
   then force a refresh and confirm **both** rows update.
3. Revoke the app inside one user's Xero and confirm your app surfaces a "reconnect" state
   instead of looping on failed refreshes.
4. Post the same invoice twice with the same `idempotency_key` and confirm only one invoice
   is created.
5. Disconnect from your app and confirm the org disappears from the user's Xero connected
   apps list.
