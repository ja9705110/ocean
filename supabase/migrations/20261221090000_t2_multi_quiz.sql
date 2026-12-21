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

-- ============================================================
-- 讓 PostgREST 立即看見上面的變更
-- ============================================================
notify pgrst, 'reload schema';
select pg_notify('pgrst', 'reload schema');

-- ============================================================
-- 驗證
-- ============================================================
select
  public.trivia_slug_is_valid('ab')          as "兩個字（應為 f）",
  public.trivia_slug_is_valid('my-quiz')     as "一般名稱（應為 t）",
  public.trivia_slug_is_valid('host')        as "保留字（應為 f）",
  public.trivia_slug_is_valid('-abc')        as "開頭連字號（應為 f）",
  public.trivia_slug_is_valid('ABC123')      as "大寫（應為 f）";
