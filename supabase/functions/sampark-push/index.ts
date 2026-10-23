import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

// Push a SARWAM ticket into Sampark (ManageEngine SDP) as an incident, then store
// the Sampark request id + display id back on the ticket. Invoked right after a
// ticket is created (and can be re-run to retry a failed push). Body:
//   { "ticket_id": "<uuid>" }  or  { "ticket_number": "SARWAM-1012" }

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};
const SDP_ACCEPT = 'application/vnd.manageengine.sdp.v3+json';

// SARWAM priority → Sampark priority name. Sampark's actual picklist (confirmed
// live via sampark-sync's ?probe=1 against real historical requests) is
// Low/Medium/High/Critical — no "Urgent" tier exists, so that guess silently
// rejected every critical-priority push with a 400 (field: priority, failed).
const PRIORITY_MAP: Record<string, string> = {
  low: 'Low', medium: 'Medium', high: 'High', critical: 'Critical',
};

interface Cfg {
  serviceUrl: string; portal: string; dataCenter: string;
  clientId: string; clientSecret: string; refreshToken: string;
}

async function loadCfg(supabase: ReturnType<typeof createClient>): Promise<Cfg> {
  const { data } = await supabase
    .from('integration_settings')
    .select('sampark_service_url, sampark_portal, sampark_data_center, sampark_enabled')
    .eq('id', 1).maybeSingle();
  const row = (data ?? {}) as Record<string, string | boolean | null>;
  return {
    serviceUrl: String(row.sampark_service_url || 'https://sdpondemand.manageengine.in').replace(/\/+$/, ''),
    portal: String(row.sampark_portal || 'itdesk'),
    dataCenter: String(row.sampark_data_center || 'in'),
    clientId: Deno.env.get('SAMPARK_CLIENT_ID') || '',
    clientSecret: Deno.env.get('SAMPARK_CLIENT_SECRET') || '',
    refreshToken: Deno.env.get('SAMPARK_REFRESH_TOKEN') || '',
  };
}

