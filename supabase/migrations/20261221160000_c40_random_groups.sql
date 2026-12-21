-- ============================================================
-- C40：活動平台改成「一個入口碼 + 隨機分組」
-- ============================================================
--
-- 原本的做法是每一桌一張 QR，掃哪一桌就是哪一隊，分組在印桌卡的
-- 時候就定好了。那適合「大家本來就有座位」的場合。
--
-- 現在多一種：整場只發一個入口碼，大家掃同一張 QR 進來，
-- 系統隨機把人攤到各隊。主持人在後台選要用哪一種。
--
--   fixed  原本的做法。每桌一張 QR，掃哪桌就是哪隊
--   count  一個入口碼，固定分成幾隊
--   size   一個入口碼，每隊固定人數，來幾個人就開幾隊
--
-- 為什麼不做「等待區」：
--   game_players.team_id 是 not null，而且整個系統有七十幾處
--   直接讀它。要做一個「還沒分組」的狀態，就得讓它變成可以是空的，
--   或者生一支假的隊伍再去每一支查詢函式裡把它濾掉。
--   活動前改這種東西，壞掉的機率比做出來的價值高。
--
--   所以這裡的做法是：掃進來的當下就先放進人最少的那一隊，
--   主持人按「隨機分組」的時候再整批重洗一次。
--   對玩的人來說結果一樣——掃一張碼、分到一隊；
--   對系統來說，每個人從頭到尾都在一支真的隊伍裡，
--   既有的查詢一行都不用改。
-- ============================================================

alter table public.game_sessions
  add column if not exists group_mode text not null default 'fixed';

alter table public.game_sessions
  add column if not exists group_value int not null default 6;

-- 整場共用的入口碼。fixed 模式下是空的
alter table public.game_sessions
  add column if not exists entry_code text;

do $$
begin
  alter table public.game_sessions
    add constraint game_sessions_group_mode_valid
    check (group_mode in ('fixed', 'count', 'size'));
exception
  when duplicate_object then null;
end;
$$;

do $$
begin
  alter table public.game_sessions
    add constraint game_sessions_group_value_range
    check (group_value between 2 and 50);
exception
  when duplicate_object then null;
end;
$$;

create unique index if not exists game_sessions_entry_code_idx
  on public.game_sessions (entry_code)
  where entry_code is not null;

-- ============================================================
-- 代碼產生器：入口碼不能跟任何一張桌卡的代碼撞到
-- ============================================================
--
-- join_game() 是拿代碼去 teams 裡找隊伍的。如果入口碼剛好跟
-- 某一桌的代碼一樣，掃同一串字會跑到不同地方，而且是隨機的。
-- 原本的產生器只檢查 teams，這裡補上 game_sessions。
-- ============================================================

create or replace function public.generate_team_code()
returns text
language plpgsql
volatile
set search_path = public, pg_temp
as $$
declare
  v_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_code text;
  v_attempt int := 0;
begin
  loop
    v_code := '';
    for i in 1..6 loop
      v_code := v_code || substr(v_alphabet, 1 + floor(random() * length(v_alphabet))::int, 1);
    end loop;

    exit when not exists (select 1 from public.teams t where t.join_code = v_code)
          and not exists (select 1 from public.game_sessions s where s.entry_code = v_code);

    v_attempt := v_attempt + 1;
    if v_attempt > 50 then
      raise exception 'CODE_GENERATION_FAILED';
    end if;
  end loop;

  return v_code;
end;
$$;

revoke execute on function public.generate_team_code() from public;
grant execute on function public.generate_team_code() to authenticated;

-- ============================================================
-- 主持人身分檢查
-- ============================================================

create or replace function public.session_is_mine(p_session_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
      from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = p_session_id and e.host_id = auth.uid()
  );
$$;

revoke execute on function public.session_is_mine(uuid) from public;
revoke execute on function public.session_is_mine(uuid) from anon;
grant execute on function public.session_is_mine(uuid) to authenticated;

