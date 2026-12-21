-- ============================================================
-- T5：冷知識測驗加上複選題
-- ============================================================
--
-- 每一題各自決定是單選還是複選，不是整份測驗一起。
--
-- 一題最多兩個正解。這不是為了限制出題，是計分公式的前提：
-- 正解放寬到三個的話，四個全勾會變成 (3−1)/3，還有三分之二的分數。
--
-- 計分（答對幾個算幾個）：
--
--   得分比例 = (選對的個數 − 選錯的個數) ÷ 正解總數，最低 0
--   最後得分 = 題目分數 × 速度倍率 × 得分比例
--
-- 正解是 A、C 的話：
--   只選 A        → 1/2 的分
--   選 A、C       → 滿分
--   選 A、B       → 0 分（對一個錯一個，抵銷掉）
--   四個全選      → 0 分（對兩個錯兩個）
--   什麼都沒選    → 0 分
--
-- 「全選就有分」是這種題型最容易出的漏洞，扣掉選錯的就堵住了。
-- 現場如果有人全選卻拿到分數，那一題就等於白出。
--
-- 速度倍率沿用原本的（秒答 1.0、壓線 0.4），所以單選題的分數
-- 跟改之前完全一樣——只有一個正解時得分比例必定是 0 或 1。
-- ============================================================

-- ============================================================
-- 選項編號的合法性
-- ============================================================
--
-- 寫成函式是因為 CHECK 裡面不能放子查詢，而「有沒有重複」
-- 非得去重比對不可。immutable 才能用在 CHECK 上。
-- ============================================================

create or replace function public.trivia_indexes_ok(p_indexes int[])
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

revoke execute on function public.trivia_indexes_ok(int[]) from public;
grant execute on function public.trivia_indexes_ok(int[]) to anon, authenticated;

-- ============================================================
-- 題目：多個正解
-- ============================================================

alter table public.trivia_questions
  add column if not exists correct_indexes int[] not null default '{}';

alter table public.trivia_questions
  add column if not exists multi boolean not null default false;

-- 既有的題目搬過來。只跑一次：已經搬過的 correct_indexes 不是空的
do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'trivia_questions'
       and column_name = 'correct_index'
  ) then
    execute $x$
      update public.trivia_questions
         set correct_indexes = array[correct_index]
       where cardinality(correct_indexes) = 0
    $x$;
  end if;
end;
$$;

do $$
begin
  alter table public.trivia_questions
    add constraint trivia_questions_correct_indexes_ok
    -- 最多兩個正解。上限是計分公式的前提，不是隨便訂的——
    -- 放寬到三個的話「全選」就會拿得到分數
    check (cardinality(correct_indexes) between 1 and 2
           and public.trivia_indexes_ok(correct_indexes))
    not valid;
exception
  when duplicate_object then null;
end;
$$;

/*
  correct_index 改成「自動算出來的」欄位。

  不能直接砍掉。setup_trivia.sql 是把所有 migration 接起來重複執行的，
  而 T1 的 list_trivia_questions 是 language sql——這種函式在「建立」
  的當下就會檢查欄位存不存在。砍掉之後重跑，會停在 T1 那一行報
  「column t.correct_index does not exist」，整份安裝檔裝不完。
  （C40 的 phase 約束也是同一類問題。）

  改成 generated column 之後：
    - 正解只有 correct_indexes 一份，不會有兩份各說各話
    - 舊的函式照樣讀得到，重跑不會壞
    - 這一欄永遠等於第一個正解，不會停在舊值
*/
do $$
begin
  -- 已經換過就不用再動
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'trivia_questions'
       and column_name = 'correct_index' and is_generated = 'ALWAYS'
  ) then
    return;
  end if;

  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'trivia_questions'
       and column_name = 'correct_index'
  ) then
    -- 資料在上面已經搬進 correct_indexes 了，這裡砍的是空殼
    alter table public.trivia_questions drop column correct_index;
  end if;

  alter table public.trivia_questions
    add column correct_index int
    generated always as (correct_indexes[1]) stored;
end;
$$;

-- ============================================================
-- 作答：多個選擇
-- ============================================================

alter table public.trivia_answers
  add column if not exists choice_indexes int[] not null default '{}';

