# Ticket attachments on Azure Blob Storage: code changes

For the app team. The live (Supabase) app stores ticket photos in Supabase Storage. On Azure they go to the
storage account **`njlazsarwamdevstgacc`**, container **`ticket-attachments`**, kept **private**. The app
gets short-lived links (SAS) from a small Azure Function, so the storage key never reaches the browser or phone.

Nothing changes in the database. `ticket_attachments.storage_path` keeps the same format:
`tickets/<ticketId>/<time>_<file name>`.

There are 6 steps: Azure settings, one new function, and 4 small app changes.

---

## Step 1: Azure settings (portal)

1. Storage account `njlazsarwamdevstgacc` → **Containers** → create `ticket-attachments`, access level **Private**.
2. Storage account → **Resource sharing (CORS)** → **Blob service**: add origin
   `https://zealous-flower-034a4ed00.8.azurestaticapps.net` with methods `GET, PUT, OPTIONS, HEAD`, allowed headers `*`,
   exposed headers `*`, max age `3600`.
3. Function App `njl-az-sarwam-dev-fnc-01` → **Environment variables** → add:

   | Name | Value |
   |---|---|
   | `STORAGE_ACCOUNT_NAME` | `njlazsarwamdevstgacc` |
   | `STORAGE_ACCOUNT_KEY` | Key Vault reference to the storage account key |
   | `POSTGREST_URL` | `https://sarwam-api.greendesert-a6ab0ff1.centralindia.azurecontainerapps.io` |

## Step 2: Add `storage-sas` to the Functions project

It plugs into the existing `EDGE_FUNCTIONS` list, so `edge-http` mounts it at `/functions/v1/storage-sas` and
`gatewayCheck` enforces sign-in, like every other function. No anonymous access.

1. Install the package in the Functions project: `npm install @azure/storage-blob`
2. Copy [`edge/storage-sas.ts`](edge/storage-sas.ts) into the project's `edge/` folder.
3. Register it in the file that defines `EDGE_FUNCTIONS`, next to `sampark-push`, and **use the same `access`
   value `sampark-push` uses** (the signed-in-user check):

   ```ts
   import { storageSasHandler } from './storage-sas';
   // inside EDGE_FUNCTIONS:
   'storage-sas': { handler: storageSasHandler, access: /* same as sampark-push */ },
   ```

   The handler takes a standard web `Request` and returns a `Response`, like the original Supabase functions.
   If your port's handlers use a different shape, adapt only the first and last lines.
4. Build and deploy. Check that `storage-sas` appears under the Function App's **Functions**.

What it does:

- `{ action: "upload", ticketId, fileName }` returns `{ path, uploadUrl }`. The link can only create or write
  that one file, for 10 minutes. The server picks the path, so nobody can overwrite another file.
- `{ action: "read", paths: [...] }` returns `{ urls: { path: link } }`. The links are read-only and last 60 minutes.
- Permission check: it asks PostgREST, **using the caller's own sign-in token**, whether that user can see the
  ticket. So the database's existing RLS rules decide, and there's no new permission logic to maintain.

## Step 3: Change `uploadAttachment` in `lib/api/tickets.ts`

Replace the upload part. The compress/read lines at the top and the database insert at the bottom stay the same:

```ts
export async function uploadAttachment(
  ticketId: string,
  uri: string,
  fileName: string,
  fileType: 'image' | 'video' | 'document' = 'image',
  mimeType?: string,
): Promise<DbTicketAttachment> {
  const contentType = mimeType ?? getMimeType(fileName, fileType);
  const compressedUri = await compressIfImage(uri, fileType);
  const bytes = await readFileAsBytes(compressedUri);

  // 1. Ask the server for a one-time upload link (valid 10 minutes).
  const { data: link, error: linkError } = await supabase.functions.invoke('storage-sas', {
    body: { action: 'upload', ticketId, fileName },
  });
  if (linkError || !link?.uploadUrl || !link?.path) {
    throw linkError ?? new Error('Could not get an upload link');
  }

  // 2. Send the file straight to Azure Blob Storage.
  const res = await fetch(link.uploadUrl, {
    method: 'PUT',
    headers: { 'x-ms-blob-type': 'BlockBlob', 'Content-Type': contentType },
    // An exact ArrayBuffer copy of the bytes: fetch accepts this in browsers and React Native.
    body: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer,
  });
  if (!res.ok) throw new Error(`Upload failed (${res.status})`);

  // 3. Record it, same as before.
  const { data, error } = await supabase
    .from('ticket_attachments')
    .insert({ ticket_id: ticketId, storage_path: link.path, file_name: fileName, file_type: fileType })
    .select()
    .single();
  if (error) throw error;
  return data as DbTicketAttachment;
}
```

- `Content-Type` must be sent, or images download instead of displaying.
- `x-ms-blob-type: BlockBlob` is required by Azure for every upload.

## Step 4: Replace `getAttachmentUrl` and remove `deleteAttachment` (same file)

```ts
/** Read-only links (valid 60 minutes) for the given attachment paths. */
export async function getAttachmentUrls(paths: string[]): Promise<Record<string, string>> {
  if (!paths.length) return {};
  const { data, error } = await supabase.functions.invoke('storage-sas', {
    body: { action: 'read', paths },
  });
  if (error) throw error;
  return (data?.urls ?? {}) as Record<string, string>;
}
```

