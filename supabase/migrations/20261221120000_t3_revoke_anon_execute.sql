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

notify pgrst, 'reload schema';
