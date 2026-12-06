# Disconnect: server function and minimal UI

The requirements are in SKILL.md §7. This is the reference implementation. It revokes the
refresh token at Xero first, then deletes every sibling row that shares the same token set,
because revocation disconnects every org the consent authorised.

```ts
// src/lib/xero-disconnect.functions.ts
import { createServerFn } from "@tanstack/react-start";
import { requireSupabaseAuth } from "@/integrations/supabase/auth-middleware";
import { z } from "zod";
import { XERO, basicAuth } from "./xero-config";

export const xeroDisconnect = createServerFn({ method: "POST" })
  .middleware([requireSupabaseAuth])
  .inputValidator((d) => z.object({ tenantId: z.string() }).parse(d))
  .handler(async ({ data, context }) => {
    const { supabaseAdmin } = await import("@/integrations/supabase/client.server");
    const { decrypt } = await import("./server/crypto.server");

    const { data: conn } = await supabaseAdmin
      .from("xero_connections")
      .select("token_set_enc")
      .eq("user_id", context.userId)
      .eq("tenant_id", data.tenantId)
      .maybeSingle();

    if (conn?.token_set_enc) {
      try {
        const tokenSet = JSON.parse(decrypt(conn.token_set_enc));
        await fetch("https://identity.xero.com/connect/revocation", {
          method: "POST",
          headers: {
            Authorization: `Basic ${basicAuth(process.env.XERO_CLIENT_ID!, process.env.XERO_CLIENT_SECRET!)}`,
            "Content-Type": "application/x-www-form-urlencoded",
          },
          body: new URLSearchParams({ token: tokenSet.refresh_token }),
        });
      } catch (e) {
        console.warn("[xero] revocation failed (continuing with local delete)", e);
      }
    }

    // Revocation killed the token for EVERY org this consent authorised, so delete all
    // sibling rows (matched on the shared ciphertext), not just this tenant — otherwise
    // the siblings keep a dead token and still look "connected".
    if (conn?.token_set_enc) {
      await supabaseAdmin
        .from("xero_connections")
        .delete()
        .eq("user_id", context.userId)
        .eq("token_set_enc", conn.token_set_enc);
    }

    return { ok: true };
  });
```

Minimal UI:

```tsx
{connected && (
  <div className="flex items-center gap-2">
    <Badge variant="secondary">Connected: {conn.tenant_name}</Badge>
    <Button
      variant="outline"
      size="sm"
      onClick={() => {
        if (!confirm(`Disconnect ${conn.tenant_name} from Xero? Other orgs connected in the same Xero sign-in will be disconnected too.`)) return;
        disconnect.mutate({ data: { tenantId: conn.tenant_id } });
      }}
    >
      Disconnect
    </Button>
  </div>
)}
```
