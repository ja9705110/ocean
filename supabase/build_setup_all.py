"""把 supabase/migrations 底下的所有檔案合併成一支可重複執行的安裝腳本。

用法（在專案根目錄）：

    python3 supabase/build_setup_all.py

新增 migration 之後一定要重跑，否則 setup_all.sql 會落後。
"""

import glob
import re

FILES = sorted(glob.glob("supabase/migrations/*.sql"))

RELOAD_MARKER = "-- ============================================================\n-- 讓 PostgREST 立即看見上面的變更"
VERIFY_MARKER = "-- ============================================================\n-- 驗證"


def strip_tail(text: str) -> str:
    """移除各檔自帶的快取重載與驗證區塊，改由合併腳本統一在最後處理。"""
    for marker in (RELOAD_MARKER, VERIFY_MARKER):
        idx = text.find(marker)
        if idx >= 0:
            text = text[:idx]
    # m7b / m8 結尾自帶的 select 驗證也一併去掉
    text = re.sub(r"\nnotify pgrst, 'reload schema';\s*", "\n", text)
    text = re.sub(r"\nselect id, file_size_limit[^;]*;\s*$", "\n", text)
    text = re.sub(r"\nselect id, public, file_size_limit[^;]*;\s*$", "\n", text)
    return text.rstrip() + "\n"


def make_idempotent(text: str) -> str:
    """M1 的建表語句原本假設是空資料庫，補上可重複執行所需的防護。"""
    text = re.sub(r"\bcreate table public\.", "create table if not exists public.", text)
    text = re.sub(r"\bcreate index (\w+)", r"create index if not exists \1", text)
    text = re.sub(
        r"\bcreate unique index (\w+)", r"create unique index if not exists \1", text
    )

    # 觸發器與政策沒有 if not exists，改為先 drop
    def guard_trigger(match: "re.Match[str]") -> str:
        name, table = match.group(1), match.group(2)
        return f"drop trigger if exists {name} on {table};\ncreate trigger {name}\n  after"

    text = re.sub(
        r"create trigger (\w+)\n  after insert or update of \w+ or delete on ([\w.]+)",
        lambda m: guard_trigger(m) + f" insert or update of is_visible or delete on {m.group(2)}",
        text,
    )

    def guard_policy(match: "re.Match[str]") -> str:
        name, table = match.group(1), match.group(2)
        return f"drop policy if exists {name} on {table};\ncreate policy {name} on {table}"

    text = re.sub(r"create policy (\w+) on ([\w.]+)", guard_policy, text)
    return text


HEADER = """-- ============================================================
-- Interactive Event Platform：一次安裝全部資料庫結構
-- ============================================================
--
-- 這一份包含了目前為止所有的資料表、函式、權限政策與儲存設定。
-- 可以重複執行，不會刪除任何既有資料，也不會因為「已存在」而中斷。
--
-- 使用方式：
--   1. Supabase → SQL Editor → 開新查詢
--   2. 整份貼上，按 Ctrl/Cmd + A 全選
--   3. 按 Run
--   4. 看最下方的驗證結果，全部都要是「已建立」
--
-- 為什麼要全選：SQL Editor 在腳本很長時，若只把游標放在某一段，
-- 按 Run 可能只執行游標所在的那一段，造成「跑了卻沒生效」。
--
-- ============================================================

"""

