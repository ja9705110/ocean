-- ============================================================
-- 線上冷知識測驗：只安裝測驗需要的部分
-- ============================================================
--
-- 什麼時候用這一份：資料庫已經跑過 setup_all.sql，只是要補上測驗。
--
-- 前提：events 這張表已經存在。還沒有的話請先跑 setup_all.sql。
--
-- 使用方式：
--   1. Supabase → SQL Editor → 開新查詢
--   2. 整份貼上，按 Ctrl/Cmd + A 全選
--   3. 按 Run
--   4. 看最下方的驗證結果
--
-- 為什麼要全選：SQL Editor 在腳本很長時，若只把游標放在某一段，
-- 按 Run 可能只執行游標所在的那一段，造成「跑了卻沒生效」。
--
-- ============================================================



-- ############################################################
-- 來源：20261202090000_t1_trivia
-- ############################################################

-- T1：線上冷知識測驗
--
-- 任何人點連結就能玩：填一個暱稱、十題選擇題、答對又答得快分數越高，
-- 最後看排行榜，排行榜底下接一段週年回顧。
--
-- 為什麼不沿用既有的「海洋問答」：
--
--   海洋問答是主持人驅動的——台上按下一題，全場同時作答，
--   分數算到桌，而且要先掃桌卡入座。它的節奏由台上那個人決定。
--   冷知識測驗相反，每個人自己一題一題往下走，只要一個暱稱。
--
--   兩者的生命週期完全不同。硬塞進同一組資料表，每一支函式都要
--   多一個 if，而那些 if 會散在三十幾個地方。分開寫反而少。
--
-- 三個安全上的決定，跟海洋問答同一套：
--
-- 1. trivia_questions 對匿名完全關閉。裡面有正解，開了等於公布答案。
--    題目一律透過函式送出，而且送出去的那一份不含 correct_index。
--
-- 2. 時間由伺服器算。題目送出的時刻記在資料庫，答案送回來時
--    用伺服器自己的時鐘相減——前端送來的時間戳一律不採信，
--    否則改一個數字就能宣稱自己零點零一秒答完。
--
-- 3. trivia_runs 對匿名關閉。那裡面有 device_token，
--    開了就能把別人的作答紀錄撈光，也能冒用別人的場次。
--    排行榜只走函式，而函式只送暱稱與分數。
--
-- 此檔可重複執行。

-- ============================================================
-- 測驗的設定：標題、說明、背景音樂、結束後的週年回顧
-- ============================================================

alter table public.events
  add column if not exists trivia_config jsonb not null default '{}'::jsonb;

-- ============================================================
-- 題目
-- ============================================================

create table if not exists public.trivia_questions (
  id            uuid primary key default gen_random_uuid(),
  event_id      uuid not null references public.events(id) on delete cascade,
  ordinal       int  not null,
  prompt        text not null,
  options       text[] not null,
  correct_index int  not null,
  -- 答完之後顯示的那段說明。冷知識的重點其實是這一段，
  -- 不是答對答錯——所以它跟題目一樣是必填欄位的地位
  explanation   text not null default '',
  seconds       int  not null default 20,
  points        int  not null default 1000,
  created_at    timestamptz not null default now(),

  constraint trivia_questions_options_four
    check (array_length(options, 1) = 4),
  constraint trivia_questions_correct_range
    check (correct_index between 0 and 3),
  constraint trivia_questions_seconds_range
    check (seconds between 5 and 120),
  constraint trivia_questions_points_range
    check (points between 100 and 5000),
  constraint trivia_questions_prompt_length
    check (char_length(btrim(prompt)) between 1 and 300)
);

create unique index if not exists trivia_questions_order_idx
  on public.trivia_questions (event_id, ordinal);

alter table public.trivia_questions enable row level security;

-- 匿名一律讀不到：這張表裡有正解
drop policy if exists trivia_questions_host_all on public.trivia_questions;
create policy trivia_questions_host_all on public.trivia_questions
  for all to authenticated
  using (exists (select 1 from public.events e
                  where e.id = trivia_questions.event_id
                    and e.host_id = auth.uid()))
  with check (exists (select 1 from public.events e
                       where e.id = trivia_questions.event_id
                         and e.host_id = auth.uid()));

-- ============================================================
-- 一次作答（一個人玩一輪）
-- ============================================================

