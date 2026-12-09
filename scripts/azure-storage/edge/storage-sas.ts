// =====================================================================
// SARWAM on Azure: "storage-sas" as an EDGE_FUNCTIONS entry
// =====================================================================
// Drop-in for the Azure Functions project's edge/ folder. It is mounted at
// /functions/v1/storage-sas by edge-http, like every other ported function,
// and gatewayCheck enforces sign-in (register it with the same `access` value
// as sampark-push). No anonymous access.
//
//   POST { action: "upload", ticketId, fileName }
//     -> { path, uploadUrl }       write-only link for one file, 10 minutes
//   POST { action: "read", paths: [...] }
//     -> { urls: { [path]: url } }  read-only links, 60 minutes
//
// Permission: asks PostgREST, with the caller's own token, whether the user
// can see the ticket. The database's existing RLS rules decide.
//
// Function App settings:
//   STORAGE_ACCOUNT_NAME  njlazsarwamdevstgacc
//   STORAGE_ACCOUNT_KEY   Key Vault reference (never in the web app)
//   POSTGREST_URL         https://sarwam-api.greendesert-a6ab0ff1.centralindia.azurecontainerapps.io
// Package: @azure/storage-blob v12
// =====================================================================

import {
  StorageSharedKeyCredential,
  generateBlobSASQueryParameters,
  BlobSASPermissions,
  SASProtocol,
} from '@azure/storage-blob';

const CONTAINER = 'ticket-attachments';
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// Same layout the app has always used: tickets/<ticketId>/<time>_<name>
const PATH_RE = /^tickets\/([0-9a-f-]{36})\/[A-Za-z0-9._-]{1,200}$/i;
const MAX_READ_PATHS = 50;

const CORS: Record<string, string> = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};

function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...CORS, 'Content-Type': 'application/json' },
  });
}

function config() {
  const account = process.env.STORAGE_ACCOUNT_NAME ?? '';
  const key = process.env.STORAGE_ACCOUNT_KEY ?? '';
  const postgrest = (process.env.POSTGREST_URL ?? '').replace(/\/+$/, '');
  if (!account || !key || !postgrest) return null;
  return { account, cred: new StorageSharedKeyCredential(account, key), postgrest };
}

function sasUrl(cfg: NonNullable<ReturnType<typeof config>>, path: string, permissions: string, minutes: number): string {
  const qs = generateBlobSASQueryParameters(
    {
      containerName: CONTAINER,
      blobName: path,
      permissions: BlobSASPermissions.parse(permissions),
      startsOn: new Date(Date.now() - 5 * 60 * 1000), // allow for clock drift
      expiresOn: new Date(Date.now() + minutes * 60 * 1000),
      protocol: SASProtocol.Https,
    },
    cfg.cred,
  ).toString();
  const encoded = path.split('/').map(encodeURIComponent).join('/');
  return `https://${cfg.account}.blob.core.windows.net/${CONTAINER}/${encoded}?${qs}`;
}

// Ticket ids the caller may see, or null if PostgREST rejected the token.
async function visibleTicketIds(postgrest: string, token: string, ids: string[]): Promise<Set<string> | null> {
  const res = await fetch(`${postgrest}/tickets?select=id&id=in.(${ids.join(',')})`, {
    headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
  });
  if (res.status === 401 || res.status === 403) return null;
  if (!res.ok) throw new Error(`PostgREST returned ${res.status}`);
  const rows = (await res.json()) as Array<{ id: string }>;
  return new Set(rows.map((r) => String(r.id).toLowerCase()));
}

export async function storageSasHandler(req: Request): Promise<Response> {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json(405, { error: 'POST only' });

  const cfg = config();
  if (!cfg) {
    console.error('storage-sas: STORAGE_ACCOUNT_NAME, STORAGE_ACCOUNT_KEY or POSTGREST_URL is not set');
    return json(500, { error: 'storage not configured' });
  }

  const auth = req.headers.get('authorization') ?? '';
  const token = auth.startsWith('Bearer ') ? auth.slice(7).trim() : '';
  if (!token) return json(401, { error: 'sign-in required' });

  let body: { action?: string; ticketId?: string; fileName?: string; paths?: unknown };
  try {
    body = await req.json();
  } catch {
    return json(400, { error: 'invalid JSON body' });
  }

  try {
    // ---------- upload: one write-only link for one new file ----------
    if (body.action === 'upload') {
      const ticketId = String(body.ticketId ?? '').toLowerCase();
      if (!UUID.test(ticketId)) return json(400, { error: 'ticketId required' });

      const visible = await visibleTicketIds(cfg.postgrest, token, [ticketId]);
      if (!visible) return json(401, { error: 'sign-in expired' });
      if (!visible.has(ticketId)) return json(403, { error: 'not allowed for this ticket' });

      // The server picks the path, so a caller can't overwrite another file.
      const safeName = String(body.fileName ?? 'file').replace(/[^a-zA-Z0-9._-]/g, '_').slice(-120);
      const path = `tickets/${ticketId}/${Date.now()}_${safeName}`;
      // c = create, w = write. No read, delete or list.
      return json(200, { path, uploadUrl: sasUrl(cfg, path, 'cw', 10) });
    }

    // ---------- read: read-only links for files the user may see ----------
    if (body.action === 'read') {
      const paths = (Array.isArray(body.paths) ? body.paths : [])
        .slice(0, MAX_READ_PATHS)
        .map(String)
        .filter((p) => PATH_RE.test(p));
      if (!paths.length) return json(200, { urls: {} });

      const ids = [...new Set(paths.map((p) => p.split('/')[1].toLowerCase()))];
      if (!ids.every((id) => UUID.test(id))) return json(400, { error: 'invalid path' });

      const visible = await visibleTicketIds(cfg.postgrest, token, ids);
      if (!visible) return json(401, { error: 'sign-in expired' });

      const urls: Record<string, string> = {};
      for (const p of paths) {
        if (visible.has(p.split('/')[1].toLowerCase())) urls[p] = sasUrl(cfg, p, 'r', 60);
      }
      return json(200, { urls });
    }

    return json(400, { error: 'unknown action' });
  } catch (err) {
    console.error('storage-sas failed:', err);
    return json(500, { error: 'storage-sas failed' });
  }
}