FOOTER = """

-- ============================================================
-- 重載 PostgREST 結構快取
-- ============================================================
-- 沒有這一步，新函式要等快取自然過期才會生效，
-- 前端在那之前一律收到「找不到函式 ...（schema cache）」。
notify pgrst, 'reload schema';
select pg_notify('pgrst', 'reload schema');

-- ============================================================
-- 驗證一：資料表
-- ============================================================
with expected(obj) as (
  values ('events'), ('participants'), ('draws'), ('prizes'),
         ('game_sessions'), ('teams'), ('game_players'), ('team_results'),
         ('event_roster')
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

-- ============================================================
-- 驗證二：函式（全部都必須是「已建立」）
-- ============================================================
with expected(fn) as (
  values
    -- 參與者與世界
    ('get_my_participant'), ('get_stage_participants'),
    ('sync_participant_count'), ('broadcast_participant_change'),
    -- 活動與主持人
    ('generate_event_code'), ('create_event'), ('claim_event'),
    ('list_my_events'), ('list_event_participants'), ('get_event_snapshot'),
    -- 抽獎
    ('list_event_prizes'), ('list_event_draws'),
    ('draw_winner'), ('void_draw'), ('replay_draw'),
    -- 遊戲
    ('generate_team_code'), ('create_game_session'), ('join_game'),
    ('list_session_teams'), ('list_team_players'),
    ('list_event_game_sessions'), ('sync_team_player_count'),
    -- 節拍與對時
    ('server_now'), ('start_round'), ('end_round'), ('get_play_state'),
    -- 問答
    ('upsert_quiz_question'), ('delete_quiz_question'), ('move_quiz_question'),
    ('list_quiz_questions'), ('start_quiz_question'), ('set_quiz_phase'),
    ('submit_quiz_answer'), ('get_quiz_play_state'), ('get_quiz_stage_state'),
    ('quiz_individual_leaderboard'), ('quiz_team_leaderboard'),
    ('claim_captain'), ('set_team_captain'),
    -- 簽到
    ('normalize_person_name'), ('lookup_roster'), ('check_in_signature'),
    ('list_event_signatures')
)
select
  e.fn as 函式名稱,
  case when p.oid is null then '缺少' else '已建立' end as 狀態
from expected e
left join pg_proc p
       on p.proname = e.fn and p.pronamespace = 'public'::regnamespace
order by 狀態, e.fn;

-- ============================================================
-- 驗證三：儲存空間
-- ============================================================
select
  id as bucket,
  case when public then '公開' else '私有' end as 存取,
  file_size_limit as 單檔上限
from storage.buckets
where id in ('characters', 'assets')
order by id;

-- ============================================================
-- 驗證四：後續新增的欄位
-- ============================================================
with expected(tbl, col) as (
  values ('teams', 'creature_key'), ('game_sessions', 'started_at'),
         ('game_sessions', 'current_question_id'), ('game_sessions', 'phase'),
         ('events', 'join_mode'), ('events', 'stage_display'),
         ('events', 'stage_config'),
         ('participants', 'organization'), ('participants', 'seat_no'),
         ('participants', 'signature_path')
)
select
  e.tbl || '.' || e.col as 欄位,
  case when c.column_name is null then '缺少' else '已建立' end as 狀態
from expected e
left join information_schema.columns c
       on c.table_schema = 'public'
      and c.table_name = e.tbl
      and c.column_name = e.col
order by 狀態, 欄位;

-- ============================================================
-- 驗證五：示範活動
-- ============================================================
select code as 活動代碼, name as 名稱, status as 狀態,
       participant_count as 參與人數
  from public.events
 where code = 'DEMO01';
"""

def build(files, header, footer, out_path):
    parts = [header]
    for path in files:
        raw = open(path).read()
        body = strip_tail(raw)
        if "m1_init" in path or "m1_seed" in path:
            body = make_idempotent(body)
        title = path.split("/")[-1].replace(".sql", "")
        parts.append("\n\n-- ############################################################\n")
        parts.append(f"-- 來源：{title}\n")
        parts.append("-- ############################################################\n\n")
        parts.append(body)
    parts.append(footer)
    out = "".join(parts)
    open(out_path, "w").write(out)
    print(out_path, "lines:", out.count("\n"))


QUIZ_HEADER = """-- ============================================================
-- 海洋問答：只安裝問答需要的部分
-- ============================================================
--
-- 什麼時候用這一份：資料庫已經跑過 setup_all.sql，只是要補上問答，
-- 或是 setup_all.sql 太長、在 SQL Editor 裡跑得不安穩。
--
-- 前提：events / game_sessions / teams / game_players 已經存在。
-- 如果還沒有，請先跑 setup_all.sql。
--
-- 使用方式：
--   1. Supabase → SQL Editor → 開新查詢
--   2. 整份貼上，按 Ctrl/Cmd + A 全選
--   3. 按 Run
--   4. 看最下方的驗證結果，全部都要是「已建立」
--
-- ============================================================

-- ============================================================
-- 前置需求
-- ============================================================
--
-- 問答會用到其他 migration 加上去的欄位。這一份是「只裝問答」的
-- 精簡版，所以要自己把那些欄位補齊，否則在還沒跑過那批 migration 的
-- 資料庫上會停在中間——而 SQL Editor 一遇到錯誤就整份中止，
-- 前面建好的東西也跟著回滾，看起來就像什麼都沒發生。
--
-- 每一行都是 if not exists，已經有的資料庫不受影響。

alter table public.teams
  add column if not exists creature_key text not null default 'fish';

"""

