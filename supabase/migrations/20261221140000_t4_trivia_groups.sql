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

notify pgrst, 'reload schema';
