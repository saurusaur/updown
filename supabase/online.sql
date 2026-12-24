-- ===========================================================================
-- 온라인 목욕탕 : 지금 접속한 사람, 위치, 채팅, 캐릭터 색, 금샘탕 일정
-- schema.sql 다음에 SQL Editor 에 통째로 붙여넣고 실행합니다.
-- 여러 번 실행해도 안전하고, 기존 글과 회원은 건드리지 않습니다.
--
-- 페이지가 보이는 동안 몇 초마다 fc_bath 하나만 부른다. 서버가 토큰으로 누구인지
-- 찾아 출석을 적고, 누가 어디에 있는지와 방금 한 말을 돌려준다.
-- 이름과 색은 서버가 정하고 위치도 서버가 들고 있어서 모든 사람에게 똑같이 보이고,
-- 남의 이름이나 노란색으로 들어올 수 없다.
-- ===========================================================================

-- 고를 수 있는 색. 노랑(owner)은 사장님 자리라 여기에 없다.
-- (페이지 쪽 Bath.COLORS 의 이름과 순서도 같이 맞춰주세요.)
create or replace function fc_colors()
returns text[] language sql immutable as $$
  select array['tomato','berry','plum','grape','navy','blue','sky','teal','green','brown','stone','white']
$$;

alter table fc_members add column if not exists color text;

-- 한 사람에 한 줄. 기기를 여러 대 켜도 캐릭터는 하나다.
-- a, b 는 방 안의 위치. a 는 오른쪽 아래로, b 는 왼쪽 아래로 커진다. (페이지 쪽 Bath 와 같은 자)
create table if not exists fc_bathers (
  member_id bigint       primary key references fc_members(id) on delete cascade,
  a         numeric(4,2) not null,
  b         numeric(4,2) not null,
  came_at   timestamptz  not null default now(),   -- 이번에 들어온 시각
  seen_at   timestamptz  not null default now()
);
create index if not exists fc_bathers_seen on fc_bathers (seen_at);
alter table fc_bathers enable row level security;
revoke all on fc_bathers from anon, authenticated;

-- 채팅. 캐릭터 위에 8초 떠 있다가 사라지고, 하루 지난 말은 다음 사람이 말할 때 지운다.
create table if not exists fc_chats (
  id         bigint generated always as identity primary key,
  member_id  bigint      not null references fc_members(id) on delete cascade,
  body       text        not null,
  created_at timestamptz not null default now()
);
create index if not exists fc_chats_at on fc_chats (created_at);
alter table fc_chats enable row level security;
revoke all on fc_chats from anon, authenticated;

-- 금샘탕 일정. 게시판 달력에 보인다.
create table if not exists fc_events (
  id         bigint generated always as identity primary key,
  day        date        not null,
  title      text        not null,
  updated_at timestamptz not null default now()
);
create index if not exists fc_events_day on fc_events (day);
alter table fc_events enable row level security;
revoke all on fc_events from anon, authenticated;
create or replace view v_events as
  select id, day, title, updated_at from fc_events where day > current_date - 400 order by day, id;

