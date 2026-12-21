-- ============================================================
-- C42：後台看得到各組名單，而且可以把人搬到別組
-- ============================================================
--
-- 隨機分組（C40）分完之後，現場一定會有要手動調的情況：
-- 一家人想同一組、報到時走錯桌、某一組臨時少了兩個人。
-- 沒有這個功能的話，主持人只能叫那個人重掃別人的桌卡，
-- 而且重掃也只進得了有桌卡的那一隊。
--
-- 搬動時有兩件事要一起處理：
--
--   隊長標記  搬走的如果是隊長，新的那一隊會變成有兩個隊長，
--             原本那一隊沒有人能按。所以一律清掉。
--   已得分數  quiz_answers 記的是作答當下的隊伍。人搬走而分數
--             留在原隊的話，兩邊的隊伍總分都不對。分數跟著人走。
-- ============================================================

-- ============================================================
-- 各組名單
-- ============================================================
--
-- 一次把整場的人撈出來，不要每一隊打一次。三十桌就是三十次往返，
-- 後台每五秒輪詢一輪，那是現場網路最不需要的東西。
-- ============================================================

drop function if exists public.list_session_roster(uuid);

create or replace function public.list_session_roster(p_session_id uuid)
returns table (
  player_id    uuid,
  display_name text,
  team_id      uuid,
  table_no     int,
  team_name    text,
  team_color   text,
  is_captain   boolean,
  joined_at    timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select gp.id, gp.display_name, t.id, t.table_no, t.name, t.color,
         gp.is_captain, gp.joined_at
    from public.game_players gp
    join public.teams t on t.id = gp.team_id
   where gp.session_id = p_session_id
     and exists (
       select 1 from public.game_sessions s
         join public.events e on e.id = s.event_id
        where s.id = p_session_id and e.host_id = auth.uid())
   order by t.table_no, gp.is_captain desc, gp.joined_at;
$$;

revoke execute on function public.list_session_roster(uuid) from public;
revoke execute on function public.list_session_roster(uuid) from anon;
grant execute on function public.list_session_roster(uuid) to authenticated;

-- ============================================================
-- 把一個人搬到別組
-- ============================================================

drop function if exists public.move_player_to_team(uuid, uuid);

create or replace function public.move_player_to_team(
  p_player_id uuid,
  p_team_id   uuid
)
returns table (
  display_name  text,
  from_table_no int,
  to_table_no   int,
  was_captain   boolean
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_from   public.teams;
  v_to     public.teams;
begin
  select * into v_player from public.game_players gp where gp.id = p_player_id;

  -- 不是自己活動底下的人：一律當成找不到，不透露他存不存在
  if v_player.id is null then
    raise exception 'PLAYER_NOT_FOUND';
  end if;

  if not exists (
    select 1
      from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = v_player.session_id and e.host_id = auth.uid()
  ) then
    raise exception 'PLAYER_NOT_FOUND';
  end if;

  select * into v_to from public.teams t where t.id = p_team_id;

  if v_to.id is null then
    raise exception 'TEAM_NOT_FOUND';
  end if;

  -- 隊伍必須是同一場的。跨場次搬人會讓兩場的人數統計都壞掉
  if v_to.session_id is distinct from v_player.session_id then
    raise exception 'TEAM_NOT_IN_SESSION';
  end if;

  select * into v_from from public.teams t where t.id = v_player.team_id;

  -- 本來就在那一隊：什麼都不用做，但也不該報錯。
  -- 拖拉的時候放回原處是很常見的動作
  if v_player.team_id = p_team_id then
    return query
      select v_player.display_name, v_from.table_no, v_to.table_no, false;
    return;
  end if;

  update public.game_players
     set team_id = p_team_id,
         -- 搬走的如果是隊長，兩邊都會亂掉，所以一律清掉重選
         is_captain = false
   where id = p_player_id;

  /*
    已得的分數跟著人走。

    quiz_answers.team_id 記的是作答當下的隊伍，隊伍總分就是
    照它加總的。不一起搬的話，他的分數會留在原本那一隊，
    兩邊的總分都不對——而大螢幕上的排名就是看這個。
  */
  update public.quiz_answers
     set team_id = p_team_id
   where player_id = p_player_id and session_id = v_player.session_id;

  return query
    select v_player.display_name, v_from.table_no, v_to.table_no,
           v_player.is_captain;
end;
$$;

revoke execute on function public.move_player_to_team(uuid, uuid) from public;
revoke execute on function public.move_player_to_team(uuid, uuid) from anon;
grant execute on function public.move_player_to_team(uuid, uuid) to authenticated;

notify pgrst, 'reload schema';