-- ============================================================
-- 設定分組方式
-- ============================================================
--
-- 切到 count / size 的時候順便把入口碼生出來，不要讓主持人
-- 自己再按一個「產生代碼」。少一個按鈕就少一個現場會忘記按的東西。
-- ============================================================

create or replace function public.set_session_grouping(
  p_session_id uuid,
  p_mode       text,
  p_value      int
)
returns table (group_mode text, group_value int, entry_code text)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_mode  text;
  v_value int;
  v_code  text;
begin
  if not public.session_is_mine(p_session_id) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  v_mode := lower(btrim(coalesce(p_mode, 'fixed')));
  if v_mode not in ('fixed', 'count', 'size') then
    v_mode := 'fixed';
  end if;

  v_value := greatest(2, least(coalesce(p_value, 6), 50));

  select s.entry_code into v_code
    from public.game_sessions s where s.id = p_session_id;

  -- 已經發出去的入口碼不要換掉：桌卡可能已經印了
  if v_mode <> 'fixed' and v_code is null then
    v_code := public.generate_team_code();
  end if;

  update public.game_sessions s
     set group_mode  = v_mode,
         group_value = v_value,
         entry_code  = v_code
   where s.id = p_session_id;

  return query select v_mode, v_value, v_code;
end;
$$;

revoke execute on function public.set_session_grouping(uuid, text, int) from public;
revoke execute on function public.set_session_grouping(uuid, text, int) from anon;
grant execute on function public.set_session_grouping(uuid, text, int) to authenticated;

-- ============================================================
-- 補足隊伍數
-- ============================================================
--
-- 顏色與海洋生物的順序要跟 create_game_session() 一樣，
-- 不然後來補出來的隊伍在大螢幕上會跟原本那幾隊長得不成套。
-- ============================================================

create or replace function public.ensure_group_teams(
  p_session_id uuid,
  p_needed     int
)
returns int
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_colors constant text[] := array[
    '#4fc3d9', '#f2963a', '#4caf6d', '#e8574c', '#8e5fd0',
    '#f4d03f', '#2f5fd0', '#f083b0', '#7ce0b8', '#ffb066'
  ];
  v_creatures constant text[] := array[
    'whale', 'crab', 'seahorse', 'shark', 'jellyfish',
    'turtle', 'pufferfish', 'octopus', 'starfish', 'fish'
  ];
  v_have  int;
  v_want  int;
  i       int;
begin
  v_want := greatest(1, least(coalesce(p_needed, 1), 100));

  select coalesce(max(t.table_no), 0) into v_have
    from public.teams t where t.session_id = p_session_id;

  for i in (v_have + 1)..v_want loop
    insert into public.teams (session_id, table_no, name, join_code, color, creature_key)
    values (
      p_session_id,
      i,
      '第 ' || i || ' 隊',
      public.generate_team_code(),
      v_colors[1 + ((i - 1) % array_length(v_colors, 1))],
      v_creatures[1 + ((i - 1) % array_length(v_creatures, 1))]
    )
    on conflict (session_id, table_no) do nothing;
  end loop;

  select count(*)::int into v_have
    from public.teams t where t.session_id = p_session_id;
  return v_have;
end;
$$;

revoke execute on function public.ensure_group_teams(uuid, int) from public;
revoke execute on function public.ensure_group_teams(uuid, int) from anon;
grant execute on function public.ensure_group_teams(uuid, int) to authenticated;

-- ============================================================
-- 掃入口碼進來
-- ============================================================
--
-- 回傳的形狀跟 join_game() 一模一樣，手機端兩種模式共用同一段程式。
-- ============================================================