QUIZ_FOOTER = """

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
    ('upsert_quiz_question', 'authenticated'),
    ('delete_quiz_question', 'authenticated'),
    ('move_quiz_question',   'authenticated'),
    ('list_quiz_questions',  'authenticated'),
    ('start_quiz_question',  'authenticated'),
    ('set_quiz_phase',       'authenticated'),
    ('end_answer_early',     'authenticated'),
    ('submit_quiz_answer',   'anon'),
    ('get_quiz_play_state',  'anon'),
    ('get_quiz_stage_state', 'anon'),
    ('quiz_phase_at',        'anon'),
    ('quiz_answer_grace_ms', 'anon'),
    ('quiz_individual_leaderboard', 'anon'),
    ('quiz_team_leaderboard',       'anon'),
    ('claim_captain',        'anon'),
    ('set_team_captain',     'authenticated')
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

-- 問答的資料表
with expected(obj) as (values ('quiz_questions'), ('quiz_answers'))
select
  e.obj as 資料表,
  case when c.oid is null then '缺少' else '已建立' end as 狀態
from expected e
left join pg_class c
       on c.relname = e.obj
      and c.relnamespace = 'public'::regnamespace
      and c.relkind = 'r'
order by 狀態, e.obj;
"""

CHECKIN_HEADER = """-- ============================================================
-- 電子簽到：只安裝簽到需要的部分
-- ============================================================
--
-- 什麼時候用這一份：資料庫已經跑過 setup_all.sql，只是要補上簽到。
--
-- 前提：只需要 events 與 participants 兩張表，任何跑過 setup_all.sql 的
-- 資料庫都已經有了。這一份不依賴遊戲或問答的任何欄位。
--
-- 使用方式：
--   1. Supabase → SQL Editor → 開新查詢
--   2. 整份貼上，按 Ctrl/Cmd + A 全選
--   3. 按 Run
--   4. 看最下方的驗證結果，全部都要是「已建立」
--
-- 為什麼要全選：SQL Editor 只會執行選取的範圍，游標放在中間按 Run
-- 可能只跑了一段，看起來像是「跑了卻沒生效」。
--
-- ============================================================

"""

CHECKIN_FOOTER = """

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
    ('normalize_person_name', 'anon'),
    ('lookup_roster',         'anon'),
    ('check_in_signature',    'anon'),
    ('get_stage_participants','anon'),
    ('list_event_signatures', 'authenticated')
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

-- 名冊資料表與新增的欄位
with expected(tbl, col) as (
  values ('events', 'join_mode'),
         ('events', 'stage_display'),
         ('events', 'stage_config'),
         ('participants', 'organization'),
         ('participants', 'seat_no'),
         ('participants', 'signature_path'),
         ('event_roster', 'display_name')
)
select
  e.tbl || '.' || e.col as 欄位,
  case when c.column_name is null then '缺少' else '已建立' end as 狀態
from expected e
left join information_schema.columns c
       on c.table_schema = 'public'
      and c.table_name = e.tbl
      and c.column_name = e.col
order by 狀態, 欄位;
"""

TRIVIA_HEADER = """-- ============================================================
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

"""

TRIVIA_FOOTER = """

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
"""

build(FILES, HEADER, FOOTER, "supabase/setup_all.sql")
build(
    [f for f in FILES if re.search(r"_q\d+_", f)],
    QUIZ_HEADER,
    QUIZ_FOOTER,
    "supabase/setup_quiz.sql",
)
build(
    [f for f in FILES if re.search(r"_c\d+_", f)],
    CHECKIN_HEADER,
    CHECKIN_FOOTER,
    "supabase/setup_checkin.sql",
)
build(
    [f for f in FILES if re.search(r"_t\d+_", f)],
    TRIVIA_HEADER,
    TRIVIA_FOOTER,
    "supabase/setup_trivia.sql",
)

