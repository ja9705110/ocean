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

-- T1：線上冷知識測驗（獨立平台版）
--
-- 這是一個不依賴任何其他東西的測驗：沒有活動、沒有活動代碼、
-- 不必報到。網址就是 /trivia，任何人點開、取個暱稱就能玩。
--
-- 「獨立」是這一版最重要的性質，而且是刻意的：
-- 這份 SQL 在一個全新的、什麼都沒有的 Supabase 專案上可以直接跑完。
-- 它只用到 auth.users（Supabase 內建）與 storage（Supabase 內建），
-- 不碰 events、participants 或這個專案裡任何既有的資料表。
--
-- 為什麼不沿用既有的「海洋問答」：
--
--   海洋問答是主持人驅動的——台上按下一題、全場同時作答、分數算到桌，
--   而且要先掃桌卡入座。它的節奏由台上那個人決定。
--   冷知識測驗相反，每個人自己一題一題往下走，只要一個暱稱。
--   兩者的生命週期完全不同，硬塞進同一組資料表，每一支函式都要多一個 if。
--
-- 三個安全上的決定：
--
-- 1. trivia_questions 對匿名完全關閉。裡面有正解，開了等於公布答案。
--    題目一律透過函式送出，而送出去的那一份不含 correct_index。
--
-- 2. 時間由伺服器算。題目送出的時刻記在資料庫，答案送回來時用伺服器
--    自己的時鐘相減——前端送來的時間戳一律不採信，否則改一個數字
--    就能宣稱自己零點零一秒答完。
--
-- 3. trivia_runs 對匿名關閉。那裡面有 device_token，開了就能把別人的
--    作答紀錄撈光，也能冒用別人的場次。排行榜只走函式，而函式只送
--    暱稱與分數。
--
-- 此檔可重複執行。

-- ============================================================
-- 測驗本身
-- ============================================================

/*
  一個測驗一列。

  slug 是網址上的名字，預設只有 'main' 這一個——現在要的就是
  「一個平台，大家都上去玩」。但留著這一欄，以後想同時辦第二份
  測驗的時候不必改資料表。

  owner_id 決定誰能編輯。第一個登入後台的人會自動成為擁有者
  （ensure_trivia_quiz），之後就只有他改得動。
*/
create table if not exists public.trivia_quizzes (
  id         uuid primary key default gen_random_uuid(),
  slug       text not null default 'main',
  owner_id   uuid not null references auth.users(id) on delete cascade,
  title      text not null default '',
  intro      text not null default '',
  bgm_url    text not null default '',
  is_open    boolean not null default true,
  -- 排行榜底下的週年回顧。積木的形狀由前端定義，這裡只存著
  ending     jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),

  constraint trivia_quizzes_slug_shape
    check (slug ~ '^[a-z0-9-]{1,40}$')
);

create unique index if not exists trivia_quizzes_slug_idx
  on public.trivia_quizzes (slug);

alter table public.trivia_quizzes enable row level security;

/*
  匿名讀得到。

  這張表裡只有標題、說明、音樂網址與那段回顧——全部都是要給玩的人
  看的東西，沒有一樣是秘密。開放直接讀可以讓開場少一次函式呼叫。
  正解在另一張表，那一張對匿名完全關閉。
*/
drop policy if exists trivia_quizzes_public_read on public.trivia_quizzes;
create policy trivia_quizzes_public_read on public.trivia_quizzes
  for select to anon, authenticated
  using (true);

drop policy if exists trivia_quizzes_owner_write on public.trivia_quizzes;
create policy trivia_quizzes_owner_write on public.trivia_quizzes
  for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

-- ============================================================
-- 題目
-- ============================================================

