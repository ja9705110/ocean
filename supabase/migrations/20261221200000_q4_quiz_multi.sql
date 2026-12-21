-- ============================================================
-- Q4：海洋問答加上複選題
-- ============================================================
--
-- 跟冷知識測驗（T5）同一套規則，故意做成一樣：
-- 同一個主持人會兩邊都用，兩邊的計分方式不一樣的話，
-- 他在台上就得解釋兩次。
--
--   一題最多兩個正解
--   得分比例 = (選對的個數 − 選錯的個數) ÷ 正解總數，最低 0
--
-- 上限兩個是計分公式的前提，不是隨便訂的：放寬到三個的話，
-- 四個全勾會變成 (3−1)/3，還有三分之二的分數，等於鼓勵大家全部勾。
--
-- 速度加成沿用海洋問答原本的（滿分到五折線性遞減），
-- 所以單選題的分數跟改版前完全一樣。
-- ============================================================

-- ============================================================
-- 選項編號的合法性
-- ============================================================
--
-- 跟 trivia_indexes_ok 是同一段邏輯，但這裡要自己再寫一次：
-- setup_quiz.sql 只收 _q 開頭的檔案，不含測驗那一套。
-- 共用的話單獨安裝海洋問答會少一支函式而整份裝不起來。
-- ============================================================

create or replace function public.quiz_indexes_ok(p_indexes int[])
returns boolean
language sql
immutable
set search_path = public, pg_temp
as $$
  select p_indexes is not null
     and cardinality(p_indexes) <= 4
     and not exists (select 1 from unnest(p_indexes) as x where x < 0 or x > 3)
     -- 同一個選項填兩次會讓「選對幾個」算錯，直接擋在資料層
     and cardinality(p_indexes)
         = (select count(distinct x) from unnest(p_indexes) as x);
$$;

revoke execute on function public.quiz_indexes_ok(int[]) from public;
grant execute on function public.quiz_indexes_ok(int[]) to anon, authenticated;

/*
  得分比例 = (選對的個數 − 選錯的個數) ÷ 正解總數，最低 0。

  一句話：選錯一個就抵銷一個選對的。

  正解最多兩個，所以「四個全勾」必定拿不到分數：
    正解一個 → 選對 1、選錯 3 → (1−3)/1 是負的 → 0
    正解兩個 → 選對 2、選錯 2 → (2−2)/2 → 0
*/
create or replace function public.quiz_score_ratio(
  p_correct int[],
  p_chosen  int[]
)
returns numeric
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
    when p_correct is null or cardinality(p_correct) = 0 then 0
    else greatest(
      0,
      (
        (select count(distinct c) from unnest(coalesce(p_chosen, '{}'::int[])) as c
          where c = any (p_correct))
        -
        (select count(distinct c) from unnest(coalesce(p_chosen, '{}'::int[])) as c
          where not (c = any (p_correct)))
      )::numeric / cardinality(p_correct)
    )
  end;
$$;

revoke execute on function public.quiz_score_ratio(int[], int[]) from public;
grant execute on function public.quiz_score_ratio(int[], int[])
  to anon, authenticated;

-- ============================================================
-- 題目：多個正解
-- ============================================================

alter table public.quiz_questions
  add column if not exists correct_indexes int[] not null default '{}';

alter table public.quiz_questions
  add column if not exists multi boolean not null default false;

do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_questions'
       and column_name = 'correct_index'
  ) then
    execute $x$
      update public.quiz_questions
         set correct_indexes = array[correct_index]
       where cardinality(correct_indexes) = 0
    $x$;
  end if;
end;
$$;

do $$
begin
  alter table public.quiz_questions
    add constraint quiz_questions_correct_indexes_ok
    -- 最多兩個正解。上限是計分公式的前提，不是隨便訂的
    check (cardinality(correct_indexes) between 1 and 2
           and public.quiz_indexes_ok(correct_indexes))
    not valid;
exception
  when duplicate_object then null;
end;
$$;

