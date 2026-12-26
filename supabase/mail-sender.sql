-- 1단계 (2026-12-26): 매니저님이 코드 보내는 Gmail 을 페이지에서 연결하는 데 필요한 것만. online.sql 다음에 한 번 돌린다. 여러 번 돌려도 된다.
-- 회원의 가입, 로그인, 지금의 비번 부탁은 하나도 안 바뀐다. 2단계(비번 찾기 전체)는 연결이 되는 걸 확인한 다음에 따로 돌린다.
-- 주의: online.sql 을 다시 돌리면 종(알림함) 함수가 예전 것으로 돌아가니, 그 뒤에 이 파일을 한 번 더 돌린다.
begin;

create table if not exists fc_code_log (
  member_id bigint not null references fc_members(id) on delete cascade,
  what text not null,               -- send = 메일 보냄, badpin = 이메일 바꿀 때 비번 틀림
  at timestamptz not null default now()
);
create index if not exists fc_code_log_at on fc_code_log (at);
alter table fc_code_log enable row level security;
revoke all on fc_code_log from anon, authenticated, public;

create or replace function fc_mail_norm(p text) returns text language sql immutable as $$
  select case when length(btrim(p)) <= 254 and btrim(p) ~ '^[^\s@,;<>"]+@[^\s@,;<>"]+\.[^\s@,;<>".]+$' then lower(btrim(p)) end
$$;

-- 한 사람에게 1분에 1통, 하루 5통. 전체 하루 300통.
create or replace function fc_may_send(p_id bigint) returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform pg_advisory_xact_lock(hashtext('fc_send'));   -- 동시에 눌러도 한 통만
  delete from fc_code_log where at < now() - interval '1 day';
  if exists (select 1 from fc_code_log where member_id=p_id and what='send' and at > now()-interval '1 minute')
     or (select count(*) from fc_code_log where member_id=p_id and what='send') >= 5
     or (select count(*) from fc_code_log where what='send') >= 300 then return false; end if;
  insert into fc_code_log values (p_id, 'send', clock_timestamp());
  return true;
end $$;

-- 지금 비번이 맞나. 15분에 다섯 번까지 틀릴 수 있다.
create or replace function fc_pin_ok(v fc_members, p_pin text) returns text
language plpgsql security definer set search_path = public, extensions as $$
declare h text := case when v.is_admin then v.admin_hash else v.pin_hash end;
begin
  perform 1 from fc_members where id=v.id for update;
  if (select count(*) from fc_code_log where member_id=v.id and what='badpin' and at>now()-interval '15 minutes') >= 5 then return 'TOO_MANY'; end if;
  if h is null or p_pin is null or crypt(p_pin,h) is distinct from h then insert into fc_code_log values (v.id,'badpin',clock_timestamp()); return 'BAD_PIN'; end if;
  return null;
end $$;

-- ============ 코드 보내는 메일 ============
-- 매니저님이 페이지에서 직접 연결한다. 이 메일함을 가진 사람은 모든 비번 찾기 코드를 볼 수 있어서,
-- 연결하고 바꾸는 데는 로그인에 더해 매니저 비번을 한 번 더 받고, 바뀌면 범쨩의 종에 뜬다. 끊는 건 매니저님이나 범쨩이 자기 비번으로 한다.
-- 앱 비밀번호는 수파베이스 Vault 에 잠가 두고, 메일 함수만 꺼내 쓴다. 화면이나 운영자에게는 다시 보여주지 않는다.
do $$ begin
  if to_regclass('vault.decrypted_secrets') is null then create extension supabase_vault with schema vault; end if;
end $$;
create table if not exists fc_sender (
  one boolean primary key default true check (one),
  addr text not null, secret_id uuid not null,
  since timestamptz not null default now(), broken_at timestamptz
);
create table if not exists fc_sender_log (id bigserial primary key, at timestamptz not null default now(), nick text not null, what text not null, addr text not null);
alter table fc_sender enable row level security; alter table fc_sender_log enable row level security;
revoke all on fc_sender, fc_sender_log from anon, authenticated, public;

create or replace function fc_sender_who(p_token uuid) returns fc_members
language plpgsql stable security definer set search_path = public, extensions as $$
declare v fc_members := fc_need_admin(p_token);
begin if not fc_is_owner(v) and v.nick_key <> fc_norm('범쨩') then raise exception 'NOT_KEEPER'; end if; return v; end $$;

-- 누구나 물을 수 있는 건 '지금 메일을 보낼 수 있나' 뿐이다
create or replace function fc_mail_ready() returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from fc_sender where broken_at is null) $$;
create or replace function fc_sender_state(p_token uuid) returns json
language plpgsql stable security definer set search_path = public, extensions as $$
begin perform fc_sender_who(p_token);
  return json_build_object('addr',(select addr from fc_sender),'since',(select since from fc_sender),'broken',(select broken_at is not null from fc_sender),
    'log',(select coalesce(json_agg(x),'[]') from (select at,nick,what,addr from fc_sender_log order by id desc limit 5) x));
