-- ===========================================================================
-- 온라인 목욕탕 : 지금 접속한 사람, 위치, 채팅, 캐릭터 색, 게시판(공지, 일정, 고정, 이용 수칙)
-- schema.sql 다음에 SQL Editor 에 통째로 붙여넣고 실행합니다.
-- 여러 번 실행해도 안전하고, 기존 글과 회원은 건드리지 않습니다.
-- 다시 실행한 뒤에는 mail-sender.sql 도 한 번 더 실행합니다(운영자 종이 메일 알림을 잊지 않게).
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
-- 체온. heat_at 때의 값이고, 그 뒤로 얼마나 변했는지는 지금 자리와 지난 시간으로 셈한다. 1 이면 새빨갛고 -1 이면 새파랗다.
alter table fc_bathers add column if not exists heat double precision not null default 0;
alter table fc_bathers add column if not exists heat_at timestamptz not null default now();
-- 다른 창을 보는 중인가. 매니저님만 다른 창을 봐도 방에 남고, 눈 감은 모습으로 보인다
alter table fc_bathers add column if not exists away boolean not null default false;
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
alter table fc_events add column if not exists body text not null default '';
create or replace view v_events as
  select id, day, title, updated_at, body from fc_events where day > current_date - 400 order by day, id;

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
  perform fc_board_touch();
end $$;

-- 게시판 관리 -------------------------------------------------------------
-- 공지, 일정, Q&A 고정, 탕 이용 수칙. 사장님과 범쨩만 고친다. 다른 운영자는 안 된다.
create or replace function fc_need_keeper(p_token uuid)
returns fc_members language plpgsql stable security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_need_admin(p_token);
  if v.nick_key <> fc_norm('매니저') and v.nick_key <> fc_norm('범쨩') then raise exception 'NOT_KEEPER'; end if;
  return v;
end $$;