create table if not exists public.trivia_questions (
  id            uuid primary key default gen_random_uuid(),
  quiz_id       uuid not null references public.trivia_quizzes(id) on delete cascade,
  ordinal       int  not null,
  prompt        text not null,
  options       text[] not null,
  correct_index int  not null,
  -- 答完之後顯示的那段說明。冷知識的重點其實是這一段，
  -- 不是答對答錯——所以它跟題目一樣是第一級的欄位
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
  on public.trivia_questions (quiz_id, ordinal);

alter table public.trivia_questions enable row level security;

-- 匿名一律讀不到：這張表裡有正解
drop policy if exists trivia_questions_owner_all on public.trivia_questions;
create policy trivia_questions_owner_all on public.trivia_questions
  for all to authenticated
  using (exists (select 1 from public.trivia_quizzes q
                  where q.id = trivia_questions.quiz_id
                    and q.owner_id = auth.uid()))
  with check (exists (select 1 from public.trivia_quizzes q
                       where q.id = trivia_questions.quiz_id
                         and q.owner_id = auth.uid()));

-- ============================================================
-- 一次作答（一個人玩一輪）
-- ============================================================

create table if not exists public.trivia_runs (
  id            uuid primary key default gen_random_uuid(),
  quiz_id       uuid not null references public.trivia_quizzes(id) on delete cascade,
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
  on public.trivia_runs (quiz_id, total_points desc, total_ms asc)
  where finished_at is not null;

create index if not exists trivia_runs_device_idx
  on public.trivia_runs (quiz_id, device_token);

alter table public.trivia_runs enable row level security;

-- 匿名讀不到：有 device_token。排行榜走函式
drop policy if exists trivia_runs_owner_read on public.trivia_runs;
create policy trivia_runs_owner_read on public.trivia_runs
  for select to authenticated
  using (exists (select 1 from public.trivia_quizzes q
                  where q.id = trivia_runs.quiz_id
                    and q.owner_id = auth.uid()));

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

drop policy if exists trivia_answers_owner_read on public.trivia_answers;
create policy trivia_answers_owner_read on public.trivia_answers
  for select to authenticated
  using (exists (select 1 from public.trivia_runs r
                  join public.trivia_quizzes q on q.id = r.quiz_id
                 where r.id = trivia_answers.run_id
                   and q.owner_id = auth.uid()));

-- ============================================================
-- 權限：誰讀得到哪一張表
-- ============================================================

/*
  明確寫出來，不靠 Supabase 的預設權限。

  Supabase 的新專案會對 public schema 設 default privileges，
  讓 anon 自動拿到所有新資料表的 select。那個設計本身沒問題——
  真正擋住的是 RLS，沒有 permissive policy 就一列也讀不到。

  但「正解」這種東西不該只有一層防線。萬一哪天有人為了除錯
  暫時放寬一條 policy，或是把 RLS 關掉一下忘了開回來，
  整份答案就公開了。所以這裡把 anon 的權限直接收掉：
  就算 RLS 出事，權限層還擋著。

  trivia_quizzes 相反，要明確給——裡面只有標題、說明與那段回顧，
  全部都是要給玩的人看的東西。開放直接讀可以讓開場少一次函式呼叫。
*/
grant select on public.trivia_quizzes to anon, authenticated;

revoke all on public.trivia_questions from anon;
revoke all on public.trivia_runs      from anon;
revoke all on public.trivia_answers   from anon;

-- 登入的人也只能透過上面那幾條 policy 看自己的測驗
grant select, insert, update, delete on public.trivia_questions to authenticated;
grant select on public.trivia_runs    to authenticated;
grant select on public.trivia_answers to authenticated;

-- ============================================================
-- 素材（照片與背景音樂）
-- ============================================================

/*
  測驗有自己的 bucket。

  既有的 assets bucket 的政策是綁在 events 上的，而這份測驗不認識
  events——在全新的專案上那張表根本不存在。與其讓兩套權限模型
  互相牽扯，不如各自獨立。

  音檔比圖片大得多，所以上限放到 10MB。
*/
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'trivia',
  'trivia',
  true,
  10485760,
  array['image/png', 'image/jpeg', 'image/webp',
        'audio/mpeg', 'audio/mp3', 'audio/mp4', 'audio/aac',
        'audio/ogg', 'audio/wav', 'audio/x-m4a']
)
on conflict (id) do update
  set public             = excluded.public,
      file_size_limit    = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists trivia_assets_write on storage.objects;
drop policy if exists trivia_assets_update on storage.objects;
drop policy if exists trivia_assets_delete on storage.objects;

-- 只有測驗的擁有者能上傳到那份測驗的資料夾
create policy trivia_assets_write on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'trivia'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] in (
      select q.id::text from public.trivia_quizzes q where q.owner_id = auth.uid()
    )
  );

create policy trivia_assets_update on storage.objects
  for update to authenticated
  using (
    bucket_id = 'trivia'
    and (storage.foldername(name))[1] in (
      select q.id::text from public.trivia_quizzes q where q.owner_id = auth.uid()
    )
  );

create policy trivia_assets_delete on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'trivia'
    and (storage.foldername(name))[1] in (
      select q.id::text from public.trivia_quizzes q where q.owner_id = auth.uid()
    )
  );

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
  寫 900 卻拿到 700，玩的人會覺得被坑。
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
-- 建立／取得這份測驗（主持人）
-- ============================================================

/*
  第一個登入後台的人成為擁有者。

  這是一個私人部署的平台，不是公開註冊的服務，所以「先到先得」
  是夠用的——而且它只發生一次：之後 slug 已經被佔走，
  別人進後台只會看到「這份測驗不是你的」。

  已經有擁有者的時候，這一支不會改任何東西，只是把它查回來。
*/
drop function if exists public.ensure_trivia_quiz(text);

create or replace function public.ensure_trivia_quiz(p_slug text default 'main')
returns table (
  id       uuid,
  slug     text,
  is_mine  boolean,
  title    text,
  intro    text,
  bgm_url  text,
  is_open  boolean,
  ending   jsonb
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_slug text := lower(btrim(coalesce(p_slug, 'main')));
  v_quiz public.trivia_quizzes;
begin
  if auth.uid() is null then
    raise exception 'NOT_SIGNED_IN';
  end if;

  if v_slug !~ '^[a-z0-9-]{1,40}$' then
    raise exception 'BAD_SLUG';
  end if;

  select * into v_quiz from public.trivia_quizzes q where q.slug = v_slug;

  if v_quiz.id is null then
    insert into public.trivia_quizzes (slug, owner_id)
    values (v_slug, auth.uid())
    returning * into v_quiz;
  end if;

  return query
  select v_quiz.id, v_quiz.slug, v_quiz.owner_id = auth.uid(),
         v_quiz.title, v_quiz.intro, v_quiz.bgm_url, v_quiz.is_open,
         v_quiz.ending;
end;
$$;

revoke execute on function public.ensure_trivia_quiz(text) from public;
grant execute on function public.ensure_trivia_quiz(text) to authenticated;

drop function if exists public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb);