- Delete the old `getAttachmentUrl`. It built a public link, which no longer works on a private container.
- Delete `deleteAttachment` too. Nothing in the app calls it, and it would need a delete link the server
  deliberately doesn't hand out.

## Step 5: Update `components/tickets/AttachmentGrid.tsx`

The grid now fetches all links in one call, and each thumbnail receives its link.

1. Imports:

   ```ts
   import { useQuery } from '@tanstack/react-query';
   import { getAttachmentUrls } from '../../lib/api/tickets';
   ```

2. In `AttachmentGrid`, add this directly under the `useState` line, **before** the `if (!attachments.length)` return:

   ```ts
   const paths = attachments.map((a) => a.storage_path);
   const { data: urls = {} } = useQuery({
     queryKey: ['attachment-urls', paths],
     queryFn: () => getAttachmentUrls(paths),
     enabled: paths.length > 0,
     staleTime: 50 * 60 * 1000, // links last 60 minutes; refresh before they expire
   });
   ```

3. `handlePress` takes the link instead of building it:

   ```ts
   const handlePress = (att: DbTicketAttachment, url?: string) => {
     if (!url) return; // link still loading
     const isImage = !att.file_type || att.file_type === 'image';
     if (isImage) setLightboxUrl(url);
     else Linking.openURL(url).catch(() => null);
   };
   ```

4. Pass the link to each thumbnail:

   ```tsx
   <AttachmentThumb
     key={att.id}
     att={att}
     url={urls[att.storage_path]}
     onPress={() => handlePress(att, urls[att.storage_path])}
   />
   ```

5. In `AttachmentThumb`, take `url` as a prop (`url?: string`), delete the `getAttachmentUrl(...)` line, and
   show a grey tile while the link loads:

   ```tsx
   if (isImage) {
     return (
       <TouchableOpacity onPress={onPress} style={styles.thumbWrap}>
         {url
           ? <Image source={{ uri: url }} style={styles.thumb} resizeMode="cover" />
           : <View style={[styles.thumb, styles.fileTile]} />}
       </TouchableOpacity>
     );
   }
   ```

---

## Step 6: Send photos added at ticket creation to Sampark too

Today, photos picked while creating a ticket are saved in SARWAM but **never sent to Sampark**. This gap
exists in the live app as well. Only photos added later in the ticket chat reach Sampark (through
`sampark-notes`). Fix in `app/create-ticket.tsx`:

1. Imports:

   ```ts
   import { addSamparkAttachment } from '../lib/api/samparkComments';
   import { getMimeType } from '../lib/utils/fileUpload';
   ```

2. Right after `samparkDisplayId = res.display_id;` add:

   ```ts
   // Send the photos/files picked during creation to Sampark as well.
   for (const a of attachments) {
     try {
       await addSamparkAttachment(
         ticketId,
         { uri: a.uri, name: a.name, type: getMimeType(a.name, a.kind) },
         profile.display_name ?? null,
       );
     } catch (err) {
       console.warn('[create-ticket] attachment not sent to Sampark:', a.name, err);
     }
   }
   ```

Each file then appears in Sampark as a note with the file attached, the same as photos sent from the chat.
This only runs when the ticket reached Sampark at creation; if Sampark was down then, the photos stay in SARWAM
only. It also needs `sampark-push` working (no `invalid_client`).

These snippets were applied to this repo and passed `npm run typecheck`. They were then reverted, because the
live app still runs on Supabase Storage.

## Test

1. Create a ticket with a photo. In DevTools → Network you should see `storage-sas` return **200**, then a
   **PUT** to `njlazsarwamdevstgacc.blob.core.windows.net` return **201**, then `sampark-notes` return **200**.
   The photo appears on the request in Sampark.
2. Open the ticket. The photo shows, and the network tab shows a `storage-sas` call and then a GET to blob
   storage with **200**.
3. Copy the image link, wait over an hour, and open it again. It must fail. That proves links expire.
4. Sign in as a user from a different store and try to open the ticket. They should not see it, and
   `storage-sas` gives them no link.
5. Check the file appears under `ticket-attachments/tickets/<ticketId>/` in the portal.

## Common errors

| Symptom | Cause |
|---|---|
| Upload blocked with a "CORS" error in the console | Step 1.2 not done, or the web address differs |
| PUT returns 403 `AuthenticationFailed` | Wrong `STORAGE_ACCOUNT_KEY`, or the Function App clock is far out |
| `storage-sas` returns 500 "storage not configured" | One of the 3 settings in Step 1.3 is missing |
| `storage-sas` returns 401 "Missing authorization header" | gatewayCheck: the app isn't sending the sign-in token |
| `storage-sas` returns 401 "sign-in expired" | PostgREST rejects the token. Check it uses the same JWT secret |
| `storage-sas` returns 404 | Not registered in `EDGE_FUNCTIONS`, or not deployed |
| Photo in SARWAM but not in Sampark | Step 6 not done, or `sampark-push` failing (`invalid_client`) |
| `storage-sas` returns 403 on upload | RLS doesn't let this user see that ticket |
| Image downloads instead of showing | `Content-Type` header missing on the PUT |

## Later improvement

Instead of the storage account key, give the Function App a **managed identity** with the
*Storage Blob Data Contributor* role and sign the links with a *user delegation key*. Then no storage key exists
in any setting.