-- 일정 올리기와 고치기. p_id 가 없으면 새로 올린다. 운영자만.
create or replace function fc_admin_event(p_token uuid, p_id bigint, p_day date, p_title text)
returns bigint language plpgsql security definer
set search_path = public, extensions as $$
declare t text; k bigint;
begin
  perform fc_need_admin(p_token);
  t := btrim(regexp_replace(coalesce(p_title, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  if p_day is null or t = '' or char_length(t) > 40 then raise exception 'BAD_EVENT'; end if;
  if p_id is null then insert into fc_events (day, title) values (p_day, t) returning id into k;
  else update fc_events set day = p_day, title = t, updated_at = now() where id = p_id returning id into k; end if;
  if k is null then raise exception 'NOT_FOUND'; end if;
  return k;
end $$;

create or replace function fc_admin_event_del(p_token uuid, p_id bigint)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_admin(p_token);
  delete from fc_events where id = p_id;
end $$;

-- 사장님 본인 계정인가
create or replace function fc_is_owner(v fc_members)
returns boolean language sql stable as $$
  select v.is_admin and v.nick_key = fc_norm('강다운')
$$;

-- 화면에 보일 색. 사장님은 저장된 값과 상관없이 늘 노랑이고,
-- 아직 안 고른 사람은 번호에 따라 하나씩 돌아간다.
create or replace function fc_color_of(v fc_members)
returns text language sql stable as $$
  select case when fc_is_owner(v) then 'owner'
              when v.color = any (fc_colors()) then v.color
              else (fc_colors())[1 + (v.id % array_length(fc_colors(), 1))::int] end
$$;

-- 지금 있는 사람. 45초 안에 소식이 있었던 사람만, 차단된 사람은 빼고.
-- 시각과 토큰은 내보내지 않는다.
create or replace view v_bathers as
  select m.nick, m.nick_key, fc_color_of(m) as color, fc_is_owner(m) as is_owner, p.a, p.b
  from fc_bathers p join fc_members m on m.id = p.member_id
  where p.seen_at > now() - interval '45 seconds'
    and (m.banned_until is null or m.banned_until <= now())
  order by p.came_at, m.id;

-- 방 한 번 들여다보기. 토큰이 없으면 구경만 하고, 있으면 출석을 겸한다.
-- p_a, p_b 를 보내면 그 위치로 옮긴다. 안 보내면 있던 곳, 처음이면 탕이나 평상 근처.
-- p_rev 가 지금 모습과 같으면 짧게 rev 만 돌려줘서 전송량을 아낀다.
create or replace function fc_bath(
  p_token uuid default null, p_a real default null, p_b real default null, p_rev text default null)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare
  v fc_members; na numeric; nb numeric; k int;
  people json; chats json; r text; news bigint;
begin
  if p_token is not null then
    v := fc_auth(p_token);
    if p_a is not null and p_b is not null then
      -- 방 밖으로는 못 나간다
      na := round(least(greatest(p_a, 0.6), 12.9)::numeric, 2);
      nb := round(least(greatest(p_b, 0.5), 11.5)::numeric, 2);
    end if;
    k := 1 + floor(random() * 6)::int;
    insert into fc_bathers as p (member_id, a, b)
    values (v.id,
      coalesce(na, (array[3.4, 6.9, 6.8, 11.9, 8.9, 2.0])[k] + round((random() * 0.8 - 0.4)::numeric, 2)),
      coalesce(nb, (array[7.0, 5.6, 1.2,  6.0, 8.2, 11.0])[k] + round((random() * 0.8 - 0.4)::numeric, 2)))
    on conflict (member_id) do update
       set a = coalesce(na, p.a), b = coalesce(nb, p.b), seen_at = now(),
           came_at = case when p.seen_at > now() - interval '45 seconds' then p.came_at else now() end
     where na is not null or p.seen_at < now() - interval '10 seconds';   -- 가만히 있으면 10초에 한 번만 적는다
  end if;

  -- 게시판에 마지막으로 뭔가 올라온 때. 바뀌면 페이지가 공지, 질문, 일정을 다시 받아온다
  select extract(epoch from greatest((select max(updated_at) from fc_notices), (select max(updated_at) from fc_events),
         (select max(greatest(created_at, answered_at)) from fc_questions)))::bigint into news;
  select coalesce(json_agg(o), '[]'::json) into people from v_bathers o;
  select coalesce(json_agg(json_build_object('id', c.id, 'nick_key', m.nick_key, 'body', c.body,
           'age', round(extract(epoch from now() - c.created_at) * 1000)) order by c.id), '[]'::json),
         md5(people::text || coalesce(news, 0) || '/' || coalesce(string_agg(c.id::text, ',' order by c.id), ''))
    into chats, r
    from fc_chats c join fc_members m on m.id = c.member_id
   where c.created_at > now() - interval '8 seconds'
     and (m.banned_until is null or m.banned_until <= now());
  if r = p_rev then return json_build_object('rev', r); end if;
  return json_build_object('rev', r, 'online', people, 'chats', chats, 'news', news);
end $$;

-- 한마디. 인사를 마친 사람만, 서른 자까지, 1초에 한 번, 30초에 열 번까지.
create or replace function fc_say(p_token uuid, p_body text)
returns bigint language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; b text; new_id bigint;
begin
  v := fc_auth(p_token);
  if v.greeted_at is null then raise exception 'NEED_GREET'; end if;
  b := btrim(regexp_replace(coalesce(p_body, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  if b = '' then raise exception 'CHAT_EMPTY'; end if;
  if char_length(b) > 30 then raise exception 'CHAT_LONG'; end if;
  perform pg_advisory_xact_lock(hashtext('fc_say'), v.id::int);
  if exists (select 1 from fc_chats where member_id = v.id and created_at > now() - interval '1 second')
     or (select count(*) from fc_chats where member_id = v.id and created_at > now() - interval '30 seconds') >= 10
  then raise exception 'CHAT_FAST'; end if;
  delete from fc_chats where created_at < now() - interval '1 day';
  insert into fc_chats (member_id, body) values (v.id, b) returning id into new_id;
  return new_id;
end $$;

-- 나가기. 마지막 자리는 남겨둔다.
create or replace function fc_leave(p_token uuid)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  update fc_bathers p set seen_at = now() - interval '1 day'
    from fc_members m where m.token = p_token and p.member_id = m.id;
end $$;

-- 색 고르기. 화면에서 노랑을 못 누르게 하는 것과 별개로 서버에서도 막는다.
create or replace function fc_set_color(p_token uuid, p_color text)
returns text language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_auth(p_token);
  if fc_is_owner(v) then raise exception 'OWNER_COLOR'; end if;
  if p_color is null or not (p_color = any (fc_colors())) then raise exception 'BAD_COLOR'; end if;
  update fc_members set color = p_color where id = v.id;
  return p_color;
end $$;

-- 뷰 안에서 부르는 함수는 보는 사람에게도 실행 권한이 있어야 한다. 읽는 표가 없어 열어둬도 된다.
grant execute on function fc_is_owner(fc_members), fc_color_of(fc_members), fc_colors() to anon, authenticated;
grant select on v_bathers, v_events to anon, authenticated;
grant execute on function fc_admin_event(uuid,bigint,date,text) to anon, authenticated;
grant execute on function fc_admin_event_del(uuid,bigint) to anon, authenticated;
grant execute on function fc_bath(uuid,real,real,text) to anon, authenticated;
grant execute on function fc_say(uuid,text) to anon, authenticated;
grant execute on function fc_leave(uuid) to anon, authenticated;
grant execute on function fc_set_color(uuid,text) to anon, authenticated;
notify pgrst, 'reload schema';