create table if not exists public.trivia_runs (
  id            uuid primary key default gen_random_uuid(),
  event_id      uuid not null references public.events(id) on delete cascade,
  device_token  text not null,
  nickname      text not null,
  started_at    timestamptz not null default now(),
  -- 答完最後一題才會有值。中途離開的那些不進排行榜
  finished_at   timestamptz,
  total_points  int    not null default 0,
  correct_count int    not null default 0,
  total_ms      bigint not null default 0,
  -- 目前出到第幾題，以及那一題是什麼時候送出去的。
  -- 倒數與計分都以 served_at 為準，重新整理不會讓時間重來
  served_ordinal int not null default 0,
  served_at      timestamptz,

  constraint trivia_runs_nickname_length
    check (char_length(btrim(nickname)) between 1 and 16)
);

create index if not exists trivia_runs_board_idx
  on public.trivia_runs (event_id, total_points desc, total_ms asc)
  where finished_at is not null;

create index if not exists trivia_runs_device_idx
  on public.trivia_runs (event_id, device_token);

alter table public.trivia_runs enable row level security;

-- 匿名讀不到：有 device_token。排行榜走函式
drop policy if exists trivia_runs_host_read on public.trivia_runs;
create policy trivia_runs_host_read on public.trivia_runs
  for select to authenticated
  using (exists (select 1 from public.events e
                  where e.id = trivia_runs.event_id
                    and e.host_id = auth.uid()));

-- ============================================================
-- 每一題的作答
-- ============================================================

create table if not exists public.trivia_answers (
  id           uuid primary key default gen_random_uuid(),
  run_id       uuid not null references public.trivia_runs(id) on delete cascade,
  question_id  uuid not null references public.trivia_questions(id) on delete cascade,
  ordinal      int  not null,
  -- -1 代表時間到沒有作答
  choice_index int  not null,
  is_correct   boolean not null,
  elapsed_ms   int  not null,
  points       int  not null,
  created_at   timestamptz not null default now(),

  -- 一題只能答一次。連點兩下不該變成兩筆
  unique (run_id, question_id),
  constraint trivia_answers_choice_range
    check (choice_index between -1 and 3)
);

alter table public.trivia_answers enable row level security;

drop policy if exists trivia_answers_host_read on public.trivia_answers;
create policy trivia_answers_host_read on public.trivia_answers
  for select to authenticated
  using (exists (select 1 from public.trivia_runs r
                  join public.events e on e.id = r.event_id
                 where r.id = trivia_answers.run_id
                   and e.host_id = auth.uid()));

-- ============================================================
-- 計分
-- ============================================================

/*
  答對才有分，而且越快越高：base × (0.4 + 0.6 × 剩餘時間比例)。

    一按就答對   1000
    用掉一半      700
    快超時        400
    答錯或超時      0

  下限 0.4 是刻意的。想清楚才按的人不該跟完全沒答的人一樣，
  但沒有速度差又不好玩。四成到十成之間，快的人大概領先兩倍多，
  差得出來也追得回來。

  這一支要跟前端的 triviaPoints() 完全一致——畫面上那個
  「現在按值幾分」是前端自己跑的，兩邊不一樣的話，
  寫 900 卻拿到 700，玩的人會覺得被坑。check:game 有一條在比對。
*/
create or replace function public.trivia_award_points(
  p_base       int,
  p_elapsed_ms numeric,
  p_limit_ms   numeric,
  p_correct    boolean
)
returns int
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
    when not p_correct or p_limit_ms <= 0 then 0
    -- 超時一律 0：留著畫面不答不該還有分數
    when p_elapsed_ms > p_limit_ms then 0
    else round(
      p_base * (0.4 + 0.6 * (1 - least(greatest(p_elapsed_ms, 0), p_limit_ms) / p_limit_ms))
    )::int
  end;
$$;

revoke execute on function public.trivia_award_points(int, numeric, numeric, boolean) from public;
grant execute on function public.trivia_award_points(int, numeric, numeric, boolean) to anon, authenticated;

/*
  網路來回的寬限。

  手機在最後一刻按下去，封包晚個兩三百毫秒才到是常態。
  沒有寬限的話那一下會被算成超時、0 分，而玩的人明明看到
  自己在時間內按了。寬限內的遲到一律當成「壓線答對」（底分），
  超過就是真的沒答。

  跟海洋問答的 quiz_answer_grace_ms 分開：那邊是全場同時作答，
  這邊是各自一題一題走，情境不同，數字也不必綁在一起。
*/
create or replace function public.trivia_grace_ms()
returns int
language sql
immutable
set search_path = public, pg_temp
as $$ select 1500 $$;

