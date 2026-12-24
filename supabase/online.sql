-- ===========================================================================
-- 온라인 목욕탕 : 지금 접속한 사람과 캐릭터 색
-- schema.sql 다음에 SQL Editor 에 통째로 붙여넣고 실행합니다.
-- 여러 번 실행해도 안전하고, 기존 글과 회원은 건드리지 않습니다.
--
-- 페이지가 보이는 동안 15초마다 fc_ping 을 부른다. 서버가 토큰으로 누구인지
-- 찾아서 출석을 적고, 지금 있는 사람 목록을 돌려준다. 이름과 색을 브라우저가
-- 보내지 않으므로 남의 이름이나 노란색으로 들어올 수 없다.
-- ===========================================================================

-- 고를 수 있는 색. 노랑(owner)은 사장님 자리라 여기에 없다.
-- (페이지 쪽 Bath.COLORS 의 이름과 순서도 같이 맞춰주세요.)
create or replace function fc_colors()
returns text[] language sql immutable as $$
  select array['tomato','berry','plum','grape','navy','blue','sky','teal','green','brown','stone','white']
$$;

-- 있을 수 있는 자리. (페이지 쪽 Bath.SPOTS 와 같은 이름)
create or replace function fc_spots()
returns text[] language sql immutable as $$
  select array['hot','warm','bowl','cold','sauna','chair','wash','rest']
$$;

alter table fc_members add column if not exists color text;

-- 한 사람에 한 줄. 기기를 여러 대 켜도 캐릭터는 하나다.
create table if not exists fc_presence (
  member_id bigint      primary key references fc_members(id) on delete cascade,
  spot      text        not null default 'hot',
  came_at   timestamptz not null default now(),   -- 이번에 들어온 시각. 자리 순서에 쓴다
  seen_at   timestamptz not null default now()
);
create index if not exists fc_presence_seen on fc_presence (seen_at);
alter table fc_presence enable row level security;
revoke all on fc_presence from anon, authenticated;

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
create or replace view v_online as
  select m.nick, m.nick_key, fc_color_of(m) as color, p.spot, fc_is_owner(m) as is_owner
  from fc_presence p join fc_members m on m.id = p.member_id
  where p.seen_at > now() - interval '45 seconds'
    and (m.banned_until is null or m.banned_until <= now())
  order by p.came_at, m.id;

-- 출석. 자리를 안 보내면 마지막에 있던 자리, 처음이면 아무 데나.
create or replace function fc_ping(p_token uuid, p_spot text default null)
returns json language plpgsql security definer
set search_path = public, extensions as $$
declare v fc_members;
begin
  v := fc_auth(p_token);
  if p_spot is not null and not (p_spot = any (fc_spots())) then raise exception 'BAD_SPOT'; end if;
  insert into fc_presence as p (member_id, spot)
  values (v.id, coalesce(p_spot, (fc_spots())[1 + floor(random() * array_length(fc_spots(), 1))::int]))
  on conflict (member_id) do update
     set spot    = coalesce(p_spot, p.spot),
         came_at = case when p.seen_at > now() - interval '45 seconds' then p.came_at else now() end,
         seen_at = now();
  return (select coalesce(json_agg(o), '[]'::json) from v_online o);
end $$;

-- 나가기. 마지막 자리는 남겨둔다.
create or replace function fc_leave(p_token uuid)
returns void language plpgsql security definer
set search_path = public, extensions as $$
begin
  update fc_presence p set seen_at = now() - interval '1 day'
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
grant execute on function fc_is_owner(fc_members), fc_color_of(fc_members), fc_colors(), fc_spots() to anon, authenticated;
grant select on v_online to anon, authenticated;
grant execute on function fc_ping(uuid,text) to anon, authenticated;
grant execute on function fc_leave(uuid) to anon, authenticated;
grant execute on function fc_set_color(uuid,text) to anon, authenticated;
notify pgrst, 'reload schema';
