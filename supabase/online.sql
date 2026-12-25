-- 업다운 팬클럽: 이 파일 하나만 SQL Editor 에 통째로 붙여넣고 Run 하면 됩니다.
-- 1부는 로그인 보안, 2부는 온라인 목욕탕이에요.
-- 여러 번 실행해도 안전하고, 앞서 받은 로그인 SQL 세 개를 이미 돌렸어도 그대로 돌리면 돼요.
-- 글, 회원, 비밀번호, 리셋 코드 값은 바뀌지 않아요. 중간에 실패하면 전부 없던 일이 돼요.
-- 이 파일은 공개 레포에 올리지 마세요.

begin;

-- ============================ 1부. 로그인 보안 ============================
create or replace function fc_login(p_nick text, p_pin text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  select * into v from fc_members where nick_key = fc_norm(p_nick);
  if v.id is null       then raise exception 'NO_MEMBER'; end if;
  if v.reset_at is not null then raise exception 'NEED_RESET'; end if;
  if v.pin_hash is null then raise exception 'NO_PIN'; end if;
  -- is distinct from 으로 비교한다. <> 는 한쪽이 비면 null 이 되고,
  -- null 은 참이 아니라서 검사를 지나가 버린다 (비번 없이 로그인).
  if v.pin_hash is distinct from crypt(p_pin, v.pin_hash) then raise exception 'BAD_PIN'; end if;
  return fc_profile(v);
end $$;

create or replace function fc_admin_login(p_nick text, p_pin text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  select * into v from fc_members where nick_key = fc_norm(p_nick);
  if v.id is null           then raise exception 'NO_MEMBER'; end if;
  if v.reset_at is not null then raise exception 'NEED_RESET'; end if;
  if v.admin_hash is null   then raise exception 'NO_MEMBER'; end if;
  if v.admin_hash is distinct from crypt(p_pin, v.admin_hash) then raise exception 'BAD_PIN'; end if;
  return fc_profile(v);
end $$;

create or replace function fc_reset_pin(p_nick text, p_code text, p_new text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; want text;
begin
  select * into v from fc_members where nick_key = fc_norm(p_nick);
  if v.id is null           then raise exception 'NO_MEMBER'; end if;
  if v.reset_at is null     then raise exception 'NO_RESET'; end if;
  if p_code is distinct from fc_reset_code() then raise exception 'BAD_CODE'; end if;
  want := case when v.is_admin then '^\d{8}$' else '^\d{4}$' end;
  if coalesce(p_new,'') !~ want then raise exception 'PIN_FORMAT'; end if;
  if v.is_admin then
    update fc_members set admin_hash = crypt(p_new, gen_salt('bf', 10)), reset_at = null
     where id = v.id returning * into v;
  else
    update fc_members set pin_hash = crypt(p_new, gen_salt('bf', 10)), reset_at = null
     where id = v.id returning * into v;
  end if;
  return fc_profile(v);
end $$;

create or replace function fc_change_pin(p_token uuid, p_old text, p_new text)
returns void language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; cur text; want text;
begin
  v := fc_auth(p_token);
  if v.is_admin then cur := v.admin_hash; want := '^\d{8}$';
  else               cur := v.pin_hash;   want := '^\d{4}$';
  end if;
  if cur is null then raise exception 'NO_PIN'; end if;
  if cur is distinct from crypt(p_old, cur) then raise exception 'BAD_PIN'; end if;
  if coalesce(p_new,'') !~ want then raise exception 'PIN_FORMAT'; end if;
  if v.is_admin then
    update fc_members set admin_hash = crypt(p_new, gen_salt('bf', 10)) where id = v.id;
  else
    update fc_members set pin_hash   = crypt(p_new, gen_salt('bf', 10)) where id = v.id;
  end if;
end $$;

create or replace function fc_join(p_nick text, p_pin text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; k text; n text;
begin
  n := btrim(p_nick); k := fc_norm(n);
  -- 빈 값이 들어오면 비교가 null 이 되어 검사를 그냥 지나간다.
  -- 그래서 비교 전에 빈 문자열로 바꿔 둔다.
  n := coalesce(n,''); p_pin := coalesce(p_pin,'');
  if char_length(n) < 2 or char_length(n) > 12 then raise exception 'NICK_LEN'; end if;
  if p_pin !~ '^\d{4}$' then raise exception 'PIN_FORMAT'; end if;
  if n !~ '^[가-힣ㄱ-ㅎㅏ-ㅣa-zA-Z0-9._-]+$'                then raise exception 'NICK_CHARS'; end if;
  if fc_is_admin_nick(k)                                     then raise exception 'ADMIN_RESERVED'; end if;
  if k = any (array['관리자','운영자','어드민','admin','사장님','금샘탕','사우나범','범짱'])
                                                             then raise exception 'NICK_BANNED'; end if;
  insert into fc_members (nick, nick_key, pin_hash)
  values (n, k, crypt(p_pin, gen_salt('bf', 10))) returning * into v;
  return fc_profile(v);
exception when unique_violation then raise exception 'NICK_TAKEN';
end $$;

create or replace function fc_set_pin(p_token uuid, p_pin text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_auth(p_token);
  if coalesce(p_pin,'') !~ '^\d{4}$' then raise exception 'PIN_FORMAT'; end if;
  if v.pin_hash is not null then raise exception 'PIN_EXISTS'; end if;
  update fc_members set pin_hash = crypt(p_pin, gen_salt('bf', 10))
   where id = v.id returning * into v;
  return fc_profile(v);
end $$;

create or replace function fc_admin_claim(p_nick text, p_pin text)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members; k text;
begin
  k := fc_norm(p_nick);
  if not fc_is_admin_nick(k) then raise exception 'NOT_ADMIN'; end if;
  if coalesce(p_pin,'') !~ '^\d{8}$' then raise exception 'PIN_FORMAT'; end if;
  select * into v from fc_members where nick_key = k;
  if v.id is not null then
    -- 비번이 리셋된 자리는 리셋 코드로만 되찾는다
    if v.reset_at is not null then raise exception 'NEED_RESET'; end if;
    -- 8자리가 이미 걸려 있으면 주인이 있는 것이다
    if v.admin_hash is not null then raise exception 'ADMIN_EXISTS'; end if;
    -- 예약어가 되기 전에 그 이름으로 가입한 계정이 있으면 그 자리를 그대로 쓴다.
    -- 글과 공감이 딸려 있으니 지우지 않고 운영자로 올린다.
    -- 4자리 문은 닫는다. 운영자는 8자리로만 들어온다.
    update fc_members
       set admin_hash = crypt(p_pin, gen_salt('bf', 10)),
           is_admin   = true,
           pin_hash   = null,
           greeted_at = coalesce(greeted_at, now())
     where id = v.id
    returning * into v;
    return fc_profile(v);
  end if;
  insert into fc_members (nick, nick_key, admin_hash, is_admin, greeted_at)
  values (btrim(p_nick), k, crypt(p_pin, gen_salt('bf', 10)), true, now())
  returning * into v;
  return fc_profile(v);
end $$;

-- ========================== 2부. 온라인 목욕탕 ==========================
-- ===========================================================================
-- 온라인 목욕탕 : 지금 접속한 사람, 위치, 채팅, 캐릭터 색, 게시판(공지, 일정, 고정, 이용 수칙)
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
-- 체온. heat_at 때의 값이고, 그 뒤로 얼마나 변했는지는 지금 자리와 지난 시간으로 셈한다. 1 이면 새빨갛고 -1 이면 새파랗다.
alter table fc_bathers add column if not exists heat double precision not null default 0;
alter table fc_bathers add column if not exists heat_at timestamptz not null default now();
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
    from fc_closed where day > current_date - 400;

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

-- 지금 있는 사람. 45초 안에 소식이 있었던 사람만, 차단된 사람은 빼고.
-- 시각과 토큰은 내보내지 않는다.
-- 그 자리에서 1초에 변하는 체온. 탕 자리는 페이지 쪽 Bath 의 TUBS 와 같아야 한다.
-- 고온탕과 사우나 1분, 온탕 1분 30초, 냉탕 1분이면 끝까지 간다.
create or replace function fc_heat_rate(a numeric, b numeric)
returns double precision language sql immutable as $$
  select case
    when a > 2.1 and a < 4.95 and b > 4.5  and b < 9.8  then 1/60.0
    when a > 5.4 and a < 8.4  and b > 3.95 and b < 7.1  then 1/90.0
    when a > 5.1 and a < 9.0  and b < 2.35              then -1/60.0
    when a < 4.75 and b < 3.3                           then 1/60.0
    else 0 end::double precision
$$;
-- s 초 뒤의 체온. 보통 자리에서는 20초에 다 돌아오고, 반대쪽 물이면 먼저 돌아온 다음 변한다.
create or replace function fc_warm(h double precision, g double precision, s double precision)
returns double precision language sql immutable as $$
  select case
    when g = 0 then sign(h) * greatest(0, abs(h) - s / 20)
    when h * g < 0 and s < abs(h) * 20 then h + sign(g) * s / 20
    when h * g < 0 then greatest(-1, least(1, g * (s - abs(h) * 20)))
    else greatest(-1, least(1, h + g * s)) end
$$;

create or replace view v_bathers as
  select m.nick, m.nick_key, fc_color_of(m) as color, fc_is_owner(m) as is_owner, p.a, p.b,
         round(p.heat::numeric, 3) as heat, (extract(epoch from p.heat_at) * 1000)::bigint as heat_at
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
           came_at = case when p.seen_at > now() - interval '45 seconds' then p.came_at else now() end,
           -- 자리를 옮길 때 그때까지의 체온을 적어둔다. 나갔다 오면 처음부터
           heat = case when p.seen_at <= now() - interval '45 seconds' then 0 when na is null then p.heat
                  else fc_warm(p.heat, fc_heat_rate(p.a, p.b), extract(epoch from now() - p.heat_at)::float8) end,
           heat_at = case when na is null and p.seen_at > now() - interval '45 seconds' then p.heat_at else now() end
     where na is not null or p.seen_at < now() - interval '10 seconds';   -- 가만히 있으면 10초에 한 번만 적는다
  end if;

  -- 게시판에 마지막으로 뭔가 올라온 때. 바뀌면 페이지가 공지, 질문, 일정을 다시 받아온다
  select (extract(epoch from greatest((select max(updated_at) from fc_notices), (select max(updated_at) from fc_events),
         (select max(greatest(created_at, answered_at)) from fc_questions), (select touched_at from fc_rules))) * 1000)::bigint into news;
  select coalesce(json_agg(o), '[]'::json) into people from v_bathers o;
  select coalesce(json_agg(json_build_object('id', c.id, 'nick_key', m.nick_key, 'body', c.body,
           'age', round(extract(epoch from now() - c.created_at) * 1000)) order by c.id), '[]'::json),
         md5(people::text || coalesce(news, 0) || '/' || coalesce(string_agg(c.id::text, ',' order by c.id), ''))
    into chats, r
    from fc_chats c join fc_members m on m.id = c.member_id
   where c.created_at > now() - interval '8 seconds'
     and (m.banned_until is null or m.banned_until <= now());
  if r = p_rev then return json_build_object('rev', r); end if;
  return json_build_object('rev', r, 'online', people, 'chats', chats, 'news', news,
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
grant execute on function fc_bath(uuid,real,real,text) to anon, authenticated;
grant execute on function fc_say(uuid,text) to anon, authenticated;
grant execute on function fc_leave(uuid) to anon, authenticated;
grant execute on function fc_set_color(uuid,text) to anon, authenticated;
notify pgrst, 'reload schema';

commit;

select '다 됐어요' as "결과", (select count(*) from fc_members) as "회원 수", (select count(*) from v_bathers) as "지금 접속";