/*
  correct_index 改成「自動算出來的」欄位，不是砍掉。

  setup_all.sql 把所有 migration 接起來重複執行，而 q0 的
  list_quiz_questions、get_quiz_play_state、get_quiz_stage_state
  都是 language sql——這種函式在建立當下就檢查欄位存不存在。
  砍掉之後重跑會停在那幾行，整份安裝檔裝不完。

  改成 generated column 之後：正解只有 correct_indexes 一份、
  舊函式照樣讀得到、重跑不會壞，而且這一欄永遠等於第一個正解。
*/
do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_questions'
       and column_name = 'correct_index' and is_generated = 'ALWAYS'
  ) then
    return;
  end if;

  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_questions'
       and column_name = 'correct_index'
  ) then
    -- q0 的範圍檢查綁在這一欄上，先拆掉才動得了它
    alter table public.quiz_questions
      drop constraint if exists quiz_questions_correct_range;
    alter table public.quiz_questions drop column correct_index;
  end if;

  alter table public.quiz_questions
    add column correct_index int
    generated always as (correct_indexes[1]) stored;
end;
$$;

-- ============================================================
-- 作答：多個選擇
-- ============================================================

alter table public.quiz_answers
  add column if not exists choice_indexes int[] not null default '{}';

do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_answers'
       and column_name = 'choice_index'
  ) then
    execute $x$
      update public.quiz_answers
         set choice_indexes = case when choice_index is null or choice_index < 0
                                   then '{}'::int[]
                                   else array[choice_index] end
       where cardinality(choice_indexes) = 0
    $x$;
  end if;
end;
$$;

do $$
begin
  alter table public.quiz_answers
    add constraint quiz_answers_choice_indexes_ok
    check (public.quiz_indexes_ok(choice_indexes))
    not valid;
exception
  when duplicate_object then null;
end;
$$;

-- 同樣改成生成欄位：大螢幕的 option_counts 本來就讀這一欄
do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_answers'
       and column_name = 'choice_index' and is_generated = 'ALWAYS'
  ) then
    return;
  end if;

  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'quiz_answers'
       and column_name = 'choice_index'
  ) then
    alter table public.quiz_answers
      drop constraint if exists quiz_answers_choice_range;
    alter table public.quiz_answers drop column choice_index;
  end if;

  alter table public.quiz_answers
    add column choice_index int
    generated always as (choice_indexes[1]) stored;
end;
$$;

-- ============================================================
-- 出題
-- ============================================================

drop function if exists public.upsert_quiz_question(
  uuid, uuid, text, text[], int, int, int, int, text, int);
drop function if exists public.upsert_quiz_question(
  uuid, uuid, text, text[], int[], int, int, int, text, int, boolean);

create or replace function public.upsert_quiz_question(
  p_session_id      uuid,
  p_question_id     uuid,
  p_prompt          text,
  p_options         text[],
  p_correct_indexes int[],
  p_prep_seconds    int default 5,
  p_answer_seconds  int default 20,
  p_points          int default 1000,
  p_image_url       text default null,
  p_reveal_seconds  int default 6,
  p_multi           boolean default false
)
returns public.quiz_questions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.quiz_questions;
  v_ordinal int;
  v_correct int[];
  v_multi boolean;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  if not exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = p_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 去重並排序：存進去的正解順序固定，後台每次打開看到的一樣
  select coalesce(array_agg(distinct x order by x), '{}'::int[])
    into v_correct
    from unnest(coalesce(p_correct_indexes, '{}'::int[])) as x;

  if cardinality(v_correct) = 0 then
    raise exception 'NEED_A_CORRECT_ANSWER';
  end if;

  if not public.quiz_indexes_ok(v_correct) then
    raise exception 'BAD_CORRECT_ANSWER';
  end if;

  if cardinality(v_correct) > 2 then
    raise exception 'TOO_MANY_CORRECT';
  end if;

  /*
    正解超過一個就一定是複選題，不管前端送什麼過來。
    只有一個正解時尊重 p_multi：有些題目是「可複選，但這一題
    剛好只有一個對的」，那種要維持勾選框的樣子，
    不然玩的人會以為自己只能選一個。
  */
  v_multi := coalesce(p_multi, false) or cardinality(v_correct) > 1;

  if p_question_id is not null then
    update public.quiz_questions
       set prompt          = btrim(p_prompt),
           options         = p_options,
           correct_indexes = v_correct,
           multi           = v_multi,
           prep_seconds    = p_prep_seconds,
           answer_seconds  = p_answer_seconds,
           reveal_seconds  = p_reveal_seconds,
           points          = p_points,
           image_url       = nullif(btrim(coalesce(p_image_url, '')), '')
     where id = p_question_id and session_id = p_session_id
    returning * into v_row;

    if v_row.id is null then
      raise exception 'QUESTION_NOT_FOUND';
    end if;
    return v_row;
  end if;

  select coalesce(max(q.ordinal), 0) + 1 into v_ordinal
    from public.quiz_questions q where q.session_id = p_session_id;

  insert into public.quiz_questions
    (session_id, ordinal, prompt, options, correct_indexes, multi,
     prep_seconds, answer_seconds, reveal_seconds, points, image_url)
  values
    (p_session_id, v_ordinal, btrim(p_prompt), p_options, v_correct, v_multi,
     p_prep_seconds, p_answer_seconds, p_reveal_seconds, p_points,
     nullif(btrim(coalesce(p_image_url, '')), ''))
  returning * into v_row;

  return v_row;
