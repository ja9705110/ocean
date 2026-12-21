-- ============================================================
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



-- ############################################################
-- 來源：20260729180000_c0_checkin
-- ############################################################

-- C0：電子簽到
--
-- 報到台的流程：掃 QR Code → 確認自己的資料 → 簽名 → 簽名流進大螢幕的河道。
--
-- 設計決策：
--
-- 1. 簽名不另開一套資料表。一個簽名就是一張透明背景的圖，
--    跟手繪角色走同一條路：Storage 存圖、participants 存路徑、
--    大螢幕用同一個 WorldRenderer 顯示。多開一張表只會讓抽獎、
--    人數統計、Realtime 廣播全部都要寫第二遍。
--
-- 2. 「確認資料」需要一份名冊，但名冊是選配的。
--    有匯入名冊時，打姓名可以帶出服務單位與桌次讓本人確認；
--    沒有名冊時，本人自己填，流程完全一樣。
--    現場報到不能因為名冊沒匯入就卡住。
--
-- 3. event_roster 對 anon 完全關閉 select。
--    那是一份完整的與會者名單，開放查詢等同把整份名冊送出去。
--    手機端查名字一律走 lookup_roster()，而且只接受「完整姓名相符」，
--    不能用一個字去撈出所有姓王的人。
--
-- 4. 兩支新函式都回傳 jsonb 而不是 returns table。
--    returns table 的回傳欄位一旦要調整，create or replace 會直接報
--    「cannot change return type of existing function」，必須先 drop；
--    而且 OUT 欄位名稱會和同名的資料表欄位在 PL/pgSQL 裡打架
--    （join_game 的 team_id 就是這樣壞掉的）。jsonb 兩個問題都沒有。

-- ============================================================
-- 欄位
-- ============================================================

-- 報到模式：畫角色（原本的玩法）或電子簽名
alter table public.events
  add column if not exists join_mode text not null default 'draw';

alter table public.events
  drop constraint if exists events_join_mode_valid;

alter table public.events
  add constraint events_join_mode_valid check (join_mode in ('draw', 'signature'));

-- 簽到時確認的資料。兩個都可以是 null：沒有名冊、本人也不想填時照樣簽得了名
alter table public.participants
  add column if not exists organization text;

alter table public.participants
  add column if not exists seat_no text;

alter table public.participants
  drop constraint if exists participants_organization_length;

alter table public.participants
  add constraint participants_organization_length
  check (organization is null or char_length(organization) between 1 and 60);

alter table public.participants
  drop constraint if exists participants_seat_no_length;

alter table public.participants
  add constraint participants_seat_no_length
  check (seat_no is null or char_length(seat_no) between 1 and 20);

-- ============================================================
-- 名冊
-- ============================================================

create table if not exists public.event_roster (
  id             uuid primary key default gen_random_uuid(),
  event_id       uuid not null references public.events(id) on delete cascade,
  display_name   text not null,
  organization   text,                              -- 服務單位
  title          text,                              -- 職稱
  seat_no        text,                              -- 桌次
  note           text,
  -- 簽到之後回填，主持人才看得出誰還沒到
  participant_id uuid references public.participants(id) on delete set null,
  checked_in_at  timestamptz,
  created_at     timestamptz not null default now(),

  constraint event_roster_name_length check (char_length(display_name) between 1 and 30),
  constraint event_roster_organization_length check (organization is null or char_length(organization) between 1 and 60),
  constraint event_roster_title_length check (title is null or char_length(title) between 1 and 40),
  constraint event_roster_seat_no_length check (seat_no is null or char_length(seat_no) between 1 and 20)
);

-- 查名字要快：報到台是尖峰，兩百人在十分鐘內全部湧進來
create index if not exists event_roster_event_name_idx
  on public.event_roster (event_id, display_name);

-- ============================================================
-- RLS
-- ============================================================

alter table public.event_roster enable row level security;

-- 名冊是主持人自己的資料，四種操作都給，前端直接用資料表操作即可，
-- 不必為了匯入名冊再多一支函式（多一支函式就多一次結構快取的風險）
drop policy if exists event_roster_host_select on public.event_roster;
create policy event_roster_host_select on public.event_roster
  for select to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