create table if not exists fc_board (
  id         bigint generated always as identity primary key,
  title      text        not null,
  body       text        not null default '',
  day        date,                                  -- 적으면 달력에도 보인다
  pinned_at  timestamptz,                           -- 비어 있으면 고정 아님
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table fc_board add column if not exists hidden_at timestamptz;   -- 적혀 있으면 숨긴 공지. v_board 에 안 나온다
alter table fc_board enable row level security;
revoke all on fc_board from anon, authenticated;

-- 탕 이용 수칙은 한 줄짜리 표. touched_at 은 게시판이 마지막으로 바뀐 때 (지우기와 고정 포함)
create table if not exists fc_rules (
  id         int primary key default 1 check (id = 1),
  body       text        not null default '',
  updated_at timestamptz,
  touched_at timestamptz not null default now()
);
insert into fc_rules (id) values (1) on conflict do nothing;
alter table fc_rules enable row level security;
revoke all on fc_rules from anon, authenticated;

alter table fc_questions add column if not exists pinned_at timestamptz;

-- 휴무일. 매주 쉬는 요일은 fc_rules 에, 하루만 다른 날은 fc_closed 에 둔다.
alter table fc_rules add column if not exists closed_dows int[] not null default '{3}';
create table if not exists fc_closed (
  day    date    primary key,
  closed boolean not null
);
alter table fc_closed enable row level security;
revoke all on fc_closed from anon, authenticated;
-- 매주 쉬는 요일이 언제부터 무엇이었는지. 바꾸면 그날(한국 날짜)부터만 바뀌고 지난 날짜는 그대로다.
create table if not exists fc_closed_weeks (
  from_day date  primary key,
  dows     int[] not null
);
alter table fc_closed_weeks enable row level security;
revoke all on fc_closed_weeks from anon, authenticated;
insert into fc_closed_weeks select '2000-01-01', closed_dows from fc_rules where id = 1 on conflict do nothing;

create or replace view v_board as
  select 'notice'::text as kind, id, title, body, day, pinned_at, created_at, updated_at from fc_board where hidden_at is null
  union all
  select 'question', id, null, null, null, pinned_at, null, null from fc_questions where pinned_at is not null and not hidden
  union all
  select 'rules', id, null, body, null, null, null, updated_at from fc_rules where body <> ''
  union all
  select 'closed_week', id, null, array_to_string(closed_dows, ','), null, null, null, null from fc_rules
  union all
  select case when closed then 'closed_day' else 'open_day' end, day - date '2000-01-01', null, null, day, null, null, null
    from fc_closed where day > current_date - 400
  union all
  select 'closed_from', from_day - date '2000-01-01', null, array_to_string(dows, ','), from_day, null, null, null from fc_closed_weeks;

create or replace function fc_board_touch()
returns void language sql security definer
set search_path = public, extensions as $$
  update fc_rules set touched_at = clock_timestamp() where id = 1
$$;

-- 공지와 일정이 같은 서식을 쓴다. p_kind 는 notice 나 event. p_id 가 없으면 새로 올린다.
create or replace function fc_board_save(
  p_token uuid, p_kind text, p_id bigint, p_title text, p_body text, p_day date, p_pin boolean)
returns bigint language plpgsql security definer
set search_path = public, extensions as $$
declare t text; b text; k bigint;
begin
  perform fc_need_keeper(p_token);
  t := btrim(regexp_replace(coalesce(p_title, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  b := btrim(replace(coalesce(p_body, ''), chr(13), ''), E' \n\t');
  if t = '' or char_length(t) > 40 then raise exception 'BOARD_TITLE'; end if;
  if char_length(b) > 1000 then raise exception 'BOARD_LONG'; end if;
  if p_kind = 'event' then
    if p_day is null then raise exception 'BOARD_DAY'; end if;
    if p_id is null then insert into fc_events (day, title, body) values (p_day, t, b) returning id into k;
    else update fc_events set day = p_day, title = t, body = b, updated_at = now() where id = p_id returning id into k; end if;
  elsif p_kind = 'notice' then
    if p_id is null then
      insert into fc_board (title, body, day, pinned_at)
      values (t, b, p_day, case when p_pin then now() end) returning id into k;
    else
      update fc_board set title = t, body = b, day = p_day, updated_at = now(),
             pinned_at = case when p_pin then coalesce(pinned_at, now()) end
       where id = p_id returning id into k;
    end if;
  else raise exception 'BAD_KIND'; end if;
  if k is null then raise exception 'NOT_FOUND'; end if;
  perform fc_board_touch();
  return k;
end $$;

create or replace function fc_board_drop(p_token uuid, p_kind text, p_id bigint)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  if p_kind = 'event' then delete from fc_events where id = p_id;
  elsif p_kind = 'notice' then update fc_board set hidden_at = coalesce(hidden_at, now()) where id = p_id;   -- 공지는 지우지 않고 숨긴다
  else raise exception 'BAD_KIND'; end if;
  perform fc_board_touch();
end $$;

-- 공지 숨기기와 다시 보이기. 숨긴 글은 관리하는 사람만 fc_board_hidden 으로 받는다
create or replace function fc_board_hide(p_token uuid, p_id bigint, p_hide boolean)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  update fc_board set hidden_at = case when p_hide then coalesce(hidden_at, now()) end where id = p_id;
  if not found then raise exception 'NOT_FOUND'; end if;
  perform fc_board_touch();
end $$;

create or replace function fc_board_hidden(p_token uuid)
returns json language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  return (select coalesce(json_agg(b order by b.created_at desc), '[]') from fc_board b where hidden_at is not null);
end $$;

-- 고정하기와 풀기. 공지(notice)와 Q&A(question)
create or replace function fc_board_pin(p_token uuid, p_kind text, p_id bigint, p_on boolean)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  if p_kind = 'notice' then update fc_board set pinned_at = case when p_on then now() end where id = p_id;
  elsif p_kind = 'question' then update fc_questions set pinned_at = case when p_on then now() end where id = p_id;
  else raise exception 'BAD_KIND'; end if;
  if not found then raise exception 'NOT_FOUND'; end if;
  perform fc_board_touch();
end $$;

create or replace function fc_board_rules(p_token uuid, p_body text)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare b text;
begin
  perform fc_need_keeper(p_token);
  b := btrim(replace(coalesce(p_body, ''), chr(13), ''), E' \n\t');
  if char_length(b) > 2000 then raise exception 'RULES_LONG'; end if;
  update fc_rules set body = b, updated_at = now(), touched_at = clock_timestamp() where id = 1;
end $$;

-- 매주 쉬는 요일. 0 이 일요일, 6 이 토요일
create or replace function fc_closed_week(p_token uuid, p_dows int[])
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  if exists (select 1 from unnest(p_dows) d where d is null or d not between 0 and 6) then raise exception 'BAD_DOW'; end if;
  update fc_rules set closed_dows = array(select distinct d from unnest(coalesce(p_dows, '{}')) d order by d) where id = 1;
  insert into fc_closed_weeks select (now() at time zone 'Asia/Seoul')::date, closed_dows from fc_rules where id = 1
    on conflict (from_day) do update set dows = excluded.dows;
  perform fc_board_touch();
end $$;
-- 하루만 다르게. true 는 쉬는 날, false 는 여는 날, 비우면 요일대로
create or replace function fc_closed_day(p_token uuid, p_day date, p_closed boolean)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_keeper(p_token);
  if p_day is null then raise exception 'BOARD_DAY'; end if;
  if p_closed is null then delete from fc_closed where day = p_day;
  else insert into fc_closed values (p_day, p_closed) on conflict (day) do update set closed = excluded.closed; end if;
  perform fc_board_touch();
end $$;

revoke all on function fc_need_keeper(uuid), fc_board_touch() from anon, authenticated, public;

-- 사장님 본인 계정인가
create or replace function fc_is_owner(v fc_members)
returns boolean language sql stable as $$
  select v.is_admin and v.nick_key = fc_norm('매니저')
$$;

-- 화면에 보일 색. 사장님은 저장된 값과 상관없이 늘 노랑이고,
-- 아직 안 고른 사람은 번호에 따라 하나씩 돌아간다.
create or replace function fc_color_of(v fc_members)
returns text language sql stable as $$
  select case when fc_is_owner(v) then 'owner'
              when v.color = any (fc_colors()) then v.color
              else (fc_colors())[1 + (v.id % array_length(fc_colors(), 1))::int] end
$$;

-- 끝까지 변하는 데 걸리는 초: 고온탕, 온탕, 냉탕, 사우나, 다른 자리에서 원래 색으로 돌아오는 시간,
-- 그리고 반대쪽 물에 들어갔을 때 원래 색까지 오는 시간.
-- 페이지도 이 숫자를 받아서 센다. 빠르기를 바꿀 때는 여기 숫자만 고쳐서 이 함수 하나만 다시 만들면 된다.
create or replace function fc_heat_secs()
returns int[] language sql immutable as $$ select array[5, 5, 5, 5, 8, 5] $$;
-- 그 자리에서 1초에 변하는 체온. 탕 자리는 페이지 쪽 Bath 의 TUBS 와 같아야 한다.
create or replace function fc_heat_rate(a numeric, b numeric)
returns double precision language sql stable as $$
  select case
    when a > 2.1 and a < 4.95 and b > 4.5  and b < 9.8  then  1.0 / s[1]
    when a > 5.4 and a < 8.4  and b > 3.95 and b < 7.1  then  1.0 / s[2]
    when a > 5.1 and a < 9.0  and b < 2.35              then -1.0 / s[3]
    when a < 4.75 and b < 3.3                           then  1.0 / s[4]
    else 0 end::double precision
  from (select fc_heat_secs() as s) q
$$;
-- s 초 뒤의 체온. 다른 자리에서는 0 으로 돌아온다. 반대쪽 물이면 먼저 빠르게 0 까지 온 다음 그 물대로 변한다.
create or replace function fc_warm(h double precision, g double precision, s double precision)
returns double precision language sql stable as $$
  select case
    when g = 0 then sign(h) * greatest(0, abs(h) - s / (fc_heat_secs())[5])
    when h * g < 0 and s < abs(h) * (fc_heat_secs())[6] then h + sign(g) * s / (fc_heat_secs())[6]
    when h * g < 0 then greatest(-1, least(1, g * (s - abs(h) * (fc_heat_secs())[6])))
    else greatest(-1, least(1, h + g * s)) end
$$;

-- 채팅 신고와 채팅 관리 ----------------------------------------------------
-- 남의 캐릭터를 눌러 신고한다. 서로 다른 두 명이 10분 안에 같은 사람을 신고하면 그 사람은 10분 동안 채팅을 쉰다.
-- 셈은 서버가 하고, 누가 신고했는지는 운영자만 본다.
alter table fc_chats add column if not exists hidden_at timestamptz;   -- 운영자가 가린 말. 하루가 지나면 다른 말처럼 지워진다
create table if not exists fc_mutes (
  member_id bigint primary key references fc_members(id) on delete cascade,
  at        timestamptz not null,   -- 쉬기 시작했거나 풀린 때. 이 뒤에 들어온 신고부터 다시 센다
  until     timestamptz not null
);
create table if not exists fc_chat_reports (
  id          bigint generated always as identity primary key,
  reporter_id bigint      not null references fc_members(id) on delete cascade,
  target_id   bigint      not null references fc_members(id) on delete cascade,
  lines       json        not null default '[]',   -- 신고한 때 그 사람이 마지막으로 한 말 다섯 줄
  created_at  timestamptz not null default now()
);
alter table fc_chat_reports add column if not exists reason text not null default '';   -- 고른 까닭과 한 줄. 운영자만 본다
create index if not exists fc_chat_reports_target on fc_chat_reports (target_id, created_at);
create index if not exists fc_chat_reports_reporter on fc_chat_reports (reporter_id, created_at);
alter table fc_mutes enable row level security;
alter table fc_chat_reports enable row level security;
revoke all on fc_mutes, fc_chat_reports from anon, authenticated;

drop function if exists fc_chat_report(uuid, text);   -- 까닭을 안 받던 것
create or replace function fc_chat_report(p_token uuid, p_key text, p_why text default null)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; o fc_members; since timestamptz; w text;
begin
  v := fc_auth(p_token);
  if v.greeted_at is null then raise exception 'NEED_GREET'; end if;
  select * into o from fc_members where nick_key = p_key;
  if o.id is null or not exists (select 1 from fc_bathers where member_id = o.id and seen_at > now() - interval '10 minutes')
     and not exists (select 1 from fc_chats where member_id = o.id and created_at > now() - interval '10 minutes')
  then raise exception 'REPORT_GONE'; end if;
  if o.id = v.id then raise exception 'NOT_YOURSELF'; end if;
  if o.is_admin then raise exception 'REPORT_ADMIN'; end if;
  w := btrim(regexp_replace(coalesce(p_why, ''), '[[:space:][:cntrl:]]+', ' ', 'g'));
  if w = '기타' then raise exception 'REPORT_WHY'; end if;   -- 기타면 한 줄을 적어야 한다
  if char_length(w) > 70 then raise exception 'REPORT_LONG'; end if;
  -- 둘이 동시에 눌러도 한 명씩 센다
  perform pg_advisory_xact_lock(hashtext('fc_chat_reporter'), v.id::int);
  perform pg_advisory_xact_lock(hashtext('fc_chat_target'), o.id::int);
  if exists (select 1 from fc_chat_reports where reporter_id = v.id and target_id = o.id
                and created_at > clock_timestamp() - interval '10 minutes') then raise exception 'REPORT_AGAIN'; end if;
  if (select count(*) from fc_chat_reports where reporter_id = v.id and created_at > clock_timestamp() - interval '1 hour') >= 5
  then raise exception 'REPORT_MANY'; end if;
  insert into fc_chat_reports (reporter_id, target_id, reason, lines, created_at)
  values (v.id, o.id, w, (select coalesce(json_agg(json_build_object('body', q.body,
            'at', (extract(epoch from q.created_at) * 1000)::bigint) order by q.id), '[]'::json)
          from (select id, body, created_at from fc_chats where member_id = o.id order by id desc limit 5) q), clock_timestamp());
  -- 이미 쉬는 중이면 적어두기만 한다
  if exists (select 1 from fc_mutes where member_id = o.id and until > clock_timestamp()) then return; end if;
  select at into since from fc_mutes where member_id = o.id;
  if (select count(distinct reporter_id) from fc_chat_reports where target_id = o.id
         and created_at > greatest(clock_timestamp() - interval '10 minutes', coalesce(since, '-infinity'))) >= 2 then
    insert into fc_mutes values (o.id, clock_timestamp(), clock_timestamp() + interval '10 minutes')
    on conflict (member_id) do update set at = excluded.at, until = excluded.until;
  end if;
end $$;

-- 채팅 관리는 매니저, 빵야씨, 범쨩만
create or replace function fc_need_chat_admin(p_token uuid)
returns fc_members language plpgsql stable security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_need_admin(p_token);
  if not v.nick_key = any (array[fc_norm('매니저'), fc_norm('빵야씨'), fc_norm('범쨩')]) then raise exception 'NOT_ADMIN'; end if;
  return v;
end $$;

-- 하루치 채팅과 지금 쉬는 사람
create or replace function fc_chat_log(p_token uuid)
returns json language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_chat_admin(p_token);
  delete from fc_chats where created_at < now() - interval '1 day';
  return json_build_object(
    'lines', (select coalesce(json_agg(q order by q.id desc), '[]'::json) from (
       select c.id, c.body, (extract(epoch from c.created_at) * 1000)::bigint as at, c.hidden_at is not null as hidden,
              m.id as member_id, m.nick, m.is_admin, coalesce(m.banned_until > now(), false) as banned,
              exists (select 1 from fc_chat_reports t where t.target_id = m.id and t.created_at > now() - interval '1 day') as reported
         from fc_chats c join fc_members m on m.id = c.member_id
        where c.created_at > now() - interval '1 day' order by c.id desc limit 500) q),
    'mutes', (select coalesce(json_agg(json_build_object('member_id', m.id, 'nick', m.nick,
                'left', ceil(extract(epoch from u.until - now()) * 1000)::bigint) order by u.until), '[]'::json)
         from fc_mutes u join fc_members m on m.id = u.member_id where u.until > now()));
end $$;

create or replace function fc_chat_hide(p_token uuid, p_id bigint, p_hide boolean)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_chat_admin(p_token);
  update fc_chats set hidden_at = case when p_hide then coalesce(hidden_at, now()) end where id = p_id;
  if not found then raise exception 'CHAT_GONE'; end if;
end $$;

create or replace function fc_chat_unmute(p_token uuid, p_member_id bigint)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_chat_admin(p_token);
  update fc_mutes set at = clock_timestamp(), until = clock_timestamp() where member_id = p_member_id and until > now();
end $$;

-- 신고함에 같이 보여줄 채팅 신고. 30일이 지난 것은 지운다
create or replace function fc_chat_reported(p_token uuid)
returns json language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_chat_admin(p_token);
  delete from fc_chat_reports where created_at < now() - interval '30 days';
  return (select coalesce(json_agg(json_build_object('id', t.id, 'chat', true, 'createdAt', t.created_at, 'nick', r.nick,
      'authorId', o.id, 'authorNick', o.nick, 'reason', t.reason, 'lines', t.lines,
      'authorBannedUntil', case when o.banned_until > now() then o.banned_until end,
      'authorWarnings', (select count(*) from fc_warnings w where w.member_id = o.id),
      'mutedLeft', (select ceil(extract(epoch from u.until - now()) * 1000)::bigint from fc_mutes u where u.member_id = o.id and u.until > now()))
      order by t.created_at desc), '[]'::json)
    from fc_chat_reports t join fc_members r on r.id = t.reporter_id join fc_members o on o.id = t.target_id);
end $$;

create or replace function fc_chat_report_done(p_token uuid, p_id bigint)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  perform fc_need_chat_admin(p_token);
  delete from fc_chat_reports where id = p_id;
end $$;
revoke all on function fc_need_chat_admin(uuid) from anon, authenticated, public;

-- 따라다니기 ----------------------------------------------------------------
-- 남의 캐릭터를 눌러 따라다닌다. 앞사람이 자리를 옮기면 서버가 뒷사람들 자리도 그 곁으로 같이 옮겨서, 모두 같은 줄을 본다.
-- 다른 곳을 누르면 그만두고, 앞사람이 나가면 끝난다. 해산하면 내 뒤의 줄이 다 풀린다.
alter table fc_bathers add column if not exists follow_id bigint references fc_members(id) on delete set null;
alter table fc_bathers add column if not exists follow_at timestamptz;
-- 지금 방에 있는 사람
create or replace function fc_here()
returns setof fc_bathers language sql stable as $$
  select p.* from fc_bathers p join fc_members m on m.id = p.member_id
   where p.seen_at > now() - interval '45 seconds' and (m.banned_until is null or m.banned_until <= now())
$$;
-- 내 뒤에 선 사람들. 나를 따라오는 사람과 그 뒤를 따라오는 사람까지, 따라온 순서대로
create or replace function fc_line(p_id bigint)
returns bigint[] language sql stable as $$
  with recursive l as (
    select h.member_id, h.follow_at from fc_here() h where h.follow_id = p_id
    union select h.member_id, h.follow_at from fc_here() h join l on h.follow_id = l.member_id)
  select coalesce(array_agg(member_id order by follow_at, member_id), '{}') from l where member_id <> p_id
$$;
-- 따라온 사람이 멈출 수 있는 자리. 페이지 쪽 Bath 의 방 모양에서 골랐다
create or replace function fc_seats()
returns table (a float8, b float8) language sql immutable as $$
  select * from unnest(
    array[0.75,1,1,1,1,1,1,1,1,1,1,1.56,1.6,1.7,1.7,1.7,1.7,1.7,1.7,1.7,1.7,1.7,1.8,1.8,2.3,2.38,2.4,2.4,2.4,2.6,2.75,2.82,2.82,2.82,2.82,2.82,3,3,3,3.1,3.19,3.2,3.4,3.6,3.7,3.8,3.8,3.9,4,4.2,4.2,4.23,4.23,4.23,4.23,4.23,4.4,4.5,4.6,4.6,5,5,5,5,5,5.1,5.1,5.1,5.1,5.2,5.2,5.3,5.7,5.78,5.78,5.8,5.9,6,6.1,6.1,6.1,6.3,6.4,6.5,6.5,6.5,6.63,6.63,6.9,6.9,6.9,6.9,7.1,7.1,7.2,7.3,7.47,7.47,7.7,7.7,7.7,7.7,7.8,7.8,7.8,7.8,7.8,8.2,8.2,8.2,8.32,8.32,8.4,8.5,8.5,8.5,8.5,8.6,8.6,8.7,8.8,8.9,9,9.1,9.1,9.4,9.4,9.5,9.7,9.8,10.2,10.6,10.6,10.6,10.6,10.6,10.6,10.6,10.6,10.6,10.6,10.6,11,11.3,11.3,11.3,11.3,11.3,11.4,11.5,11.5,11.5,11.5,11.5,11.6,11.7,12,12,12,12.1,12.2,12.2,12.3,12.4,12.4,12.4,12.4,12.4,12.7,12.8,12.8,12.9,12.9]::float8[],
    array[0.55,3.7,4.5,5.3,6.1,6.9,7.7,8.5,9.3,10.1,10.9,0.55,11.5,4.1,4.9,5.7,6.5,7.3,8.1,8.9,9.7,10.5,1.4,2.2,11.1,0.55,3.7,4.5,10.1,1.4,2.35,5.22,6.18,7.15,8.12,9.08,3.1,10.7,11.5,4.1,0.55,9.9,1.4,2.2,11.1,3.7,4.5,10.3,0.55,1.4,2.8,5.22,6.18,7.15,8.12,9.08,11.5,4.1,9.9,10.7,4.8,5.6,6.4,7.4,8.3,1.1,2.1,2.9,9.1,3.7,11.3,10.3,7.8,0.68,1.67,8.6,10.9,3.12,4.65,5.53,6.4,7.2,3.9,2.5,8,11.5,0.68,1.67,4.65,5.53,6.4,9.7,7.2,10.9,8.4,3.12,0.68,1.67,4.65,5.53,6.4,11.5,2.4,3.8,7.6,9,10.4,3.1,8.3,9.7,0.68,1.67,11,4.2,5,5.8,6.6,7.4,9,2.4,10.3,3.5,8.1,0.5,1.3,2.8,8.8,2,3.6,8,8.7,0.5,2.5,3.9,4.7,5.5,6.3,7.1,7.9,9.4,10.2,11,8.6,0.9,1.7,9.8,10.6,11.4,2.5,3.3,4.6,5.47,6.33,7.2,8,9,0.5,1.3,10.2,2.1,2.9,3.7,8.4,4.6,5.47,6.33,7.2,9.4,0.9,1.7,10.1,2.5,3.3]::float8[])
$$;
-- p_ids 를 순서대로 p_lead 곁의 빈 자리에 세운다. 같은 물이 먼저고, 다 찼으면 가까운 다른 데로 간다
create or replace function fc_gather(p_lead bigint, p_ids bigint[])
returns void language plpgsql as $$
declare l fc_bathers; g float8; ta float8[]; tb float8[]; x bigint; sa float8; sb float8;
begin
  select * into l from fc_bathers where member_id = p_lead;
  g := fc_heat_rate(l.a, l.b);
  select array_agg(h.a::float8), array_agg(h.b::float8) into ta, tb from fc_here() h where h.member_id <> all (p_ids);
  foreach x in array p_ids loop
    select q.a, q.b into sa, sb
      from fc_seats() q, lateral (select min(sqrt((t.a - q.a) ^ 2 + (t.b - q.b) ^ 2)) as d from unnest(ta, tb) t(a, b)) n
     order by coalesce(n.d < 0.7, false), fc_heat_rate(q.a::numeric, q.b::numeric) is distinct from g, coalesce(n.d < 1.1, false),
              (q.a - l.a) ^ 2 + (q.b - l.b) ^ 2, q.a, q.b
     limit 1;
    update fc_bathers p set a = sa, b = sb, heat_at = now(),
           heat = fc_warm(p.heat, fc_heat_rate(p.a, p.b), extract(epoch from now() - p.heat_at)::float8)
     where p.member_id = x;
    ta := ta || sa; tb := tb || sb;
  end loop;
end $$;
revoke all on function fc_here(), fc_line(bigint), fc_seats(), fc_gather(bigint, bigint[]) from public, anon, authenticated;

-- 지금 있는 사람. 45초 안에 소식이 있었던 사람만, 차단된 사람은 빼고.
-- 토큰은 내보내지 않는다. follow 는 따라가는 사람, follow_no 는 줄 선 순서.
create or replace view v_bathers as
  select m.nick, m.nick_key, fc_color_of(m) as color, fc_is_owner(m) as is_owner, p.a, p.b,
         round(p.heat::numeric, 3) as heat, (extract(epoch from p.heat_at) * 1000)::bigint as heat_at,
         1 as pace, fc_heat_secs() as secs,   -- pace 는 예전 페이지가 보던 것. 지금은 secs 를 본다
         w.nick_key as follow, case when w.id is not null then rank() over (order by p.follow_at, m.id) end as follow_no,
         p.away
  from fc_bathers p join fc_members m on m.id = p.member_id
  left join fc_bathers q on q.member_id = p.follow_id and q.seen_at > now() - interval '45 seconds'
  left join fc_members w on w.id = q.member_id and (w.banned_until is null or w.banned_until <= now())
  where p.seen_at > now() - interval '45 seconds'
    and (m.banned_until is null or m.banned_until <= now())
  order by p.came_at, m.id;

-- 따라가기. p_key 가 비면 그만 따라간다.
create or replace function fc_follow(p_token uuid, p_key text)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; me fc_bathers; t bigint;
begin
  v := fc_auth(p_token);
  perform pg_advisory_xact_lock(hashtext('fc_follow'));
  if p_key is null then update fc_bathers set follow_id = null where member_id = v.id; return; end if;
  select * into me from fc_here() where member_id = v.id;
  if me.member_id is null then raise exception 'FOLLOW_OUT'; end if;
  select h.member_id into t from fc_here() h join fc_members m on m.id = h.member_id where m.nick_key = p_key;
  if t is null or t = v.id then raise exception 'FOLLOW_GONE'; end if;
  if t = me.follow_id then return; end if;
  if t = any (fc_line(v.id)) then raise exception 'FOLLOW_LOOP'; end if;
  update fc_bathers set follow_id = t, follow_at = clock_timestamp() where member_id = v.id;
  perform fc_gather(t, v.id || fc_line(v.id));
end $$;

-- 그룹 해산. 내 뒤의 줄을 다 풀고, 내가 누구를 따라가던 중이면 나도 빠진다.
create or replace function fc_disband(p_token uuid)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_auth(p_token);
  perform pg_advisory_xact_lock(hashtext('fc_follow'));
  update fc_bathers set follow_id = null where follow_id is not null and member_id = any (v.id || fc_line(v.id));
end $$;

-- 운영자 알림함. 새 질문은 매니저님과 범쨩에게, 비번 문의는 범쨩에게, 신고는 세 운영자 모두에게. 처리하면 저절로 빠진다
create or replace function fc_inbox_of(v fc_members)
returns json language sql stable security definer
set search_path = public, extensions as $$
  select case when v.is_admin and v.nick_key = any (array[fc_norm('매니저'), fc_norm('빵야씨'), fc_norm('범쨩')]) then (
    select coalesce(json_agg(json_build_object('k', x.k, 'id', x.id, 'at', (extract(epoch from x.at) * 1000)::bigint, 't', x.t) order by x.at desc), '[]'::json)
      from (select * from (
        select 'q' as k, q.id, q.created_at as at, m.nick || ': ' || left(q.body, 80) as t
          from fc_questions q join fc_members m on m.id = q.member_id
         where q.answer is null and not q.hidden and v.nick_key <> fc_norm('빵야씨')
        union all select 'help', h.id, h.created_at, h.nick from fc_help h where v.nick_key = fc_norm('범쨩')
        union all select 'rep', p.id, p.created_at, '글' from fc_reports p
        union all select 'chat', c.id, c.created_at, '채팅' from fc_chat_reports c) y
       order by at desc limit 40) x) end
$$;
revoke all on function fc_inbox_of(fc_members) from anon, authenticated, public;
-- 다른 창을 보는 운영자가 방에는 안 들어가고 알림만 받을 때
create or replace function fc_inbox(p_token uuid)
returns json language plpgsql security definer
set search_path = public, extensions as $$
begin return fc_inbox_of(fc_need_admin(p_token)); end $$;

-- 방 한 번 들여다보기. 토큰이 없으면 구경만 하고, 있으면 출석을 겸한다.
-- p_a, p_b 를 보내면 그 위치로 옮긴다. 안 보내면 있던 곳, 처음이면 탕이나 평상 근처.
-- p_rev 가 지금 모습과 같으면 짧게 rev 만 돌려줘서 전송량을 아낀다.
drop function if exists fc_bath(uuid,real,real,text);   -- 칸이 하나 늘어서 예전 것을 내린다
create or replace function fc_bath(
  p_token uuid default null, p_a real default null, p_b real default null, p_rev text default null, p_away boolean default false)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare
  v fc_members; na numeric; nb numeric; k int;
  people json; chats json; r text; news bigint; gone json; mu timestamptz; fresh boolean; ids bigint[]; aw boolean := false; box json;
begin
  if p_token is not null then
    v := fc_auth(p_token);
    if p_a is not null and p_b is not null then
      -- 방 밖으로는 못 나간다
      na := round(least(greatest(p_a, 0.6), 12.9)::numeric, 2);
      nb := round(least(greatest(p_b, 0.5), 11.5)::numeric, 2);
    end if;
    aw := coalesce(p_away, false) and fc_is_owner(v);
    fresh := not exists (select 1 from fc_bathers where member_id = v.id and seen_at > now() - interval '45 seconds');
    -- 줄이 걸린 일은 한 번에 하나씩. 여러 사람 자리를 같이 옮기기 때문이다
    if na is not null or fresh then perform pg_advisory_xact_lock(hashtext('fc_follow')); end if;
    k := 1 + floor(random() * 6)::int;
    insert into fc_bathers as p (member_id, a, b, away)
    values (v.id,
      coalesce(na, (array[3.4, 6.9, 6.8, 11.9, 8.9, 2.0])[k] + round((random() * 0.8 - 0.4)::numeric, 2)),
      coalesce(nb, (array[7.0, 5.6, 1.2,  6.0, 8.2, 11.0])[k] + round((random() * 0.8 - 0.4)::numeric, 2)), aw)
    on conflict (member_id) do update
       set a = coalesce(na, p.a), b = coalesce(nb, p.b), seen_at = now(), away = aw,
           came_at = case when p.seen_at > now() - interval '45 seconds' then p.came_at else now() end,
           -- 자리를 옮길 때 그때까지의 체온을 적어둔다. 나갔다 오면 처음부터
           heat = case when p.seen_at <= now() - interval '45 seconds' then 0 when na is null then p.heat
                  else fc_warm(p.heat, fc_heat_rate(p.a, p.b), extract(epoch from now() - p.heat_at)::float8) end,
           heat_at = case when na is null and p.seen_at > now() - interval '45 seconds' then p.heat_at else now() end,
           follow_id = case when na is null and p.seen_at > now() - interval '45 seconds' then p.follow_id end   -- 다른 곳을 누르면 그만 따라간다
     where na is not null or p.seen_at < now() - interval '10 seconds' or p.away <> aw;   -- 가만히 있으면 10초에 한 번만 적는다
    if fresh then update fc_bathers set follow_id = null where follow_id = v.id;   -- 나갔다 온 사람 뒤에는 줄이 안 남는다
    elsif na is not null then ids := fc_line(v.id); if cardinality(ids) > 0 then perform fc_gather(v.id, ids); end if; end if;
  end if;

  -- 게시판에 마지막으로 뭔가 올라온 때. 바뀌면 페이지가 공지, 질문, 일정을 다시 받아온다
  select (extract(epoch from greatest((select max(updated_at) from fc_notices), (select max(updated_at) from fc_events),
         (select max(greatest(created_at, answered_at)) from fc_questions), (select touched_at from fc_rules))) * 1000)::bigint into news;
  select coalesce(json_agg(o), '[]'::json) into people from v_bathers o;
  -- 가린 말과 차단된 사람의 말. 이미 받아 간 화면에서도 지워지게 번호만 알려준다
  select coalesce(json_agg(q.id order by q.id), '[]'::json) into gone from (
    select c.id from fc_chats c join fc_members m on m.id = c.member_id
     where c.created_at > now() - interval '1 day' and (c.hidden_at is not null or m.banned_until > now())
     order by c.id desc limit 300) q;
  -- 신고로 채팅을 쉬는 중인지는 본인에게만 알려준다
  box := fc_inbox_of(v);
  select until into mu from fc_mutes where member_id = v.id and until > now();
  select coalesce(json_agg(json_build_object('id', c.id, 'nick_key', m.nick_key, 'body', c.body,
           'age', round(extract(epoch from now() - c.created_at) * 1000)) order by c.id), '[]'::json),
         md5(people::text || coalesce(news, 0) || '/' || coalesce(string_agg(c.id::text, ',' order by c.id), '') || gone::text || coalesce(mu::text, '') || coalesce(box::text, ''))
    into chats, r
    from fc_chats c join fc_members m on m.id = c.member_id
   where c.created_at > now() - interval '8 seconds' and c.hidden_at is null
     and (m.banned_until is null or m.banned_until <= now());
  if r = p_rev then return json_build_object('rev', r); end if;
  return json_build_object('rev', r, 'online', people, 'chats', chats, 'news', news, 'gone', gone, 'inbox', box,
    'muted', ceil(extract(epoch from mu - now()) * 1000)::bigint,
    'now', (extract(epoch from now()) * 1000)::bigint);
end $$;

-- 한마디. 인사를 마친 사람만, 서른 자까지, 1초에 한 번, 30초에 열 번까지.
create or replace function fc_say(p_token uuid, p_body text)
returns bigint language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; b text; new_id bigint;
begin
  v := fc_auth(p_token);
  if v.greeted_at is null then raise exception 'NEED_GREET'; end if;
  if exists (select 1 from fc_mutes where member_id = v.id and until > now()) then raise exception 'CHAT_MUTED'; end if;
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

-- 나가기. 마지막 자리는 남겨두고, 나를 따라오던 줄은 풀린다.
create or replace function fc_leave(p_token uuid)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare i bigint;
begin
  select id into i from fc_members where token = p_token;
  if i is null then return; end if;
  perform pg_advisory_xact_lock(hashtext('fc_follow'));
  update fc_bathers set follow_id = null where follow_id = i;
  update fc_bathers set seen_at = now() - interval '1 day', follow_id = null where member_id = i;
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
grant select on v_bathers, v_events, v_board to anon, authenticated;
grant execute on function fc_closed_week(uuid,int[]), fc_closed_day(uuid,date,boolean) to anon, authenticated;
grant execute on function fc_admin_event(uuid,bigint,date,text) to anon, authenticated;
grant execute on function fc_admin_event_del(uuid,bigint) to anon, authenticated;
grant execute on function fc_board_save(uuid,text,bigint,text,text,date,boolean) to anon, authenticated;
grant execute on function fc_board_drop(uuid,text,bigint) to anon, authenticated;
grant execute on function fc_board_hide(uuid,bigint,boolean) to anon, authenticated;
grant execute on function fc_board_hidden(uuid) to anon, authenticated;
grant execute on function fc_board_pin(uuid,text,bigint,boolean) to anon, authenticated;
grant execute on function fc_board_rules(uuid,text) to anon, authenticated;
grant execute on function fc_bath(uuid,real,real,text,boolean), fc_inbox(uuid) to anon, authenticated;
grant execute on function fc_say(uuid,text) to anon, authenticated;
grant execute on function fc_chat_report(uuid,text,text), fc_chat_log(uuid), fc_chat_hide(uuid,bigint,boolean), fc_chat_unmute(uuid,bigint),
  fc_chat_reported(uuid), fc_chat_report_done(uuid,bigint) to anon, authenticated;
grant execute on function fc_leave(uuid) to anon, authenticated;
grant execute on function fc_follow(uuid,text), fc_disband(uuid) to anon, authenticated;
grant execute on function fc_set_color(uuid,text) to anon, authenticated;
notify pgrst, 'reload schema';
