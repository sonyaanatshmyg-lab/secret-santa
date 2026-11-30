-- Тайный Санта: схема базы для Supabase.
-- Таблицы закрыты (RLS без политик): напрямую их читать нельзя.
-- Сайт работает только через функции ниже, и каждая отдаёт ровно то, что положено по токену.

create table if not exists public.santa_groups (
  id          uuid primary key default gen_random_uuid(),
  admin_token text not null default replace(gen_random_uuid()::text, '-', ''),
  name        text not null check (char_length(name) between 1 and 80),
  budget      text check (char_length(budget) <= 40),
  event_date  date,
  note        text check (char_length(note) <= 300),
  ask_size    boolean not null default true,
  created_at  timestamptz not null default now()
);

create table if not exists public.santa_people (
  id           uuid primary key default gen_random_uuid(),
  group_id     uuid not null references public.santa_groups(id) on delete cascade,
  token        text not null unique default replace(gen_random_uuid()::text, '-', ''),
  name         text not null check (char_length(name) between 1 and 60),
  position     int  not null,
  recipient_id uuid references public.santa_people(id),
  size         text check (char_length(size) <= 30),
  wishes       text check (char_length(wishes) <= 600),
  sent         boolean not null default false,
  updated_at   timestamptz not null default now()
);
create index if not exists santa_people_group_idx on public.santa_people(group_id);

alter table public.santa_groups enable row level security;
alter table public.santa_people enable row level security;
revoke all on public.santa_groups from anon, authenticated;
revoke all on public.santa_people from anon, authenticated;

-- Создать группу. p_people: [{"name": "...", "to": <индекс подопечного>}, ...]
create or replace function public.santa_create_group(
  p_name text, p_budget text, p_date date, p_note text, p_ask_size boolean, p_people jsonb
) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  g public.santa_groups;
  n int := jsonb_array_length(p_people);
  i int;
  ids uuid[] := array[]::uuid[];
  used int[] := array[]::int[];
  t int;
  pid uuid;
begin
  if n < 3 or n > 40 then raise exception 'people count must be 3..40'; end if;
  -- проверка: каждый дарит ровно одному, получает ровно один, никто не дарит себе
  for i in 0..n-1 loop
    t := (p_people->i->>'to')::int;
    if t is null or t < 0 or t >= n or t = i or t = any(used) then
      raise exception 'invalid assignment';
    end if;
    used := used || t;
  end loop;

  insert into public.santa_groups(name, budget, event_date, note, ask_size)
  values (trim(p_name), nullif(trim(p_budget), ''), p_date, nullif(trim(p_note), ''), coalesce(p_ask_size, true))
  returning * into g;

  for i in 0..n-1 loop
    insert into public.santa_people(group_id, name, position)
    values (g.id, trim(p_people->i->>'name'), i) returning id into pid;
    ids := ids || pid;
  end loop;
  for i in 0..n-1 loop
    update public.santa_people set recipient_id = ids[(p_people->i->>'to')::int + 1] where id = ids[i+1];
  end loop;

  return jsonb_build_object('group_id', g.id, 'admin_token', g.admin_token);
end $$;

-- Страница организатора: ссылки, отметки, кто вписал размер. Пар здесь нет.
create or replace function public.santa_admin(p_group uuid, p_admin text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare g public.santa_groups;
begin
  select * into g from public.santa_groups where id = p_group and admin_token = p_admin;
  if not found then return null; end if;
  return jsonb_build_object(
    'name', g.name, 'budget', g.budget, 'date', g.event_date, 'note', g.note, 'ask_size', g.ask_size,
    'people', (select coalesce(jsonb_agg(jsonb_build_object(
        'name', p.name, 'token', p.token, 'sent', p.sent, 'ready', p.wishes is not null
      ) order by p.position), '[]'::jsonb)
      from public.santa_people p where p.group_id = g.id)
  );
end $$;

create or replace function public.santa_set_sent(p_group uuid, p_admin text, p_token text, p_sent boolean)
returns boolean
language sql security definer set search_path = public as $$
  update public.santa_people p set sent = p_sent
  from public.santa_groups g
  where g.id = p_group and g.admin_token = p_admin and p.group_id = g.id and p.token = p_token
  returning true;
$$;

-- Страница участника. Подопечный виден только после того, как участник написал о себе и пожелания.
create or replace function public.santa_me(p_token text)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare me public.santa_people; g public.santa_groups; r public.santa_people;
begin
  select * into me from public.santa_people where token = p_token;
  if not found then return null; end if;
  select * into g from public.santa_groups where id = me.group_id;
  select * into r from public.santa_people where id = me.recipient_id;
  return jsonb_build_object(
    'group', jsonb_build_object('name', g.name, 'budget', g.budget, 'date', g.event_date, 'note', g.note, 'ask_size', g.ask_size),
    'me', jsonb_build_object('name', me.name, 'size', me.size, 'wishes', me.wishes),
    'recipient', case when me.wishes is not null or not g.ask_size
      then jsonb_build_object('name', r.name, 'size', r.size, 'wishes', r.wishes)
      else null end
  );
end $$;

create or replace function public.santa_save_me(p_token text, p_size text, p_wishes text)
returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  if char_length(coalesce(trim(p_wishes), '')) < 3 then raise exception 'wishes required'; end if;
  update public.santa_people
     set size = nullif(left(trim(coalesce(p_size, '')), 30), ''), wishes = left(trim(p_wishes), 600), updated_at = now()
   where token = p_token;
  if not found then return null; end if;
  return public.santa_me(p_token);
end $$;

revoke all on function public.santa_create_group(text, text, date, text, boolean, jsonb) from public;
revoke all on function public.santa_admin(uuid, text) from public;
revoke all on function public.santa_set_sent(uuid, text, text, boolean) from public;
revoke all on function public.santa_me(text) from public;
revoke all on function public.santa_save_me(text, text, text) from public;
grant execute on function public.santa_create_group(text, text, date, text, boolean, jsonb) to anon, authenticated;
grant execute on function public.santa_admin(uuid, text) to anon, authenticated;
grant execute on function public.santa_set_sent(uuid, text, text, boolean) to anon, authenticated;
grant execute on function public.santa_me(text) to anon, authenticated;
grant execute on function public.santa_save_me(text, text, text) to anon, authenticated;
