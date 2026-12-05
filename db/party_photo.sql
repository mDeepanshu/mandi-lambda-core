-- Party profile photos (PUT/DELETE /party/photo).
--
-- The phone shrinks every photo to a ~256px JPEG (~15-30 KB) before upload, so
-- ~1000 parties fit in ~30 MB of the free plan's 1 GB of Storage. Each upload
-- gets a new object key ({partyId}/{epochMs}.jpg) and a one-year Cache-Control,
-- so a phone downloads each photo once and a replaced photo is a new URL.
--
-- Only photo_path is added; none of the legacy_* party functions read or write
-- it, so the per-client (his/hmb) create/edit/list SQL is untouched. The lambda
-- turns photo_path into photoUrl itself. Safe on any stage, re-runnable.
begin;

-- key inside the `party-photos` bucket, null = no photo
alter table party add column if not exists photo_path text;

-- Public bucket: object keys carry a millisecond timestamp, so URLs are not
-- guessable, and public URLs are what let the CDN and the phone cache them.
-- The size cap backs up the lambda's own 200 KB check.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('party-photos', 'party-photos', true, 204800, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update
  set public = true,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

commit;