create or replace function public.join_entry(
  p_entry_code   text,
  p_device_token text,
  p_display_name text
)
returns table (
  session_id uuid,
  session_status text,
  game_key text,
  team_id uuid,
  team_name text,
  team_color text,
  team_creature text,
  table_no int,
  player_id uuid
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_team    public.teams;
  v_player  public.game_players;
  v_participant_id uuid;
  v_people  int;
  v_needed  int;
begin
  select * into v_session from public.game_sessions s
   where s.entry_code = upper(btrim(coalesce(p_entry_code, '')));

  if v_session.id is null then
    raise exception 'ENTRY_NOT_FOUND';
  end if;

  if v_session.status = 'finished' then
    raise exception 'SESSION_FINISHED';
  end if;

  select p.id into v_participant_id
    from public.participants p
   where p.event_id = v_session.event_id
     and p.device_token = p_device_token
   limit 1;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;

  -- 已經進來過就回原本那一隊，重新整理不會被換隊
  if v_player.id is not null then
    select * into v_team from public.teams t where t.id = v_player.team_id;

    update public.game_players
       set display_name = btrim(p_display_name),
           participant_id = coalesce(v_participant_id, participant_id)
     where id = v_player.id
    returning * into v_player;

    return query
      select v_session.id, v_session.status, v_session.game_key,
             v_team.id, v_team.name, v_team.color, v_team.creature_key,
             v_team.table_no, v_player.id;
    return;
  end if;

  -- 要開幾隊
  select count(*)::int into v_people
    from public.game_players gp where gp.session_id = v_session.id;

  if v_session.group_mode = 'size' then
    -- 加上現在這一位
    v_needed := ceil((v_people + 1)::numeric / v_session.group_value)::int;
  else
    v_needed := v_session.group_value;
  end if;

  perform public.ensure_group_teams(v_session.id, v_needed);

  /*
    放進人最少的那一隊，同樣少的才用 random() 抽。

    純亂數會出現 9 人對 2 人的場面，分組的意義就沒了。
    每次補進最少的那一隊，結果既是隨機的，人數也不會差超過一個。

    size 模式挑的是「人最多但還沒滿」的那一隊：主持人寫
    「每隊 8 人」的意思是要湊滿 8 個，平均攤開會變成每隊 3、4 個。
  */
  if v_session.group_mode = 'size' then
    select * into v_team from public.teams t
     where t.session_id = v_session.id
       and t.player_count < v_session.group_value
     order by t.player_count desc, t.table_no asc
     limit 1;
  end if;

  if v_team.id is null then
    select * into v_team from public.teams t
     where t.session_id = v_session.id
     order by t.player_count asc, random()
     limit 1;
  end if;

  if v_team.id is null then
    raise exception 'NO_TEAMS';
  end if;

  insert into public.game_players
    (session_id, team_id, device_token, display_name, participant_id)
  values
    (v_session.id, v_team.id, p_device_token, btrim(p_display_name), v_participant_id)
  returning * into v_player;

  return query
    select v_session.id, v_session.status, v_session.game_key,
           v_team.id, v_team.name, v_team.color, v_team.creature_key,
           v_team.table_no, v_player.id;
end;
$$;

revoke execute on function public.join_entry(text, text, text) from public;
grant execute on function public.join_entry(text, text, text) to anon, authenticated;

-- ============================================================
-- 一個網址吃兩種代碼
-- ============================================================
--
-- /play/<代碼> 這個網址不知道手上這一串是桌卡代碼還是入口碼，
-- 兩種都可能。由前端先試一種、失敗再試另一種也行，但那是兩次往返——
-- 現場 250 支手機同時掃碼的時候，多一次往返是看得出來的。
--
-- 所以在資料庫這邊一次判完：先當桌卡代碼找，找不到再當入口碼找。
-- 兩邊都沒有才回 CODE_NOT_FOUND。
-- ============================================================

create or replace function public.join_any(
  p_code         text,
  p_device_token text,
  p_display_name text
)
returns table (
  session_id uuid,
  session_status text,
  game_key text,
  team_id uuid,
  team_name text,
  team_color text,
  team_creature text,
  table_no int,
  player_id uuid
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_code text;
begin
  v_code := upper(btrim(coalesce(p_code, '')));

  if exists (select 1 from public.teams t where t.join_code = v_code) then
    return query
      select * from public.join_game(v_code, p_device_token, p_display_name);
    return;
  end if;

  if exists (select 1 from public.game_sessions s where s.entry_code = v_code) then
    return query
      select * from public.join_entry(v_code, p_device_token, p_display_name);
    return;
  end if;

  raise exception 'CODE_NOT_FOUND';
end;
$$;

revoke execute on function public.join_any(text, text, text) from public;
grant execute on function public.join_any(text, text, text) to anon, authenticated;

-- ============================================================
-- 重新隨機分組
-- ============================================================
--
-- 主持人按「開始」的時候按這個，把已經進來的人整批重洗。
--
-- 洗完之後隊長標記一律清掉：原本的隊長被換到別隊之後，
-- 兩隊都有隊長或都沒有隊長，投票那一套就亂了。
-- ============================================================

drop function if exists public.assign_teams_randomly(uuid);

create or replace function public.assign_teams_randomly(p_session_id uuid)
returns table (team_count int, player_count int)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_people  int;
  v_needed  int;
  v_teams   uuid[];
  v_count   int;
begin
  if not public.session_is_mine(p_session_id) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  select * into v_session from public.game_sessions s where s.id = p_session_id;
  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  if v_session.group_mode = 'fixed' then
    raise exception 'GROUPING_IS_FIXED';
  end if;

  select count(*)::int into v_people
    from public.game_players gp where gp.session_id = p_session_id;

  if v_people = 0 then
    return query select 0, 0;
    return;
  end if;

  if v_session.group_mode = 'size' then
    v_needed := ceil(v_people::numeric / v_session.group_value)::int;
  else
    v_needed := v_session.group_value;
  end if;

  perform public.ensure_group_teams(p_session_id, v_needed);

  select array_agg(t.id order by t.table_no)
    into v_teams
    from public.teams t
   where t.session_id = p_session_id and t.table_no <= v_needed;

  v_count := array_length(v_teams, 1);
  if v_count is null or v_count = 0 then
    raise exception 'NO_TEAMS';
  end if;

  /*
    先把人隨機排序，再一個一個輪流發牌。

    輪流發牌保證人數平均（最多差一個人），隨機排序保證
    是誰進到哪一隊是隨機的。兩件事要分開做——
    只有隨機沒有輪流，人數會不平均；
    只有輪流沒有隨機，等於照報到順序分，坐在一起的人還是同一隊。
  */
  with shuffled as (
    select gp.id,
           row_number() over (order by random()) as seat
      from public.game_players gp
     where gp.session_id = p_session_id
  )
  update public.game_players gp
     set team_id = v_teams[1 + ((s.seat - 1) % v_count)],
         is_captain = false
    from shuffled s
   where gp.id = s.id;

  return query select v_count, v_people;
end;
$$;

revoke execute on function public.assign_teams_randomly(uuid) from public;
revoke execute on function public.assign_teams_randomly(uuid) from anon;
grant execute on function public.assign_teams_randomly(uuid) to authenticated;

-- ============================================================
-- 後台的場次清單要看得到分組設定
-- ============================================================

drop function if exists public.list_event_game_sessions(uuid);

create or replace function public.list_event_game_sessions(p_event_id uuid)
returns table (
  id uuid,
  game_key text,
  name text,
  status text,
  round_no int,
  config jsonb,
  started_at_ms bigint,
  team_count bigint,
  player_count bigint,
  created_at timestamptz,
  group_mode text,
  group_value int,
  entry_code text
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    s.id, s.game_key, s.name, s.status, s.round_no, s.config,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (select count(*) from public.teams t where t.session_id = s.id),
    (select count(*) from public.game_players gp where gp.session_id = s.id),
    s.created_at,
    s.group_mode, s.group_value, s.entry_code
  from public.game_sessions s
  where s.event_id = p_event_id
    and exists (select 1 from public.events e where e.id = p_event_id and e.host_id = auth.uid())
  order by s.created_at desc;
$$;

revoke execute on function public.list_event_game_sessions(uuid) from public;
revoke execute on function public.list_event_game_sessions(uuid) from anon;
grant execute on function public.list_event_game_sessions(uuid) to authenticated;

notify pgrst, 'reload schema';
