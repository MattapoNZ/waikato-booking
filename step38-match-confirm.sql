-- Step 38: "Is this you?" at app sign-up. DRAFT - not run yet.
-- When someone signing up types an email (or mobile) that matches exactly one existing customer,
-- the app shows a masked hint and sends a 6-digit code to the contact already on file.
-- Only after they enter that code is a match request queued for Matt. Matt approves it on the
-- run sheet; the duplicate's bookings fold into the original record, and the original keeps its
-- install date, subsidy and pricing. Until approved, the new person sees none of the other profile.

-- ---------- codes sent to the on-file contact (stored hashed, short-lived) ----------
create table if not exists customer_match_codes (
  id           uuid primary key default gen_random_uuid(),
  auth_user_id uuid not null,
  candidate_id uuid not null references customers(id) on delete cascade,
  code_hash    text not null,
  sent_via     text not null,
  attempts     int  not null default 0,
  expires_at   timestamptz not null,
  used_at      timestamptz,
  created_at   timestamptz not null default now()
);
alter table customer_match_codes enable row level security;   -- no policies: only the functions below touch it

-- ---------- match requests waiting for Matt ----------
create table if not exists customer_match_requests (
  id           uuid primary key default gen_random_uuid(),
  candidate_id uuid not null references customers(id) on delete cascade,  -- the original record (keeps its details)
  self_id      uuid not null references customers(id) on delete cascade,   -- the new sign-up record
  new_mobile   text,
  status       text not null default 'pending' check (status in ('pending', 'approved', 'declined')),
  created_at   timestamptz not null default now(),
  decided_at   timestamptz
);
alter table customer_match_requests enable row level security;
drop policy if exists staff_all on customer_match_requests;
create policy staff_all on customer_match_requests for all using (is_staff()) with check (is_staff());

-- ---------- helpers ----------
-- the one existing customer (not a sign-up) that this email or mobile belongs to; null if none or more than one
create or replace function match_candidate(p_email text, p_mobile text) returns uuid
language plpgsql stable security definer set search_path = public as $$
declare n int; cand uuid;
begin
  select count(*), (array_agg(c.id))[1] into n, cand from customers c
   where not c.self_registered
     and c.auth_user_id is distinct from auth.uid()
     and ((coalesce(trim(p_email), '') <> '' and lower(c.email) = lower(trim(p_email)))
       or (coalesce(nz_mobile(p_mobile), '') <> '' and nz_mobile(c.mobile) = nz_mobile(p_mobile)));
  if n = 1 then return cand; end if;
  return null;
end $$;

create or replace function mask_email(e text) returns text
language sql immutable as $$
  select case when e is null or position('@' in e) = 0 then null
         else left(split_part(e, '@', 1), 1) || '•••@' || left(split_part(e, '@', 2), 1) || '•••' || substring(split_part(e, '@', 2) from '\.[^.]*$') end
$$;