end $$;
-- 연결해도 되는지. 틀린 횟수도 센다.
create or replace function fc_sender_check(p_token uuid, p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v fc_members := fc_need_admin(p_token); e text;
begin
  if not fc_is_owner(v) then raise exception 'NOT_OWNER'; end if;
  e := fc_pin_ok(v,p_pin); if e is not null then return json_build_object('ok',false,'error',e); end if;
  return json_build_object('ok',true);
end $$;
-- 메일 함수가 시험 메일을 보낸 다음에만 부른다.
create or replace function fc_sender_save(p_token uuid, p_pin text, p_addr text, p_pass text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare c json; v fc_members; old uuid; s uuid; m text := fc_mail_norm(p_addr);
begin
  c := fc_sender_check(p_token,p_pin); if not (c->>'ok')::boolean then return c; end if;
  if m is null or coalesce(p_pass,'') = '' then return json_build_object('ok',false,'error','MAIL_FORMAT'); end if;
  v := fc_auth(p_token);
  select secret_id into old from fc_sender for update;
  s := vault.create_secret(p_pass, 'fc_sender_'||gen_random_uuid(), '비번 찾기 코드를 보내는 Gmail 앱 비밀번호');
  insert into fc_sender(addr,secret_id) values (m,s) on conflict (one) do update set addr=excluded.addr, secret_id=excluded.secret_id, since=now(), broken_at=null;
  if old is not null then delete from vault.secrets where id=old; end if;
  insert into fc_sender_log(nick,what,addr) values (v.nick,'연결',m);
  return json_build_object('ok',true);
end $$;
create or replace function fc_sender_off(p_token uuid, p_pin text) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v fc_members := fc_sender_who(p_token); e text; g fc_sender;
begin
  e := fc_pin_ok(v,p_pin); if e is not null then return json_build_object('ok',false,'error',e); end if;
  delete from fc_sender returning * into g;
  if g.addr is not null then delete from vault.secrets where id=g.secret_id; insert into fc_sender_log(nick,what,addr) values (v.nick,'끊음',g.addr); end if;
  return json_build_object('ok',true);
end $$;
-- 아래 셋은 메일 함수만 부른다
create or replace function fc_sender_get() returns json language sql stable security definer set search_path = public as $$
  select json_build_object('addr',s.addr,'pass',d.decrypted_secret) from fc_sender s join vault.decrypted_secrets d on d.id=s.secret_id $$;
create or replace function fc_sender_fail(p_addr text) returns void language sql security definer set search_path = public as $$
  update fc_sender set broken_at=coalesce(broken_at,now()) where addr=p_addr $$;
create or replace function fc_sender_test(p_token uuid) returns json
language plpgsql security definer set search_path = public, extensions as $$
declare v fc_members := fc_sender_who(p_token);
begin
  if not exists (select 1 from fc_sender) then return json_build_object('ok',false,'error','NO_SENDER'); end if;
  if not fc_may_send(v.id) then return json_build_object('ok',false,'error','WAIT'); end if;
  return json_build_object('ok',true);
end $$;
create or replace function fc_sender_fixed(p_addr text) returns void language sql security definer set search_path = public as $$
  update fc_sender set broken_at=null where addr=p_addr $$;

-- 운영자 알림함(종)에 두 가지를 더한다: 메일이 바뀌면 범쨩에게 사흘 동안, 연결이 끊기면 매니저님과 범쨩에게 고칠 때까지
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
        union all select 'chat', c.id, c.created_at, '채팅' from fc_chat_reports c
        union all select 'mail', l.id, l.at, l.nick || '님이 코드 보내는 메일을 ' || case l.what when '연결' then '연결했어요: ' else '끊었어요: ' end || l.addr from fc_sender_log l
         where v.nick_key = fc_norm('범쨩') and l.nick <> v.nick and l.at > now() - interval '3 days'
        union all select 'mail', 0, s.broken_at, '코드 보내는 메일 연결이 끊겼어요. 지금은 코드가 안 나가요.' from fc_sender s where s.broken_at is not null and v.nick_key <> fc_norm('빵야씨')) y
       order by at desc limit 40) x) end
$$;
revoke all on function fc_inbox_of(fc_members), fc_sender_who(uuid), fc_sender_check(uuid,text), fc_sender_save(uuid,text,text,text), fc_sender_get(), fc_sender_fail(text), fc_sender_fixed(text), fc_sender_test(uuid) from public, anon, authenticated;
grant execute on function fc_sender_check(uuid,text), fc_sender_save(uuid,text,text,text), fc_sender_get(), fc_sender_fail(text), fc_sender_fixed(text), fc_sender_test(uuid) to service_role;
revoke all on function fc_mail_ready(), fc_sender_state(uuid), fc_sender_off(uuid,text) from public;
grant execute on function fc_mail_ready(), fc_sender_state(uuid), fc_sender_off(uuid,text) to anon, authenticated;
revoke all on function fc_mail_norm(text), fc_may_send(bigint), fc_pin_ok(fc_members,text) from public, anon, authenticated;

-- 잠금 보관함이 정말 되는지 가짜 값으로 한 번 해 본다. 안 되면 여기서 멈추고, 위에서 한 것도 모두 없던 일이 된다.
do $$ declare k uuid; begin
  k := vault.create_secret('test-only', 'fc_sender_check_'||gen_random_uuid(), '확인용');
  if (select decrypted_secret from vault.decrypted_secrets where id=k) is distinct from 'test-only' then raise exception 'VAULT_CHECK'; end if;
  delete from vault.secrets where id=k;
end $$;
notify pgrst, 'reload schema';
commit;
select '다 됐어요' as "결과";