create or replace function public.save_trivia_quiz(
  p_quiz_id uuid,
  p_title   text,
  p_intro   text,
  p_bgm_url text,
  p_is_open boolean,
  p_ending  jsonb
)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
begin
  update public.trivia_quizzes q
     set title   = left(btrim(coalesce(p_title, '')), 30),
         intro   = left(btrim(coalesce(p_intro, '')), 200),
         -- 這個網址會直接進 <audio src>，只收 http(s)
         bgm_url = case when coalesce(p_bgm_url, '') ~* '^https?://'
                        then p_bgm_url else '' end,
         is_open = coalesce(p_is_open, true),
         ending  = coalesce(p_ending, '{}'::jsonb)
   where q.id = p_quiz_id and q.owner_id = auth.uid();

  if not found then
    raise exception 'NOT_QUIZ_OWNER';
  end if;
end;
$$;

revoke execute on function public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb) from public;
grant execute on function public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb) to authenticated;

-- ============================================================
-- 開場：這場測驗長什麼樣子
-- ============================================================

drop function if exists public.get_trivia_intro(text);

create or replace function public.get_trivia_intro(p_slug text default 'main')
returns table (
  quiz_id        uuid,
  title          text,
  intro          text,
  bgm_url        text,
  is_open        boolean,
  ending         jsonb,
  question_total int,
  player_count   int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.title, q.intro, q.bgm_url, q.is_open, q.ending,
    (select count(*)::int from public.trivia_questions t where t.quiz_id = q.id),
    -- 玩過的人數。開場寫「已經有 N 個人玩過」比空蕩蕩的畫面好
    (select count(distinct r.device_token)::int
       from public.trivia_runs r
      where r.quiz_id = q.id and r.finished_at is not null)
  from public.trivia_quizzes q
  where q.slug = lower(btrim(coalesce(p_slug, 'main')));
$$;

revoke execute on function public.get_trivia_intro(text) from public;
grant execute on function public.get_trivia_intro(text) to anon, authenticated;

-- ============================================================
-- 開始一輪
-- ============================================================

drop function if exists public.start_trivia_run(text, text, text);

create or replace function public.start_trivia_run(
  p_slug         text,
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
  v_quiz  public.trivia_quizzes;
  v_total int;
  v_nick  text;
  v_run   uuid;
begin
  select * into v_quiz from public.trivia_quizzes q
   where q.slug = lower(btrim(coalesce(p_slug, 'main')));

  if v_quiz.id is null then
    raise exception 'QUIZ_NOT_FOUND';
  end if;

  if not v_quiz.is_open then
    raise exception 'TRIVIA_CLOSED';
  end if;

  select count(*)::int into v_total
    from public.trivia_questions t where t.quiz_id = v_quiz.id;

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

    重玩是允許的——這是給大家玩的，不是考試。排行榜只取每台裝置
    最好的那一輪，所以重玩不會洗榜，只會把自己往上推。
  */
  insert into public.trivia_runs (quiz_id, device_token, nickname)
  values (v_quiz.id, btrim(p_device_token), v_nick)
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
    from public.trivia_questions t where t.quiz_id = v_run.quiz_id;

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
  p_slug         text default 'main',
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
      join public.trivia_quizzes q on q.id = r.quiz_id
     where q.slug = lower(btrim(coalesce(p_slug, 'main')))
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
  rank          int,
  player_count  int,
  total_points  int,
  correct_count int,
  total_ms      bigint,
  nickname      text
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
     where r.quiz_id = (select m.quiz_id from me m)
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

create or replace function public.list_trivia_questions(p_quiz_id uuid)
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
  select t.id, t.ordinal, t.prompt, t.options, t.correct_index,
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
grant execute on function public.list_trivia_questions(uuid) to authenticated;

drop function if exists public.upsert_trivia_question(uuid, uuid, text, text[], int, text, int, int);

create or replace function public.upsert_trivia_question(
  p_quiz_id       uuid,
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
  if not exists (select 1 from public.trivia_quizzes q
                  where q.id = p_quiz_id and q.owner_id = auth.uid()) then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  if array_length(p_options, 1) is distinct from 4 then
    raise exception 'NEED_FOUR_OPTIONS';
  end if;

  if p_question_id is null then
    select coalesce(max(t.ordinal), 0) + 1 into v_next
      from public.trivia_questions t where t.quiz_id = p_quiz_id;

    insert into public.trivia_questions
      (quiz_id, ordinal, prompt, options, correct_index, explanation, seconds, points)
    values
      (p_quiz_id, v_next, btrim(p_prompt), p_options, p_correct_index,
       coalesce(btrim(p_explanation), ''), p_seconds, p_points)
    returning id into v_id;
  else
    update public.trivia_questions t
       set prompt        = btrim(p_prompt),
           options       = p_options,
           correct_index = p_correct_index,
           explanation   = coalesce(btrim(p_explanation), ''),
           seconds       = p_seconds,
           points        = p_points
     where t.id = p_question_id and t.quiz_id = p_quiz_id
    returning t.id into v_id;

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
  v_quiz uuid;
begin
  select t.quiz_id into v_quiz from public.trivia_questions t
   where t.id = p_question_id
     and exists (select 1 from public.trivia_quizzes q
                  where q.id = t.quiz_id and q.owner_id = auth.uid());

  if v_quiz is null then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  delete from public.trivia_questions t where t.id = p_question_id;

  /*
    題號要補起來，否則第 3 題被刪掉之後出題會跳號然後卡住
    （trivia_next_question 找不到第 2 題就直接 QUESTION_MISSING）。

    分兩段走：先全部搬到負數，再翻回正數。

    一次 UPDATE 做不到——唯一索引是逐列檢查的，而 PostgreSQL
    不保證更新哪一列在先。剩下 2、3 兩題要變成 1、2 時，
    如果 3→2 先發生，那一刻 2 還沒讓出來，直接撞上唯一索引。
  */
  with ordered as (
    select t.id, row_number() over (order by t.ordinal) as rn
      from public.trivia_questions t where t.quiz_id = v_quiz
  )
  update public.trivia_questions t
     set ordinal = -o.rn
    from ordered o
   where t.id = o.id;

  update public.trivia_questions t
     set ordinal = -t.ordinal
   where t.quiz_id = v_quiz and t.ordinal < 0;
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
  v_quiz  uuid;
  v_from  int;
  v_to    int;
  v_other uuid;
begin
  select t.quiz_id, t.ordinal into v_quiz, v_from
    from public.trivia_questions t
   where t.id = p_question_id
     and exists (select 1 from public.trivia_quizzes q
                  where q.id = t.quiz_id and q.owner_id = auth.uid());

  if v_quiz is null then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  v_to := v_from + case when p_direction < 0 then -1 else 1 end;

  select t.id into v_other from public.trivia_questions t
   where t.quiz_id = v_quiz and t.ordinal = v_to;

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
  要打測驗的標題確認——排行榜清掉就回不來了。
*/
drop function if exists public.reset_trivia_runs(uuid, text);

create or replace function public.reset_trivia_runs(
  p_quiz_id uuid,
  p_confirm text
)
returns int
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_title   text;
  v_deleted int;
begin
  select q.title into v_title from public.trivia_quizzes q
   where q.id = p_quiz_id and q.owner_id = auth.uid();

  if not found then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  -- 標題還沒取名字的時候用 slug 當確認字串，否則要打一個空字串
  if coalesce(btrim(v_title), '') = '' then
    select q.slug into v_title from public.trivia_quizzes q where q.id = p_quiz_id;
  end if;

  if btrim(coalesce(p_confirm, '')) is distinct from btrim(v_title) then
    raise exception 'NAME_MISMATCH';
  end if;

  delete from public.trivia_runs r where r.quiz_id = p_quiz_id;
  get diagnostics v_deleted = row_count;
  return v_deleted;
end;
$$;

revoke execute on function public.reset_trivia_runs(uuid, text) from public;
grant execute on function public.reset_trivia_runs(uuid, text) to authenticated;


-- ############################################################
-- 來源：20261221090000_t2_multi_quiz
-- ############################################################

-- T2：每個主持人都有自己的遊戲間
--
-- T1 做的是「整個站只有一份測驗，第一個登入的人是主人」。
-- 現在要的是平台：任何人註冊、自己出題、拿到一個專屬網址發出去。
--
-- 資料表不用動——trivia_quizzes 當初就是 (slug, owner_id) 的形狀，
-- 多一份只是多一列。要換掉的是那幾支把它鎖成單一份的函式：
--
--   ensure_trivia_quiz   「沒有就建一個 main，第一個人當主人」→ 刪掉
--   create_trivia_quiz   自己取一個網址名稱，建立一間
--   list_my_trivia_quizzes  我有哪幾間
--   get_trivia_quiz      打開其中一間來編輯
--   delete_trivia_quiz   整間刪掉
--
-- 玩的人那一側完全不用改：get_trivia_intro、start_trivia_run、
-- trivia_leaderboard 本來就是吃 slug 的。
--
-- 此檔可重複執行。

-- ============================================================
-- 網址名稱的規則
-- ============================================================

/*
  三個字以上。

  一兩個字的名稱會被先搶先贏搶光，而且短到看不出是什麼。
  另外擋掉幾個保留字：它們之後可能會變成平台自己的頁面，
  被佔走的話那個人的遊戲間會突然打不開。
*/
create or replace function public.trivia_slug_is_valid(p_slug text)
returns boolean
language sql
immutable
set search_path = public, pg_temp
as $$
  select p_slug ~ '^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$'
     and p_slug not in (
       'host', 'admin', 'api', 'new', 'edit', 'login', 'signup',
       'about', 'help', 'trivia', 'settings', 'account', 'dashboard'
     );
$$;

revoke execute on function public.trivia_slug_is_valid(text) from public;
grant execute on function public.trivia_slug_is_valid(text) to anon, authenticated;

-- ============================================================
-- 建立一間
-- ============================================================

-- T1 的「整個站只有一份」已經不適用了
drop function if exists public.ensure_trivia_quiz(text);

drop function if exists public.create_trivia_quiz(text, text);

create or replace function public.create_trivia_quiz(
  p_slug  text,
  p_title text
)
returns uuid
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_slug text := lower(btrim(coalesce(p_slug, '')));
  v_id   uuid;
  v_mine int;
begin
  if auth.uid() is null then
    raise exception 'NOT_SIGNED_IN';
  end if;

  if not public.trivia_slug_is_valid(v_slug) then
    raise exception 'BAD_SLUG';
  end if;

  if exists (select 1 from public.trivia_quizzes q where q.slug = v_slug) then
    raise exception 'SLUG_TAKEN';
  end if;

  /*
    一個人最多二十間。

    不是為了收費，是為了擋住「寫個迴圈把好名字全部佔走」。
    真的要辦二十場活動的人，二十間也夠。
  */
  select count(*)::int into v_mine
    from public.trivia_quizzes q where q.owner_id = auth.uid();

  if v_mine >= 20 then
    raise exception 'TOO_MANY_QUIZZES';
  end if;

  insert into public.trivia_quizzes (slug, owner_id, title)
  values (v_slug, auth.uid(), left(btrim(coalesce(p_title, '')), 30))
  returning id into v_id;

  return v_id;
end;
$$;

revoke execute on function public.create_trivia_quiz(text, text) from public;
grant execute on function public.create_trivia_quiz(text, text) to authenticated;

-- ============================================================
-- 我有哪幾間
-- ============================================================

drop function if exists public.list_my_trivia_quizzes();

create or replace function public.list_my_trivia_quizzes()
returns table (
  id             uuid,
  slug           text,
  title          text,
  is_open        boolean,
  question_total int,
  player_count   int,
  created_at     timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.slug, q.title, q.is_open,
    (select count(*)::int from public.trivia_questions t where t.quiz_id = q.id),
    (select count(distinct r.device_token)::int
       from public.trivia_runs r
      where r.quiz_id = q.id and r.finished_at is not null),
    q.created_at
  from public.trivia_quizzes q
  where q.owner_id = auth.uid()
  order by q.created_at desc;
$$;

revoke execute on function public.list_my_trivia_quizzes() from public;
grant execute on function public.list_my_trivia_quizzes() to authenticated;

-- ============================================================
-- 打開一間來編輯
-- ============================================================

drop function if exists public.get_trivia_quiz(text);

create or replace function public.get_trivia_quiz(p_slug text)
returns table (
  id      uuid,
  slug    text,
  title   text,
  intro   text,
  bgm_url text,
  is_open boolean,
  ending  jsonb
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select q.id, q.slug, q.title, q.intro, q.bgm_url, q.is_open, q.ending
    from public.trivia_quizzes q
   where q.slug = lower(btrim(coalesce(p_slug, '')))
     and q.owner_id = auth.uid();
$$;

revoke execute on function public.get_trivia_quiz(text) from public;
grant execute on function public.get_trivia_quiz(text) to authenticated;

-- ============================================================
-- 刪掉一間
-- ============================================================

/*
  連同題目與所有人的成績一起消失，所以要打一次網址名稱確認。

  用 slug 而不是標題當確認字串：標題可以留空，而且可能重複；
  slug 一定有、一定唯一，而且就印在他正要刪掉的那一列上。
*/
drop function if exists public.delete_trivia_quiz(uuid, text);

create or replace function public.delete_trivia_quiz(
  p_quiz_id uuid,
  p_confirm text
)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_slug text;
begin
  select q.slug into v_slug from public.trivia_quizzes q
   where q.id = p_quiz_id and q.owner_id = auth.uid();

  if v_slug is null then
    raise exception 'NOT_QUIZ_OWNER';
  end if;

  if btrim(coalesce(p_confirm, '')) is distinct from v_slug then
    raise exception 'NAME_MISMATCH';
  end if;

  delete from public.trivia_quizzes q where q.id = p_quiz_id;
end;
$$;

revoke execute on function public.delete_trivia_quiz(uuid, text) from public;
grant execute on function public.delete_trivia_quiz(uuid, text) to authenticated;

-- ============================================================
-- 既有資料：把 T1 建立的那一間留著
-- ============================================================

/*
  T1 的 slug 預設是 'main'，而 'main' 在新規則下仍然合法，
  所以已經建好的那一間不受影響，照樣用 /trivia/main 打得開。

  新建立的那些由主持人自己取名字。
*/


-- ############################################################
-- 來源：20261221120000_t3_revoke_anon_execute
-- ############################################################

-- ============================================================
-- T3：把主持人專用函式的匿名執行權真正收掉
-- ============================================================
--
-- 背景：
--   T1/T2 的每個主持人專用函式後面都寫了
--     revoke execute on function X from public;
--     grant  execute on function X to authenticated;
--
--   但 Supabase 對 public schema 的新函式設了預設授權
--   (alter default privileges ... grant execute ... to anon)，
--   anon 拿到的是「直接授權」，不是透過 public 繼承來的，
--   所以 revoke ... from public 收不掉它。
--
--   實測結果：匿名身分呼叫 create_trivia_quiz 會進到函式本體，
--   只是被裡面的 NOT_SIGNED_IN 擋下來；呼叫 delete_trivia_quiz
--   會被 NOT_QUIZ_OWNER 擋下來。功能上是安全的，但只剩一層防線。
--
--   這支把 anon 的執行權明確收掉，讓權限層先擋一次，
--   函式本體的檢查變成第二層。
--
-- 注意：玩家那一側的函式（get_trivia_intro、start_trivia_run、
--   trivia_next_question、submit_trivia_answer、trivia_leaderboard、
--   trivia_my_standing、trivia_award_points、trivia_grace_ms、
--   trivia_slug_is_valid）不在這裡，它們本來就要給 anon 用。
-- ============================================================

revoke execute on function public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb) from anon;
revoke execute on function public.list_trivia_questions(uuid) from anon;
revoke execute on function public.upsert_trivia_question(uuid, uuid, text, text[], int, text, int, int) from anon;
revoke execute on function public.delete_trivia_question(uuid) from anon;
revoke execute on function public.move_trivia_question(uuid, int) from anon;
revoke execute on function public.reset_trivia_runs(uuid, text) from anon;
revoke execute on function public.create_trivia_quiz(text, text) from anon;
revoke execute on function public.list_my_trivia_quizzes() from anon;
revoke execute on function public.get_trivia_quiz(text) from anon;
revoke execute on function public.delete_trivia_quiz(uuid, text) from anon;

-- 之後再建的函式不要再自動給 anon 執行權。
-- 這一行要夠高的權限才做得到，權限不夠就跳過，
-- 不要讓整份安裝檔卡在這裡（上面的 revoke 已經是主要的防線）。
do $$
begin
  execute 'alter default privileges in schema public revoke execute on functions from anon';
exception
  when insufficient_privilege then
    raise notice '略過 default privileges 調整：權限不足';
  when others then
    raise notice '略過 default privileges 調整：%', sqlerrm;
end;
$$;


-- ############################################################
-- 來源：20261221140000_t4_trivia_groups
-- ############################################################

-- ============================================================
-- T4：冷知識測驗加上隨機分組
-- ============================================================
--
-- 主持人在後台選分組方式：
--   none  不分組（維持原本只有個人排行榜）
--   count 固定分幾組，例如「分 6 組」，人數平均攤進這 6 組
--   size  每組固定人數，例如「每組 8 人」，來多少人就開多少組
--
-- 組別在「按開始」那一刻決定，也就是 start_trivia_run。
-- 測驗是各玩各的、隨到隨玩，沒有一個全場統一的開始時間，
-- 所以分組只能綁在每個人自己的開始，不能綁在主持人按鈕上。
--
-- 同一台裝置重玩時會留在原本那一組。不這樣做的話，
-- 一個人可以一直重玩直到被分進想要的那一組，
-- 組別成績就沒有意義了。
-- ============================================================

alter table public.trivia_quizzes
  add column if not exists group_mode text not null default 'none';

alter table public.trivia_quizzes
  add column if not exists group_value int not null default 6;

do $$
begin
  alter table public.trivia_quizzes
    add constraint trivia_quizzes_group_mode_valid
    check (group_mode in ('none', 'count', 'size'));
exception
  when duplicate_object then null;
end;
$$;

do $$
begin
  alter table public.trivia_quizzes
    add constraint trivia_quizzes_group_value_range
    check (group_value between 2 and 50);
exception
  when duplicate_object then null;
end;
$$;

-- 沒分組的時候是 null，不是 0。0 會被誤讀成「第 0 組」
alter table public.trivia_runs
  add column if not exists group_no int;

do $$
begin
  alter table public.trivia_runs
    add constraint trivia_runs_group_no_positive
    check (group_no is null or group_no between 1 and 200);
exception
  when duplicate_object then null;
end;
$$;

create index if not exists trivia_runs_group_idx
  on public.trivia_runs (quiz_id, group_no)
  where group_no is not null;

-- ============================================================
-- 決定一台裝置該進哪一組
-- ============================================================
--
-- 抽出來成獨立函式，是為了能單獨餵各種人數進去測平均程度，
-- 不用每次都跑一輪完整的測驗流程。
--
-- 回傳 null 代表這場不分組。
-- ============================================================

create or replace function public.trivia_pick_group(
  p_quiz_id      uuid,
  p_device_token text
)
returns int
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_mode   text;
  v_value  int;
  v_group  int;
  v_open   int;
begin
  select q.group_mode, q.group_value into v_mode, v_value
    from public.trivia_quizzes q where q.id = p_quiz_id;

  if v_mode is null or v_mode = 'none' then
    return null;
  end if;

  -- 重玩的人留在原本那一組
  select r.group_no into v_group
    from public.trivia_runs r
   where r.quiz_id = p_quiz_id
     and r.device_token = btrim(p_device_token)
     and r.group_no is not null
   limit 1;

  if v_group is not null then
    return v_group;
  end if;

  if v_mode = 'count' then
    /*
      分 N 組：挑現在人最少的那一組。

      「隨機」不是指亂丟——亂丟會出現 9 人對 2 人這種場面。
      這裡是每次都補進最少人的組，同樣少的再用 random() 抽，
      所以結果既是隨機的，人數也不會差超過一個人。
    */
    select g.n into v_group
      from generate_series(1, v_value) as g(n)
      left join (
        select r.group_no as gn, count(distinct r.device_token) as c
          from public.trivia_runs r
         where r.quiz_id = p_quiz_id and r.group_no is not null
         group by r.group_no
      ) t on t.gn = g.n
     order by coalesce(t.c, 0) asc, random()
     limit 1;

    return v_group;
  end if;

  /*
    每組 N 人：先把已經開的組填滿，填不下才開新的一組。

    這裡刻意挑「人最多但還沒滿」的那一組，而不是最少的。
    主持人寫「每組 8 人」的意思是要湊滿 8 個，
    平均攤開會變成每組都只有 3、4 個人，不是他要的。
  */
  select coalesce(max(r.group_no), 0) into v_open
    from public.trivia_runs r
   where r.quiz_id = p_quiz_id and r.group_no is not null;

  select g.n into v_group
    from generate_series(1, greatest(v_open, 1)) as g(n)
    left join (
      select r.group_no as gn, count(distinct r.device_token) as c
        from public.trivia_runs r
       where r.quiz_id = p_quiz_id and r.group_no is not null
       group by r.group_no
    ) t on t.gn = g.n
   where coalesce(t.c, 0) < v_value
   order by coalesce(t.c, 0) desc, g.n asc
   limit 1;

  if v_group is null then
    v_group := least(v_open + 1, 200);
  end if;

  return v_group;
end;
$$;

revoke execute on function public.trivia_pick_group(uuid, text) from public;
revoke execute on function public.trivia_pick_group(uuid, text) from anon;
grant execute on function public.trivia_pick_group(uuid, text) to authenticated;

-- ============================================================
-- 開始一輪：順便配組
-- ============================================================

drop function if exists public.start_trivia_run(text, text, text);

create or replace function public.start_trivia_run(
  p_slug         text,
  p_device_token text,
  p_nickname     text
)
returns table (run_id uuid, question_total int, group_no int)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_quiz   public.trivia_quizzes;
  v_total  int;
  v_nick   text;
  v_run    uuid;
  v_device text;
  v_group  int;
begin
  select * into v_quiz from public.trivia_quizzes q
   where q.slug = lower(btrim(coalesce(p_slug, 'main')));

  if v_quiz.id is null then
    raise exception 'QUIZ_NOT_FOUND';
  end if;

  if not v_quiz.is_open then
    raise exception 'TRIVIA_CLOSED';
  end if;

  select count(*)::int into v_total
    from public.trivia_questions t where t.quiz_id = v_quiz.id;

  if v_total = 0 then
    raise exception 'NO_QUESTIONS';
  end if;

  v_nick := btrim(coalesce(p_nickname, ''));
  if char_length(v_nick) = 0 then
    raise exception 'NICKNAME_REQUIRED';
  end if;
  v_nick := left(v_nick, 16);

  v_device := btrim(coalesce(p_device_token, ''));
  if v_device = '' then
    raise exception 'DEVICE_REQUIRED';
  end if;

  v_group := public.trivia_pick_group(v_quiz.id, v_device);

  /*
    每次開始都是新的一輪，不覆蓋舊的。

    重玩是允許的——這是給大家玩的，不是考試。排行榜只取每台裝置
    最好的那一輪，所以重玩不會洗榜，只會把自己往上推。
  */
  insert into public.trivia_runs (quiz_id, device_token, nickname, group_no)
  values (v_quiz.id, v_device, v_nick, v_group)
  returning id into v_run;

  return query select v_run, v_total, v_group;
end;
$$;

revoke execute on function public.start_trivia_run(text, text, text) from public;
grant execute on function public.start_trivia_run(text, text, text)
  to anon, authenticated;

-- ============================================================
-- 組別成績
-- ============================================================
--
-- 每台裝置只取最好的那一輪，跟個人排行榜同一個規則，
-- 不然重玩次數多的組會單靠次數贏。
--
-- 排名用「平均分」而不是總分：各組人數可能差一個人，
-- 用總分的話人多的那組先天佔便宜。
-- ============================================================

drop function if exists public.trivia_group_leaderboard(text, int);

create or replace function public.trivia_group_leaderboard(
  p_slug  text default 'main',
  p_limit int default 20
)
returns table (
  rank          int,
  group_no      int,
  member_count  int,
  total_points  int,
  avg_points    int,
  correct_count int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  with best as (
    select distinct on (r.device_token)
           r.device_token, r.group_no, r.total_points, r.correct_count
      from public.trivia_runs r
      join public.trivia_quizzes q on q.id = r.quiz_id
     where q.slug = lower(btrim(coalesce(p_slug, 'main')))
       and r.finished_at is not null
       and r.group_no is not null
     order by r.device_token, r.total_points desc, r.total_ms asc
  ),
  grouped as (
    select b.group_no                        as gn,
           count(*)::int                     as members,
           sum(b.total_points)::int          as points,
           round(avg(b.total_points))::int   as avg_points,
           sum(b.correct_count)::int         as corrects
      from best b
     group by b.group_no
  )
  select
    (row_number() over (order by g.avg_points desc, g.points desc, g.gn asc))::int,
    g.gn, g.members, g.points, g.avg_points, g.corrects
  from grouped g
  order by g.avg_points desc, g.points desc, g.gn asc
  limit greatest(1, least(coalesce(p_limit, 20), 100));
$$;

revoke execute on function public.trivia_group_leaderboard(text, int) from public;
grant execute on function public.trivia_group_leaderboard(text, int)
  to anon, authenticated;

-- ============================================================
-- 設定與讀取：帶上分組欄位
-- ============================================================

drop function if exists public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb);

create or replace function public.save_trivia_quiz(
  p_quiz_id     uuid,
  p_title       text,
  p_intro       text,
  p_bgm_url     text,
  p_is_open     boolean,
  p_ending      jsonb,
  p_group_mode  text default 'none',
  p_group_value int default 6
)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_mode  text;
  v_value int;
begin
  -- 前端送什麼都不能直接相信，不認得的一律當成不分組
  v_mode := lower(btrim(coalesce(p_group_mode, 'none')));
  if v_mode not in ('none', 'count', 'size') then
    v_mode := 'none';
  end if;

  v_value := greatest(2, least(coalesce(p_group_value, 6), 50));

  update public.trivia_quizzes q
     set title   = left(btrim(coalesce(p_title, '')), 30),
         intro   = left(btrim(coalesce(p_intro, '')), 200),
         -- 這個網址會直接進 <audio src>，只收 http(s)
         bgm_url = case when coalesce(p_bgm_url, '') ~* '^https?://'
                        then p_bgm_url else '' end,
         is_open = coalesce(p_is_open, true),
         ending  = coalesce(p_ending, '{}'::jsonb),
         group_mode  = v_mode,
         group_value = v_value
   where q.id = p_quiz_id and q.owner_id = auth.uid();

  if not found then
    raise exception 'NOT_QUIZ_OWNER';
  end if;
end;
$$;

revoke execute on function
  public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb, text, int) from public;
revoke execute on function
  public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb, text, int) from anon;
grant execute on function
  public.save_trivia_quiz(uuid, text, text, text, boolean, jsonb, text, int)
  to authenticated;

drop function if exists public.get_trivia_quiz(text);

create or replace function public.get_trivia_quiz(p_slug text)
returns table (
  id          uuid,
  slug        text,
  title       text,
  intro       text,
  bgm_url     text,
  is_open     boolean,
  ending      jsonb,
  group_mode  text,
  group_value int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select q.id, q.slug, q.title, q.intro, q.bgm_url, q.is_open, q.ending,
         q.group_mode, q.group_value
    from public.trivia_quizzes q
   where q.slug = lower(btrim(coalesce(p_slug, '')))
     and q.owner_id = auth.uid();
$$;

revoke execute on function public.get_trivia_quiz(text) from public;
revoke execute on function public.get_trivia_quiz(text) from anon;
grant execute on function public.get_trivia_quiz(text) to authenticated;

drop function if exists public.get_trivia_intro(text);

create or replace function public.get_trivia_intro(p_slug text default 'main')
returns table (
  quiz_id        uuid,
  title          text,
  intro          text,
  bgm_url        text,
  is_open        boolean,
  ending         jsonb,
  question_total int,
  player_count   int,
  group_mode     text,
  group_value    int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.title, q.intro, q.bgm_url, q.is_open, q.ending,
    (select count(*)::int from public.trivia_questions t where t.quiz_id = q.id),
    -- 玩過的人數。開場寫「已經有 N 個人玩過」比空蕩蕩的畫面好
    (select count(distinct r.device_token)::int
       from public.trivia_runs r
      where r.quiz_id = q.id and r.finished_at is not null),
    q.group_mode, q.group_value
  from public.trivia_quizzes q
  where q.slug = lower(btrim(coalesce(p_slug, 'main')));
$$;

revoke execute on function public.get_trivia_intro(text) from public;
grant execute on function public.get_trivia_intro(text) to anon, authenticated;


-- ############################################################
-- 來源：20261221180000_t5_trivia_multi
-- ############################################################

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