// Uses integration_settings-cached access token; refresh only when ≤5 min left.
async function getToken(cfg: Cfg, supabase: ReturnType<typeof createClient>): Promise<string> {
  const { data: cached } = await supabase
    .from('integration_settings')
    .select('sampark_access_token, sampark_access_expires_at')
    .eq('id', 1).maybeSingle();
  const c = (cached ?? {}) as { sampark_access_token?: string | null; sampark_access_expires_at?: string | null };
  if (c.sampark_access_token && c.sampark_access_expires_at) {
    const ms = new Date(c.sampark_access_expires_at).getTime();
    if (ms - Date.now() > 5 * 60 * 1000) return c.sampark_access_token;
  }
  const body = new URLSearchParams({
    refresh_token: cfg.refreshToken, client_id: cfg.clientId,
    client_secret: cfg.clientSecret, grant_type: 'refresh_token',
  });
  const res = await fetch(`https://accounts.zoho.${cfg.dataCenter}/oauth/v2/token`, { method: 'POST', body });
  const text = await res.text();
  if (!res.ok) throw new Error(`Zoho token refresh failed: ${res.status} ${text.slice(0, 200)}`);
  const parsed = JSON.parse(text);
  const t = parsed.access_token;
  if (!t) throw new Error(`No access_token: ${text.slice(0, 200)}`);
  const expiresAt = new Date(Date.now() + (Number(parsed.expires_in) || 3600) * 1000).toISOString();
  await supabase.from('integration_settings').update({ sampark_access_token: t, sampark_access_expires_at: expiresAt }).eq('id', 1);
  return t;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (!req.headers.get('Authorization')) {
    return new Response(JSON.stringify({ error: 'Unauthorized' }), { status: 401, headers: { ...CORS, 'Content-Type': 'application/json' } });
  }

  const supabase = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!);

  try {
    const payload = await req.json().catch(() => ({}));
    const { ticket_id, ticket_number } = payload as { ticket_id?: string; ticket_number?: string };

    // Load the ticket + requester email.
    let q = supabase.from('tickets').select('id, ticket_number, description, long_description, category, subcategory, item, priority, requester_id, sampark_request_id, contact_number');
    q = ticket_id ? q.eq('id', ticket_id) : q.eq('ticket_number', ticket_number ?? '');
    const { data: ticket, error: tErr } = await q.maybeSingle();
    if (tErr) throw tErr;
    if (!ticket) return new Response(JSON.stringify({ ok: false, error: 'ticket_not_found' }), { status: 404, headers: { ...CORS, 'Content-Type': 'application/json' } });
    if ((ticket as any).sampark_request_id) {
      return new Response(JSON.stringify({ ok: true, already: true, request_id: (ticket as any).sampark_request_id }), { headers: { ...CORS, 'Content-Type': 'application/json' } });
    }

    const { data: prof } = await supabase.from('profiles').select('display_name').eq('id', (ticket as any).requester_id).maybeSingle();
    const { data: authUser } = await supabase.auth.admin.getUserById((ticket as any).requester_id);
    const email = authUser?.user?.email ?? '';
    const requesterName = (prof as { display_name?: string } | null)?.display_name || '';

    const cfg = await loadCfg(supabase);
    const token = await getToken(cfg, supabase);

    const desc = String((ticket as any).long_description || (ticket as any).description || '').trim();
    const subject = (desc.split('\n')[0] || 'SARWAM ticket').slice(0, 200);

    // Build the request. category/subcategory come FROM Sampark so names match.
    const request: Record<string, unknown> = {
      subject,
      description: desc,
      priority: { name: PRIORITY_MAP[String((ticket as any).priority)] ?? 'Medium' },
    };
    if (email) {
      // A name-less requester object gives Sampark nothing to auto-create a
      // new contact from — it can only match an EXISTING requester by email,
      // which fails (status_code 4001, field "requester") for anyone who
      // hasn't been separately provisioned as a Sampark requester yet (e.g. a
      // brand-new SARWAM user whose only identity so far is Azure AD/SSO).
      // Supplying name lets Sampark auto-create the requester on the fly.
      const requester: Record<string, string> = { email_id: email };
      if (requesterName) requester.name = requesterName;
      if ((ticket as any).contact_number) requester.phone = (ticket as any).contact_number;
      request.requester = requester;
    }
    if ((ticket as any).category) request.category = { name: (ticket as any).category };
    if ((ticket as any).subcategory) request.subcategory = { name: (ticket as any).subcategory };
    if ((ticket as any).item) request.item = { name: (ticket as any).item };

    const requestsUrl = `${cfg.serviceUrl}/app/${cfg.portal}/api/v3/requests`;
    async function postRequest(): Promise<{ ok: boolean; status: number; text: string }> {
      const form = new URLSearchParams({ input_data: JSON.stringify({ request }) });
      const r = await fetch(requestsUrl, {
        method: 'POST',
        headers: {
          Authorization: `Zoho-oauthtoken ${token}`,
          Accept: SDP_ACCEPT,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: form,
      });
      return { ok: r.ok, status: r.status, text: await r.text() };
    }

    let attempt = await postRequest();

    // Azure AD / SSO auto-provisions a SARWAM account the instant someone
    // signs in — Sampark does not. Its POST /requests only MATCHES an
    // existing requester by email; it doesn't auto-create one (confirmed:
    // adding `name` to the requester object alone did not help). So on a
    // "requester failed" rejection, explicitly create the requester in
    // Sampark first, then retry the original request once.
    let requesterProvisioned: unknown = null;
    if (!attempt.ok && email && /"field":"requester"/.test(attempt.text)) {
      const requesterPayload: Record<string, unknown> = { email_id: email, name: requesterName || email };
      if ((ticket as any).contact_number) requesterPayload.phone = (ticket as any).contact_number;
      const createForm = new URLSearchParams({ input_data: JSON.stringify({ requester: requesterPayload }) });
      const createUrl = `${cfg.serviceUrl}/app/${cfg.portal}/api/v3/requesters`;
      const createRes = await fetch(createUrl, {
        method: 'POST',
        headers: {
          Authorization: `Zoho-oauthtoken ${token}`,
          Accept: SDP_ACCEPT,
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: createForm,
      });
      const createText = await createRes.text();
      requesterProvisioned = { status: createRes.status, body: createText.slice(0, 500) };
      if (createRes.ok) {
        attempt = await postRequest();
      }
    }

    if (!attempt.ok) {
      // Signal the client when the failure is specifically that this email is
      // not a Sampark requester (and couldn't be provisioned) — the ticket
      // exists in SARWAM but never registered on Sampark, so the UI can warn the
      // user to re-login with the common store ID that exists on both systems.
      const requesterInvalid = !!email && /"field":"requester"/.test(attempt.text);
      return new Response(JSON.stringify({ ok: false, status: attempt.status, requester_invalid: requesterInvalid, sampark_error: attempt.text.slice(0, 500), sent: request, requesterProvisioned }), { status: 502, headers: { ...CORS, 'Content-Type': 'application/json' } });
    }
    const json = JSON.parse(attempt.text);
    const created = json.request ?? {};
    const reqId = String(created.id ?? '');
    const displayId = String(created.display_id ?? created.id ?? '');
    if (!reqId) throw new Error(`No request id in response: ${attempt.text.slice(0, 300)}`);

    await supabase.from('tickets').update({
      sampark_request_id: reqId,
      sampark_display_id: displayId,
      sampark_synced_at: new Date().toISOString(),
    }).eq('id', (ticket as any).id);

    return new Response(JSON.stringify({ ok: true, request_id: reqId, display_id: displayId }), { headers: { ...CORS, 'Content-Type': 'application/json' } });
  } catch (err) {
    console.error('[sampark-push]', err);
    return new Response(JSON.stringify({ ok: false, error: err instanceof Error ? err.message : String(err) }), { status: 500, headers: { ...CORS, 'Content-Type': 'application/json' } });
  }
});