-- ---------- step 1: the app asks; a code goes to the contact on file ----------
-- p: email, mobile (what they typed). Returns status none | sent (with a masked hint) | too_many
create or replace function request_match_code(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare cand uuid; c customers; code text; via text; hint text;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  if (select count(*) from customer_match_codes where auth_user_id = auth.uid() and created_at > now() - interval '1 hour') >= 5 then
    return '{"status":"too_many"}'::jsonb;
  end if;
  cand := match_candidate(p->>'email', p->>'mobile');
  if cand is null then return '{"status":"none"}'::jsonb; end if;
  select * into c from customers where id = cand;
  -- a 6-digit code (uuid-based randomness, fine for a 10-minute, 5-try code)
  code := lpad(((('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint) % 1000000)::text, 6, '0');
  via := case when coalesce(c.email, '') <> '' then 'email' else 'sms' end;
  if via = 'sms' and nz_e164(c.mobile) is null then return '{"status":"none"}'::jsonb; end if;
  update customer_match_codes set used_at = now() where auth_user_id = auth.uid() and used_at is null;
  insert into customer_match_codes (auth_user_id, candidate_id, code_hash, sent_via, expires_at)
  values (auth.uid(), cand, encode(sha256(convert_to(code, 'UTF8')), 'hex'), via, now() + interval '10 minutes');
  if via = 'email' then
    perform email_send(c.email, 'Your Waikato Interlocks code', 'Your code is ' || code || E'.\n\nIt expires in 10 minutes. If you did not ask for this, ignore this email.', 'signup-check', c.id);
  else
    perform sms_send(c.mobile, 'Waikato Interlocks: your code is ' || code || '. It expires in 10 minutes.', 'notice', c.id);
  end if;
  hint := coalesce(mask_email(c.email), '') || case when c.email is not null and c.mobile is not null then ', ' else '' end
          || case when c.mobile is not null then 'number ending ' || right(nz_mobile(c.mobile), 2) else '' end;
  return jsonb_build_object('status', 'sent', 'via', via, 'hint', hint);
end $$;

-- ---------- step 2: they type the code; a request is queued for Matt (nothing merges yet) ----------
create or replace function confirm_match_code(p_code text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare r customer_match_codes; self customers; req uuid;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  select * into r from customer_match_codes where auth_user_id = auth.uid() and used_at is null
   order by created_at desc limit 1 for update;
  if r.id is null or r.expires_at < now() then return '{"status":"expired"}'::jsonb; end if;
  if r.attempts >= 5 then return '{"status":"locked"}'::jsonb; end if;
  update customer_match_codes set attempts = attempts + 1 where id = r.id;
  if encode(sha256(convert_to(trim(coalesce(p_code, '')), 'UTF8')), 'hex') <> r.code_hash then
    return '{"status":"wrong"}'::jsonb;
  end if;
  update customer_match_codes set used_at = now() where id = r.id;
  select * into self from customers where auth_user_id = auth.uid() and self_registered limit 1;
  if self.id is null then raise exception 'No sign-up record to join'; end if;
  insert into customer_match_requests (candidate_id, self_id, new_mobile)
  values (r.candidate_id, self.id, nz_mobile(self.mobile)) returning id into req;
  return jsonb_build_object('status', 'pending', 'request', req);
end $$;

-- ---------- step 3: Matt approves or declines on the run sheet ----------
-- Approve: the original record keeps its details (install date, subsidy, pricing); the new sign-up folds in.
create or replace function approve_match(p_request uuid) returns text
language plpgsql security definer set search_path = public as $$
declare q customer_match_requests; self_auth uuid;
begin
  if not is_staff() then raise exception 'Staff only'; end if;
  select * into q from customer_match_requests where id = p_request and status = 'pending' for update;
  if q.id is null then raise exception 'That request is no longer pending'; end if;
  select auth_user_id into self_auth from customers where id = q.self_id;
  perform merge_customers_internal(q.candidate_id, q.self_id, self_auth);
  update customer_match_requests set status = 'approved', decided_at = now() where id = q.id;
  return 'Joined';
end $$;

create or replace function decline_match(p_request uuid) returns text
language plpgsql security definer set search_path = public as $$
begin
  if not is_staff() then raise exception 'Staff only'; end if;
  update customer_match_requests set status = 'declined', decided_at = now() where id = p_request and status = 'pending';
  return 'Kept separate';
end $$;

revoke execute on function match_candidate(text, text) from public, anon, authenticated;
revoke execute on function mask_email(text) from public, anon;
revoke execute on function request_match_code(jsonb) from public, anon;
revoke execute on function confirm_match_code(text) from public, anon;
revoke execute on function approve_match(uuid) from public, anon;
revoke execute on function decline_match(uuid) from public, anon;
grant execute on function request_match_code(jsonb) to authenticated;
grant execute on function confirm_match_code(text) to authenticated;
grant execute on function approve_match(uuid) to authenticated;
grant execute on function decline_match(uuid) to authenticated;

select 'Step 38 drafted: Is this you? check (not yet live until run)' as result;