end;
$$;

revoke execute on function public.upsert_quiz_question(
  uuid, uuid, text, text[], int[], int, int, int, text, int, boolean) from public;
grant execute on function public.upsert_quiz_question(
  uuid, uuid, text, text[], int[], int, int, int, text, int, boolean) to authenticated;

-- ============================================================
-- 後台題目列表
-- ============================================================

drop function if exists public.list_quiz_questions(uuid);

create or replace function public.list_quiz_questions(p_session_id uuid)
returns table (
  id uuid,
  ordinal int,
  prompt text,
  image_url text,
  options text[],
  correct_indexes int[],
  multi boolean,
  prep_seconds int,
  answer_seconds int,
  reveal_seconds int,
  points int,
  answer_count bigint
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.ordinal, q.prompt, q.image_url, q.options,
    q.correct_indexes, q.multi,
    q.prep_seconds, q.answer_seconds, q.reveal_seconds, q.points,
    (select count(*) from public.quiz_answers a where a.question_id = q.id)
  from public.quiz_questions q
  where q.session_id = p_session_id
    and exists (
      select 1 from public.game_sessions s
        join public.events e on e.id = s.event_id
       where s.id = p_session_id and e.host_id = auth.uid())
  order by q.ordinal;
$$;

revoke execute on function public.list_quiz_questions(uuid) from public;
revoke execute on function public.list_quiz_questions(uuid) from anon;
grant execute on function public.list_quiz_questions(uuid) to authenticated;

-- ============================================================
-- 作答
-- ============================================================

drop function if exists public.submit_quiz_answer(uuid, text, int);
drop function if exists public.submit_quiz_answer(uuid, text, int[]);

create or replace function public.submit_quiz_answer(
  p_question_id    uuid,
  p_device_token   text,
  p_choice_indexes int[]
)
returns table (ok boolean, elapsed_ms int)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_q public.quiz_questions;
  v_session public.game_sessions;
  v_player public.game_players;
  v_open_at timestamptz;
  v_elapsed int;
  v_limit int;
  v_ratio numeric;
  v_correct boolean;
  v_points int;
  v_chosen int[];
begin
  v_chosen := coalesce(p_choice_indexes, '{}'::int[]);

  if cardinality(v_chosen) = 0 or not public.quiz_indexes_ok(v_chosen) then
    raise exception 'INVALID_CHOICE';
  end if;

  select * into v_q from public.quiz_questions q where q.id = p_question_id;
  if v_q.id is null then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_q.session_id;

  if v_session.current_question_id is distinct from p_question_id
     or v_session.started_at is null then
    raise exception 'QUESTION_NOT_ACTIVE';
  end if;

  if v_session.phase = 'idle' then
    raise exception 'QUESTION_NOT_ACTIVE';
  end if;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  -- 隊長代表賽：資格檢查一定要在伺服器端。前端把按鈕藏起來只是介面，
  -- 任何人都能直接呼叫這支函式。
  if coalesce(v_session.config->>'mode', 'team') = 'captain'
     and not v_player.is_captain then
    raise exception 'NOT_CAPTAIN';
  end if;

  v_open_at := v_session.started_at + make_interval(secs => v_q.prep_seconds);
  v_limit := v_q.answer_seconds * 1000;
  v_elapsed := floor(
    extract(epoch from (clock_timestamp() - v_open_at)) * 1000
  )::int;

  if v_elapsed < -150 then
    raise exception 'ANSWER_NOT_OPEN';
  end if;

  if v_elapsed > v_limit + public.quiz_answer_grace_ms() then
    raise exception 'TOO_LATE';
  end if;

  v_elapsed := least(greatest(v_elapsed, 0), v_limit);

  /*
    速度加成維持原本的：滿分線性遞減到五折。
    得分比例是 1 的時候算出來的分數跟改版前一模一樣。

    比例為 0 時直接給 0，不套那個 greatest(1, ...)——
    全錯還拿 1 分的話，大螢幕上的長條圖會每一桌都有一截。
  */
  v_ratio := public.quiz_score_ratio(v_q.correct_indexes, v_chosen);
  v_correct := v_ratio >= 1;

  v_points := case
    when v_ratio > 0 then greatest(1, round(
      v_q.points * (1 - 0.5 * v_elapsed::numeric / v_limit) * v_ratio
    )::int)
    else 0
  end;

  insert into public.quiz_answers
    (session_id, question_id, player_id, team_id, choice_indexes,
     elapsed_ms, is_correct, points)
  values
    (v_session.id, p_question_id, v_player.id, v_player.team_id, v_chosen,
     v_elapsed, v_correct, v_points)
  on conflict (question_id, player_id) do nothing;

  return query select true, v_elapsed;
end;
$$;

revoke execute on function public.submit_quiz_answer(uuid, text, int[]) from public;
grant execute on function public.submit_quiz_answer(uuid, text, int[])
  to anon, authenticated;

-- ============================================================
-- 手機端的狀態
-- ============================================================

drop function if exists public.get_quiz_play_state(uuid, text);

create or replace function public.get_quiz_play_state(
  p_session_id   uuid,
  p_device_token text
)
returns table (
  phase            text,
  mode             text,
  is_captain       boolean,
  captain_name     text,
  question_id      uuid,
  ordinal          int,
  total            int,
  prompt           text,
  image_url        text,
  options          text[],
  prep_seconds     int,
  answer_seconds   int,
  reveal_seconds   int,
  started_at_ms    bigint,
  server_ms        bigint,
  my_choices       int[],
  correct_indexes  int[],
  my_points        int,
  my_total         int,
  show_prompt      boolean,
  show_options     boolean,
  show_chat        boolean,
  multi            boolean,
  correct_total    int
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    p.effective,
    coalesce(s.config->>'mode', 'team'),
    coalesce(gp.is_captain, false),
    (select c.display_name from public.game_players c
      where c.team_id = gp.team_id and c.is_captain limit 1),
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    -- 關掉就不送。前端藏起來的東西在開發者工具裡看得到，而且白花流量。
    case when p.effective = 'idle' or not d.show_prompt then null
         else q.prompt end,
    case when p.effective = 'idle' or not d.show_prompt then null
         else q.image_url end,
    case when p.effective = 'idle' or not d.show_options then null
         else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    q.reveal_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    a.choice_indexes,
    -- 正解一樣要等到揭曉才送出去
    case when p.effective in ('reveal', 'scoreboard')
         then q.correct_indexes else null end,
    case when p.effective in ('reveal', 'scoreboard')
         then a.points else null end,
    -- 隊長代表賽時，手機上顯示的是全桌的分數，因為那才是「我們的」成績
    case when coalesce(s.config->>'mode', 'team') = 'captain'
         then (select coalesce(sum(t.points), 0)::int
                 from public.quiz_answers t where t.team_id = gp.team_id)
         else (select coalesce(sum(t.points), 0)::int
                 from public.quiz_answers t
                where t.session_id = s.id and t.player_id = gp.id)
    end,
    d.show_prompt,
    d.show_options,
    d.show_chat,
    -- 是不是複選、有幾個正解：畫面上要寫「選 2 個」用的。
    -- 知道個數猜不到是哪幾個，所以不算洩題
    coalesce(q.multi, false),
    cardinality(q.correct_indexes)
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  left join public.game_players gp
         on gp.session_id = s.id and gp.device_token = p_device_token
  left join public.quiz_answers a
         on a.question_id = q.id and a.player_id = gp.id
  cross join lateral (
    select public.quiz_phase_at(
      s.phase,
      case when s.started_at is null or q.id is null then null
           else (extract(epoch from (clock_timestamp() - s.started_at)) * 1000)::bigint end,
      coalesce(q.prep_seconds, 0),
      coalesce(q.answer_seconds, 0),
      coalesce(q.reveal_seconds, 0)
    ) as effective
  ) p
  cross join lateral (
    select
      -- 沒設定過就用預設。舊的場次不必先去後台按一輪才能玩。
      coalesce((s.config->>'showPrompt')::boolean, false)  as show_prompt,
      coalesce((s.config->>'showOptions')::boolean, true)  as show_options,
      coalesce((s.config->>'showChat')::boolean, true)     as show_chat
  ) d
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_play_state(uuid, text) from public;
grant execute on function public.get_quiz_play_state(uuid, text)
  to anon, authenticated;

-- ============================================================
-- 大螢幕的狀態
-- ============================================================

drop function if exists public.get_quiz_stage_state(uuid);

create or replace function public.get_quiz_stage_state(p_session_id uuid)
returns table (
  phase           text,
  session_name    text,
  mode            text,
  question_id     uuid,
  ordinal         int,
  total           int,
  prompt          text,
  image_url       text,
  options         text[],
  prep_seconds    int,
  answer_seconds  int,
  reveal_seconds  int,
  started_at_ms   bigint,
  server_ms       bigint,
  answered_count  int,
  player_count    int,
  correct_indexes int[],
  option_counts   int[],
  multi           boolean
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    p.effective,
    s.name,
    m.mode,
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    case when p.effective = 'idle' then null else q.prompt end,
    case when p.effective = 'idle' then null else q.image_url end,
    case when p.effective = 'idle' then null else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    q.reveal_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    (select count(*)::int from public.quiz_answers a where a.question_id = q.id),
    -- 分母是「有資格作答的人數」：隊長代表賽時是有隊長的桌數，
    -- 否則是入座人數。用錯分母會讓大螢幕永遠顯示不到滿
    case when m.mode = 'captain'
         then (select count(*)::int from public.game_players gp
                where gp.session_id = s.id and gp.is_captain)
         else (select count(*)::int from public.game_players gp
                where gp.session_id = s.id)
    end,
    case when p.effective in ('reveal', 'scoreboard')
         then q.correct_indexes else null end,
    /*
      每個選項被幾個人選。

      複選題一個人會出現在好幾個長條裡，所以這幾個數字加起來
      會大於作答人數——那是對的，長條圖問的是「這個選項幾個人選」，
      不是「怎麼把人分配掉」。
    */
    case when p.effective in ('reveal', 'scoreboard') then array(
      select count(a.id)::int from generate_series(0, 3) g
       left join public.quiz_answers a
              on a.question_id = q.id and a.choice_indexes @> array[g]
       group by g order by g
    ) else null end,
    coalesce(q.multi, false)
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  cross join lateral (select coalesce(s.config->>'mode', 'team') as mode) m
  cross join lateral (
    select public.quiz_phase_at(
      s.phase,
      case when s.started_at is null or q.id is null then null
           else (extract(epoch from (clock_timestamp() - s.started_at)) * 1000)::bigint end,
      coalesce(q.prep_seconds, 0),
      coalesce(q.answer_seconds, 0),
      coalesce(q.reveal_seconds, 0)
    ) as effective
  ) p
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_stage_state(uuid) from public;
grant execute on function public.get_quiz_stage_state(uuid)
  to anon, authenticated;

notify pgrst, 'reload schema';
