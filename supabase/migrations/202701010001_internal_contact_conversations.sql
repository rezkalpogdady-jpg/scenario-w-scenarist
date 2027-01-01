-- Internal contact conversations (development branch only)
-- Adds private reply threads while preserving all existing contact messages.

alter table public.platform_contact_messages
  add column if not exists owner_user_id uuid references auth.users(id) on delete set null,
  add column if not exists conversation_token_hash text,
  add column if not exists conversation_token_expires_at timestamptz;

create index if not exists platform_contact_messages_owner_created_idx
  on public.platform_contact_messages (owner_user_id, created_at desc);

drop policy if exists "Members read own contact messages" on public.platform_contact_messages;
create policy "Members read own contact messages"
  on public.platform_contact_messages
  for select to authenticated
  using (owner_user_id = (select auth.uid()));

drop policy if exists "Public can send platform contact messages" on public.platform_contact_messages;
create policy "Public can send platform contact messages"
  on public.platform_contact_messages
  for insert to anon, authenticated
  with check (
    char_length(btrim(name)) between 2 and 100
    and char_length(btrim(email)) between 5 and 254
    and char_length(btrim(subject)) between 2 and 120
    and char_length(btrim(message)) between 10 and 5000
    and status = 'new'
    and (
      (auth.uid() is null and owner_user_id is null)
      or (auth.uid() is not null and (owner_user_id is null or owner_user_id = auth.uid()))
    )
    and (
      conversation_token_hash is null
      or conversation_token_hash ~ '^[0-9a-f]{64}$'
    )
  );

create table if not exists public.platform_contact_replies (
  id uuid primary key default gen_random_uuid(),
  message_id uuid not null references public.platform_contact_messages(id) on delete cascade,
  sender_type text not null check (sender_type in ('admin','member','visitor')),
  sender_user_id uuid references auth.users(id) on delete set null,
  body text not null check (char_length(btrim(body)) between 1 and 5000),
  created_at timestamptz not null default now(),
  constraint platform_contact_replies_sender_identity_check check (
    (sender_type = 'admin' and sender_user_id is not null)
    or (sender_type = 'member' and sender_user_id is not null)
    or (sender_type = 'visitor' and sender_user_id is null)
  )
);

create index if not exists platform_contact_replies_message_created_idx
  on public.platform_contact_replies (message_id, created_at asc);

alter table public.platform_contact_replies enable row level security;

drop policy if exists "Admins read contact replies" on public.platform_contact_replies;
create policy "Admins read contact replies"
  on public.platform_contact_replies for select to authenticated
  using (private.is_platform_admin());

drop policy if exists "Members read own contact replies" on public.platform_contact_replies;
create policy "Members read own contact replies"
  on public.platform_contact_replies for select to authenticated
  using (
    exists (
      select 1 from public.platform_contact_messages m
      where m.id = message_id and m.owner_user_id = (select auth.uid())
    )
  );

drop policy if exists "Admins insert contact replies" on public.platform_contact_replies;
create policy "Admins insert contact replies"
  on public.platform_contact_replies for insert to authenticated
  with check (
    sender_type = 'admin'
    and sender_user_id = (select auth.uid())
    and private.is_platform_admin()
  );

drop policy if exists "Members insert own contact replies" on public.platform_contact_replies;
create policy "Members insert own contact replies"
  on public.platform_contact_replies for insert to authenticated
  with check (
    sender_type = 'member'
    and sender_user_id = (select auth.uid())
    and exists (
      select 1 from public.platform_contact_messages m
      where m.id = message_id and m.owner_user_id = (select auth.uid())
    )
  );

-- Guest access is token-based. Only a SHA-256 hash is stored in the database.
create or replace function public.get_guest_contact_conversation(
  p_message_id uuid,
  p_token text
) returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_message public.platform_contact_messages%rowtype;
  v_replies jsonb;
