// =====================================================================
// SARWAM on Azure: "storage-sas" Azure Function
// =====================================================================
// Hands out short-lived links (SAS URLs) for ticket attachments, so the
// web/mobile app never holds the storage account key.
//
//   POST { action: "upload", ticketId, fileName }
//     -> { path, uploadUrl }      write-only link, valid 10 minutes
//   POST { action: "read", paths: [ ... ] }
//     -> { urls: { [path]: url } } read-only links, valid 60 minutes
//
// Who may do what is NOT decided here. The function asks PostgREST, using
// the caller's own sign-in token, whether that user can see the ticket.
// So the database's existing row-level security (RLS) rules decide, the
// same rules that already protect tickets.
//
// App settings needed on the Function App:
//   STORAGE_ACCOUNT_NAME  njlazsarwamdevstgacc
//   STORAGE_ACCOUNT_KEY   (Key Vault reference; never in the web app)
//   POSTGREST_URL         https://sarwam-api.greendesert-a6ab0ff1.centralindia.azurecontainerapps.io
//
// Node 18+ (built-in fetch), @azure/functions v4 programming model.
// =====================================================================

const { app } = require('@azure/functions');
const {
  StorageSharedKeyCredential,
  generateBlobSASQueryParameters,
  BlobSASPermissions,
  SASProtocol,
} = require('@azure/storage-blob');

const ACCOUNT = process.env.STORAGE_ACCOUNT_NAME;
const KEY = process.env.STORAGE_ACCOUNT_KEY;
const POSTGREST = String(process.env.POSTGREST_URL || '').replace(/\/+$/, '');
const CONTAINER = 'ticket-attachments';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
// Same layout the app has always used: tickets/<ticketId>/<time>_<name>
const PATH_RE = /^tickets\/([0-9a-f-]{36})\/[A-Za-z0-9._-]{1,200}$/i;
const MAX_READ_PATHS = 50;

const cred = ACCOUNT && KEY ? new StorageSharedKeyCredential(ACCOUNT, KEY) : null;

function json(status, body) {
  return { status, jsonBody: body };
}

function sasUrl(path, permissions, minutes) {
  const qs = generateBlobSASQueryParameters(
    {
      containerName: CONTAINER,
      blobName: path,
      permissions: BlobSASPermissions.parse(permissions),
      startsOn: new Date(Date.now() - 5 * 60 * 1000), // allow for clock drift
      expiresOn: new Date(Date.now() + minutes * 60 * 1000),
      protocol: SASProtocol.Https,
    },
    cred,
  ).toString();
  const encoded = path.split('/').map(encodeURIComponent).join('/');
  return `https://${ACCOUNT}.blob.core.windows.net/${CONTAINER}/${encoded}?${qs}`;
}

// Returns the set of ticket ids the caller may see, or null if the token
// was rejected. PostgREST checks the token and applies RLS.
async function visibleTicketIds(token, ids) {
  const url = `${POSTGREST}/tickets?select=id&id=in.(${ids.join(',')})`;
  const res = await fetch(url, {
    headers: { Authorization: `Bearer ${token}`, Accept: 'application/json' },
  });
  if (res.status === 401 || res.status === 403) return null;
  if (!res.ok) throw new Error(`PostgREST returned ${res.status}`);
  const rows = await res.json();
  return new Set(rows.map((r) => String(r.id).toLowerCase()));
}

app.http('storage-sas', {
  methods: ['POST'],
  authLevel: 'anonymous', // the caller's sign-in token is checked below
  route: 'storage-sas', // change to match how your other functions are routed
  handler: async (req, ctx) => {
    if (!cred || !POSTGREST) {
      ctx.error('storage-sas: STORAGE_ACCOUNT_NAME, STORAGE_ACCOUNT_KEY or POSTGREST_URL is not set');
      return json(500, { error: 'storage not configured' });
    }

    const auth = req.headers.get('authorization') || '';
    const token = auth.startsWith('Bearer ') ? auth.slice(7).trim() : '';
    if (!token) return json(401, { error: 'sign-in required' });

    let body;
    try {
      body = await req.json();
    } catch {
      return json(400, { error: 'invalid JSON body' });
    }

    try {
      // ---------- upload: one write-only link for one new file ----------
      if (body.action === 'upload') {
        const ticketId = String(body.ticketId || '').toLowerCase();
        if (!UUID.test(ticketId)) return json(400, { error: 'ticketId required' });

        const visible = await visibleTicketIds(token, [ticketId]);
        if (!visible) return json(401, { error: 'sign-in expired' });
        if (!visible.has(ticketId)) return json(403, { error: 'not allowed for this ticket' });

        // The server picks the file path, so a caller can't overwrite
        // someone else's file.
        const safeName = String(body.fileName || 'file')
          .replace(/[^a-zA-Z0-9._-]/g, '_')
          .slice(-120);
        const path = `tickets/${ticketId}/${Date.now()}_${safeName}`;
        // c = create, w = write. No read, no delete, no list.
        return json(200, { path, uploadUrl: sasUrl(path, 'cw', 10) });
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

        const visible = await visibleTicketIds(token, ids);
        if (!visible) return json(401, { error: 'sign-in expired' });

        const urls = {};
        for (const p of paths) {
          if (visible.has(p.split('/')[1].toLowerCase())) urls[p] = sasUrl(p, 'r', 60);
        }
        return json(200, { urls });
      }

      return json(400, { error: 'unknown action' });
    } catch (err) {
      ctx.error('storage-sas failed:', err);
      return json(500, { error: 'storage-sas failed' });
    }
  },
});