revoke execute on function public.trivia_grace_ms() from public;
grant execute on function public.trivia_grace_ms() to anon, authenticated;

-- ============================================================
-- 開場：這場測驗長什麼樣子
-- ============================================================

drop function if exists public.get_trivia_intro(text);

create or replace function public.get_trivia_intro(p_code text)
returns table (
  event_id       uuid,
  event_name     text,
  config         jsonb,
  question_total int,
  player_count   int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    e.id,
    e.name,
    coalesce(e.trivia_config, '{}'::jsonb),
    (select count(*)::int from public.trivia_questions q where q.event_id = e.id),
    -- 玩過的人數。開場寫「已經有 N 個人玩過」比空蕩蕩的畫面好
    (select count(distinct r.device_token)::int
       from public.trivia_runs r
      where r.event_id = e.id and r.finished_at is not null)
  from public.events e
  where upper(e.code) = upper(btrim(p_code));
$$;

revoke execute on function public.get_trivia_intro(text) from public;
grant execute on function public.get_trivia_intro(text) to anon, authenticated;

-- ============================================================
-- 開始一輪
-- ============================================================

drop function if exists public.start_trivia_run(text, text, text);

create or replace function public.start_trivia_run(
  p_code         text,
  p_device_token text,
  p_nickname     text
)
returns table (run_id uuid, question_total int)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
  v_total int;
  v_nick  text;
  v_run   uuid;
begin
  select * into v_event from public.events e
   where upper(e.code) = upper(btrim(p_code));

  if v_event.id is null then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if coalesce(v_event.trivia_config->>'isOpen', 'true') = 'false' then
    raise exception 'TRIVIA_CLOSED';
  end if;

  select count(*)::int into v_total
    from public.trivia_questions q where q.event_id = v_event.id;

  if v_total = 0 then
    raise exception 'NO_QUESTIONS';
  end if;

  v_nick := btrim(coalesce(p_nickname, ''));
  if char_length(v_nick) = 0 then
    raise exception 'NICKNAME_REQUIRED';
  end if;
  v_nick := left(v_nick, 16);

  if coalesce(btrim(p_device_token), '') = '' then
    raise exception 'DEVICE_REQUIRED';
  end if;

  /*
    每次開始都是新的一輪，不覆蓋舊的。

    重玩是允許的——這是給大家玩的，不是考試。排行榜只取
    每台裝置最好的那一輪，所以重玩不會洗榜，只會把自己往上推。
  */
  insert into public.trivia_runs (event_id, device_token, nickname)
  values (v_event.id, btrim(p_device_token), v_nick)
  returning id into v_run;

  return query select v_run, v_total;
end;
$$;

revoke execute on function public.start_trivia_run(text, text, text) from public;
grant execute on function public.start_trivia_run(text, text, text) to anon, authenticated;

-- ============================================================
-- 下一題
-- ============================================================

drop function if exists public.trivia_next_question(uuid, text);

create or replace function public.trivia_next_question(
  p_run_id       uuid,
  p_device_token text
)
returns table (
  ordinal       int,
  total         int,
  prompt        text,
  options       text[],
  seconds       int,
  points        int,
  served_at_ms  bigint,
  server_ms     bigint
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_run    public.trivia_runs;
  v_total  int;
  v_next   int;
  v_q      public.trivia_questions;
begin
  select * into v_run from public.trivia_runs r
   where r.id = p_run_id and r.device_token = btrim(p_device_token);

  if v_run.id is null then
    raise exception 'RUN_NOT_FOUND';
  end if;

  select count(*)::int into v_total
    from public.trivia_questions q where q.event_id = v_run.event_id;

  -- 答過幾題就輪到第幾＋1 題
  select count(*)::int + 1 into v_next
    from public.trivia_answers a where a.run_id = v_run.id;

  if v_next > v_total then
    -- 全部答完了。結算一次就好，重複呼叫不會蓋掉時間
    update public.trivia_runs as r
       set finished_at = coalesce(r.finished_at, clock_timestamp())
     where r.id = v_run.id;
    return;
  end if;

  select * into v_q from public.trivia_questions q
   where q.event_id = v_run.event_id and q.ordinal = v_next;

  if v_q.id is null then
    raise exception 'QUESTION_MISSING';
  end if;

  /*
    送出時刻只記一次。

    重新整理、切出去再切回來，拿到的都是同一個 served_at，
    倒數接著跑而不是重來——否則只要一直重整就有無限時間。
  */
  if v_run.served_ordinal is distinct from v_next or v_run.served_at is null then
    update public.trivia_runs as r
       set served_ordinal = v_next, served_at = clock_timestamp()
     where r.id = v_run.id
    returning r.* into v_run;
  end if;

  return query
  select
    v_next,
    v_total,
    v_q.prompt,
    v_q.options,
    v_q.seconds,
    v_q.points,
    (extract(epoch from v_run.served_at) * 1000)::bigint,
    (extract(epoch from clock_timestamp()) * 1000)::bigint;
end;
$$;

revoke execute on function public.trivia_next_question(uuid, text) from public;
grant execute on function public.trivia_next_question(uuid, text) to anon, authenticated;

-- ============================================================
-- 作答
-- ============================================================

drop function if exists public.submit_trivia_answer(uuid, text, int);

create or replace function public.submit_trivia_answer(
  p_run_id       uuid,
  p_device_token text,
  p_choice_index int
)
returns table (
  is_correct    boolean,
  correct_index int,
  points        int,
  explanation   text,
  total_points  int,
  is_last       boolean
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_run      public.trivia_runs;
  v_q        public.trivia_questions;
  v_total    int;
  v_elapsed  numeric;
  v_limit    numeric;
  v_scored   numeric;
  v_correct  boolean;
  v_points   int;
  v_existing public.trivia_answers;
begin
  if p_choice_index is null or p_choice_index < -1 or p_choice_index > 3 then
    raise exception 'BAD_CHOICE';
  end if;

  select * into v_run from public.trivia_runs r
   where r.id = p_run_id and r.device_token = btrim(p_device_token);

  if v_run.id is null then
    raise exception 'RUN_NOT_FOUND';
  end if;

  if v_run.served_at is null or v_run.served_ordinal < 1 then
    raise exception 'NO_QUESTION_SERVED';
  end if;

  select * into v_q from public.trivia_questions q
   where q.event_id = v_run.event_id and q.ordinal = v_run.served_ordinal;

  if v_q.id is null then
    raise exception 'QUESTION_MISSING';
  end if;

  /*
    同一題再送一次就把上一次的結果原樣回去。

    手機連點兩下、或是送出的瞬間網路重試，都會變成第二次呼叫。
    報錯的話畫面會跳一個看不懂的訊息；回同一個結果，
    使用者只會覺得「按到了」。
  */
  select * into v_existing from public.trivia_answers a
   where a.run_id = v_run.id and a.question_id = v_q.id;

  if v_existing.id is not null then
    select count(*)::int into v_total
      from public.trivia_questions q where q.event_id = v_run.event_id;
    return query
    select v_existing.is_correct, v_q.correct_index, v_existing.points,
           v_q.explanation, v_run.total_points, v_existing.ordinal >= v_total;
    return;
  end if;

  v_limit   := v_q.seconds * 1000;
  v_elapsed := extract(epoch from (clock_timestamp() - v_run.served_at)) * 1000;

  /*
    寬限期內的遲到算「壓線」，不算超時。

    手機在最後一刻按下去，封包晚兩三百毫秒才到是常態——
    那一下在使用者眼裡明明按在時間內。超過寬限才是真的沒答完。
  */
  if v_elapsed <= v_limit + public.trivia_grace_ms() then
    v_scored := least(v_elapsed, v_limit);
  else
    v_scored := v_limit + 1;
  end if;

  v_correct := p_choice_index >= 0 and p_choice_index = v_q.correct_index;
  v_points  := public.trivia_award_points(v_q.points, v_scored, v_limit, v_correct);

  insert into public.trivia_answers
    (run_id, question_id, ordinal, choice_index, is_correct, elapsed_ms, points)
  values
    (v_run.id, v_q.id, v_q.ordinal, p_choice_index, v_correct,
     least(greatest(v_elapsed, 0), 2147483647)::int, v_points);

  select count(*)::int into v_total
    from public.trivia_questions q where q.event_id = v_run.event_id;

  /*
    一定要用別名把右邊那幾個欄位指明白。

    total_points 同時是這支函式 RETURNS TABLE 的欄位名稱，
    不加別名的話 PostgreSQL 分不出「資料表的那一欄」還是「回傳值那一欄」，
    直接報 column reference is ambiguous。
  */
  update public.trivia_runs as r
     set total_points  = r.total_points + v_points,
         correct_count = r.correct_count + case when v_correct then 1 else 0 end,
         total_ms      = r.total_ms + least(greatest(v_elapsed, 0), 2147483647)::bigint,
         finished_at   = case when v_q.ordinal >= v_total
                              then coalesce(r.finished_at, clock_timestamp())
                              else r.finished_at end
   where r.id = v_run.id
  returning r.* into v_run;

  return query
  select v_correct, v_q.correct_index, v_points, v_q.explanation,
         v_run.total_points, v_q.ordinal >= v_total;
end;
$$;

revoke execute on function public.submit_trivia_answer(uuid, text, int) from public;
grant execute on function public.submit_trivia_answer(uuid, text, int) to anon, authenticated;

-- ============================================================
-- 排行榜
-- ============================================================

/*
  一台裝置只佔一列，取它最好的那一輪。

  重玩是允許的，但不能洗榜——同一個人玩十次就佔十個名次的話，
  排行榜會變成「誰最閒」。取最好的那一輪，重玩只會把自己往上推。

  device_token 不會出現在回傳值裡，只用來決定「哪一列是我」。
*/
drop function if exists public.trivia_leaderboard(text, int, text);

create or replace function public.trivia_leaderboard(
  p_code         text,
  p_limit        int default 20,
  p_device_token text default null
)
returns table (
  rank          int,
  nickname      text,
  total_points  int,
  correct_count int,
  total_ms      bigint,
  mine          boolean
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with best as (
    select distinct on (r.device_token)
           r.device_token, r.nickname, r.total_points, r.correct_count, r.total_ms
      from public.trivia_runs r
      join public.events e on e.id = r.event_id
     where upper(e.code) = upper(btrim(p_code))
       and r.finished_at is not null
     order by r.device_token, r.total_points desc, r.total_ms asc
  )
  select
    (row_number() over (order by b.total_points desc, b.total_ms asc))::int,
    b.nickname,
    b.total_points,
    b.correct_count,
    b.total_ms,
    p_device_token is not null and b.device_token = btrim(p_device_token)
  from best b
  order by b.total_points desc, b.total_ms asc
  limit greatest(1, least(coalesce(p_limit, 20), 100));
$$;

revoke execute on function public.trivia_leaderboard(text, int, text) from public;
grant execute on function public.trivia_leaderboard(text, int, text) to anon, authenticated;

/*
  我排第幾、總共幾個人。

  前二十名之外的人也想知道自己的名次——只給前二十名的話，
  多數人看完排行榜的感想是「跟我無關」。
*/
drop function if exists public.trivia_my_standing(uuid, text);

create or replace function public.trivia_my_standing(
  p_run_id       uuid,
  p_device_token text
)
returns table (
  rank         int,
  player_count int,
  total_points int,
  correct_count int,
  total_ms     bigint,
  nickname     text
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with me as (
    select r.* from public.trivia_runs r
     where r.id = p_run_id and r.device_token = btrim(p_device_token)
  ),
  best as (
    select distinct on (r.device_token)
           r.device_token, r.total_points, r.total_ms
      from public.trivia_runs r
     where r.event_id = (select event_id from me)
       and r.finished_at is not null
     order by r.device_token, r.total_points desc, r.total_ms asc
  )
  select
    (select count(*)::int + 1 from best b
      where b.total_points > (select m.total_points from me m)
         or (b.total_points = (select m.total_points from me m)
             and b.total_ms < (select m.total_ms from me m))),
    (select count(*)::int from best),
    (select m.total_points from me m),
    (select m.correct_count from me m),
    (select m.total_ms from me m),
    (select m.nickname from me m)
  where exists (select 1 from me);
$$;

revoke execute on function public.trivia_my_standing(uuid, text) from public;
grant execute on function public.trivia_my_standing(uuid, text) to anon, authenticated;

-- ============================================================
-- 出題（主持人）
-- ============================================================

drop function if exists public.list_trivia_questions(uuid);

create or replace function public.list_trivia_questions(p_event_id uuid)
returns table (
  id            uuid,
  ordinal       int,
  prompt        text,
  options       text[],
  correct_index int,
  explanation   text,
  seconds       int,
  points        int,
  answer_count  int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select q.id, q.ordinal, q.prompt, q.options, q.correct_index,
         q.explanation, q.seconds, q.points,
         (select count(*)::int from public.trivia_answers a
           where a.question_id = q.id)
    from public.trivia_questions q
   where q.event_id = p_event_id
     and exists (select 1 from public.events e
                  where e.id = p_event_id and e.host_id = auth.uid())
   order by q.ordinal;
$$;

revoke execute on function public.list_trivia_questions(uuid) from public;
grant execute on function public.list_trivia_questions(uuid) to authenticated;

drop function if exists public.upsert_trivia_question(uuid, uuid, text, text[], int, text, int, int);

create or replace function public.upsert_trivia_question(
  p_event_id      uuid,
  p_question_id   uuid,
  p_prompt        text,
  p_options       text[],
  p_correct_index int,
  p_explanation   text,
  p_seconds       int,
  p_points        int
)
returns uuid
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_id   uuid;
  v_next int;
begin
  if not exists (select 1 from public.events e
                  where e.id = p_event_id and e.host_id = auth.uid()) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  if array_length(p_options, 1) is distinct from 4 then
    raise exception 'NEED_FOUR_OPTIONS';
  end if;

  if p_question_id is null then
    select coalesce(max(q.ordinal), 0) + 1 into v_next
      from public.trivia_questions q where q.event_id = p_event_id;

    insert into public.trivia_questions
      (event_id, ordinal, prompt, options, correct_index, explanation, seconds, points)
    values
      (p_event_id, v_next, btrim(p_prompt), p_options, p_correct_index,
       coalesce(btrim(p_explanation), ''), p_seconds, p_points)
    returning id into v_id;
  else
    update public.trivia_questions q
       set prompt        = btrim(p_prompt),
           options       = p_options,
           correct_index = p_correct_index,
           explanation   = coalesce(btrim(p_explanation), ''),
           seconds       = p_seconds,
           points        = p_points
     where q.id = p_question_id and q.event_id = p_event_id
    returning q.id into v_id;

    if v_id is null then
      raise exception 'QUESTION_NOT_FOUND';
    end if;
  end if;

  return v_id;
end;
$$;

revoke execute on function public.upsert_trivia_question(uuid, uuid, text, text[], int, text, int, int) from public;
grant execute on function public.upsert_trivia_question(uuid, uuid, text, text[], int, text, int, int) to authenticated;

drop function if exists public.delete_trivia_question(uuid);

create or replace function public.delete_trivia_question(p_question_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_event uuid;
begin
  select q.event_id into v_event from public.trivia_questions q
   where q.id = p_question_id
     and exists (select 1 from public.events e
                  where e.id = q.event_id and e.host_id = auth.uid());

  if v_event is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  delete from public.trivia_questions q where q.id = p_question_id;

  /*
    題號要補起來，否則第 3 題被刪掉之後出題會跳號然後卡住
    （trivia_next_question 找不到第 2 題就直接 QUESTION_MISSING）。

    分兩段走：先全部搬到負數，再翻回正數。

    一次 UPDATE 做不到——唯一索引是逐列檢查的，而 PostgreSQL
    不保證更新哪一列在先。剩下 2、3 兩題要變成 1、2 時，
    如果 3→2 先發生，那一刻 2 還沒讓出來，直接撞上唯一索引。
    負數區不可能跟正數撞，所以中繼一下最省事。
  */
  with ordered as (
    select q.id, row_number() over (order by q.ordinal) as rn
      from public.trivia_questions q where q.event_id = v_event
  )
  update public.trivia_questions q
     set ordinal = -o.rn
    from ordered o
   where q.id = o.id;

  update public.trivia_questions q
     set ordinal = -q.ordinal
   where q.event_id = v_event and q.ordinal < 0;
end;
$$;

revoke execute on function public.delete_trivia_question(uuid) from public;
grant execute on function public.delete_trivia_question(uuid) to authenticated;

drop function if exists public.move_trivia_question(uuid, int);

create or replace function public.move_trivia_question(
  p_question_id uuid,
  p_direction   int
)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_event uuid;
  v_from  int;
  v_to    int;
  v_other uuid;
begin
  select q.event_id, q.ordinal into v_event, v_from
    from public.trivia_questions q
   where q.id = p_question_id
     and exists (select 1 from public.events e
                  where e.id = q.event_id and e.host_id = auth.uid());

  if v_event is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  v_to := v_from + case when p_direction < 0 then -1 else 1 end;

  select q.id into v_other from public.trivia_questions q
   where q.event_id = v_event and q.ordinal = v_to;

  -- 已經在頭或尾就什麼都不做，不要報錯
  if v_other is null then
    return;
  end if;

  -- 唯一索引擋著，不能直接對調，先挪到一個不可能的題號
  update public.trivia_questions set ordinal = -1 where id = p_question_id;
  update public.trivia_questions set ordinal = v_from where id = v_other;
  update public.trivia_questions set ordinal = v_to where id = p_question_id;
end;
$$;

revoke execute on function public.move_trivia_question(uuid, int) from public;
grant execute on function public.move_trivia_question(uuid, int) to authenticated;

/*
  清掉所有作答紀錄。

  測試時自己玩了幾輪，正式開放前要清乾淨。
  跟刪活動一樣要打名稱確認——排行榜清掉就回不來了。
*/
drop function if exists public.reset_trivia_runs(uuid, text);

create or replace function public.reset_trivia_runs(
  p_event_id uuid,
  p_confirm  text
)
returns int
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_name    text;
  v_deleted int;
begin
  select e.name into v_name from public.events e
   where e.id = p_event_id and e.host_id = auth.uid();

  if v_name is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  if btrim(coalesce(p_confirm, '')) is distinct from btrim(v_name) then
    raise exception 'NAME_MISMATCH';
  end if;

  delete from public.trivia_runs r where r.event_id = p_event_id;
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke execute on function public.reset_trivia_runs(uuid, text) from public;
grant execute on function public.reset_trivia_runs(uuid, text) to authenticated;


-- ============================================================
-- 重載 PostgREST 結構快取
-- ============================================================
notify pgrst, 'reload schema';
select pg_notify('pgrst', 'reload schema');

-- ============================================================
-- 驗證：函式在不在，以及前端的身分有沒有權限呼叫
-- ============================================================
-- 「缺少」代表這份腳本沒跑完。
-- 「沒有權限」代表建立了但 grant 沒生效，PostgREST 一樣會說找不到。
with expected(fn, who) as (
  values
    ('get_trivia_intro',       'anon'),
    ('start_trivia_run',       'anon'),
    ('trivia_next_question',   'anon'),
    ('submit_trivia_answer',   'anon'),
    ('trivia_leaderboard',     'anon'),
    ('trivia_my_standing',     'anon'),
    ('trivia_award_points',    'anon'),
    ('list_trivia_questions',  'authenticated'),
    ('upsert_trivia_question', 'authenticated'),
    ('delete_trivia_question', 'authenticated'),
    ('move_trivia_question',   'authenticated'),
    ('reset_trivia_runs',      'authenticated')
)
select
  e.fn as 函式名稱,
  case
    when p.oid is null then '缺少'
    when not has_function_privilege(e.who, p.oid, 'execute') then '沒有權限'
    else '已建立'
  end as 狀態
from expected e
left join pg_proc p
       on p.proname = e.fn and p.pronamespace = 'public'::regnamespace
order by 狀態, e.fn;

-- 資料表
with expected(obj) as (
  values ('trivia_questions'), ('trivia_runs'), ('trivia_answers')
)
select
  e.obj as 資料表,
  case when c.oid is null then '缺少' else '已建立' end as 狀態
from expected e
left join pg_class c
       on c.relname = e.obj
      and c.relnamespace = 'public'::regnamespace
      and c.relkind = 'r'
order by 狀態, e.obj;

-- 匿名不能直接讀題目（裡面有正解）與作答紀錄（裡面有 device_token）
select
  case when has_table_privilege('anon', 'public.trivia_questions', 'select')
       then '危險：匿名讀得到題目' else '正常：匿名讀不到題目' end as 題目,
  case when has_table_privilege('anon', 'public.trivia_runs', 'select')
       then '危險：匿名讀得到作答紀錄' else '正常：匿名讀不到作答紀錄' end as 作答紀錄;

-- 計分（答對才有分，越快越高）
select
  public.trivia_award_points(1000, 0, 20000, true)     as "一按就答對",
  public.trivia_award_points(1000, 10000, 20000, true) as "用掉一半",
  public.trivia_award_points(1000, 20000, 20000, true) as "壓線答對",
  public.trivia_award_points(1000, 20001, 20000, true) as "超時",
  public.trivia_award_points(1000, 0, 20000, false)    as "答錯";