begin
  if p_token is null or length(p_token) < 32 or length(p_token) > 256 then
    raise exception 'رابط المحادثة غير صالح أو منتهي الصلاحية';
  end if;

  select * into v_message
  from public.platform_contact_messages
  where id = p_message_id
    and owner_user_id is null
    and conversation_token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
    and conversation_token_expires_at > now();

  if not found then
    raise exception 'رابط المحادثة غير صالح أو منتهي الصلاحية';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', r.id, 'sender_type', r.sender_type, 'body', r.body, 'created_at', r.created_at
  ) order by r.created_at asc), '[]'::jsonb)
  into v_replies
  from public.platform_contact_replies r
  where r.message_id = p_message_id;

  return jsonb_build_object(
    'message', jsonb_build_object(
      'id', v_message.id, 'name', v_message.name, 'subject', v_message.subject,
      'message', v_message.message, 'created_at', v_message.created_at
    ),
    'replies', v_replies
  );
end;
$$;

create or replace function public.add_guest_contact_reply(
  p_message_id uuid,
  p_token text,
  p_body text
) returns uuid
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_reply_id uuid;
  v_message_id uuid;
begin
  if p_token is null or length(p_token) < 32 or length(p_token) > 256 then
    raise exception 'رابط المحادثة غير صالح أو منتهي الصلاحية';
  end if;
  if p_body is null or char_length(btrim(p_body)) not between 1 and 5000 then
    raise exception 'الرسالة يجب أن تكون بين حرف واحد و5000 حرف';
  end if;
  -- Lock the parent message so concurrent requests cannot bypass the guest rate limit.
  select id into v_message_id
  from public.platform_contact_messages
  where id = p_message_id
    and owner_user_id is null
    and conversation_token_hash = encode(extensions.digest(p_token, 'sha256'), 'hex')
    and conversation_token_expires_at > now()
  for update;

  if not found then
    raise exception 'رابط المحادثة غير صالح أو منتهي الصلاحية';
  end if;

  if exists (
    select 1 from public.platform_contact_replies
    where message_id = p_message_id
      and sender_type = 'visitor'
      and created_at > now() - interval '20 seconds'
  ) then
    raise exception 'انتظر قليلًا قبل إرسال رد آخر';
  end if;

  insert into public.platform_contact_replies(message_id, sender_type, sender_user_id, body)
  values (p_message_id, 'visitor', null, btrim(p_body))
  returning id into v_reply_id;

  return v_reply_id;
end;
$$;

revoke all on function public.get_guest_contact_conversation(uuid, text) from public;
revoke all on function public.add_guest_contact_reply(uuid, text, text) from public;
grant execute on function public.get_guest_contact_conversation(uuid, text) to anon, authenticated;
grant execute on function public.add_guest_contact_reply(uuid, text, text) to anon, authenticated;

grant select, insert on public.platform_contact_replies to authenticated;

-- Notify the member automatically when an administrator replies.
create or replace function private.notify_member_contact_reply()
returns trigger
language plpgsql
security definer
set search_path = public, private
as $$
declare
  v_owner uuid;
  v_subject text;
begin
  if new.sender_type <> 'admin' then
    return new;
  end if;

  select owner_user_id, subject
    into v_owner, v_subject
  from public.platform_contact_messages
  where id = new.message_id;

  if v_owner is not null then
    insert into public.member_notifications
      (user_id, notification_type, title, message, is_read)
    values
      (v_owner, 'contact_reply', 'وصل رد جديد من إدارة سيناريو وسيناريست',
       'تم الرد على رسالتك: ' || coalesce(v_subject, 'رسالتك') || '. افتح حسابك لمتابعة المحادثة.',
       false);
  end if;
  return new;
end;
$$;

drop trigger if exists platform_contact_reply_member_notification on public.platform_contact_replies;
create trigger platform_contact_reply_member_notification
after insert on public.platform_contact_replies
for each row execute function private.notify_member_contact_reply();