do $$
begin
  if exists (
    select 1 from information_schema.columns
     where table_schema = 'public' and table_name = 'trivia_answers'
       and column_name = 'choice_index'
  ) then
    -- -1 是舊的「沒作答」，對應到空陣列
    execute $x$
      update public.trivia_answers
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
  alter table public.trivia_answers
    add constraint trivia_answers_choice_indexes_ok
    check (public.trivia_indexes_ok(choice_indexes))
    not valid;
exception
  when duplicate_object then null;
end;
$$;

alter table public.trivia_answers drop column if exists choice_index;

-- ============================================================
-- 計分
-- ============================================================

/*
  速度倍率。

  從原本的 trivia_award_points 裡拆出來，好讓單選與複選共用
  同一段速度計算——兩邊各寫一次的話，哪天改了下限只改到一邊，
  畫面寫 900、結算拿 700，玩的人會覺得被坑。
*/
create or replace function public.trivia_speed_factor(
  p_elapsed_ms numeric,
  p_limit_ms   numeric
)
returns numeric
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
    when p_limit_ms <= 0 then 0
    when p_elapsed_ms > p_limit_ms then 0
    else 0.4 + 0.6 * (1 - least(greatest(p_elapsed_ms, 0), p_limit_ms) / p_limit_ms)
  end;
$$;

revoke execute on function public.trivia_speed_factor(numeric, numeric) from public;
grant execute on function public.trivia_speed_factor(numeric, numeric)
  to anon, authenticated;

/*
  得分比例 = 選對的比例 − 選錯的比例，最低 0。

    選對的比例 = 選到的正解 ÷ 正解總數
    選錯的比例 = 選到的錯誤選項 ÷ 錯誤選項總數

  為什麼不是「(選對 − 選錯) ÷ 正解總數」：
  那個版本在正解有三個的時候會破功。四個全選是選對 3 個、
  選錯 1 個，(3−1)/3 還有三分之二的分數——等於鼓勵大家全部勾。
  check:game 的「不管正解是哪幾個，全選一律 0 分」就是在守這件事。

  改成兩個比例相減之後，全選必定是 1 − 1 = 0，
  跟正解有幾個完全無關。

  四個選項全是正解的話沒有錯誤選項可選，選錯的比例固定為 0。
*/
drop function if exists public.trivia_score_ratio(int[], int[], int);