drop policy if exists event_roster_host_insert on public.event_roster;
create policy event_roster_host_insert on public.event_roster
  for insert to authenticated
  with check (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

drop policy if exists event_roster_host_update on public.event_roster;
create policy event_roster_host_update on public.event_roster
  for update to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()))
  with check (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

drop policy if exists event_roster_host_delete on public.event_roster;
create policy event_roster_host_delete on public.event_roster
  for delete to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

-- ============================================================
-- 查名冊（手機端）
-- ============================================================

-- 姓名正規化：去掉所有空白再轉小寫。
-- 「王 小明」與「王小明」是同一個人，名冊怎麼打的不該讓本人報到失敗。
create or replace function public.normalize_person_name(p_name text)
returns text
language sql
immutable
as $$
  select lower(regexp_replace(coalesce(p_name, ''), '\s', '', 'g'))
$$;

/**
 * 以完整姓名查名冊。
 *
 * 刻意只做「完整相符」而不是模糊比對：event_roster 對 anon 是關閉的，
 * 這支函式是唯一的出口，允許前綴查詢等於開放整份名單被一個字一個字撈走。
 * 同名同姓時會回傳多筆，讓本人自己認服務單位。
 */
create or replace function public.lookup_roster(
  p_event_id uuid,
  p_name text
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_key text;
  v_result jsonb;
begin
  v_key := public.normalize_person_name(p_name);

  -- 一個字查不出東西：太短的字串會撈出過多同名，也是列舉的入口
  if char_length(v_key) < 2 then
    return '[]'::jsonb;
  end if;

  -- 只有開放報名中的簽到場次可查
  if not exists (
    select 1 from public.events e
     where e.id = p_event_id
       and e.status = 'open'
       and e.join_mode = 'signature'
  ) then
    return '[]'::jsonb;
  end if;

  select coalesce(jsonb_agg(row_to_json(t)::jsonb), '[]'::jsonb)
    into v_result
    from (
      select r.id,
             r.display_name,
             r.organization,
             r.title,
             r.seat_no,
             (r.checked_in_at is not null) as checked_in
        from public.event_roster r
       where r.event_id = p_event_id
         and public.normalize_person_name(r.display_name) = v_key
       order by r.organization nulls last, r.created_at
       limit 8
    ) t;

  return v_result;
end;
$$;

-- ============================================================
-- 簽到（手機端）
-- ============================================================

/**
 * 完成簽到：登記一位參與者，並把名冊上對應的那一列標記為已報到。
 *
 * 為什麼要用函式而不是照原本的 RLS insert：
 * 名冊回填與參與者寫入必須是同一筆交易，否則會出現
 * 「人已經簽到了但名冊顯示未到」，報到台就得靠人工核對。
 *
 * 冪等：同一台裝置重送（送出後斷線、按了兩下）只會有一位參與者。
 * 圖先上 Storage、資料列後寫入，跟手繪角色同一個順序，
 * 大螢幕不會收到沒有圖的角色。
 */
create or replace function public.check_in_signature(
  p_event_id uuid,
  p_participant_id uuid,
  p_display_name text,
  p_organization text,
  p_seat_no text,
  p_image_path text,
  p_device_token text,
  p_roster_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events%rowtype;
  v_existing public.participants%rowtype;
  v_name text;
  v_org text;
  v_seat text;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if not found then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if v_event.status <> 'open' then
    raise exception 'EVENT_NOT_OPEN';
  end if;

  -- 圖片必須落在這場活動的資料夾底下，跟 RLS insert 政策同一條規則
  if p_image_path is null or p_image_path not like (p_event_id::text || '/%') then
    raise exception 'BAD_IMAGE_PATH';
  end if;

  v_name := btrim(coalesce(p_display_name, ''));
  if char_length(v_name) < 1 or char_length(v_name) > 30 then
    raise exception 'BAD_NAME';
  end if;

  v_org := nullif(btrim(coalesce(p_organization, '')), '');
  v_seat := nullif(btrim(coalesce(p_seat_no, '')), '');

  -- 這台裝置簽過了就直接回傳原本那一筆，不再新增
  select * into v_existing
    from public.participants p
   where p.event_id = p_event_id
     and p.device_token = p_device_token;

  if found then
    return jsonb_build_object(
      'participant_id', v_existing.id,
      'image_path', v_existing.image_path,
      'already_joined', true
    );
  end if;

  begin
    insert into public.participants (
      id, event_id, display_name, character_name,
      image_path, device_token, organization, seat_no
    )
    values (
      coalesce(p_participant_id, gen_random_uuid()), p_event_id, v_name, null,
      p_image_path, p_device_token, v_org, v_seat
    )
    returning * into v_existing;
  exception
    when unique_violation then
      -- 兩次送出擠在一起：後到的那一次改讀先寫進去的那一列
      select * into v_existing
        from public.participants p
       where p.event_id = p_event_id
         and p.device_token = p_device_token;

      if not found then
        raise;
      end if;

      return jsonb_build_object(
        'participant_id', v_existing.id,
        'image_path', v_existing.image_path,
        'already_joined', true
      );
  end;

  -- 回填名冊。已經被別人認領的那一列不動：
  -- 現場多半是同名同姓認錯列，擋下報到比記錯一列嚴重得多
  if p_roster_id is not null then
    update public.event_roster r
       set participant_id = v_existing.id,
           checked_in_at = now()
     where r.id = p_roster_id
       and r.event_id = p_event_id
       and r.participant_id is null;
  end if;

  return jsonb_build_object(
    'participant_id', v_existing.id,
    'image_path', v_existing.image_path,
    'already_joined', false
  );
end;
$$;

-- ============================================================
-- 權限
-- ============================================================

grant execute on function public.normalize_person_name(text) to anon, authenticated;
grant execute on function public.lookup_roster(uuid, text) to anon, authenticated;
grant execute on function public.check_in_signature(uuid, uuid, text, text, text, text, text, uuid) to anon, authenticated;

grant select, insert, update, delete on public.event_roster to authenticated;


-- ############################################################
-- 來源：20260730090000_c1_artwork_and_sheet
-- ############################################################

-- C1：彩繪與簽名並存、大螢幕顯示方式、簽到表匯出
--
-- 三件事：
--
-- 1. 一個人可以同時有「簽名」與「彩繪」兩張圖。
--    participants.image_path 維持原本的語意（彩繪／手繪角色），
--    簽名另外存在 signature_path。兩欄都可以是 null，但至少要有一張，
--    否則大螢幕上會出現一個看不見的人。
--
-- 2. 大螢幕顯示哪一張由主持人決定，存在 events.stage_display：
--    signature（只顯示簽名）、artwork（只顯示彩繪）、both（彩繪配簽名）。
--    這是活動當下會想切換的設定——彩繪還沒畫完之前先放簽名，
--    畫完了再切成兩張一起——所以不能在報到當下就把結果燒死。
--    合成在大螢幕端做，切換設定就會立刻反映在既有的每一個人身上。
--
-- 3. 簽到表匯出。活動成果需要一份「誰來了、簽名長什麼樣」的紀錄，
--    這是主持人專用的查詢，回傳含 Storage 路徑的完整名單。

-- ============================================================
-- 欄位
-- ============================================================

alter table public.participants
  add column if not exists signature_path text;

alter table public.events
  add column if not exists stage_display text not null default 'signature';

alter table public.events
  drop constraint if exists events_stage_display_valid;

alter table public.events
  add constraint events_stage_display_valid
  check (stage_display in ('signature', 'artwork', 'both'));

-- ============================================================
-- 大螢幕：多回傳一個簽名路徑
-- ============================================================

-- returns table 的回傳欄位變了就不能只用 create or replace，
-- 會直接報 cannot change return type of existing function
drop function if exists public.get_stage_participants(uuid);

create or replace function public.get_stage_participants(p_event_id uuid)
returns table (
  id uuid,
  display_name text,
  character_name text,
  image_path text,
  signature_path text,
  joined_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id, p.display_name, p.character_name,
         p.image_path, p.signature_path, p.joined_at
    from public.participants p
   where p.event_id = p_event_id
     and p.is_visible
   order by p.joined_at;
$$;

revoke execute on function public.get_stage_participants(uuid) from public;
grant execute on function public.get_stage_participants(uuid) to anon, authenticated;

-- ============================================================
-- 簽到：可以同時帶簽名與彩繪
-- ============================================================

-- 參數變多了。加上預設值會變成多載而不是取代，PostgREST 遇到兩個
-- 同名函式會不知道該呼叫哪一支，所以先把舊的那一支拿掉。
drop function if exists public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid
);

/**
 * 完成簽到，或補上圖片。
 *
 * p_image_path 是彩繪、p_signature_path 是簽名，兩個都可以是 null，
 * 但不能都是 null——沒有任何一張圖的人在大螢幕上是看不見的。
 *
 * 同一台裝置重來時不是拒絕，而是把有帶的那一張補上去。
 * 現場的流程是「先簽名入座，中場再去畫彩繪」，第二次進來時
 * 只會帶彩繪，這時要接在原本那一位身上，而不是變成第二個人。
 */
create or replace function public.check_in_signature(
  p_event_id uuid,
  p_participant_id uuid,
  p_display_name text,
  p_organization text,
  p_seat_no text,
  p_image_path text,
  p_device_token text,
  p_roster_id uuid default null,
  p_signature_path text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events%rowtype;
  v_existing public.participants%rowtype;
  v_name text;
  v_org text;
  v_seat text;
  v_prefix text;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if not found then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if v_event.status <> 'open' then
    raise exception 'EVENT_NOT_OPEN';
  end if;

  if p_image_path is null and p_signature_path is null then
    raise exception 'NO_IMAGE';
  end if;

  -- 圖片必須落在這場活動的資料夾底下，跟 RLS insert 政策同一條規則
  v_prefix := p_event_id::text || '/%';
  if p_image_path is not null and p_image_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;
  if p_signature_path is not null and p_signature_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;

  v_name := btrim(coalesce(p_display_name, ''));
  if char_length(v_name) < 1 or char_length(v_name) > 30 then
    raise exception 'BAD_NAME';
  end if;

  v_org := nullif(btrim(coalesce(p_organization, '')), '');
  v_seat := nullif(btrim(coalesce(p_seat_no, '')), '');

  -- 這台裝置簽過了：把這次帶來的圖補上去，不新增第二位
  select * into v_existing
    from public.participants p
   where p.event_id = p_event_id
     and p.device_token = p_device_token;

  if found then
    update public.participants p
       set image_path = coalesce(p_image_path, p.image_path),
           signature_path = coalesce(p_signature_path, p.signature_path),
           display_name = v_name,
           organization = coalesce(v_org, p.organization),
           seat_no = coalesce(v_seat, p.seat_no)
     where p.id = v_existing.id
    returning * into v_existing;

    return jsonb_build_object(
      'participant_id', v_existing.id,
      'image_path', v_existing.image_path,
      'signature_path', v_existing.signature_path,
      'already_joined', true
    );
  end if;

  begin
    insert into public.participants (
      id, event_id, display_name, character_name,
      image_path, signature_path, device_token, organization, seat_no
    )
    values (
      coalesce(p_participant_id, gen_random_uuid()), p_event_id, v_name, null,
      -- image_path 是 not null，只簽名沒彩繪時就讓兩欄都指向簽名，
      -- 大螢幕與抽獎那一套完全不必知道簽到模式的存在
      coalesce(p_image_path, p_signature_path), p_signature_path,
      p_device_token, v_org, v_seat
    )
    returning * into v_existing;
  exception
    when unique_violation then
      -- 兩次送出擠在一起：後到的那一次改讀先寫進去的那一列
      select * into v_existing
        from public.participants p
       where p.event_id = p_event_id
         and p.device_token = p_device_token;

      if not found then
        raise;
      end if;

      return jsonb_build_object(
        'participant_id', v_existing.id,
        'image_path', v_existing.image_path,
        'signature_path', v_existing.signature_path,
        'already_joined', true
      );
  end;

  -- 回填名冊。已經被別人認領的那一列不動：
  -- 現場多半是同名同姓認錯列，擋下報到比記錯一列嚴重得多
  if p_roster_id is not null then
    update public.event_roster r
       set participant_id = v_existing.id,
           checked_in_at = now()
     where r.id = p_roster_id
       and r.event_id = p_event_id
       and r.participant_id is null;
  end if;

  return jsonb_build_object(
    'participant_id', v_existing.id,
    'image_path', v_existing.image_path,
    'signature_path', v_existing.signature_path,
    'already_joined', false
  );
end;
$$;

-- ============================================================
-- 簽到表（主持人）
-- ============================================================

/**
 * 活動成果用的簽到表資料。
 *
 * 回傳 jsonb 而不是 returns table：這份清單的欄位以後一定還會加
 * （職稱、報到時間格式、備註），每加一次就得 drop 一次函式，
 * 而每一次改動函式簽章都要主持人再跑一次安裝腳本。
 *
 * 排序以桌次為主、姓名為輔，跟紙本簽到簿一樣是按桌排的；
 * 桌次沒填的排在最後。
 */
create or replace function public.list_event_signatures(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_result jsonb;
begin
  if not exists (
    select 1 from public.events e
     where e.id = p_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_HOST';
  end if;

  select coalesce(jsonb_agg(row_to_json(t)::jsonb), '[]'::jsonb)
    into v_result
    from (
      select p.id,
             p.display_name,
             p.organization,
             p.seat_no,
             p.image_path,
             p.signature_path,
             p.is_visible,
             p.joined_at,
             r.title as roster_title
        from public.participants p
        left join public.event_roster r on r.participant_id = p.id
       where p.event_id = p_event_id
       -- 桌次是文字（可能是「A」「貴賓」），能轉成數字的照數字排，
       -- 不然「10」會排在「2」前面
       order by (p.seat_no is null),
                nullif(regexp_replace(coalesce(p.seat_no, ''), '\D', '', 'g'), '')::int
                  nulls last,
                p.seat_no,
                p.joined_at
    ) t;

  return v_result;
end;
$$;

grant execute on function public.list_event_signatures(uuid) to authenticated;

grant execute on function public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text
) to anon, authenticated;

-- ============================================================
-- 即時廣播：帶上簽名路徑，換圖時也要通知大螢幕
-- ============================================================

/**
 * 相對 M4 的兩個變更：
 *
 * 1. payload 多帶 signature_path。
 * 2. 圖片換了也要廣播。現場的流程是「先簽名入座、中場再去畫彩繪」，
 *    第二次是 update 而不是 insert。M4 的觸發器只認 is_visible 的變動，
 *    彩繪畫完了大螢幕不會知道。
 *
 * 換圖時先送 removed 再送 joined：大螢幕的 spawn 對同一個 id 會直接略過
 * （避免重連對帳時長出兩隻），所以只送 joined 是沒有作用的。
 * 先撤下再進場，看起來就是「畫完了，重新流進河裡」。
 */
create or replace function public.broadcast_participant_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event   text;
  v_payload jsonb;
  v_topic   text;
  v_full    jsonb;
begin
  if tg_op = 'DELETE' then
    perform realtime.send(
      jsonb_build_object('id', old.id),
      'participant:removed',
      'event:' || old.event_id,
      false
    );
    return old;
  end if;

  v_topic := 'event:' || new.event_id;
  v_full := jsonb_build_object(
    'id', new.id,
    'display_name', new.display_name,
    'character_name', new.character_name,
    'image_path', new.image_path,
    'signature_path', new.signature_path,
    'joined_at', new.joined_at
  );

  if tg_op = 'INSERT' then
    -- 理論上不會有 insert 即隱藏的情況，防禦性略過
    if not new.is_visible then
      return new;
    end if;
    v_event := 'participant:joined';
    v_payload := v_full;

  else -- UPDATE
    if old.is_visible <> new.is_visible then
      if new.is_visible then
        -- 主持人取消隱藏：以完整資料重新進場
        v_event := 'participant:joined';
        v_payload := v_full;
      else
        -- 主持人隱藏：大螢幕即時移除（規格第 16 節第 4 點）
        v_event := 'participant:removed';
        v_payload := jsonb_build_object('id', new.id);
      end if;
    elsif new.is_visible and (
      old.image_path is distinct from new.image_path
      or old.signature_path is distinct from new.signature_path
    ) then
      perform realtime.send(
        jsonb_build_object('id', new.id),
        'participant:removed',
        v_topic,
        false
      );
      v_event := 'participant:joined';
      v_payload := v_full;
    else
      return new;
    end if;
  end if;

  perform realtime.send(v_payload, v_event, v_topic, false);
  return new;

exception when others then
  -- 廣播失敗絕不能擋下報名寫入；大螢幕的定期對帳會補上遺漏
  return coalesce(new, old);
end;
$$;

drop trigger if exists participants_broadcast_change on public.participants;
create trigger participants_broadcast_change
  after insert
     or update of is_visible, image_path, signature_path
     or delete
  on public.participants
  for each row execute function public.broadcast_participant_change();


-- ############################################################
-- 來源：20260730150000_c2_stage_config
-- ############################################################

-- C2：大螢幕的可調設定
--
-- 兩件事都收在同一個 jsonb 欄位裡：
--
-- 1. 河道的流速。原本寫死在模板裡，但「多快才好看」是現場才知道的事：
--    投影機的大小、坐得多遠、當下的節奏，都會改變答案。
--    主持人要能在活動進行中拉一下就改掉，不能改程式碼重新部署。
--
-- 2. 大螢幕上那一塊固定不動的主視覺文字。
--    河道在流、簽名在流，但標題、日期、場地應該像海報一樣定在那裡。
--
-- 為什麼是一個 jsonb 而不是十幾個欄位：這些設定還會再長
-- （字級、位置、要不要顯示某一行），每加一個都動一次 schema、
-- 每動一次就要主持人再跑一次安裝腳本。jsonb 加欄位不必動資料庫。
--
-- 為什麼不做成獨立的資料表：一場活動只有一份設定，
-- 多一張表只是多一次 join 與多一組 RLS 政策要維護。

alter table public.events
  add column if not exists stage_config jsonb not null default '{}'::jsonb;

-- 讀取由既有的 events 政策涵蓋（anon 可讀公開活動、主持人可讀自己的），
-- 寫入由 events_host_update 涵蓋。這裡不需要任何新的政策或函式。


-- ############################################################
-- 來源：20260731090000_c6_assets_limit
-- ############################################################

-- C6：把 assets bucket 的單檔上限提高到 4MB
--
-- 原本是 1MB，那個數字是當初只放 logo 時訂的。現在同一個 bucket 還要放
-- 大螢幕的背景圖——活動主視覺這種圖動輒好幾 MB，主持人上傳時會撞到
-- 「The object exceeded the maximum allowed size」，而那句英文
-- 看不出是什麼意思，也看不出該怎麼辦。
--
-- 前端已經會在上傳前把圖縮到 2560 寬並壓到 900KB 以內，所以正常情況
-- 根本碰不到這個上限。這裡調高只是餘裕：編碼器的輸出大小會浮動，
-- 而活動當天不該卡在這種地方。
--
-- 為什麼不調更高：這個 bucket 是公開讀取的，每次大螢幕開場都會把
-- 背景圖整張抓下來。會場的 Wi-Fi 通常沒有那麼寬裕，留一個上限
-- 可以擋掉「不小心上傳一張 20MB 的原始輸出」這種事。

update storage.buckets
   set file_size_limit = 4194304
 where id = 'assets';

-- 順便確認 WebP 在允許的格式裡：前端壓縮之後輸出的就是 WebP
update storage.buckets
   set allowed_mime_types =
         array['image/png', 'image/jpeg', 'image/webp', 'image/svg+xml']
 where id = 'assets';


-- ############################################################
-- 來源：20260801090000_c11_delete_event
-- ############################################################

-- C11：刪除活動
--
-- 主持人測試時會建好幾個活動，活動清單很快就變成一堆「測試1」「測試2」。
-- 沒有刪除鍵的話那些永遠留著，正式那一場混在裡面很容易點錯——
-- 活動當天點錯活動是很難救的。
--
-- 幾個刻意的決定：
--
-- 1. 只有活動的主人刪得掉。RLS policy 已經是這樣，但刪除是不可逆的，
--    所以這裡再用 security definer 的函式檢查一次 host_id，
--    不依賴呼叫端有沒有帶對條件。
--
-- 2. 必須輸入活動代碼才刪得掉。函式要求呼叫端把代碼一起送上來，
--    對不上就拒絕。前端也會要求打字確認，但那只是介面；
--    真正擋住「手滑點到」的是這一層。
--
-- 3. 已經結束的活動也能刪。有人會想留紀錄，但那是主持人自己的判斷，
--    不是系統該替他決定的事——真的需要紀錄的是簽到表，那份可以先匯出。
--
-- 4. 關聯資料靠外鍵的 on delete cascade 帶走。M1 起所有子表都是
--    references public.events(id) on delete cascade，所以參與者、獎項、
--    抽獎結果、遊戲房間、題目、作答會一起消失。
--    Storage 裡的圖檔不會自動刪——那是另一個系統，而且刪錯了救不回來。
--
-- 此檔可重複執行。

-- 回傳型別可能改變，先丟掉再建（create or replace 不能改回傳型別）
drop function if exists public.delete_event(uuid, text);

create or replace function public.delete_event(
  p_event_id uuid,
  p_code     text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if v_event.id is null then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  -- 不是自己的活動：一律當成找不到，不透露這個 id 存不存在
  if v_event.host_id is null or v_event.host_id <> auth.uid() then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  -- 代碼對不上就是打錯了，不刪
  if upper(btrim(coalesce(p_code, ''))) <> upper(v_event.code) then
    raise exception 'CODE_MISMATCH';
  end if;

  delete from public.events where id = p_event_id;
end;
$$;

revoke all on function public.delete_event(uuid, text) from public;
grant execute on function public.delete_event(uuid, text) to authenticated;


-- ############################################################
-- 來源：20260801120000_c12_captain_vote
-- ############################################################

-- C12：桌長投票
--
-- 原本的桌長是「先搶先贏」——誰先按誰就是。那在趕時間的時候很有效，
-- 但它不是推派，是手速比賽：坐在最後面剛拿出手機的人永遠沒機會，
-- 而那個人可能才是這一桌想推的。
--
-- 這一版改成投票，並且把節奏交給主持人：
--
--   主持人確認大家都入座了 → 按「開始選桌長」並設定秒數
--   → 每個人在自己手機上選一位同桌的人（可以改，也可以投自己）
--   → 倒數結束，主持人按定案，票最多的那位成為桌長
--
-- 三個刻意的設計：
--
-- 1. 「現在是不是投票時間」是算出來的，不是存的狀態。
--    跟 Q2 的答題階段同一套：從 captain_vote_started_at 加上秒數推算。
--    手機、大螢幕、後台三邊各自算，永遠一致，中間不需要任何人
--    在正確的時間點寫入資料庫——那個寫入一旦漏掉（分頁被切到背景、
--    網路斷一下），全場就卡在投票畫面出不來。
--
-- 2. 定案是一次寫入，由主持人觸發，而且可以重複執行。
--    三百多支手機在倒數結束的同一秒各自去寫「誰是桌長」是災難；
--    只有一個寫入者就沒有競態。
--
-- 3. 平票取「最早投出那一票的人」。用時間決勝而不是隨機：
--    現場要能解釋為什麼是他，而「他先被投」講得通。
--
-- 此檔可重複執行。

-- ============================================================
-- 投票視窗
-- ============================================================

alter table public.game_sessions
  add column if not exists captain_vote_started_at timestamptz;

alter table public.game_sessions
  add column if not exists captain_vote_seconds int not null default 30;

do $$
begin
  alter table public.game_sessions
    add constraint game_sessions_captain_vote_range
    check (captain_vote_seconds between 10 and 300);
exception when duplicate_object then null;
end $$;

-- ============================================================
-- 票
-- ============================================================

create table if not exists public.captain_votes (
  id                  uuid primary key default gen_random_uuid(),
  session_id          uuid not null references public.game_sessions(id) on delete cascade,
  team_id             uuid not null references public.teams(id) on delete cascade,
  voter_player_id     uuid not null references public.game_players(id) on delete cascade,
  candidate_player_id uuid not null references public.game_players(id) on delete cascade,
  created_at          timestamptz not null default now(),

  -- 一人一票。改投是 update 這一列，不是插新的一列——
  -- 保留「第一次投票的時間」才有辦法用時間決平票。
  unique (session_id, voter_player_id)
);

create index if not exists captain_votes_team_idx
  on public.captain_votes (team_id);

alter table public.captain_votes enable row level security;

-- 票不開放給 anon 直接讀寫：能讀就能知道誰投給誰，
-- 而那在現場是會吵架的。所有存取一律走下面的函式。
drop policy if exists captain_votes_no_anon on public.captain_votes;

-- ============================================================
-- 開始投票（主持人）
-- ============================================================

create or replace function public.start_captain_vote(
  p_session_id uuid,
  p_seconds    int
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_seconds int := greatest(10, least(300, coalesce(p_seconds, 30)));
begin
  update public.game_sessions s
     set captain_vote_started_at = now(),
         captain_vote_seconds = v_seconds
   where s.id = p_session_id
     and exists (
       select 1 from public.events e
        where e.id = s.event_id and e.host_id = auth.uid());

  if not found then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 重開一輪投票要把上一輪的票清掉，否則舊票會混進新的計算
  delete from public.captain_votes where session_id = p_session_id;
  update public.game_players set is_captain = false
   where session_id = p_session_id and is_captain;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'seconds', v_seconds),
    'captain:vote-start', 'game:' || p_session_id, false);
end;
$$;

revoke execute on function public.start_captain_vote(uuid, int) from public;
grant execute on function public.start_captain_vote(uuid, int) to authenticated;

-- ============================================================
-- 投票（玩家，匿名）
-- ============================================================

create or replace function public.cast_captain_vote(
  p_session_id   uuid,
  p_device_token text,
  p_candidate_id uuid
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_voter     public.game_players;
  v_candidate public.game_players;
  v_session   public.game_sessions;
begin
  select * into v_session from public.game_sessions s where s.id = p_session_id;
  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  -- 投票視窗是算出來的。過了就不收——主持人晚一點按定案，
  -- 不該讓遲到的票變成有效。
  if v_session.captain_vote_started_at is null
     or now() > v_session.captain_vote_started_at
                + make_interval(secs => v_session.captain_vote_seconds) then
    raise exception 'VOTE_CLOSED';
  end if;

  select * into v_voter from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;
  if v_voter.id is null then
    raise exception 'NOT_SEATED';
  end if;

  select * into v_candidate from public.game_players gp
   where gp.id = p_candidate_id;
  if v_candidate.id is null then
    raise exception 'CANDIDATE_NOT_FOUND';
  end if;

  -- 只能投同一桌的人。跨桌投票在現場只會製造混亂。
  if v_candidate.team_id <> v_voter.team_id then
    raise exception 'DIFFERENT_TEAM';
  end if;

  insert into public.captain_votes
    (session_id, team_id, voter_player_id, candidate_player_id)
  values
    (p_session_id, v_voter.team_id, v_voter.id, v_candidate.id)
  on conflict (session_id, voter_player_id) do update
    set candidate_player_id = excluded.candidate_player_id;

  -- 廣播給同一桌就好，不是整場。一桌三十幾個人，
  -- 整場三百多人——差別是十倍的扇出。
  perform realtime.send(
    jsonb_build_object('team_id', v_voter.team_id),
    'captain:vote', 'table:' || v_voter.team_id, false);
end;
$$;

revoke execute on function public.cast_captain_vote(uuid, text, uuid) from public;
grant execute on function public.cast_captain_vote(uuid, text, uuid) to anon, authenticated;

-- ============================================================
-- 定案（主持人）
-- ============================================================

-- 回傳型別可能改變，先丟掉再建
drop function if exists public.finalize_captain_votes(uuid);

create or replace function public.finalize_captain_votes(p_session_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_decided int := 0;
  v_pending int := 0;
  v_team    record;
  v_winner  uuid;
begin
  if not exists (
    select 1 from public.game_sessions s
     join public.events e on e.id = s.event_id
    where s.id = p_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  for v_team in
    select t.id from public.teams t where t.session_id = p_session_id
  loop
    -- 票最多的人。平票取「最早被投到那一票」的人：
    -- 現場要能解釋為什麼是他，而「他先被投」講得通。
    select cv.candidate_player_id into v_winner
      from public.captain_votes cv
     where cv.team_id = v_team.id
     group by cv.candidate_player_id
     order by count(*) desc, min(cv.created_at) asc
     limit 1;

    if v_winner is null then
      -- 這一桌沒有人投票。不自動指定：沒有人想當的桌，
      -- 主持人走過去問一句比系統亂點一個人有用。
      v_pending := v_pending + 1;
      continue;
    end if;

    update public.game_players set is_captain = false
     where team_id = v_team.id and is_captain and id <> v_winner;
    update public.game_players set is_captain = true
     where id = v_winner and not is_captain;

    v_decided := v_decided + 1;
  end loop;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'decided', v_decided),
    'captain:decided', 'game:' || p_session_id, false);

  return jsonb_build_object('decided', v_decided, 'pending', v_pending);
end;
$$;

revoke execute on function public.finalize_captain_votes(uuid) from public;
grant execute on function public.finalize_captain_votes(uuid) to authenticated;

-- ============================================================
-- 我這一桌的投票畫面（玩家，匿名）
-- ============================================================

drop function if exists public.get_captain_vote_state(uuid, text);

create or replace function public.get_captain_vote_state(
  p_session_id   uuid,
  p_device_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player  public.game_players;
  v_session public.game_sessions;
  v_members jsonb;
  v_my_vote uuid;
begin
  select * into v_session from public.game_sessions s where s.id = p_session_id;
  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  select * into v_player from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  select cv.candidate_player_id into v_my_vote
    from public.captain_votes cv
   where cv.session_id = p_session_id and cv.voter_player_id = v_player.id;

  -- 只回傳票數，不回傳「誰投給誰」。知道誰投給誰在現場只會吵架。
  select coalesce(jsonb_agg(m order by m.display_name), '[]'::jsonb)
    into v_members
    from (
      select gp.id,
             gp.display_name,
             gp.is_captain,
             (select count(*) from public.captain_votes cv
               where cv.candidate_player_id = gp.id) as votes
        from public.game_players gp
       where gp.team_id = v_player.team_id
    ) m;

  return jsonb_build_object(
    'team_id', v_player.team_id,
    'team_name', (select t.name from public.teams t where t.id = v_player.team_id),
    'my_player_id', v_player.id,
    'my_vote', v_my_vote,
    'members', v_members,
    'started_at_ms',
      case when v_session.captain_vote_started_at is null then null
           else extract(epoch from v_session.captain_vote_started_at) * 1000 end,
    'vote_seconds', v_session.captain_vote_seconds,
    'server_ms', extract(epoch from now()) * 1000
  );
end;
$$;

revoke execute on function public.get_captain_vote_state(uuid, text) from public;
grant execute on function public.get_captain_vote_state(uuid, text) to anon, authenticated;

-- ============================================================
-- 大螢幕：每一桌選好了沒
-- ============================================================

drop function if exists public.get_captain_stage_state(uuid);

create or replace function public.get_captain_stage_state(p_session_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_tables  jsonb;
begin
  select * into v_session from public.game_sessions s where s.id = p_session_id;
  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  select coalesce(jsonb_agg(x order by x.table_no), '[]'::jsonb)
    into v_tables
    from (
      select t.id,
             t.table_no,
             t.name,
             t.color,
             t.player_count,
             (select gp.display_name from public.game_players gp
               where gp.team_id = t.id and gp.is_captain limit 1) as captain_name,
             (select count(*) from public.captain_votes cv
               where cv.team_id = t.id) as vote_count,
             coalesce((
               select jsonb_agg(gp.display_name order by gp.joined_at)
                 from public.game_players gp
                where gp.team_id = t.id and not gp.is_captain
             ), '[]'::jsonb) as members
        from public.teams t
       where t.session_id = p_session_id
    ) x;

  return jsonb_build_object(
    'tables', v_tables,
    'started_at_ms',
      case when v_session.captain_vote_started_at is null then null
           else extract(epoch from v_session.captain_vote_started_at) * 1000 end,
    'vote_seconds', v_session.captain_vote_seconds,
    'server_ms', extract(epoch from now()) * 1000
  );
end;
$$;

revoke execute on function public.get_captain_stage_state(uuid) from public;
grant execute on function public.get_captain_stage_state(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260801150000_c13_table_chat
-- ############################################################

-- C13：同桌聊天室
--
-- 每一桌一個聊天室，只有同桌的人看得到。桌長要做決定之前，
-- 組員在自己手機上把想法丟出來——包含直接按「我覺得 B」這種快捷鍵，
-- 那比打字快得多，而現場只有二十秒。
--
-- 三百五十個人同時打字是這個系統最容易垮的地方，所以扇出的設計
-- 是這一份最重要的部分：
--
-- 1. 廣播的頻道是「桌」不是「場」。
--    一則訊息推給同桌的三十幾個人，不是推給全場三百五十個人。
--    十桌的話，同樣的流量差十倍；而現場真正會同時講話的
--    也就是那幾桌。
--
-- 2. 廣播只送「有新訊息」這件事，不送訊息內容。
--    內容由收到通知的那一桌自己去拉。這樣訊息本體只走一次查詢，
--    而且遲到的人拉一次就有完整的上下文，不必補播歷史。
--    （送內容的話還要處理順序、重送、離線補齊，那是另一個工程。）
--
-- 3. 送出的速率在資料庫這一層擋。
--    前端的節流可以被繞過，而一個人瘋狂按貼圖就能把同桌洗版。
--    每個人每則之間至少 1.2 秒——快到不會妨礙討論，
--    但擋得住連按。
--
-- 此檔可重複執行。

create table if not exists public.table_messages (
  id         uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.game_sessions(id) on delete cascade,
  team_id    uuid not null references public.teams(id) on delete cascade,
  player_id  uuid not null references public.game_players(id) on delete cascade,
  -- text 是打出來的字，sticker 是快捷鍵（答題選項 A/B/C/D 或簡單的反應）
  kind       text not null default 'text',
  body       text not null,
  created_at timestamptz not null default now(),

  constraint table_messages_kind_valid check (kind in ('text', 'sticker')),
  constraint table_messages_body_length
    check (char_length(btrim(body)) between 1 and 200)
);

create index if not exists table_messages_team_idx
  on public.table_messages (team_id, created_at desc);

alter table public.table_messages enable row level security;

-- 不開放 anon 直接讀寫：能直接讀就能讀到別桌的討論，
-- 而別桌的討論在答題遊戲裡就是答案。一律走函式。
drop policy if exists table_messages_no_anon on public.table_messages;

-- ============================================================
-- 送出訊息（玩家，匿名）
-- ============================================================

create or replace function public.send_table_message(
  p_session_id   uuid,
  p_device_token text,
  p_kind         text,
  p_body         text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_last   timestamptz;
  v_kind   text := case when p_kind = 'sticker' then 'sticker' else 'text' end;
  v_body   text := btrim(coalesce(p_body, ''));
begin
  if char_length(v_body) = 0 then
    raise exception 'EMPTY_MESSAGE';
  end if;
  -- 超過的直接截斷而不是報錯：現場沒有人想看到「訊息太長」，
  -- 而超長的訊息在手機上本來就讀不完
  v_body := left(v_body, 200);

  select * into v_player from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  -- 速率限制。擋的是連按貼圖把同桌洗版，不是正常的討論。
  select max(tm.created_at) into v_last
    from public.table_messages tm
   where tm.player_id = v_player.id;

  if v_last is not null and now() - v_last < interval '1.2 seconds' then
    raise exception 'TOO_FAST';
  end if;

  insert into public.table_messages (session_id, team_id, player_id, kind, body)
  values (p_session_id, v_player.team_id, v_player.id, v_kind, v_body);

  -- 只通知「有新訊息」，內容讓那一桌自己去拉。
  -- 頻道是桌不是場：扇出從三百五十變成三十幾。
  perform realtime.send(
    jsonb_build_object('team_id', v_player.team_id),
    'table:message', 'table:' || v_player.team_id, false);
end;
$$;

revoke execute on function public.send_table_message(uuid, text, text, text) from public;
grant execute on function public.send_table_message(uuid, text, text, text)
  to anon, authenticated;

-- ============================================================
-- 讀同桌的訊息（玩家，匿名）
-- ============================================================

drop function if exists public.list_table_messages(uuid, text, int);

create or replace function public.list_table_messages(
  p_session_id   uuid,
  p_device_token text,
  p_limit        int default 50
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_rows   jsonb;
  v_limit  int := greatest(1, least(100, coalesce(p_limit, 50)));
begin
  select * into v_player from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  -- 只給最近的幾十則。現場的討論是即時的，往上滑三百則沒有意義，
  -- 而每一則都要過網路。
  select coalesce(jsonb_agg(x order by x.created_at), '[]'::jsonb)
    into v_rows
    from (
      select tm.id,
             tm.kind,
             tm.body,
             tm.created_at,
             tm.player_id,
             gp.display_name,
             gp.is_captain
        from public.table_messages tm
        join public.game_players gp on gp.id = tm.player_id
       where tm.team_id = v_player.team_id
       order by tm.created_at desc
       limit v_limit
    ) x;

  return jsonb_build_object(
    'team_id', v_player.team_id,
    'my_player_id', v_player.id,
    'i_am_captain', v_player.is_captain,
    'messages', v_rows
  );
end;
$$;

revoke execute on function public.list_table_messages(uuid, text, int) from public;
grant execute on function public.list_table_messages(uuid, text, int)
  to anon, authenticated;

-- ============================================================
-- 清空一桌的訊息（主持人）
-- ============================================================

create or replace function public.clear_table_messages(p_session_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not exists (
    select 1 from public.game_sessions s
     join public.events e on e.id = s.event_id
    where s.id = p_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  delete from public.table_messages where session_id = p_session_id;
end;
$$;

revoke execute on function public.clear_table_messages(uuid) from public;
grant execute on function public.clear_table_messages(uuid) to authenticated;


-- ############################################################
-- 來源：20260802090000_c14_cookies
-- ############################################################

-- C14：糖霜餅乾馬賽克
--
-- 活動中有一段是大家用糖霜彩繪餅乾。彩繪完拍照上傳，照片變成河道裡的
-- 一格，密鋪在整條河上跟著水流走——每個人的餅乾就是河的一段。
--
-- 為什麼不是「拼成流嚮25 幾個字」：算過了。中文字的筆畫細，
-- 兩百到三百五十張照片，每一筆畫分不到一格（0.72～0.95 格），
-- 筆畫會斷成一顆一顆，遠看讀不出是字；要拼到好讀需要兩千四百張。
-- 而且把字放大沒有用——格子是「用 N 張鋪滿著墨面積」算的，
-- 字變大格子跟著變大，比例完全不變。
-- 河道那條粗 S 只要一百七十五張就好讀，而且本來就是主視覺。
--
-- 幾個決定：
--
-- 1. 一台裝置一張。重拍是換掉自己那一張，不是多一張。
--    現場一定會有人拍壞想重來，而每個人佔一格才公平。
--
-- 2. 主持人可以隱藏個別照片。兩百多張裡面總會有一兩張拍到桌面、
--    拍到人臉、或是根本不是餅乾。不能刪只能藏——刪了那個人會問
--    「我的呢」，藏起來至少查得到。
--
-- 3. 上傳的視窗跟著活動狀態走（open）。跟簽到同一套規則，
--    不另外做一個開關讓主持人多記一件事。
--
-- 此檔可重複執行。

-- ============================================================
-- 餅乾照片
-- ============================================================

create table if not exists public.cookies (
  id           uuid primary key default gen_random_uuid(),
  event_id     uuid not null references public.events(id) on delete cascade,
  device_token text not null,
  -- 上傳者的名字。沒有強制填——現場排隊拍照時，多一個欄位就是多一道卡關。
  display_name text,
  image_path   text not null,
  is_visible   boolean not null default true,
  created_at   timestamptz not null default now(),

  -- 一台裝置一張。重拍是 update 這一列。
  unique (event_id, device_token),
  constraint cookies_name_length
    check (display_name is null or char_length(btrim(display_name)) between 1 and 30)
);

create index if not exists cookies_event_idx
  on public.cookies (event_id, created_at);

alter table public.cookies enable row level security;

-- 大螢幕要讀得到（匿名），所以開放讀取可見的那些。
-- 這裡沒有隱私問題：照片本來就是要投在牆上給全場看的。
drop policy if exists cookies_public_read on public.cookies;
create policy cookies_public_read on public.cookies
  for select to anon, authenticated
  using (is_visible);

-- 寫入一律走函式：要檢查活動狀態、要處理重拍、要擋掉別人的 device_token
drop policy if exists cookies_no_direct_write on public.cookies;

-- 主持人看得到全部（含被藏起來的）
drop policy if exists cookies_host_read on public.cookies;
create policy cookies_host_read on public.cookies
  for select to authenticated
  using (exists (
    select 1 from public.events e
     where e.id = cookies.event_id and e.host_id = auth.uid()));

drop policy if exists cookies_host_update on public.cookies;
create policy cookies_host_update on public.cookies
  for update to authenticated
  using (exists (
    select 1 from public.events e
     where e.id = cookies.event_id and e.host_id = auth.uid()));

-- ============================================================
-- 儲存空間
-- ============================================================

-- 照片比手繪的角色大得多，但前端會先裁切並壓到 600KB 以內。
-- 上限給 1.5MB 是餘裕：編碼器的輸出大小會浮動，而現場排隊時
-- 不該卡在「上傳失敗」。
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cookies', 'cookies', true, 1572864,
        array['image/webp', 'image/jpeg', 'image/png'])
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types,
      public = true;

-- anon 只能傳到「開放中活動」的資料夾底下，不能覆蓋也不能刪
drop policy if exists cookies_anon_upload on storage.objects;
create policy cookies_anon_upload on storage.objects
  for insert to anon, authenticated
  with check (
    bucket_id = 'cookies'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] in (
      select e.id::text from public.events e where e.status = 'open')
  );

-- ============================================================
-- 上傳／重拍（匿名）
-- ============================================================

drop function if exists public.submit_cookie(uuid, text, text, text);

create or replace function public.submit_cookie(
  p_event_id     uuid,
  p_device_token text,
  p_image_path   text,
  p_display_name text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
  v_id    uuid;
  v_replaced boolean := false;
begin
  select * into v_event from public.events e where e.id = p_event_id;
  if v_event.id is null then
    raise exception 'EVENT_NOT_FOUND';
  end if;
  if v_event.status <> 'open' then
    raise exception 'EVENT_CLOSED';
  end if;

  if coalesce(btrim(p_image_path), '') = '' then
    raise exception 'IMAGE_REQUIRED';
  end if;

  -- 路徑必須落在這場活動的資料夾底下。少了這一條，
  -- 有人就能把自己的紀錄指到別場活動的圖片。
  if p_image_path not like p_event_id::text || '/%' then
    raise exception 'BAD_IMAGE_PATH';
  end if;

  select id into v_id from public.cookies c
   where c.event_id = p_event_id and c.device_token = p_device_token;

  if v_id is null then
    insert into public.cookies (event_id, device_token, image_path, display_name)
    values (p_event_id, p_device_token, p_image_path,
            nullif(btrim(coalesce(p_display_name, '')), ''))
    returning id into v_id;
  else
    -- 重拍：換掉自己那一張，順便解除主持人先前的隱藏
    -- （重拍通常就是為了修正被藏起來的原因）
    update public.cookies
       set image_path = p_image_path,
           display_name = coalesce(
             nullif(btrim(coalesce(p_display_name, '')), ''), display_name),
           is_visible = true,
           created_at = now()
     where id = v_id;
    v_replaced := true;
  end if;

  perform realtime.send(
    jsonb_build_object('event_id', p_event_id, 'cookie_id', v_id),
    'cookie:changed', 'event:' || p_event_id, false);

  return jsonb_build_object('id', v_id, 'replaced', v_replaced);
end;
$$;

revoke execute on function public.submit_cookie(uuid, text, text, text) from public;
grant execute on function public.submit_cookie(uuid, text, text, text)
  to anon, authenticated;

-- ============================================================
-- 我自己那一張（匿名）
-- ============================================================

drop function if exists public.get_my_cookie(uuid, text);

create or replace function public.get_my_cookie(
  p_event_id     uuid,
  p_device_token text
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.cookies;
begin
  select * into v_row from public.cookies c
   where c.event_id = p_event_id and c.device_token = p_device_token;

  if v_row.id is null then
    return null;
  end if;

  return jsonb_build_object(
    'id', v_row.id,
    'image_path', v_row.image_path,
    'display_name', v_row.display_name,
    'is_visible', v_row.is_visible
  );
end;
$$;

revoke execute on function public.get_my_cookie(uuid, text) from public;
grant execute on function public.get_my_cookie(uuid, text) to anon, authenticated;

-- ============================================================
-- 大螢幕要的清單（匿名）
-- ============================================================

drop function if exists public.list_cookies(uuid);

create or replace function public.list_cookies(p_event_id uuid)
returns table (
  id           uuid,
  image_path   text,
  display_name text,
  created_at   timestamptz
)
language sql
security definer
set search_path = public, pg_temp
as $$
  -- 依上傳時間排序：大螢幕靠這個順序把新的那一張排在固定的位置，
  -- 不會因為有人重拍就整片重排（重排的話大家都會找不到自己的）
  select c.id, c.image_path, c.display_name, c.created_at
    from public.cookies c
   where c.event_id = p_event_id and c.is_visible
   order by c.created_at, c.id
$$;

revoke execute on function public.list_cookies(uuid) from public;
grant execute on function public.list_cookies(uuid) to anon, authenticated;

-- ============================================================
-- 主持人：隱藏／恢復
-- ============================================================

create or replace function public.set_cookie_visible(
  p_cookie_id uuid,
  p_visible   boolean
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event_id uuid;
begin
  select c.event_id into v_event_id from public.cookies c where c.id = p_cookie_id;
  if v_event_id is null then
    raise exception 'COOKIE_NOT_FOUND';
  end if;

  if not exists (
    select 1 from public.events e
     where e.id = v_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  update public.cookies set is_visible = p_visible where id = p_cookie_id;

  perform realtime.send(
    jsonb_build_object('event_id', v_event_id, 'cookie_id', p_cookie_id),
    'cookie:changed', 'event:' || v_event_id, false);
end;
$$;

revoke execute on function public.set_cookie_visible(uuid, boolean) from public;
grant execute on function public.set_cookie_visible(uuid, boolean) to authenticated;


-- ############################################################
-- 來源：20260802150000_c15_delete_game_session
-- ############################################################

-- C15：刪除遊戲房間
--
-- 測試的時候會建好幾個房間，場次選單很快就變成一排「測試」「測試2」
-- 「這次才是真的」。活動當天在那個選單裡點錯場次，等於整場遊戲的
-- 隊伍與分數都不對——而且要在幾百人面前發現。
--
-- 跟刪除活動同一套規則：
--
-- 1. 只有活動的主人刪得掉，而且在函式裡再檢查一次，不依賴呼叫端。
-- 2. 要把場次名稱一起送上來，對不上就拒絕。前端也會要求打字確認，
--    但真正擋住手滑的是這一層。
-- 3. 關聯資料靠外鍵的 on delete cascade 帶走：隊伍、玩家、回合結果、
--    題目、作答、桌長票、同桌訊息。
--
-- 進行中的場次不擋。主持人要刪一定有他的理由（例如剛才建錯了、
-- 現在要重來），系統跳出來說「不行，這場正在進行」只會讓人卡住。
--
-- 此檔可重複執行。

drop function if exists public.delete_game_session(uuid, text);

create or replace function public.delete_game_session(
  p_session_id uuid,
  p_name       text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
begin
  select * into v_session from public.game_sessions s where s.id = p_session_id;

  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  -- 不是自己活動底下的場次：一律當成找不到，不透露它存不存在
  if not exists (
    select 1 from public.events e
     where e.id = v_session.event_id and e.host_id = auth.uid()
  ) then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  -- 名稱對不上就是打錯了，不刪
  if btrim(coalesce(p_name, '')) <> btrim(v_session.name) then
    raise exception 'NAME_MISMATCH';
  end if;

  delete from public.game_sessions where id = p_session_id;
end;
$$;

revoke all on function public.delete_game_session(uuid, text) from public;
grant execute on function public.delete_game_session(uuid, text) to authenticated;


-- ############################################################
-- 來源：20260803090000_c16_lobby_board
-- ############################################################

-- C16：大螢幕的入座看板
--
-- 主持人在台上要做的判斷只有一個：現在可以開始了嗎？
-- 這個判斷需要的資訊是「哪幾桌還沒進來」，不是「總共幾個人」。
-- 一個總數在三十桌的場子裡完全沒有用——少了十個人，你不知道是
-- 某一桌整桌沒掃，還是十桌各少一個。
--
-- 所以這個函式一次把每一桌的狀態都給出來：桌號、隊名、顏色、
-- 幾個人、桌長是誰。大螢幕自己去分「已加入」與「還沒加入」，
-- 主持人抬頭一看就知道要喊第幾桌。
--
-- 跟 list_session_teams 的差別：
--
--   不回傳 join_code。大螢幕不需要，而那是投影在兩三百人面前的畫面，
--   加入碼出現在上面等於任何人都能坐進任何一桌。
--
--   多回傳桌長。桌長選舉（C12）的畫面還沒做，但資料層已經在了，
--   等那邊接上來這裡就會自己亮起來，不必再改一次。
--
-- 開放給 anon：大螢幕不登入。回傳的都是本來就要投影出去的東西
-- （桌號、隊名、人數、桌長的顯示名稱），沒有 device_token，
-- 也沒有完整的參與者名單。
--
-- 此檔可重複執行。

drop function if exists public.get_lobby_board(uuid);

create or replace function public.get_lobby_board(p_session_id uuid)
returns table (
  id           uuid,
  table_no     int,
  name         text,
  color        text,
  creature_key text,
  player_count int,
  captain_name text
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select t.id,
         t.table_no,
         t.name,
         t.color,
         t.creature_key,
         t.player_count,
         (select gp.display_name
            from public.game_players gp
           where gp.team_id = t.id and gp.is_captain
           limit 1) as captain_name
    from public.teams t
   where t.session_id = p_session_id
   order by t.table_no;
$$;

revoke execute on function public.get_lobby_board(uuid) from public;
grant execute on function public.get_lobby_board(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260804090000_c18_checkin_lookup
-- ############################################################

-- C18：以姓名查自己是不是已經報到過
--
-- 同一支手機重掃 QR 會直接跳到完成頁，那是靠瀏覽器裡存的紀錄。
-- 但現場真正會發生的是這些：手機換了、用無痕開、清了瀏覽資料、
-- 或是報到台幫忙用平板代簽過一次，本人自己再掃一次。
-- 這些情況下瀏覽器裡什麼都沒有，於是同一個人會被簽進去第二次——
-- 大螢幕上出現兩個一樣的名字，抽獎名單裡也多一份。
--
-- 這支函式讓報到頁在送出之前先問一次：這個名字報到過了嗎？
-- 報到過就直接把他帶到完成頁，看到的是他原本那一筆。
--
-- 為什麼只接受完整姓名相符：
--
--   participants 對匿名端是完全關閉的，就是為了不讓任何人把
--   與會者名單整份撈走。這支函式維持同樣的限制——要先知道
--   完整姓名才問得出東西，跟 lookup_roster 同一套規則。
--   前綴、模糊、列舉一律不支援。
--
-- 回傳裡沒有 device_token。那是別人手機的身分，一旦外流就能冒用。
--
-- 此檔可重複執行。

drop function if exists public.find_checkin_by_name(uuid, text);

create or replace function public.find_checkin_by_name(
  p_event_id uuid,
  p_name     text
)
returns table (
  id             uuid,
  display_name   text,
  organization   text,
  seat_no        text,
  image_path     text,
  signature_path text,
  joined_at      timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id,
         p.display_name,
         p.organization,
         p.seat_no,
         p.image_path,
         p.signature_path,
         p.joined_at
    from public.participants p
   where p.event_id = p_event_id
     -- btrim + lower：現場最常見的是多打一個空白或大小寫不同，
     -- 那不該被當成另一個人
     and lower(btrim(p.display_name)) = lower(btrim(coalesce(p_name, '')))
     and btrim(coalesce(p_name, '')) <> ''
   order by p.joined_at
   limit 5;
$$;

revoke execute on function public.find_checkin_by_name(uuid, text) from public;
grant execute on function public.find_checkin_by_name(uuid, text) to anon, authenticated;


-- ############################################################
-- 來源：20260804120000_c19_quiz_replay
-- ############################################################

-- C19：主持人可以把任何一題重新叫出來
--
-- 現在的流程是單向的：出第 1 題、第 2 題……過去就過去了。
-- 但現場不是這樣走的。投影機斷訊、有人喊「題目沒看清楚」、
-- 主持人手滑按了下一題、中場休息回來想再放一次上一題——
-- 這些每一場都會發生，而系統只給得出「下一題」。
--
-- 重新顯示本身不需要新東西：start_quiz_question 本來就吃任何一個
-- question_id。缺的是清掉那一題的作答。
--
-- 為什麼要分成兩件事：
--
--   重新顯示（不清作答）  投影出問題、有人沒看到題目。分數是對的，
--                         不該因為重放一次就重算。已經答過的人
--                         會直接看到公布的畫面。
--   清掉作答再重來        那一題真的作廢了——題目打錯、選項貼錯、
--                         或是搶答時網路出問題整桌沒送出去。
--                         這時候要讓大家重答，舊的分數必須消失。
--
-- 只有活動的主人能清，而且在函式裡再檢查一次，不依賴呼叫端。
--
-- 此檔可重複執行。

drop function if exists public.reset_quiz_question(uuid);

create or replace function public.reset_quiz_question(p_question_id uuid)
returns int
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session_id uuid;
  v_removed    int;
begin
  select q.session_id into v_session_id
    from public.quiz_questions q
   where q.id = p_question_id;

  if v_session_id is null then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  -- 不是自己活動底下的題目：當成找不到，不透露它存不存在
  if not exists (
    select 1
      from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = v_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  delete from public.quiz_answers where question_id = p_question_id;
  get diagnostics v_removed = row_count;

  return v_removed;
end;
$$;

revoke all on function public.reset_quiz_question(uuid) from public;
grant execute on function public.reset_quiz_question(uuid) to authenticated;


-- ############################################################
-- 來源：20260805090000_c21_artwork_redraw
-- ############################################################

-- C21：一支手機只能重畫一次彩繪
--
-- 彩繪可以晚一點再畫——報到台前面排著隊，沒有人有時間當場塗鴉，
-- 所以簽完名先放行，入座之後再回來畫。這條路一直是開著的，
-- 也就表示同一支手機可以一直重送新的彩繪。
--
-- 現場會變成這樣：有人畫完覺得不滿意，再畫一次、再一次、再一次。
-- 每一次都是兩張新圖上傳到儲存空間，而大螢幕上那條河會一直在換。
-- 給一次重來的機會就夠了：第一次是「先交出來」，第二次是「認真畫」。
--
-- 為什麼要記在資料庫而不是瀏覽器裡：瀏覽器裡的紀錄清掉就沒了，
-- 而清瀏覽資料是現場最容易做到的事。這一欄跟著人走，不跟著手機走。
--
-- 只算彩繪。簽名補送、回頭改名字、補填執業單位都不佔次數——
-- 那些不是「重畫」。
--
-- 此檔可重複執行。

alter table public.participants
  add column if not exists artwork_count int not null default 0;

comment on column public.participants.artwork_count is
  '送出過幾次彩繪。第一次是 1，重畫一次變成 2，上限就是 2。';

-- ============================================================
-- 重寫 check_in_signature：多一道彩繪次數的檢查
-- ============================================================

create or replace function public.check_in_signature(
  p_event_id uuid,
  p_participant_id uuid,
  p_display_name text,
  p_organization text,
  p_seat_no text,
  p_image_path text,
  p_device_token text,
  p_roster_id uuid default null,
  p_signature_path text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events%rowtype;
  v_existing public.participants%rowtype;
  v_name text;
  v_org text;
  v_seat text;
  v_prefix text;
  v_is_artwork boolean;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if not found then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if v_event.status <> 'open' then
    raise exception 'EVENT_NOT_OPEN';
  end if;

  if p_image_path is null and p_signature_path is null then
    raise exception 'NO_IMAGE';
  end if;

  -- 圖片必須落在這場活動的資料夾底下，跟 RLS insert 政策同一條規則
  v_prefix := p_event_id::text || '/%';
  if p_image_path is not null and p_image_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;
  if p_signature_path is not null and p_signature_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;

  v_name := btrim(coalesce(p_display_name, ''));
  if char_length(v_name) < 1 or char_length(v_name) > 30 then
    raise exception 'BAD_NAME';
  end if;

  v_org := nullif(btrim(coalesce(p_organization, '')), '');
  v_seat := nullif(btrim(coalesce(p_seat_no, '')), '');

  -- 「這次帶了彩繪來」＝有 image_path，而且它跟簽名不是同一張。
  -- 只送簽名時呼叫端會讓兩欄指向同一個路徑，那不算彩繪。
  v_is_artwork :=
    p_image_path is not null
    and (p_signature_path is null or p_image_path <> p_signature_path);

  -- 這台裝置簽過了：把這次帶來的圖補上去，不新增第二位
  select * into v_existing
    from public.participants p
   where p.event_id = p_event_id
     and p.device_token = p_device_token;

  if found then
    -- 第一次畫是 1，重畫一次變成 2。要送第三次就擋下來。
    if v_is_artwork and v_existing.artwork_count >= 2 then
      raise exception 'REDRAW_USED';
    end if;

    update public.participants p
       set image_path = coalesce(p_image_path, p.image_path),
           signature_path = coalesce(p_signature_path, p.signature_path),
           display_name = v_name,
           organization = coalesce(v_org, p.organization),
           seat_no = coalesce(v_seat, p.seat_no),
           artwork_count = p.artwork_count + case when v_is_artwork then 1 else 0 end
     where p.id = v_existing.id
    returning * into v_existing;

    return jsonb_build_object(
      'participant_id', v_existing.id,
      'image_path', v_existing.image_path,
      'signature_path', v_existing.signature_path,
      'artwork_count', v_existing.artwork_count,
      'already_joined', true
    );
  end if;

  begin
    insert into public.participants (
      id, event_id, display_name, character_name,
      image_path, signature_path, device_token, organization, seat_no,
      artwork_count
    )
    values (
      coalesce(p_participant_id, gen_random_uuid()), p_event_id, v_name, null,
      -- image_path 是 not null，只簽名沒彩繪時就讓兩欄都指向簽名，
      -- 大螢幕與抽獎那一套完全不必知道簽到模式的存在
      coalesce(p_image_path, p_signature_path), p_signature_path,
      p_device_token, v_org, v_seat,
      case when v_is_artwork then 1 else 0 end
    )
    returning * into v_existing;
  exception
    when unique_violation then
      -- 兩次送出擠在一起：後到的那一次改讀先寫進去的那一列
      select * into v_existing
        from public.participants p
       where p.event_id = p_event_id
         and p.device_token = p_device_token;

      if not found then
        raise;
      end if;

      return jsonb_build_object(
        'participant_id', v_existing.id,
        'image_path', v_existing.image_path,
        'signature_path', v_existing.signature_path,
        'artwork_count', v_existing.artwork_count,
        'already_joined', true
      );
  end;

  -- 回填名冊。已經被別人認領的那一列不動：
  -- 現場多半是同名同姓認錯列，擋下報到比記錯一列嚴重得多
  if p_roster_id is not null then
    update public.event_roster r
       set participant_id = v_existing.id,
           checked_in_at = now()
     where r.id = p_roster_id
       and r.event_id = p_event_id
       and r.participant_id is null;
  end if;

  return jsonb_build_object(
    'participant_id', v_existing.id,
    'image_path', v_existing.image_path,
    'signature_path', v_existing.signature_path,
    'artwork_count', v_existing.artwork_count,
    'already_joined', false
  );
end;
$$;

revoke all on function public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text
) from public;
grant execute on function public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text
) to anon, authenticated;


-- ############################################################
-- 來源：20260806090000_c22_jump_phase
-- ############################################################

-- C22：主持人按下去要真的跳過去
--
-- 這是一個我上一版做壞的東西，先講清楚它為什麼壞：
--
-- 大螢幕與手機看到的階段不是讀 game_sessions.phase 那一欄，而是
-- quiz_phase_at() 依 started_at 推算出來的。那個設計是對的——
-- 三百支手機不必為了「現在第幾秒」一直問伺服器，各自從同一個
-- started_at 算就好。
--
-- 但 quiz_phase_at 只認 'idle' 這一個存下來的值，其他一律看時間。
-- 所以 set_quiz_phase 寫進去的 'reveal'／'scoreboard' 沒有人在讀，
-- 主持人按了「現在公布答案」，畫面完全不動。
--
-- 正確的做法跟 end_answer_early 一樣：不是去寫一個沒人看的欄位，
-- 而是把 started_at 往回挪，讓時間軸本身落在要的那一段。
--
-- 各段的起點（grace 是作答截止後的寬限期，正解要等它過去才准出現）：
--
--   prep        now
--   answer      now - prep
--   reveal      now - prep - answer - grace
--   scoreboard  now - prep - answer - reveal - grace
--
-- reveal 與 scoreboard 多退一秒，避開剛好卡在邊界上的來回跳動。
--
-- idle 仍然走存下來的欄位——那是「整個收掉」，不屬於時間軸。
--
-- 此檔可重複執行。

drop function if exists public.jump_quiz_phase(uuid, text);

create or replace function public.jump_quiz_phase(
  p_session_id uuid,
  p_phase      text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_q       public.quiz_questions;
  v_grace   numeric;
  v_back    numeric;
begin
  if p_phase not in ('idle', 'prep', 'answer', 'reveal', 'scoreboard') then
    raise exception 'INVALID_PHASE';
  end if;

  select * into v_session from public.game_sessions s
   where s.id = p_session_id
     and exists (select 1 from public.events e
                  where e.id = s.event_id and e.host_id = auth.uid());

  if v_session.id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 收掉整個問答：這個不是時間軸上的一段
  if p_phase = 'idle' then
    update public.game_sessions set phase = 'idle' where id = p_session_id;
    perform realtime.send(
      jsonb_build_object('session_id', p_session_id, 'phase', 'idle'),
      'quiz:phase', 'game:' || p_session_id, false);
    return;
  end if;

  select * into v_q from public.quiz_questions q
   where q.id = v_session.current_question_id;

  -- 還沒出題就沒有時間軸可以跳
  if v_q.id is null then
    return;
  end if;

  v_grace := public.quiz_answer_grace_ms() / 1000.0;

  v_back := case p_phase
    when 'prep'   then 0
    when 'answer' then v_q.prep_seconds
    when 'reveal' then v_q.prep_seconds + v_q.answer_seconds + v_grace + 1
    else v_q.prep_seconds + v_q.answer_seconds + v_q.reveal_seconds + v_grace + 1
  end;

  update public.game_sessions
     set phase = 'answer',
         started_at = clock_timestamp() - make_interval(secs => v_back)
   where id = p_session_id;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'phase', p_phase),
    'quiz:phase', 'game:' || p_session_id, false);
end;
$$;

revoke all on function public.jump_quiz_phase(uuid, text) from public;
grant execute on function public.jump_quiz_phase(uuid, text) to authenticated;


-- ############################################################
-- 來源：20260807090000_c23_artwork_record
-- ############################################################

-- C23：把彩繪這件事記下來
--
-- 現在資料庫裡只知道「這個人的圖在哪個路徑」。活動結束之後想回答的
-- 問題卻是別的：有幾個人真的畫了？誰挑了哪一張線稿？哪幾張最受歡迎？
-- 誰用掉了重畫的機會？這些現在一個都查不到——image_path 那一欄
-- 在只簽名的人身上放的是簽名，在有畫的人身上放的是彩繪，
-- 光看它分不出這個人到底畫了沒。
--
-- 三個欄位就夠：
--
--   artwork_path     彩繪本身。跟 image_path 分開存——image_path 是
--                    「大螢幕上顯示哪一張」，那是展示用的欄位，
--                    會被後來的動作蓋掉。這一欄是紀錄，不會被蓋。
--   artwork_stencil  挑了哪一張線稿。null 表示空白畫布自己畫。
--   artwork_at       畫完送出的時間。跟報到時間分開——很多人是報到
--                    很久之後才回來補畫的，那兩個時間差本身就是資訊。
--
-- artwork_count（C21）留著算次數，這三欄是內容。
--
-- 此檔可重複執行。

alter table public.participants
  add column if not exists artwork_path text,
  add column if not exists artwork_stencil text,
  add column if not exists artwork_at timestamptz;

comment on column public.participants.artwork_path is
  '彩繪圖片的路徑。跟 image_path 分開：那一欄是大螢幕要顯示哪張，這一欄是紀錄。';
comment on column public.participants.artwork_stencil is
  '挑了哪一張線稿的 key。null 表示空白畫布自己畫。';

-- 這一欄是拿來做成果統計的，會照活動撈整份
create index if not exists participants_artwork_idx
  on public.participants (event_id, artwork_at)
  where artwork_path is not null;

-- ============================================================
-- 送出彩繪時一併記下來
-- ============================================================

create or replace function public.check_in_signature(
  p_event_id uuid,
  p_participant_id uuid,
  p_display_name text,
  p_organization text,
  p_seat_no text,
  p_image_path text,
  p_device_token text,
  p_roster_id uuid default null,
  p_signature_path text default null,
  p_stencil text default null
)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events%rowtype;
  v_existing public.participants%rowtype;
  v_name text;
  v_org text;
  v_seat text;
  v_prefix text;
  v_is_artwork boolean;
  v_stencil text;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if not found then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if v_event.status <> 'open' then
    raise exception 'EVENT_NOT_OPEN';
  end if;

  if p_image_path is null and p_signature_path is null then
    raise exception 'NO_IMAGE';
  end if;

  -- 圖片必須落在這場活動的資料夾底下，跟 RLS insert 政策同一條規則
  v_prefix := p_event_id::text || '/%';
  if p_image_path is not null and p_image_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;
  if p_signature_path is not null and p_signature_path not like v_prefix then
    raise exception 'BAD_IMAGE_PATH';
  end if;

  v_name := btrim(coalesce(p_display_name, ''));
  if char_length(v_name) < 1 or char_length(v_name) > 30 then
    raise exception 'BAD_NAME';
  end if;

  v_org := nullif(btrim(coalesce(p_organization, '')), '');
  v_seat := nullif(btrim(coalesce(p_seat_no, '')), '');
  -- 線稿的 key 是前端給的字串，只是拿來做統計，長度擋一下就好
  v_stencil := nullif(btrim(coalesce(p_stencil, '')), '');
  if v_stencil is not null and char_length(v_stencil) > 40 then
    v_stencil := left(v_stencil, 40);
  end if;

  -- 「這次帶了彩繪來」＝有 image_path，而且它跟簽名不是同一張。
  -- 只送簽名時呼叫端會讓兩欄指向同一個路徑，那不算彩繪。
  v_is_artwork :=
    p_image_path is not null
    and (p_signature_path is null or p_image_path <> p_signature_path);

  -- 這台裝置簽過了：把這次帶來的圖補上去，不新增第二位
  select * into v_existing
    from public.participants p
   where p.event_id = p_event_id
     and p.device_token = p_device_token;

  if found then
    -- 第一次畫是 1，重畫一次變成 2。要送第三次就擋下來。
    if v_is_artwork and v_existing.artwork_count >= 2 then
      raise exception 'REDRAW_USED';
    end if;

    update public.participants p
       set image_path = coalesce(p_image_path, p.image_path),
           signature_path = coalesce(p_signature_path, p.signature_path),
           display_name = v_name,
           organization = coalesce(v_org, p.organization),
           seat_no = coalesce(v_seat, p.seat_no),
           artwork_count = p.artwork_count + case when v_is_artwork then 1 else 0 end,
           artwork_path = case when v_is_artwork then p_image_path else p.artwork_path end,
           artwork_stencil = case when v_is_artwork then v_stencil else p.artwork_stencil end,
           artwork_at = case when v_is_artwork then now() else p.artwork_at end
     where p.id = v_existing.id
    returning * into v_existing;

    return jsonb_build_object(
      'participant_id', v_existing.id,
      'image_path', v_existing.image_path,
      'signature_path', v_existing.signature_path,
      'artwork_count', v_existing.artwork_count,
      'already_joined', true
    );
  end if;

  begin
    insert into public.participants (
      id, event_id, display_name, character_name,
      image_path, signature_path, device_token, organization, seat_no,
      artwork_count, artwork_path, artwork_stencil, artwork_at
    )
    values (
      coalesce(p_participant_id, gen_random_uuid()), p_event_id, v_name, null,
      -- image_path 是 not null，只簽名沒彩繪時就讓兩欄都指向簽名，
      -- 大螢幕與抽獎那一套完全不必知道簽到模式的存在
      coalesce(p_image_path, p_signature_path), p_signature_path,
      p_device_token, v_org, v_seat,
      case when v_is_artwork then 1 else 0 end,
      case when v_is_artwork then p_image_path else null end,
      case when v_is_artwork then v_stencil else null end,
      case when v_is_artwork then now() else null end
    )
    returning * into v_existing;
  exception
    when unique_violation then
      -- 兩次送出擠在一起：後到的那一次改讀先寫進去的那一列
      select * into v_existing
        from public.participants p
       where p.event_id = p_event_id
         and p.device_token = p_device_token;

      if not found then
        raise;
      end if;

      return jsonb_build_object(
        'participant_id', v_existing.id,
        'image_path', v_existing.image_path,
        'signature_path', v_existing.signature_path,
        'artwork_count', v_existing.artwork_count,
        'already_joined', true
      );
  end;

  -- 回填名冊。已經被別人認領的那一列不動：
  -- 現場多半是同名同姓認錯列，擋下報到比記錯一列嚴重得多
  if p_roster_id is not null then
    update public.event_roster r
       set participant_id = v_existing.id,
           checked_in_at = now()
     where r.id = p_roster_id
       and r.event_id = p_event_id
       and r.participant_id is null;
  end if;

  return jsonb_build_object(
    'participant_id', v_existing.id,
    'image_path', v_existing.image_path,
    'signature_path', v_existing.signature_path,
    'artwork_count', v_existing.artwork_count,
    'already_joined', false
  );
end;
$$;

-- 舊的九參數版本要移掉，否則 PostgREST 會因為兩個同名函式而無法決定
-- 該呼叫哪一個（PGRST203）
drop function if exists public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text
);

revoke all on function public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text, text
) from public;
grant execute on function public.check_in_signature(
  uuid, uuid, text, text, text, text, text, uuid, text, text
) to anon, authenticated;

-- ============================================================
-- 彩繪成果：誰畫了、挑了哪一張、什麼時候畫的
-- ============================================================

drop function if exists public.list_event_artworks(uuid);

create or replace function public.list_event_artworks(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_result jsonb;
begin
  if not exists (
    select 1 from public.events e
     where e.id = p_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_HOST';
  end if;

  select coalesce(jsonb_agg(row_to_json(t)::jsonb), '[]'::jsonb)
    into v_result
    from (
      select p.id,
             p.display_name,
             p.organization,
             p.seat_no,
             p.artwork_path,
             p.artwork_stencil,
             p.artwork_at,
             p.artwork_count,
             p.joined_at,
             p.is_visible
        from public.participants p
       where p.event_id = p_event_id
         and p.artwork_path is not null
       order by p.artwork_at
    ) t;

  return v_result;
end;
$$;

revoke all on function public.list_event_artworks(uuid) from public;
grant execute on function public.list_event_artworks(uuid) to authenticated;


-- ############################################################
-- 來源：20260808090000_c25_chat_since
-- ############################################################

-- C25：聊天室的保險輪詢只拿新的
--
-- 量出來的數字：一次 list_table_messages 帶回 50 則訊息是 9.3 KB。
-- 保險輪詢是六秒一次，280 支手機就是
--
--     280 ÷ 6 × 9.3 KB ≈ 436 KB／秒
--
-- 而且絕大多數時候那 50 則一個字都沒變——同一份東西一直重送。
--
-- 這在兩個地方會痛：
--
--   免費版的流量額度。一場四十分鐘的問答光聊天室就吃掉大約 1 GB。
--   場館的 Wi-Fi。280 支手機共用一條線，這是實實在在的頻寬。
--
-- 而且會落到保險輪詢的，正好是連線數超過上限、接不到即時推播的那幾十支
-- 手機——最需要省的那幾支，反而是最花的。
--
-- 加一個 p_since：只要「這個時間之後的」。沒有新訊息就回一個空陣列，
-- 大約 100 位元組。第一次載入不帶 since，照樣拿完整的歷史。
--
-- 此檔可重複執行。

drop function if exists public.list_table_messages(uuid, text, int);
drop function if exists public.list_table_messages(uuid, text, int, timestamptz);

create or replace function public.list_table_messages(
  p_session_id   uuid,
  p_device_token text,
  p_limit        int default 50,
  p_since        timestamptz default null
)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_rows   jsonb;
  v_limit  int := greatest(1, least(100, coalesce(p_limit, 50)));
begin
  select * into v_player from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  select coalesce(jsonb_agg(x order by x.created_at), '[]'::jsonb)
    into v_rows
    from (
      select tm.id,
             tm.kind,
             tm.body,
             tm.created_at,
             tm.player_id,
             gp.display_name,
             gp.is_captain
        from public.table_messages tm
        join public.game_players gp on gp.id = tm.player_id
       where tm.team_id = v_player.team_id
         -- 帶了 since 就只要新的。這是保險輪詢的常態，
         -- 而且常態的答案是「沒有新的」——回一個空陣列就好。
         and (p_since is null or tm.created_at > p_since)
       order by tm.created_at desc
       limit v_limit
    ) x;

  return jsonb_build_object(
    'team_id', v_player.team_id,
    'my_player_id', v_player.id,
    'i_am_captain', v_player.is_captain,
    -- 呼叫端要知道這是增量還是全量，才知道該接上去還是整個換掉
    'incremental', p_since is not null,
    'messages', v_rows
  );
end;
$$;

revoke execute on function public.list_table_messages(uuid, text, int, timestamptz)
  from public;
grant execute on function public.list_table_messages(uuid, text, int, timestamptz)
  to anon, authenticated;


-- ############################################################
-- 來源：20260809090000_c26_phone_display
-- ############################################################

-- C26：主持人決定手機上看得到什麼
--
-- 題目、選項、聊天室三樣，各自能開能關。存在 game_sessions.config 裡，
-- 跟 mode、theme 同一個地方——那是「這場怎麼玩」的設定，不是資料。
--
-- 三個都預設為開以外的既有行為：
--
--   showPrompt   預設關。題目只在大螢幕（C23 就是這樣改的）。
--                想讓看不清楚大螢幕的人也讀得到題目時再打開。
--   showOptions  預設開。關掉之後手機上沒有任何按鈕，
--                整場就只剩下大螢幕與討論。
--   showChat     預設開。
--
-- 為什麼要放進 get_quiz_play_state 而不是讓手機另外查一次設定：
--
--   主持人可能在活動中途才關掉聊天室（「現在專心答題」）。手機本來就
--   一直在拉這支狀態，順手帶回來就是即時生效；另外查一次設定，
--   等於 280 支手機每隔幾秒多打一次伺服器——那正是上一輪剛省下來的。
--
-- 題目與選項在關掉時直接不送，不是送了再讓前端藏起來。前端藏的東西
-- 在開發者工具裡看得到，而且白白花流量。
--
-- 此檔可重複執行。

drop function if exists public.get_quiz_play_state(uuid, text);

create or replace function public.get_quiz_play_state(
  p_session_id   uuid,
  p_device_token text
)
returns table (
  phase          text,
  mode           text,
  i_am_captain   boolean,
  captain_name   text,
  question_id    uuid,
  question_no    int,
  question_total int,
  prompt         text,
  image_url      text,
  options        text[],
  prep_seconds   int,
  answer_seconds int,
  reveal_seconds int,
  started_at_ms  bigint,
  server_ms      bigint,
  my_choice      int,
  correct_index  int,
  my_points      int,
  my_total       int,
  show_prompt    boolean,
  show_options   boolean,
  show_chat      boolean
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
    a.choice_index,
    case when p.effective in ('reveal', 'scoreboard')
         then q.correct_index else null end,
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
    d.show_chat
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


-- ############################################################
-- 來源：20260810090000_c27_remove_players
-- ############################################################

-- C27：把人請出去
--
-- 現在完全沒有辦法移除已經入座的人。現場一定會遇到的三件事：
--
--   掃錯桌卡。第 7 桌的人掃到第 8 桌那一張，坐進了別人的隊伍。
--             他自己重掃也沒用——join_game 認的是裝置，
--             同一支手機在同一場只會有一個座位。
--   彩排沒清。活動前試玩留下來的假玩家還坐在裡面，
--             人數與排行榜從第一題就是錯的。
--   有人走了。中途離席的人一直掛在名單上，
--             「已作答 18／25」永遠到不了滿。
--
-- 兩支函式：
--
--   remove_game_player   踢一個人。他在這場的作答、投票、訊息會跟著走
--                        （外鍵 cascade）——掃錯桌的人在錯的隊伍裡拿的分數
--                        本來就不該留著。踢完他重掃桌卡就能重新入座。
--   reset_game_players   整場清空，回到「一個人都還沒進來」。
--                        這是彩排完要做的事，破壞性很大，
--                        所以要把場次名稱一起送上來對過。
--
-- teams.player_count 由既有的 game_players_sync_count 觸發器維護，
-- 它本來就處理 DELETE，不必另外扣。
--
-- 踢掉桌長不自動遞補。誰當桌長是那一桌自己的事，系統挑一個人硬塞給他們
-- 只會讓那一桌一頭霧水；後台的桌長名單本來就能一秒改派。
--
-- 此檔可重複執行。

drop function if exists public.remove_game_player(uuid);

create or replace function public.remove_game_player(p_player_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_was_captain boolean;
  v_name text;
begin
  select * into v_player from public.game_players gp where gp.id = p_player_id;

  if v_player.id is null then
    raise exception 'PLAYER_NOT_FOUND';
  end if;

  -- 不是自己活動底下的人：一律當成找不到，不透露他存不存在
  if not exists (
    select 1
      from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = v_player.session_id and e.host_id = auth.uid()
  ) then
    raise exception 'PLAYER_NOT_FOUND';
  end if;

  v_was_captain := v_player.is_captain;
  v_name := v_player.display_name;

  delete from public.game_players where id = p_player_id;

  return jsonb_build_object(
    'display_name', v_name,
    -- 踢掉的是桌長的話要講出來，那一桌現在沒有人能按了
    'was_captain', v_was_captain
  );
end;
$$;

revoke all on function public.remove_game_player(uuid) from public;
grant execute on function public.remove_game_player(uuid) to authenticated;

-- ============================================================
-- 整場清空
-- ============================================================

drop function if exists public.reset_game_players(uuid, text);

create or replace function public.reset_game_players(
  p_session_id uuid,
  p_name       text
)
returns int
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_removed int;
begin
  select * into v_session from public.game_sessions s where s.id = p_session_id;

  if v_session.id is null then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  if not exists (
    select 1 from public.events e
     where e.id = v_session.event_id and e.host_id = auth.uid()
  ) then
    raise exception 'SESSION_NOT_FOUND';
  end if;

  -- 跟刪場次同一套：名稱對不上就是打錯了。這一下會把所有人與所有
  -- 分數一起清掉，不能只靠一個「你確定嗎」。
  if btrim(coalesce(p_name, '')) <> btrim(v_session.name) then
    raise exception 'NAME_MISMATCH';
  end if;

  select count(*)::int into v_removed
    from public.game_players where session_id = p_session_id;

  -- 作答、投票、訊息都掛在玩家或場次底下，外鍵會帶走。
  -- 題目不動——清的是人，不是這場的題庫。
  delete from public.game_players where session_id = p_session_id;

  return v_removed;
end;
$$;

revoke all on function public.reset_game_players(uuid, text) from public;
grant execute on function public.reset_game_players(uuid, text) to authenticated;


-- ############################################################
-- 來源：20260811090000_c28_artwork_live
-- ############################################################

-- C28：重畫之後大螢幕自己換掉那張圖
--
-- 現在重畫完，大螢幕要整頁重新整理才看得到新的。追下去是兩層都擋住：
--
--   1. 觸發器寫的是 `update of is_visible`。重畫改的是 image_path，
--      is_visible 一個字都沒動——所以觸發器根本不會被叫到，
--      廣播從來沒有發出去過。
--
--   2. 就算發出去了，函式裡第一件事是
--          if old.is_visible = new.is_visible then return new; end if;
--      也會直接略過。那個判斷原本的用意是「只關心顯示／隱藏」，
--      在只有隱藏功能的時候是對的，有了重畫就不對了。
--
-- （前端還有第三層：reconcile 對已經在畫面上的 id 會略過，
--   所以連三十秒一次的保險對帳也補不上。那一層在 WorldRenderer 修。）
--
-- 改法：觸發器改成也監看 image_path 與 signature_path，
-- 函式多一條分支——still visible 但圖換了，就發 participant:updated。
--
-- 為什麼是新的事件名而不是重用 participant:joined：
-- 收到 joined 的人會播進場動畫並且新增一隻角色，
-- 而這裡要做的是「同一隻角色換一張圖」。兩件事分開，
-- 前端才能各自決定要怎麼演。
--
-- 此檔可重複執行。

create or replace function public.broadcast_participant_change()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event   text;
  v_payload jsonb;
  v_topic   text;
begin
  if tg_op = 'INSERT' then
    -- 理論上不會有 insert 即隱藏的情況，防禦性略過
    if not new.is_visible then
      return new;
    end if;
    v_event := 'participant:joined';
    v_payload := jsonb_build_object(
      'id', new.id,
      'display_name', new.display_name,
      'character_name', new.character_name,
      'image_path', new.image_path,
      'signature_path', new.signature_path,
      'joined_at', new.joined_at
    );
    v_topic := 'event:' || new.event_id;

  elsif tg_op = 'UPDATE' then
    if old.is_visible <> new.is_visible then
      if new.is_visible then
        -- 主持人取消隱藏：以完整資料重新進場
        v_event := 'participant:joined';
        v_payload := jsonb_build_object(
          'id', new.id,
          'display_name', new.display_name,
          'character_name', new.character_name,
          'image_path', new.image_path,
          'signature_path', new.signature_path,
          'joined_at', new.joined_at
        );
      else
        -- 主持人隱藏：大螢幕即時移除（規格第 16 節第 4 點）
        v_event := 'participant:removed';
        v_payload := jsonb_build_object('id', new.id);
      end if;

    elsif new.is_visible
      and (old.image_path is distinct from new.image_path
        or old.signature_path is distinct from new.signature_path)
    then
      -- 重畫：同一個人、同一隻角色，換一張圖（C28）
      v_event := 'participant:updated';
      v_payload := jsonb_build_object(
        'id', new.id,
        'display_name', new.display_name,
        'character_name', new.character_name,
        'image_path', new.image_path,
        'signature_path', new.signature_path,
        'joined_at', new.joined_at
      );

    else
      -- 其他欄位的變動（改名字、補執業單位）大螢幕上看不出來，不必打擾它
      return new;
    end if;

    v_topic := 'event:' || new.event_id;

  else -- DELETE
    v_event := 'participant:removed';
    v_payload := jsonb_build_object('id', old.id);
    v_topic := 'event:' || old.event_id;
  end if;

  perform realtime.send(v_payload, v_event, v_topic, false);
  return coalesce(new, old);

exception when others then
  -- 廣播失敗絕不能擋下報名寫入；大螢幕的定期對帳會補上遺漏
  return coalesce(new, old);
end;
$$;

-- 監看的欄位要跟著加，否則改了 image_path 這支函式根本不會被呼叫
drop trigger if exists participants_broadcast_change on public.participants;
create trigger participants_broadcast_change
  after insert
     or update of is_visible, image_path, signature_path
     or delete
  on public.participants
  for each row execute function public.broadcast_participant_change();


-- ############################################################
-- 來源：20260812090000_c32_cookie_admin
-- ############################################################

-- C32：主持人的餅乾照片清單
--
-- 到目前為止，餅乾照片上傳完就只活在大螢幕上。活動結束之後：
--
--   * 沒有任何地方看得到全部的照片
--   * set_cookie_visible 這支函式從 C14 就存在，但沒有介面呼叫它——
--     現場真的拍到桌面、拍到人臉的那一兩張，主持人藏不掉
--   * 照片存不下來。那是大家自己畫的東西，活動結束該給得回去。
--
-- list_cookies（給大螢幕的那一支）只回傳看得見的，而且不含 is_visible，
-- 所以後台沒辦法用它——後台要看到「被藏起來的那幾張」，
-- 不然按了隱藏之後那張就從畫面上消失，再也叫不回來。
--
-- 沒有另外做刪除。藏起來就夠了：刪掉之後那個人問「我的呢」就查不到了，
-- 而現場一定會有人問。
--
-- 此檔可重複執行。

drop function if exists public.list_cookies_admin(uuid);

create or replace function public.list_cookies_admin(p_event_id uuid)
returns table (
  id           uuid,
  image_path   text,
  display_name text,
  is_visible   boolean,
  created_at   timestamptz
)
language sql
security definer
set search_path = public, pg_temp
as $$
  select c.id, c.image_path, c.display_name, c.is_visible, c.created_at
    from public.cookies c
   where c.event_id = p_event_id
     -- 只有自己的活動。不是的話回傳空集合，而不是報錯——
     -- 報錯等於告訴對方「這場活動存在」。
     and exists (
       select 1 from public.events e
        where e.id = c.event_id and e.host_id = auth.uid())
   -- 上傳順序：跟大螢幕上的排列一致，主持人講「左上角第三張」對得起來
   order by c.created_at, c.id
$$;

revoke execute on function public.list_cookies_admin(uuid) from public;
grant execute on function public.list_cookies_admin(uuid) to authenticated;


-- ############################################################
-- 來源：20260813090000_c34_admin_cleanup
-- ############################################################

-- C34：現場要收拾的四件事
--
-- 1. 報到者可以刪、可以整批清掉
-- 2. 餅乾照片可以改署名
-- 3. 餅乾照片可以真的刪掉（連 Storage 裡的檔案）
-- 4. 大螢幕的設定改了就立刻生效，不必重新整理
--
-- 前三件的共同背景：彩排一定會留下測試資料。以前只能藏不能刪，
-- 而「藏起來」在測試資料上是錯的做法——它會一直算在人數裡。
--
-- 此檔可重複執行。

-- ============================================================
-- 一、刪掉一位報到者
-- ============================================================
--
-- 圖片留在 Storage 裡不動。刪掉那一列之後任何地方都看不到他，
-- 而檔案本身沒有任何入口找得到（路徑是 uuid）。要連檔案一起清的話
-- 得再開一條 Storage 的刪除政策，那個權限比這裡需要的大得多。
--
-- 抽中過獎的人擋下來不給刪：draws.participant_id 沒有 cascade，
-- 硬刪會撞外鍵，而那個錯誤訊息現場沒有人看得懂。更重要的是
-- 「刪掉一位中獎者」幾乎一定是誤操作。

drop function if exists public.remove_participant(uuid);

create or replace function public.remove_participant(p_participant_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.participants;
  v_draws int;
begin
  select * into v_row from public.participants p where p.id = p_participant_id;

  if v_row.id is null then
    raise exception 'PARTICIPANT_NOT_FOUND';
  end if;

  -- 不是自己活動底下的人：一律當成找不到，不透露他存不存在
  if not exists (
    select 1 from public.events e
     where e.id = v_row.event_id and e.host_id = auth.uid()
  ) then
    raise exception 'PARTICIPANT_NOT_FOUND';
  end if;

  select count(*)::int into v_draws
    from public.draws d where d.participant_id = p_participant_id;

  if v_draws > 0 then
    raise exception 'HAS_DRAW';
  end if;

  -- participants_broadcast_change 會處理 DELETE，大螢幕上那一隻立刻消失；
  -- participants_sync_count 會把人數扣回來。兩件事都不必在這裡做。
  delete from public.participants where id = p_participant_id;

  return jsonb_build_object('display_name', v_row.display_name);
end;
$$;

revoke all on function public.remove_participant(uuid) from public;
grant execute on function public.remove_participant(uuid) to authenticated;

-- ============================================================
-- 二、整場清空報到資料
-- ============================================================
--
-- 這是彩排完要做的事，破壞性很大，所以跟刪場次同一套：
-- 要把活動名稱一起送上來對過。
--
-- 抽獎紀錄跟著清掉。留著的話那幾列會指向已經不存在的人，
-- 而「重置報到」本來就等於「這場從頭開始」。

drop function if exists public.reset_participants(uuid, text);

create or replace function public.reset_participants(
  p_event_id uuid,
  p_name     text
)
returns int
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
  v_removed int;
begin
  select * into v_event from public.events e where e.id = p_event_id;

  if v_event.id is null then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if v_event.host_id <> auth.uid() then
    raise exception 'EVENT_NOT_FOUND';
  end if;

  if btrim(coalesce(p_name, '')) <> btrim(v_event.name) then
    raise exception 'NAME_MISMATCH';
  end if;

  select count(*)::int into v_removed
    from public.participants where event_id = p_event_id;

  -- 先清抽獎紀錄：draws.participant_id 沒有 cascade
  delete from public.draws where event_id = p_event_id;
  delete from public.participants where event_id = p_event_id;

  return v_removed;
end;
$$;

revoke all on function public.reset_participants(uuid, text) from public;
grant execute on function public.reset_participants(uuid, text) to authenticated;

-- ============================================================
-- 三、餅乾照片：改署名
-- ============================================================
--
-- 現場會遇到的是「打錯字」與「根本沒填」。照片牆上寫的就是這一欄，
-- 主持人看得到牆、也看得到是誰，補一個名字比請那個人重拍快得多。

drop function if exists public.set_cookie_name(uuid, text);

create or replace function public.set_cookie_name(
  p_cookie_id uuid,
  p_name      text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event_id uuid;
  v_clean text;
begin
  select c.event_id into v_event_id from public.cookies c where c.id = p_cookie_id;
  if v_event_id is null then
    raise exception 'COOKIE_NOT_FOUND';
  end if;

  if not exists (
    select 1 from public.events e
     where e.id = v_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 空字串等於清掉署名，存成 null（跟上傳時沒填是同一個狀態）
  v_clean := nullif(btrim(coalesce(p_name, '')), '');

  if v_clean is not null and char_length(v_clean) > 30 then
    raise exception 'NAME_TOO_LONG';
  end if;

  update public.cookies set display_name = v_clean where id = p_cookie_id;

  perform realtime.send(
    jsonb_build_object('event_id', v_event_id, 'cookie_id', p_cookie_id),
    'cookie:changed', 'event:' || v_event_id, false);
end;
$$;

revoke all on function public.set_cookie_name(uuid, text) from public;
grant execute on function public.set_cookie_name(uuid, text) to authenticated;

-- ============================================================
-- 四、餅乾照片：真的刪掉
-- ============================================================
--
-- C14 刻意只做「隱藏」，理由是「刪了那個人問起就查不到」。那個理由
-- 對真的參與者成立，對彩排時自己拍的測試照片不成立——那幾張會一直
-- 算在「已經有 N 張」裡面，而且打包下載時也會被收進去。
--
-- 回傳 image_path，讓前端接著把 Storage 裡的檔案也刪掉。
-- 不在這裡刪檔案：SQL 端刪 storage.objects 只會拿掉索引那一列，
-- 底層的物件不一定會跟著回收，用 Storage 的 API 才是乾淨的做法。

drop function if exists public.delete_cookie(uuid);

create or replace function public.delete_cookie(p_cookie_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.cookies;
begin
  select * into v_row from public.cookies c where c.id = p_cookie_id;
  if v_row.id is null then
    raise exception 'COOKIE_NOT_FOUND';
  end if;

  if not exists (
    select 1 from public.events e
     where e.id = v_row.event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  delete from public.cookies where id = p_cookie_id;

  perform realtime.send(
    jsonb_build_object('event_id', v_row.event_id, 'cookie_id', p_cookie_id),
    'cookie:changed', 'event:' || v_row.event_id, false);

  return jsonb_build_object('image_path', v_row.image_path);
end;
$$;

revoke all on function public.delete_cookie(uuid) from public;
grant execute on function public.delete_cookie(uuid) to authenticated;

-- 主持人可以刪掉自己活動資料夾底下的餅乾檔案。
-- 路徑的第一段就是 event_id（submit_cookie 強制的），所以這一條政策
-- 精確地只開放「自己那一場」。
drop policy if exists cookies_host_delete_object on storage.objects;
create policy cookies_host_delete_object on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'cookies'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] in (
      select e.id::text from public.events e where e.host_id = auth.uid())
  );

-- ============================================================
-- 五、大螢幕的設定改了就立刻生效
-- ============================================================
--
-- 設定是後台直接 update events 那一列，大螢幕靠八秒一次的輪詢發現。
-- 切換「餅乾照片牆／流動／關閉」的時候，那八秒（加上餅乾清單自己的
-- 十二秒）長到會讓人以為壞掉，去按重新整理。
--
-- 改成寫入時廣播一則，大螢幕收到就立刻重查一次設定。輪詢留著當保險：
-- 廣播掉了最多還是八秒。
--
-- 只監看真的會改變畫面的那幾欄。subtitle、logo_url 走的是另一條
-- 既有的快照輪詢，不必為它們多發一則。

create or replace function public.broadcast_stage_settings()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  perform realtime.send(
    jsonb_build_object('event_id', new.id),
    'stage:settings', 'event:' || new.id, false);
  return new;
exception when others then
  -- 廣播失敗絕不能擋下設定的寫入；輪詢會補上
  return new;
end;
$$;

drop trigger if exists events_broadcast_settings on public.events;
create trigger events_broadcast_settings
  after update of stage_config, stage_display, world_template
  on public.events
  for each row execute function public.broadcast_stage_settings();


-- ############################################################
-- 來源：20260814090000_c37_quiz_awards
-- ############################################################

-- C37：問答的頒獎畫面
--
-- 最後一題結束之後，現在只會停在「各桌積分」那一頁——那是一張表格，
-- 每一題結束都長一樣。整場遊戲玩完，前幾名值得一個獨立的畫面。
--
-- 資料層要做的只有一件事：多一個階段。前五名本來就查得到
-- （quiz_team_leaderboard／quiz_individual_leaderboard），不必新增任何查詢。
--
-- awards 跟 idle 同一類：它不在時間軸上。
--
--   prep／answer／reveal／scoreboard 是從 started_at 推算出來的，
--   三百支手機各自算，不必為了「現在第幾秒」一直問伺服器。
--   awards 沒有倒數、不會自己跑完，也不該被下一秒的時間推走——
--   主持人要它停多久就停多久。所以它跟 idle 一樣存在欄位裡，
--   由 quiz_phase_at 直接認出來，不看 started_at。
--
-- 這也表示跳到頒獎不會動到 started_at，因此「這一題重播」
-- 與既有的作答判定完全不受影響。
--
-- 此檔可重複執行。

-- ============================================================
-- 欄位的合法值多一個
-- ============================================================

-- 'auto' 一定要留著：start_quiz_question 就是寫這一個值，
-- 意思是「這一段照時間走」。把它從清單裡漏掉的話，
-- 整個問答會在主持人按下「開始第 1 題」的那一刻壞掉。
alter table public.game_sessions
  drop constraint if exists game_sessions_phase_valid;

alter table public.game_sessions
  add constraint game_sessions_phase_valid
  check (phase in ('idle', 'auto', 'prep', 'answer', 'reveal',
                   'scoreboard', 'awards'));

-- ============================================================
-- 階段推算：awards 與 idle 一樣直接認欄位
-- ============================================================

-- 簽名沒變，create or replace 就夠；其他函式都是呼叫它，不必跟著改。
create or replace function public.quiz_phase_at(
  p_stored     text,
  p_elapsed_ms bigint,
  p_prep       int,
  p_answer     int,
  p_reveal     int
)
returns text
language sql
immutable
set search_path = public, pg_temp
as $$
  select case
    -- 頒獎：主持人按下去才會進來，也只有主持人能讓它離開
    when p_stored = 'awards' then 'awards'
    -- 主持人按了「回到待機」，或根本還沒出過題
    when p_stored = 'idle' or p_elapsed_ms is null then 'idle'
    when p_elapsed_ms < p_prep * 1000 then 'prep'
    -- 寬限期內畫面仍停在作答，正解要等它過去才准出現
    when p_elapsed_ms < (p_prep + p_answer) * 1000 + public.quiz_answer_grace_ms()
      then 'answer'
    when p_elapsed_ms
       < (p_prep + p_answer + p_reveal) * 1000 + public.quiz_answer_grace_ms()
      then 'reveal'
    else 'scoreboard'
  end;
$$;

revoke execute on function public.quiz_phase_at(text, bigint, int, int, int) from public;
grant execute on function public.quiz_phase_at(text, bigint, int, int, int) to anon, authenticated;

-- ============================================================
-- 主持人跳段：多接一個 awards
-- ============================================================

drop function if exists public.jump_quiz_phase(uuid, text);

create or replace function public.jump_quiz_phase(
  p_session_id uuid,
  p_phase      text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_q       public.quiz_questions;
  v_grace   numeric;
  v_back    numeric;
begin
  if p_phase not in
     ('idle', 'prep', 'answer', 'reveal', 'scoreboard', 'awards') then
    raise exception 'INVALID_PHASE';
  end if;

  select * into v_session from public.game_sessions s
   where s.id = p_session_id
     and exists (select 1 from public.events e
                  where e.id = s.event_id and e.host_id = auth.uid());

  if v_session.id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 收掉整個問答、或停在頒獎：這兩個都不是時間軸上的一段，
  -- 所以只寫欄位、不動 started_at
  if p_phase in ('idle', 'awards') then
    update public.game_sessions set phase = p_phase where id = p_session_id;
    perform realtime.send(
      jsonb_build_object('session_id', p_session_id, 'phase', p_phase),
      'quiz:phase', 'game:' || p_session_id, false);
    return;
  end if;

  select * into v_q from public.quiz_questions q
   where q.id = v_session.current_question_id;

  -- 還沒出題就沒有時間軸可以跳
  if v_q.id is null then
    return;
  end if;

  v_grace := public.quiz_answer_grace_ms() / 1000.0;

  v_back := case p_phase
    when 'prep'   then 0
    when 'answer' then v_q.prep_seconds
    when 'reveal' then v_q.prep_seconds + v_q.answer_seconds + v_grace + 1
    else v_q.prep_seconds + v_q.answer_seconds + v_q.reveal_seconds + v_grace + 1
  end;

  update public.game_sessions
     set phase = 'answer',
         started_at = clock_timestamp() - make_interval(secs => v_back)
   where id = p_session_id;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'phase', p_phase),
    'quiz:phase', 'game:' || p_session_id, false);
end;
$$;

revoke all on function public.jump_quiz_phase(uuid, text) from public;
grant execute on function public.jump_quiz_phase(uuid, text) to authenticated;

-- ============================================================
-- 舊的直接寫欄位版本也一併放行，免得它變成唯一擋住 awards 的地方
-- ============================================================

create or replace function public.set_quiz_phase(
  p_session_id uuid,
  p_phase      text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if p_phase not in
     ('idle', 'prep', 'answer', 'reveal', 'scoreboard', 'awards') then
    raise exception 'INVALID_PHASE';
  end if;

  update public.game_sessions s
     set phase = p_phase
   where s.id = p_session_id
     and exists (select 1 from public.events e
                  where e.id = s.event_id and e.host_id = auth.uid());

  if not found then
    raise exception 'NOT_EVENT_HOST';
  end if;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'phase', p_phase),
    'quiz:phase', 'game:' || p_session_id, false);
end;
$$;

revoke execute on function public.set_quiz_phase(uuid, text) from public;
grant execute on function public.set_quiz_phase(uuid, text) to authenticated;


-- ############################################################
-- 來源：20261221160000_c40_random_groups
-- ############################################################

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


-- ############################################################
-- 來源：20261221220000_c42_roster_move
-- ############################################################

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
