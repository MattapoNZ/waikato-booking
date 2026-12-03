-- Step 37: documents signed by link, for people who are not customers (an unauthorised removal form,
-- a workshop tech's paperwork). Matt uploads a PDF and enters the signer's email. The signer gets a link
-- from the booking system's sender address, opens it on any device with no login, signs with a finger or
-- mouse and types their name. The signed PDF is emailed to them and to the return address (replies too).
-- The original is deleted once signed, and the signed copy is not kept. Safe to run more than once.

create table if not exists link_sign_docs (
  id uuid primary key default gen_random_uuid(),
  token text not null unique default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  title text not null,
  signer_name text not null,
  signer_email text not null,
  return_email text not null default 'matthew.barker.contractor@draeger.com',
  file_path text,                                   -- storage path in bucket sign-docs (link/...)
  status text not null default 'pending' check (status in ('pending', 'signed', 'cancelled')),
  created_at timestamptz not null default now(),
  signed_at timestamptz,
  signed_name text);
alter table link_sign_docs enable row level security;
drop policy if exists staff_all on link_sign_docs;
create policy staff_all on link_sign_docs using (is_staff()) with check (is_staff());

-- Send an email from the booking system's sender address, with a reply-to chosen by the caller.
create or replace function email_send_from(p_to text, p_reply text, p_subject text, p_body text, p_attachments jsonb default '[]'::jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare tok text; rid bigint; txt text;
begin
  if lower(trim(coalesce(p_to, ''))) !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'Not an email address: %', p_to; end if;
  select decrypted_secret into tok from vault.decrypted_secrets where name = 'resend_api_key' limit 1;
  if coalesce(tok, '') = '' then raise exception 'Resend key missing: add resend_api_key in Supabase Vault'; end if;
  txt := p_body || E'\n\nWaikato Interlocks\nText or call Matt: 027 264 6986';
  select net.http_post(
           url     := 'https://api.resend.com/emails',
           headers := jsonb_build_object('Content-Type', 'application/json', 'Authorization', 'Bearer ' || tok),
           body    := jsonb_build_object('from', 'Waikato Interlocks <bookings@waikatointerlocks.co.nz>',
                                         'to', jsonb_build_array(lower(trim(p_to))),
                                         'reply_to', coalesce(nullif(p_reply, ''), 'waikatointerlocks@gmail.com'),
                                         'subject', p_subject, 'text', txt,
                                         'attachments', coalesce(p_attachments, '[]'::jsonb)))
    into rid;
  return rid;
end $$;
revoke execute on function email_send_from(text, text, text, text, jsonb) from public, anon, authenticated;

-- Email the signing link as soon as a document is added. If the email cannot be sent, the add fails
-- so the run sheet shows the error.
create or replace function link_sign_notify() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform email_send_from(new.signer_email, new.return_email, 'Please sign: ' || new.title,
    'Hi ' || new.signer_name || E',\n\nPlease sign this document: ' || new.title || E'.\n\n'
    || E'Open this link on your phone or computer, read the document, sign with your finger or mouse and type your name:\n'
    || 'https://yimjmbarxnmakpswbrhz.supabase.co/functions/v1/link-sign?t=' || new.token || E'\n\n'
    || 'You will get a signed copy by email. Replies to this email go to ' || new.return_email || '.');
  return null;
end $$;
revoke execute on function link_sign_notify() from public, anon, authenticated;
drop trigger if exists link_sign_notify on link_sign_docs;
create trigger link_sign_notify after insert on link_sign_docs for each row execute function link_sign_notify();

-- Called only by the link-sign edge function (service role), after the signer has signed.
-- Emails the signed PDF to the signer and to the return address, then marks the document signed.
create or replace function link_sign_complete(p_token text, p_name text, p_pdf_b64 text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare d link_sign_docs; att jsonb; fname text;
begin
  select * into d from link_sign_docs where token = p_token for update;
  if d.id is null then raise exception 'This link is not valid'; end if;
  if d.status <> 'pending' then raise exception 'This document has already been signed'; end if;
  if length(trim(coalesce(p_name, ''))) < 2 then raise exception 'Type your name to sign'; end if;
  if coalesce(length(p_pdf_b64), 0) < 1000 or length(p_pdf_b64) > 14000000 then raise exception 'The signed document is the wrong size'; end if;
  fname := regexp_replace(left(d.title, 60), '[^A-Za-z0-9 _-]', '', 'g') || ' - signed.pdf';
  att := jsonb_build_array(jsonb_build_object('filename', fname, 'content', p_pdf_b64));
  perform email_send_from(d.signer_email, d.return_email, 'Your signed copy: ' || d.title,
    'Hi ' || d.signer_name || E',\n\nThanks for signing. Your signed copy of "' || d.title || E'" is attached. Keep it for your records.',
    att);
  perform email_send_from(d.return_email, d.return_email, 'Signed: ' || d.title || ' - ' || d.signer_name,
    d.signer_name || ' signed "' || d.title || '" by link on ' || to_char(now() at time zone 'Pacific/Auckland', 'FMDD Mon YYYY FMHH12:MIam')
    || E'.\nTyped name: ' || left(trim(p_name), 80) || E'\n\nThe signed PDF is attached. It is not kept in the booking system, so save it.',
    att);
  update link_sign_docs set status = 'signed', signed_at = now(), signed_name = left(trim(p_name), 80) where id = d.id;
  return jsonb_build_object('status', 'signed', 'file_path', d.file_path);
end $$;
revoke execute on function link_sign_complete(text, text, text) from public, anon, authenticated;
grant execute on function link_sign_complete(text, text, text) to service_role;

select 'Step 37 done: documents signed by link.' as result;