/*
  得分比例 = (選對的個數 − 選錯的個數) ÷ 正解總數，最低 0。

  一句話：選錯一個就抵銷一個選對的。

  正解最多兩個（trivia_questions_correct_indexes_ok 擋著），
  所以「四個全勾」必定拿不到分數：
    正解一個 → 選對 1、選錯 3 → (1−3)/1 是負的 → 0
    正解兩個 → 選對 2、選錯 2 → (2−2)/2 → 0

  正解上限如果哪天放寬到三個，這條公式就會破：
  全選變成 (3−1)/3，還有三分之二的分數，等於鼓勵大家全部勾。
  check:game 的「不管正解是哪幾個，全選一律 0 分」在守這件事。
*/
create or replace function public.trivia_score_ratio(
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

revoke execute on function public.trivia_score_ratio(int[], int[]) from public;
grant execute on function public.trivia_score_ratio(int[], int[])
  to anon, authenticated;

/*
  原本的那支留著，改成用上面兩支組出來。

  check:game 有一條專門比對它跟前端的 TypeScript 版本，
  而且單選題的分數必須跟改版前一模一樣——留著它，
  那一條測試就還守得住這件事。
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
    when not p_correct then 0
    else round(p_base * public.trivia_speed_factor(p_elapsed_ms, p_limit_ms))::int
  end;
$$;

revoke execute on function public.trivia_award_points(int, numeric, numeric, boolean) from public;
grant execute on function public.trivia_award_points(int, numeric, numeric, boolean)
  to anon, authenticated;

-- ============================================================
-- 出題：要告訴手機這一題是不是複選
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
  server_ms     bigint,
  multi         boolean,
  correct_total int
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
    from public.trivia_questions t where t.quiz_id = v_run.quiz_id;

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

  select * into v_q from public.trivia_questions t
   where t.quiz_id = v_run.quiz_id and t.ordinal = v_next;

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

  /*
    只送「是不是複選」與「有幾個正解」，不送正解本身。

    有幾個正解是畫面上要寫「選 2 個」用的，知道個數猜不到是哪幾個。
    正解要等答完才由 submit 回去。
  */
  return query
  select
    v_next,
    v_total,
    v_q.prompt,
    v_q.options,
    v_q.seconds,
    v_q.points,
    (extract(epoch from v_run.served_at) * 1000)::bigint,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    v_q.multi,
    cardinality(v_q.correct_indexes);
end;
$$;

revoke execute on function public.trivia_next_question(uuid, text) from public;
grant execute on function public.trivia_next_question(uuid, text)
  to anon, authenticated;

-- ============================================================
-- 作答
-- ============================================================

-- 參數型別從 int 變成 int[]，兩支併存的話 PostgREST 會挑錯支
drop function if exists public.submit_trivia_answer(uuid, text, int);
drop function if exists public.submit_trivia_answer(uuid, text, int[]);

create or replace function public.submit_trivia_answer(
  p_run_id         uuid,
  p_device_token   text,
  p_choice_indexes int[]
)
returns table (
  is_correct      boolean,
  correct_indexes int[],
  hit_count       int,
  correct_total   int,
  points          int,
  explanation     text,
  total_points    int,
  is_last         boolean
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
  v_ratio    numeric;
  v_correct  boolean;
  v_points   int;
  v_chosen   int[];
  v_hits     int;
  v_existing public.trivia_answers;
begin
  v_chosen := coalesce(p_choice_indexes, '{}'::int[]);

  if not public.trivia_indexes_ok(v_chosen) then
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

  select * into v_q from public.trivia_questions t
   where t.quiz_id = v_run.quiz_id and t.ordinal = v_run.served_ordinal;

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
      from public.trivia_questions t where t.quiz_id = v_run.quiz_id;

    select count(distinct c)::int into v_hits
      from unnest(v_existing.choice_indexes) as c
     where c = any (v_q.correct_indexes);

    return query
    select v_existing.is_correct, v_q.correct_indexes, v_hits,
           cardinality(v_q.correct_indexes), v_existing.points,
           v_q.explanation, v_run.total_points, v_existing.ordinal >= v_total;
    return;
  end if;

  v_limit   := v_q.seconds * 1000;
  v_elapsed := extract(epoch from (clock_timestamp() - v_run.served_at)) * 1000;

  /*
    寬限期內的遲到算「壓線」，不算超時。

    手機在最後一刻按下去，封包晚兩三百毫秒才到是常態——
    那一下在使用者眼裡明明按在時間內。超過寬限才是真的沒答完。

    複選題更需要這段：要勾好幾個才按得下送出，本來就比較晚。
  */
  if v_elapsed <= v_limit + public.trivia_grace_ms() then
    v_scored := least(v_elapsed, v_limit);
  else
    v_scored := v_limit + 1;
  end if;

  v_ratio   := public.trivia_score_ratio(v_q.correct_indexes, v_chosen);
  v_correct := v_ratio >= 1;
  v_points  := round(
    v_q.points * public.trivia_speed_factor(v_scored, v_limit) * v_ratio
  )::int;

  select count(distinct c)::int into v_hits
    from unnest(v_chosen) as c where c = any (v_q.correct_indexes);

  insert into public.trivia_answers
    (run_id, question_id, ordinal, choice_indexes, is_correct, elapsed_ms, points)
  values
    (v_run.id, v_q.id, v_q.ordinal, v_chosen, v_correct,
     least(greatest(v_elapsed, 0), 2147483647)::int, v_points);

  select count(*)::int into v_total
    from public.trivia_questions t where t.quiz_id = v_run.quiz_id;

  /*
    一定要用別名把右邊那幾個欄位指明白。

    total_points 同時是這支函式 RETURNS TABLE 的欄位名稱，
    不加別名的話 PostgreSQL 分不出「資料表的那一欄」還是「回傳值那一欄」，
    直接報 column reference is ambiguous。

    correct_count 只算全對的：部分分數已經反映在 total_points 上，
    再把半對的算成「答對一題」，排行榜的答對題數就對不上了。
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
  select v_correct, v_q.correct_indexes, v_hits,
         cardinality(v_q.correct_indexes), v_points, v_q.explanation,
         v_run.total_points, v_q.ordinal >= v_total;
end;
$$;

revoke execute on function public.submit_trivia_answer(uuid, text, int[]) from public;
grant execute on function public.submit_trivia_answer(uuid, text, int[])
  to anon, authenticated;

-- ============================================================
-- 後台：出題與列表
-- ============================================================

drop function if exists public.list_trivia_questions(uuid);

create or replace function public.list_trivia_questions(p_quiz_id uuid)
returns table (
  id              uuid,
  ordinal         int,
  prompt          text,
  options         text[],
  correct_indexes int[],
  multi           boolean,
  explanation     text,
  seconds         int,
  points          int,
  answer_count    int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select t.id, t.ordinal, t.prompt, t.options, t.correct_indexes, t.multi,
         t.explanation, t.seconds, t.points,
         (select count(*)::int from public.trivia_answers a
           where a.question_id = t.id)
    from public.trivia_questions t
   where t.quiz_id = p_quiz_id
     and exists (select 1 from public.trivia_quizzes q
                  where q.id = p_quiz_id and q.owner_id = auth.uid())
   order by t.ordinal;
$$;

revoke execute on function public.list_trivia_questions(uuid) from public;
revoke execute on function public.list_trivia_questions(uuid) from anon;
grant execute on function public.list_trivia_questions(uuid) to authenticated;

drop function if exists public.upsert_trivia_question(
  uuid, uuid, text, text[], int, text, int, int);
drop function if exists public.upsert_trivia_question(
  uuid, uuid, text, text[], int[], text, int, int, boolean);

create or replace function public.upsert_trivia_question(
  p_quiz_id         uuid,
  p_question_id     uuid,
  p_prompt          text,
  p_options         text[],
  p_correct_indexes int[],
  p_explanation     text,
  p_seconds         int,
  p_points          int,
  p_multi           boolean default false
)
returns uuid
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_id      uuid;
  v_next    int;
  v_correct int[];
  v_multi   boolean;
begin
  if not exists (select 1 from public.trivia_quizzes q
                  where q.id = p_quiz_id and q.owner_id = auth.uid()) then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  if array_length(p_options, 1) is distinct from 4 then
    raise exception 'NEED_FOUR_OPTIONS';
  end if;

  -- 去重並排序：存進去的正解順序固定，後台每次打開看到的一樣
  select coalesce(array_agg(distinct x order by x), '{}'::int[])
    into v_correct
    from unnest(coalesce(p_correct_indexes, '{}'::int[])) as x;

  if cardinality(v_correct) = 0 then
    raise exception 'NEED_A_CORRECT_ANSWER';
  end if;

  if not public.trivia_indexes_ok(v_correct) then
    raise exception 'BAD_CORRECT_ANSWER';
  end if;

  -- 最多兩個正解。這是計分公式的前提，放寬的話全選就會有分
  if cardinality(v_correct) > 2 then
    raise exception 'TOO_MANY_CORRECT';
  end if;

  /*
    正解超過一個就一定是複選題，不管前端送什麼過來。

    反過來只有一個正解時尊重 p_multi：有些題目是「可複選，
    但這一題剛好只有一個對的」，那種要維持勾選框的樣子，
    不然玩的人會以為自己只能選一個。
  */
  v_multi := coalesce(p_multi, false) or cardinality(v_correct) > 1;

  if p_question_id is null then
    select coalesce(max(t.ordinal), 0) + 1 into v_next
      from public.trivia_questions t where t.quiz_id = p_quiz_id;

    insert into public.trivia_questions
      (quiz_id, ordinal, prompt, options, correct_indexes, multi,
       explanation, seconds, points)
    values
      (p_quiz_id, v_next, btrim(p_prompt), p_options, v_correct, v_multi,
       coalesce(btrim(p_explanation), ''), p_seconds, p_points)
    returning id into v_id;
  else
    update public.trivia_questions t
       set prompt          = btrim(p_prompt),
           options         = p_options,
           correct_indexes = v_correct,
           multi           = v_multi,
           explanation     = coalesce(btrim(p_explanation), ''),
           seconds         = p_seconds,
           points          = p_points
     where t.id = p_question_id and t.quiz_id = p_quiz_id
    returning t.id into v_id;

    if v_id is null then
      raise exception 'QUESTION_NOT_FOUND';
    end if;
  end if;

  return v_id;
end;
$$;

revoke execute on function public.upsert_trivia_question(
  uuid, uuid, text, text[], int[], text, int, int, boolean) from public;
revoke execute on function public.upsert_trivia_question(
  uuid, uuid, text, text[], int[], text, int, int, boolean) from anon;
grant execute on function public.upsert_trivia_question(
  uuid, uuid, text, text[], int[], text, int, int, boolean) to authenticated;

notify pgrst, 'reload schema';
