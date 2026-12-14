-- Private photo buckets and their access rules. Run as supabase_admin after
-- the storage service has started once (it creates the storage schema's
-- columns on first boot). Safe to re-run.

insert into storage.buckets (id, name, public)
values ('Church Images', 'Church Images', false),
       ('Team Images',   'Team Images',   false)
on conflict (id) do nothing;

drop policy if exists "members read photos"   on storage.objects;
drop policy if exists "members upload photos" on storage.objects;
drop policy if exists "members replace photos" on storage.objects;
drop policy if exists "admins delete photos"  on storage.objects;

-- Logged-in members view photos (via signed URLs) and upload them
-- (church photos from add/edit church, member photos from add/edit member and edit profile).
create policy "members read photos" on storage.objects for select to authenticated
  using (bucket_id in ('Church Images', 'Team Images'));
create policy "members upload photos" on storage.objects for insert to authenticated
  with check (bucket_id in ('Church Images', 'Team Images'));
create policy "members replace photos" on storage.objects for update to authenticated
  using (bucket_id in ('Church Images', 'Team Images'))
  with check (bucket_id in ('Church Images', 'Team Images'));
create policy "admins delete photos" on storage.objects for delete to authenticated
  using (bucket_id in ('Church Images', 'Team Images') and public.is_admin());
