-- ============================================================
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



-- ############################################################
-- 來源：20260725190000_m1_init
-- ############################################################

-- M1：資料庫初始化
-- 內容：資料表、索引、觸發器、RLS 政策、Storage bucket 與其政策、Realtime 發布設定
--
-- 設計決策（相對於原規格的增補）：
-- 1. events.participant_count：由觸發器維護的可見人數快取，
--    讓手機端輪詢「世界裡已有幾位」時只需讀 events 一列，不需掃 participants。
-- 2. draws.voided_at：支援「作廢本輪重抽」。唯一約束改為 partial index，
--    只對未作廢的輪次生效，現場按錯或中獎者離場時才有退路。
-- 3. participants 對 anon 完全關閉 select，手機端取回自己的角色一律走
--    get_my_participant() RPC，攻擊面最小（RLS 無法得知瀏覽器的 localStorage）。
-- 4. 大螢幕以主持人身分登入（authenticated），透過 host_id 政策讀取全量參與者。

-- ============================================================
-- 資料表
-- ============================================================

-- 活動
create table if not exists public.events (
  id                 uuid primary key default gen_random_uuid(),
  code               text unique not null,              -- 短碼，用於 QR Code 網址
  name               text not null,
  subtitle           text,
  world_template     text not null default 'ocean',     -- 對應程式碼中的模板 key
  draw_count         int  not null default 1,           -- 預計抽出人數
  allow_repeat       boolean not null default false,    -- 是否可重複中獎
  logo_url           text,
  bgm_url            text,
  status             text not null default 'draft',     -- draft | open | locked | drawing | finished
  participant_count  int  not null default 0,           -- 可見參與者人數快取，由觸發器維護
  host_id            uuid references auth.users(id),
  created_at         timestamptz not null default now(),

  constraint events_code_format check (code ~ '^[A-Z0-9]{4,12}$'),
  constraint events_name_length check (char_length(name) between 1 and 60),
  constraint events_status_valid check (status in ('draft', 'open', 'locked', 'drawing', 'finished')),
  constraint events_draw_count_positive check (draw_count between 1 and 100)
);

-- 參與者（= 一個角色）
create table if not exists public.participants (
  id             uuid primary key default gen_random_uuid(),
  event_id       uuid not null references public.events(id) on delete cascade,
  display_name   text not null,                    -- 姓名
  character_name text,                             -- 角色名稱（可選）
  image_path     text not null,                    -- Storage 內的路徑（{event_id}/{participant_id}.webp），不存 base64
  device_token   text not null,                    -- 前端產生的 uuid，存 localStorage，用於防重複
  is_visible     boolean not null default true,    -- 主持人可隱藏不當內容
  is_eligible    boolean not null default true,    -- 是否納入抽獎
  joined_at      timestamptz not null default now(),

  unique (event_id, device_token),                 -- 一台裝置一場活動只能送一次
  constraint participants_display_name_length check (char_length(display_name) between 1 and 30),
  constraint participants_character_name_length check (character_name is null or char_length(character_name) between 1 and 30),
  constraint participants_device_token_length check (char_length(device_token) between 8 and 64)
);

create index if not exists participants_event_joined_idx on public.participants (event_id, joined_at);

-- 抽獎結果
create table if not exists public.draws (
  id             uuid primary key default gen_random_uuid(),
  event_id       uuid not null references public.events(id) on delete cascade,
  round_no       int  not null,
  participant_id uuid not null references public.participants(id),
  drawn_at       timestamptz not null default now(),
  voided_at      timestamptz                       -- 非 null 表示本輪已作廢（重抽）
);

-- 同一活動的同一輪次只能有一筆「有效」結果；作廢的輪次可重抽
create unique index if not exists draws_event_round_active_idx
  on public.draws (event_id, round_no)
  where voided_at is null;

create index if not exists draws_event_round_idx on public.draws (event_id, round_no);

-- ============================================================
-- 觸發器：維護 events.participant_count（只計 is_visible 的參與者）
-- ============================================================

-- security definer：insert 是 anon 執行的，anon 沒有 update events 的權限，
-- 計數維護必須以函式擁有者的身分執行
create or replace function public.sync_participant_count()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if new.is_visible then
      update public.events set participant_count = participant_count + 1 where id = new.event_id;
    end if;
    return new;
  elsif tg_op = 'UPDATE' then
    if old.is_visible and not new.is_visible then
      update public.events set participant_count = participant_count - 1 where id = new.event_id;
    elsif not old.is_visible and new.is_visible then
      update public.events set participant_count = participant_count + 1 where id = new.event_id;
    end if;
    return new;
  elsif tg_op = 'DELETE' then
    if old.is_visible then
      update public.events set participant_count = participant_count - 1 where id = old.event_id;
    end if;
    return old;
  end if;
  return null;
end;
$$;

drop trigger if exists participants_sync_count on public.participants;
create trigger participants_sync_count
  after insert or update of is_visible or delete on public.participants
  for each row execute function public.sync_participant_count();

-- ============================================================
-- RLS
-- ============================================================

alter table public.events enable row level security;
alter table public.participants enable row level security;
alter table public.draws enable row level security;

-- events：匿名端只能看到已公開狀態的活動；主持人能看到自己的全部活動（含草稿）
drop policy if exists events_public_read on public.events;
create policy events_public_read on public.events
  for select to anon, authenticated
  using (status in ('open', 'locked', 'drawing', 'finished'));

drop policy if exists events_host_read on public.events;
create policy events_host_read on public.events
  for select to authenticated
  using (host_id = auth.uid());

drop policy if exists events_host_insert on public.events;
create policy events_host_insert on public.events
  for insert to authenticated
  with check (host_id = auth.uid());

drop policy if exists events_host_update on public.events;
create policy events_host_update on public.events
  for update to authenticated
  using (host_id = auth.uid())
  with check (host_id = auth.uid());

-- participants：
-- anon 可 insert，條件是活動開放中、欄位符合格式、圖片路徑落在該活動的資料夾底下。
-- anon 沒有任何 select 政策（完全關閉）；手機端取回自己的角色走 get_my_participant() RPC。
drop policy if exists participants_anon_insert on public.participants;
create policy participants_anon_insert on public.participants
  for insert to anon, authenticated
  with check (
    exists (select 1 from public.events e where e.id = event_id and e.status = 'open')
    and is_visible
    and is_eligible
    and image_path like (event_id::text || '/%')
  );

-- 主持人（含以主持人身分登入的大螢幕）可讀取自己活動的全部參與者。
-- 注意：Realtime 的 Postgres Changes 會對訂閱者套用 RLS，
-- 大螢幕收得到 INSERT 事件正是依賴這條政策。
drop policy if exists participants_host_select on public.participants;
create policy participants_host_select on public.participants
  for select to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

-- 主持人可隱藏不當內容、調整抽獎資格
drop policy if exists participants_host_update on public.participants;
create policy participants_host_update on public.participants
  for update to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()))
  with check (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

-- 主持人可刪除（現場備援：清除重複或測試資料）
drop policy if exists participants_host_delete on public.participants;
create policy participants_host_delete on public.participants
  for delete to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

-- draws：全端唯讀（手機也能看到中獎公布）。
-- 刻意不建立任何 insert/update 政策：寫入只能透過 M7 的 draw_winner() RPC
--（security definer），直接 insert 會被 RLS 擋下。
drop policy if exists draws_public_read on public.draws;
create policy draws_public_read on public.draws
  for select to anon, authenticated
  using (true);

-- ============================================================
-- RPC：手機端取回自己的角色
-- ============================================================

-- RLS 無法得知瀏覽器 localStorage 裡的 device_token，
-- 因此 participants 對 anon 關閉 select，改由這支函式比對 token 後
-- 只回傳非敏感欄位（不含 device_token 本身）
create or replace function public.get_my_participant(p_event_id uuid, p_device_token text)
returns table (
  id uuid,
  display_name text,
  character_name text,
  image_path text,
  is_visible boolean,
  joined_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id, p.display_name, p.character_name, p.image_path, p.is_visible, p.joined_at
    from public.participants p
   where p.event_id = p_event_id
     and p.device_token = p_device_token;
$$;

revoke execute on function public.get_my_participant(uuid, text) from public;
grant execute on function public.get_my_participant(uuid, text) to anon, authenticated;

-- ============================================================
-- Storage：角色圖片 bucket
-- ============================================================

-- 公開 bucket：路徑含兩層 UUID 不可枚舉，圖片本來就要投影在大螢幕上。
-- 大螢幕與手機透過 CDN 直接讀，省下 350 次簽名 URL 的往返。
-- 限制單檔 200KB、只收 WebP 與 PNG。
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('characters', 'characters', true, 204800, array['image/webp', 'image/png'])
on conflict (id) do nothing;

-- anon 只能上傳到「開放中活動」的資料夾底下；不能覆蓋、不能刪除（無 update/delete 政策）
drop policy if exists characters_anon_upload on storage.objects;
create policy characters_anon_upload on storage.objects
  for insert to anon, authenticated
  with check (
    bucket_id = 'characters'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] in (select e.id::text from public.events e where e.status = 'open')
  );

-- ============================================================
-- Realtime：讓大螢幕能訂閱 participants 的變更
-- ============================================================

do $$
begin
  alter publication supabase_realtime add table public.participants;
exception when duplicate_object then null;
end $$;

do $$
begin
  alter publication supabase_realtime add table public.draws;
exception when duplicate_object then null;
end $$;


-- ############################################################
-- 來源：20260725190001_m1_seed
-- ############################################################

-- M1：種子活動
-- 建立一場開放中的示範活動，供 M2（手機端）與 M3（大螢幕）開發測試使用。
-- host_id 先留空，M6 建立主持人登入後再指派。

insert into public.events (code, name, subtitle, world_template, draw_count, status)
values ('DEMO01', '示範活動', '海洋世界測試場', 'ocean', 3, 'open')
on conflict (code) do nothing;


-- ############################################################
-- 來源：20260726090000_m3_stage_rpc
-- ############################################################

-- M3：大螢幕的全量角色查詢
--
-- participants 對 anon 完全關閉 select（M1 決策），大螢幕在 M6 導入
-- 主持人登入之前，先以此 RPC 取得初始渲染所需的全量資料。
-- 只回傳「本來就會投影在大螢幕上」的欄位，不含 device_token，
-- 且只回傳 is_visible 的角色（主持人隱藏後大螢幕自然拿不到）。
--
-- 此檔可獨立重複執行，不影響既有資料。
--
-- 先 drop 再建，不能只靠 create or replace：這支函式是 returns table，
-- 後面的 migration（C1）加了欄位之後，合併腳本重跑時會跑到這一段舊定義，
-- 而 create or replace 不允許改變回傳型別，整份腳本會停在這裡並全部回滾。

drop function if exists public.get_stage_participants(uuid);

create or replace function public.get_stage_participants(p_event_id uuid)
returns table (
  id uuid,
  display_name text,
  character_name text,
  image_path text,
  joined_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id, p.display_name, p.character_name, p.image_path, p.joined_at
    from public.participants p
   where p.event_id = p_event_id
     and p.is_visible
   order by p.joined_at;
$$;

revoke execute on function public.get_stage_participants(uuid) from public;
grant execute on function public.get_stage_participants(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260726120000_m4_realtime_broadcast
-- ############################################################

-- M4：即時同步——資料庫端廣播
--
-- 作法：participants 的 INSERT / is_visible 變更 / DELETE 觸發時，
-- 由資料庫直接 realtime.send() 廣播到 topic「event:{event_id}」。
--
-- 為什麼不用 Postgres Changes：Realtime 的 Postgres Changes 會對每個
-- 訂閱者套用 RLS，而 participants 對 anon 完全關閉 select（M1 決策），
-- 大螢幕（M6 前是 anon 身分）會靜默收不到任何事件。改用資料庫廣播，
-- payload 由我們自行組裝：只含要投影的欄位，不含 device_token，
-- 更不含圖片位元（規格第 7 節：圖大螢幕自己去 Storage 抓）。
--
-- 此檔可獨立重複執行，不影響既有資料。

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
      'joined_at', new.joined_at
    );
    v_topic := 'event:' || new.event_id;

  elsif tg_op = 'UPDATE' then
    if old.is_visible = new.is_visible then
      return new;
    end if;
    if new.is_visible then
      -- 主持人取消隱藏：以完整資料重新進場
      v_event := 'participant:joined';
      v_payload := jsonb_build_object(
        'id', new.id,
        'display_name', new.display_name,
        'character_name', new.character_name,
        'image_path', new.image_path,
        'joined_at', new.joined_at
      );
    else
      -- 主持人隱藏：大螢幕即時移除（規格第 16 節第 4 點）
      v_event := 'participant:removed';
      v_payload := jsonb_build_object('id', new.id);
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

drop trigger if exists participants_broadcast_change on public.participants;
create trigger participants_broadcast_change
  after insert or update of is_visible or delete on public.participants
  for each row execute function public.broadcast_participant_change();


-- ############################################################
-- 來源：20260726150000_m6_host
-- ############################################################

-- M6：主持人端
--
-- 內容：活動建立 RPC（產生不重複短碼）、既有活動的 host 認領、
-- 大螢幕的活動存取政策調整。
--
-- 此檔可重複執行。

-- ============================================================
-- 短碼產生
-- ============================================================

-- 排除易混淆字元（0/O、1/I）的字母數字集合，現場口述與手動輸入才不會出錯
create or replace function public.generate_event_code()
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

    exit when not exists (select 1 from public.events e where e.code = v_code);

    v_attempt := v_attempt + 1;
    if v_attempt > 50 then
      raise exception 'CODE_GENERATION_FAILED';
    end if;
  end loop;

  return v_code;
end;
$$;

-- ============================================================
-- 建立活動
-- ============================================================

-- 以 RPC 而非直接 insert：短碼必須由伺服器產生並保證唯一，
-- 不能讓前端自行決定。回傳完整活動列供主持人端直接使用。
create or replace function public.create_event(
  p_name           text,
  p_subtitle       text default null,
  p_world_template text default 'ocean',
  p_draw_count     int  default 1,
  p_allow_repeat   boolean default false
)
returns public.events
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  insert into public.events (code, name, subtitle, world_template, draw_count, allow_repeat, status, host_id)
  values (
    public.generate_event_code(),
    btrim(p_name),
    nullif(btrim(coalesce(p_subtitle, '')), ''),
    coalesce(p_world_template, 'ocean'),
    greatest(1, least(coalesce(p_draw_count, 1), 100)),
    coalesce(p_allow_repeat, false),
    'draft',
    auth.uid()
  )
  returning * into v_event;

  return v_event;
end;
$$;

revoke execute on function public.create_event(text, text, text, int, boolean) from public;
grant execute on function public.create_event(text, text, text, int, boolean) to authenticated;

-- ============================================================
-- 認領無主活動
-- ============================================================

-- M1 的種子活動 DEMO01 沒有 host_id，任何登入的主持人都無法管理它。
-- 這支讓第一位登入者認領無主活動，避免測試資料變成孤兒。
-- 已有 host 的活動不受影響。
create or replace function public.claim_event(p_code text)
returns public.events
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  update public.events
     set host_id = auth.uid()
   where code = upper(btrim(p_code))
     and host_id is null
  returning * into v_event;

  if v_event.id is null then
    raise exception 'EVENT_NOT_CLAIMABLE';
  end if;

  return v_event;
end;
$$;

revoke execute on function public.claim_event(text) from public;
grant execute on function public.claim_event(text) to authenticated;

-- ============================================================
-- 主持人的活動清單
-- ============================================================

-- events 的 RLS 已允許主持人讀取自己的活動，這支只是加上排序與
-- 待抽人數等衍生欄位，讓清單頁一次查完
create or replace function public.list_my_events()
returns table (
  id uuid,
  code text,
  name text,
  subtitle text,
  world_template text,
  draw_count int,
  allow_repeat boolean,
  status text,
  participant_count int,
  drawn_count bigint,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    e.id, e.code, e.name, e.subtitle, e.world_template,
    e.draw_count, e.allow_repeat, e.status, e.participant_count,
    (select count(*) from public.draws d where d.event_id = e.id and d.voided_at is null),
    e.created_at
  from public.events e
  where e.host_id = auth.uid()
  order by e.created_at desc;
$$;

revoke execute on function public.list_my_events() from public;
grant execute on function public.list_my_events() to authenticated;

-- ============================================================
-- 主持人的參與者清單
-- ============================================================

-- 與大螢幕的 get_stage_participants 不同：主持人需要看到已隱藏的角色
-- 才能取消隱藏，也需要 is_eligible 來排除特定人。
-- 仍不回傳 device_token。
create or replace function public.list_event_participants(p_event_id uuid)
returns table (
  id uuid,
  display_name text,
  character_name text,
  image_path text,
  is_visible boolean,
  is_eligible boolean,
  joined_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select p.id, p.display_name, p.character_name, p.image_path,
         p.is_visible, p.is_eligible, p.joined_at
    from public.participants p
   where p.event_id = p_event_id
     and exists (
       select 1 from public.events e
        where e.id = p_event_id and e.host_id = auth.uid()
     )
   order by p.joined_at desc;
$$;

revoke execute on function public.list_event_participants(uuid) from public;
grant execute on function public.list_event_participants(uuid) to authenticated;


-- ############################################################
-- 來源：20260726180000_m7_prizes_and_draw
-- ############################################################

-- M7：獎項與抽獎
--
-- 把單一的 events.draw_count 擴充為獎項清單：每個獎項有名稱與名額，
-- 抽獎依序逐一獎項進行。draws 記錄該筆中獎屬於哪個獎項。
--
-- 核心原則（規格第 11 節）：中獎者一律由資料庫決定，
-- 前端只負責播動畫。draws 表是唯一真實來源，重整不會改變結果。
--
-- 此檔可重複執行。

-- ============================================================
-- 獎項
-- ============================================================

create table if not exists public.prizes (
  id         uuid primary key default gen_random_uuid(),
  event_id   uuid not null references public.events(id) on delete cascade,
  name       text not null,                 -- 獎項名稱，例如「頭獎 掃地機器人」
  quantity   int  not null default 1,       -- 這個獎項要抽幾位
  sort_order int  not null default 0,       -- 抽獎順序，小的先抽
  created_at timestamptz not null default now(),

  constraint prizes_name_length check (char_length(btrim(name)) between 1 and 40),
  constraint prizes_quantity_range check (quantity between 1 and 500)
);

create index if not exists prizes_event_order_idx
  on public.prizes (event_id, sort_order, created_at);

-- draws 增加獎項關聯。nullable：M7 之前的既有資料沒有獎項。
alter table public.draws
  add column if not exists prize_id uuid references public.prizes(id) on delete set null;

create index if not exists draws_prize_idx on public.draws (prize_id);

-- ============================================================
-- 獎項的 RLS
-- ============================================================

alter table public.prizes enable row level security;

drop policy if exists prizes_public_read on public.prizes;
drop policy if exists prizes_host_all on public.prizes;

-- 匿名端唯讀：大螢幕與手機需要顯示「目前抽的是什麼獎」
create policy prizes_public_read on public.prizes
  for select to anon, authenticated
  using (true);

create policy prizes_host_all on public.prizes
  for all to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()))
  with check (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

-- ============================================================
-- 建立活動時自動帶一個預設獎項
-- ============================================================

-- 讓「建立活動後就能直接抽獎」成立，主持人再視需要改名稱、加獎項。
-- 名額沿用表單上填的預計抽出人數。
create or replace function public.create_event(
  p_name           text,
  p_subtitle       text default null,
  p_world_template text default 'ocean',
  p_draw_count     int  default 1,
  p_allow_repeat   boolean default false
)
returns public.events
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event public.events;
  v_count int;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  v_count := greatest(1, least(coalesce(p_draw_count, 1), 100));

  insert into public.events (code, name, subtitle, world_template, draw_count, allow_repeat, status, host_id)
  values (
    public.generate_event_code(),
    btrim(p_name),
    nullif(btrim(coalesce(p_subtitle, '')), ''),
    coalesce(p_world_template, 'ocean'),
    v_count,
    coalesce(p_allow_repeat, false),
    'draft',
    auth.uid()
  )
  returning * into v_event;

  insert into public.prizes (event_id, name, quantity, sort_order)
  values (v_event.id, '中獎', v_count, 0);

  return v_event;
end;
$$;

revoke execute on function public.create_event(text, text, text, int, boolean) from public;
grant execute on function public.create_event(text, text, text, int, boolean) to authenticated;

-- ============================================================
-- 獎項清單（含抽獎進度）
-- ============================================================

create or replace function public.list_event_prizes(p_event_id uuid)
returns table (
  id uuid,
  name text,
  quantity int,
  sort_order int,
  drawn_count bigint
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    p.id, p.name, p.quantity, p.sort_order,
    (select count(*) from public.draws d
      where d.prize_id = p.id and d.voided_at is null)
  from public.prizes p
  where p.event_id = p_event_id
  order by p.sort_order, p.created_at;
$$;

revoke execute on function public.list_event_prizes(uuid) from public;
grant execute on function public.list_event_prizes(uuid) to anon, authenticated;

-- ============================================================
-- 抽獎結果清單
-- ============================================================

create or replace function public.list_event_draws(p_event_id uuid)
returns table (
  id uuid,
  round_no int,
  prize_id uuid,
  prize_name text,
  participant_id uuid,
  display_name text,
  character_name text,
  image_path text,
  drawn_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    d.id, d.round_no, d.prize_id,
    coalesce(pz.name, '中獎'),
    d.participant_id, pa.display_name, pa.character_name, pa.image_path,
    d.drawn_at
  from public.draws d
  join public.participants pa on pa.id = d.participant_id
  left join public.prizes pz on pz.id = d.prize_id
  where d.event_id = p_event_id
    and d.voided_at is null
  order by d.round_no;
$$;

revoke execute on function public.list_event_draws(uuid) from public;
grant execute on function public.list_event_draws(uuid) to anon, authenticated;

-- ============================================================
-- 抽獎（伺服器端決定）
-- ============================================================

-- 規格第 11 節：前端絕對不能自己 random。
--
-- 併發保護用 advisory lock 而非 for update：真正要序列化的是
-- 「算出下一個 round_no → 插入」這整段，鎖住某一列參與者並不能防止
-- 兩位主持人同時按下抽獎而產生重複輪次。
create or replace function public.draw_winner(p_event_id uuid, p_prize_id uuid)
returns table (
  draw_id uuid,
  round_no int,
  prize_id uuid,
  prize_name text,
  participant_id uuid,
  display_name text,
  character_name text,
  image_path text
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_is_host boolean;
  v_allow_repeat boolean;
  v_prize public.prizes;
  v_drawn int;
  v_round int;
  v_winner public.participants;
  v_draw_id uuid;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  select (e.host_id = auth.uid()), e.allow_repeat
    into v_is_host, v_allow_repeat
    from public.events e
   where e.id = p_event_id;

  if v_is_host is not true then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 序列化同一活動的抽獎，交易結束自動釋放
  perform pg_advisory_xact_lock(hashtext(p_event_id::text));

  select * into v_prize
    from public.prizes pz
   where pz.id = p_prize_id and pz.event_id = p_event_id;

  if v_prize.id is null then
    raise exception 'PRIZE_NOT_FOUND';
  end if;

  select count(*) into v_drawn
    from public.draws d
   where d.prize_id = v_prize.id and d.voided_at is null;

  if v_drawn >= v_prize.quantity then
    raise exception 'PRIZE_QUOTA_REACHED';
  end if;

  select p.* into v_winner
    from public.participants p
   where p.event_id = p_event_id
     and p.is_eligible
     and p.is_visible
     and (
       v_allow_repeat
       or not exists (
         select 1 from public.draws d
          where d.participant_id = p.id and d.voided_at is null
       )
     )
   order by random()
   limit 1;

  if v_winner.id is null then
    raise exception 'NO_ELIGIBLE_PARTICIPANT';
  end if;

  select coalesce(max(d.round_no), 0) + 1 into v_round
    from public.draws d
   where d.event_id = p_event_id;

  insert into public.draws (event_id, round_no, participant_id, prize_id)
  values (p_event_id, v_round, v_winner.id, v_prize.id)
  returning id into v_draw_id;

  -- 直接由資料庫廣播給大螢幕：不依賴主持人裝置的連線狀態，
  -- 主持人端當掉或重整都不影響大螢幕收到結果
  perform realtime.send(
    jsonb_build_object(
      'draw_id', v_draw_id,
      'round_no', v_round,
      'prize_id', v_prize.id,
      'prize_name', v_prize.name,
      'participant_id', v_winner.id,
      'display_name', v_winner.display_name,
      'character_name', v_winner.character_name,
      'image_path', v_winner.image_path
    ),
    'draw:reveal',
    'event:' || p_event_id,
    false
  );

  return query
    select v_draw_id, v_round, v_prize.id, v_prize.name,
           v_winner.id, v_winner.display_name, v_winner.character_name,
           v_winner.image_path;
end;
$$;

revoke execute on function public.draw_winner(uuid, uuid) from public;
grant execute on function public.draw_winner(uuid, uuid) to authenticated;

-- ============================================================
-- 作廢一輪（現場按錯、或中獎者已離場）
-- ============================================================

create or replace function public.void_draw(p_draw_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_event_id uuid;
  v_is_host boolean;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  select d.event_id into v_event_id from public.draws d where d.id = p_draw_id;
  if v_event_id is null then
    raise exception 'DRAW_NOT_FOUND';
  end if;

  select (e.host_id = auth.uid()) into v_is_host
    from public.events e where e.id = v_event_id;

  if v_is_host is not true then
    raise exception 'NOT_EVENT_HOST';
  end if;

  update public.draws set voided_at = now()
   where id = p_draw_id and voided_at is null;

  perform realtime.send(
    jsonb_build_object('draw_id', p_draw_id),
    'draw:voided',
    'event:' || v_event_id,
    false
  );
end;
$$;

revoke execute on function public.void_draw(uuid) from public;
grant execute on function public.void_draw(uuid) to authenticated;

-- ============================================================
-- 重播中獎動畫（投影當機後補救）
-- ============================================================

create or replace function public.replay_draw(p_draw_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row record;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  select d.id as draw_id, d.round_no, d.event_id,
         pz.id as prize_id, coalesce(pz.name, '中獎') as prize_name,
         pa.id as participant_id, pa.display_name, pa.character_name, pa.image_path,
         (e.host_id = auth.uid()) as is_host
    into v_row
    from public.draws d
    join public.participants pa on pa.id = d.participant_id
    join public.events e on e.id = d.event_id
    left join public.prizes pz on pz.id = d.prize_id
   where d.id = p_draw_id and d.voided_at is null;

  if v_row.draw_id is null then
    raise exception 'DRAW_NOT_FOUND';
  end if;
  if v_row.is_host is not true then
    raise exception 'NOT_EVENT_HOST';
  end if;

  perform realtime.send(
    jsonb_build_object(
      'draw_id', v_row.draw_id,
      'round_no', v_row.round_no,
      'prize_id', v_row.prize_id,
      'prize_name', v_row.prize_name,
      'participant_id', v_row.participant_id,
      'display_name', v_row.display_name,
      'character_name', v_row.character_name,
      'image_path', v_row.image_path
    ),
    'draw:reveal',
    'event:' || v_row.event_id,
    false
  );
end;
$$;

revoke execute on function public.replay_draw(uuid) from public;
grant execute on function public.replay_draw(uuid) to authenticated;

-- ============================================================
-- 為既有活動補上預設獎項
-- ============================================================

-- M7 之前建立的活動沒有任何獎項，補一個以維持可抽獎狀態
insert into public.prizes (event_id, name, quantity, sort_order)
select e.id, '中獎', greatest(e.draw_count, 1), 0
  from public.events e
 where not exists (select 1 from public.prizes p where p.event_id = e.id);


-- ############################################################
-- 來源：20260726210000_m7b_storage_limit
-- ############################################################

-- 放寬角色圖片的單檔大小上限
--
-- 原本 200KB 是以純線條畫估算的。含個人照片的角色即使壓過仍可能接近
-- 上限，只要超過就整個送不出去（現場會看到「object exceeded the
-- maximum allowed size」）。前端已改為逐步降品質，這裡再留一層餘裕。

update storage.buckets
   set file_size_limit = 512000
 where id = 'characters';


-- ############################################################
-- 來源：20260727090000_m8_assets
-- ############################################################

-- M8：活動素材（Logo）
--
-- Logo 與角色圖分開放：角色圖的政策允許匿名上傳到開放中活動的資料夾，
-- Logo 只有主持人能上傳，權限模型完全不同，混在同一個 bucket 會讓
-- 政策難以推理。

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'assets',
  'assets',
  true,
  1048576,
  array['image/png', 'image/jpeg', 'image/webp', 'image/svg+xml']
)
on conflict (id) do update
  set file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists assets_host_write on storage.objects;
drop policy if exists assets_host_update on storage.objects;
drop policy if exists assets_host_delete on storage.objects;

-- 只有活動的主持人能上傳到該活動的資料夾
create policy assets_host_write on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'assets'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] in (
      select e.id::text from public.events e where e.host_id = auth.uid()
    )
  );

create policy assets_host_update on storage.objects
  for update to authenticated
  using (
    bucket_id = 'assets'
    and (storage.foldername(name))[1] in (
      select e.id::text from public.events e where e.host_id = auth.uid()
    )
  );

create policy assets_host_delete on storage.objects
  for delete to authenticated
  using (
    bucket_id = 'assets'
    and (storage.foldername(name))[1] in (
      select e.id::text from public.events e where e.host_id = auth.uid()
    )
  );

-- ============================================================
-- 大螢幕需要讀取活動的 Logo、BGM 與狀態
-- ============================================================

-- 既有的 fetchEventByCode 只選了部分欄位；改由這支 RPC 提供大螢幕
-- 每次輪詢所需的即時快照，一次查完狀態、人數與素材。
create or replace function public.get_event_snapshot(p_event_id uuid)
returns table (
  status text,
  participant_count int,
  logo_url text,
  bgm_url text,
  subtitle text
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select e.status, e.participant_count, e.logo_url, e.bgm_url, e.subtitle
    from public.events e
   where e.id = p_event_id
     and e.status in ('open', 'locked', 'drawing', 'finished');
$$;

revoke execute on function public.get_event_snapshot(uuid) from public;
grant execute on function public.get_event_snapshot(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260727120000_g0_game_rooms
-- ############################################################

-- G0：遊戲房間與隊伍
--
-- Party Game 模式的資料基礎。與抽獎共用同一個 events：
-- 一場活動可以先玩遊戲、再抽獎，用同一份參與者名單。
--
-- 設計要點：
-- 1. 遊戲進行中的即時狀態「不寫資料庫」。每秒 250 筆寫入會打爆連線池，
--    也沒有必要——即時狀態靠 Realtime 廣播，資料庫只在回合結束時
--    記錄結果。
-- 2. 隊伍有自己的加入碼，每桌一張 QR Code，玩家掃了就直接進該隊，
--    現場不必選、不會選錯。
-- 3. game_players 與 participants 是可選的關聯：玩家可以先玩遊戲、
--    還沒畫角色；畫過角色的人則會在船上看到自己的角色。
--
-- 此檔可重複執行。

-- ============================================================
-- 遊戲場次
-- ============================================================

create table if not exists public.game_sessions (
  id          uuid primary key default gen_random_uuid(),
  event_id    uuid not null references public.events(id) on delete cascade,
  game_key    text not null,                    -- 對應程式碼中的遊戲模組
  name        text not null,
  config      jsonb not null default '{}'::jsonb,  -- 該遊戲的設定（時間、回合、BPM…）
  status      text not null default 'setup',    -- setup | lobby | countdown | playing | finished
  round_no    int  not null default 0,
  started_at  timestamptz,                      -- 本回合的開始時間，節拍由此推算
  created_at  timestamptz not null default now(),

  constraint game_sessions_status_valid
    check (status in ('setup', 'lobby', 'countdown', 'playing', 'finished')),
  constraint game_sessions_name_length
    check (char_length(btrim(name)) between 1 and 60)
);

create index if not exists game_sessions_event_idx
  on public.game_sessions (event_id, created_at desc);

-- ============================================================
-- 隊伍
-- ============================================================

create table if not exists public.teams (
  id          uuid primary key default gen_random_uuid(),
  session_id  uuid not null references public.game_sessions(id) on delete cascade,
  table_no    int  not null,                    -- 桌號，現場對照用
  name        text not null,
  join_code   text not null,                    -- 每桌一組，用於 QR Code
  color       text not null default '#4fc3d9',  -- 大螢幕上的隊伍識別色
  player_count int not null default 0,          -- 由觸發器維護
  created_at  timestamptz not null default now(),

  unique (session_id, table_no),
  unique (join_code),
  constraint teams_table_no_positive check (table_no between 1 and 200),
  constraint teams_name_length check (char_length(btrim(name)) between 1 and 40)
);

create index if not exists teams_session_idx
  on public.teams (session_id, table_no);

-- ============================================================
-- 玩家
-- ============================================================

create table if not exists public.game_players (
  id             uuid primary key default gen_random_uuid(),
  session_id     uuid not null references public.game_sessions(id) on delete cascade,
  team_id        uuid not null references public.teams(id) on delete cascade,
  device_token   text not null,                 -- 與抽獎端共用同一組
  display_name   text not null,
  participant_id uuid references public.participants(id) on delete set null,
  joined_at      timestamptz not null default now(),

  unique (session_id, device_token),            -- 一台裝置一場遊戲只能一個位置
  constraint game_players_name_length
    check (char_length(btrim(display_name)) between 1 and 30)
);

create index if not exists game_players_team_idx
  on public.game_players (team_id);

-- ============================================================
-- 回合結果
-- ============================================================

create table if not exists public.team_results (
  id            uuid primary key default gen_random_uuid(),
  session_id    uuid not null references public.game_sessions(id) on delete cascade,
  team_id       uuid not null references public.teams(id) on delete cascade,
  round_no      int  not null,
  rank          int,
  finish_ms     int,                            -- 完成時間，未完賽為 null
  sync_rate     numeric(5, 4),                  -- 平均同步率 0~1
  miss_count    int  not null default 0,
  metrics       jsonb not null default '{}'::jsonb,  -- 各遊戲自訂的額外數據
  recorded_at   timestamptz not null default now(),

  unique (session_id, team_id, round_no)
);

create index if not exists team_results_session_idx
  on public.team_results (session_id, round_no, rank);

-- ============================================================
-- 觸發器：維護隊伍人數
-- ============================================================

create or replace function public.sync_team_player_count()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    update public.teams set player_count = player_count + 1 where id = new.team_id;
    return new;
  elsif tg_op = 'DELETE' then
    update public.teams set player_count = greatest(0, player_count - 1) where id = old.team_id;
    return old;
  elsif tg_op = 'UPDATE' and old.team_id is distinct from new.team_id then
    update public.teams set player_count = greatest(0, player_count - 1) where id = old.team_id;
    update public.teams set player_count = player_count + 1 where id = new.team_id;
    return new;
  end if;
  return coalesce(new, old);
end;
$$;

drop trigger if exists game_players_sync_count on public.game_players;
create trigger game_players_sync_count
  after insert or update of team_id or delete on public.game_players
  for each row execute function public.sync_team_player_count();

-- ============================================================
-- RLS
-- ============================================================

alter table public.game_sessions enable row level security;
alter table public.teams         enable row level security;
alter table public.game_players  enable row level security;
alter table public.team_results  enable row level security;

drop policy if exists game_sessions_public_read on public.game_sessions;
drop policy if exists game_sessions_host_all    on public.game_sessions;
drop policy if exists teams_public_read         on public.teams;
drop policy if exists teams_host_all            on public.teams;
drop policy if exists game_players_host_all     on public.game_players;
drop policy if exists team_results_public_read  on public.team_results;

-- 場次與隊伍：匿名唯讀（大螢幕與手機都要顯示隊伍資訊）
create policy game_sessions_public_read on public.game_sessions
  for select to anon, authenticated using (true);

create policy game_sessions_host_all on public.game_sessions
  for all to authenticated
  using (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()))
  with check (exists (select 1 from public.events e where e.id = event_id and e.host_id = auth.uid()));

create policy teams_public_read on public.teams
  for select to anon, authenticated using (true);

create policy teams_host_all on public.teams
  for all to authenticated
  using (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()))
  with check (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()));

-- 玩家名單：匿名端完全不能直接讀寫。
-- 加入走 join_game() RPC（需要驗證加入碼），查詢走 list_team_players()。
-- 直接開放 select 會讓任何人拉走全場的 device_token 與姓名。
create policy game_players_host_all on public.game_players
  for all to authenticated
  using (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()))
  with check (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()));

-- 成績：全端唯讀，手機也要看得到排行榜
create policy team_results_public_read on public.team_results
  for select to anon, authenticated using (true);

-- ============================================================
-- 建立遊戲場次（含隊伍）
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

    exit when not exists (select 1 from public.teams t where t.join_code = v_code);

    v_attempt := v_attempt + 1;
    if v_attempt > 80 then
      raise exception 'CODE_GENERATION_FAILED';
    end if;
  end loop;

  return v_code;
end;
$$;

-- 一次建立場次與所有隊伍。分開建立會讓「建到一半失敗」留下半套資料，
-- 現場沒有時間排查這種狀態。
create or replace function public.create_game_session(
  p_event_id   uuid,
  p_game_key   text,
  p_name       text,
  p_team_count int,
  p_config     jsonb default '{}'::jsonb
)
returns public.game_sessions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_colors constant text[] := array[
    '#4fc3d9', '#f2963a', '#4caf6d', '#e8574c', '#8e5fd0',
    '#f4d03f', '#2f5fd0', '#f083b0', '#7ce0b8', '#ffb066'
  ];
  i int;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  if not exists (
    select 1 from public.events e where e.id = p_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  insert into public.game_sessions (event_id, game_key, name, config, status)
  values (p_event_id, p_game_key, btrim(p_name), coalesce(p_config, '{}'::jsonb), 'setup')
  returning * into v_session;

  for i in 1..greatest(1, least(coalesce(p_team_count, 1), 100)) loop
    insert into public.teams (session_id, table_no, name, join_code, color)
    values (
      v_session.id,
      i,
      '第 ' || i || ' 桌',
      public.generate_team_code(),
      v_colors[1 + ((i - 1) % array_length(v_colors, 1))]
    );
  end loop;

  return v_session;
end;
$$;

revoke execute on function public.create_game_session(uuid, text, text, int, jsonb) from public;
grant execute on function public.create_game_session(uuid, text, text, int, jsonb) to authenticated;

-- ============================================================
-- 玩家加入（匿名）
-- ============================================================

-- 以加入碼換取隊伍席位。碼即權限——掃到哪張 QR 就進哪一隊。
-- 同一台裝置重複加入會回傳既有席位而不是報錯：現場重整頁面很常見。
-- 先 drop 再建，理由同下方的 list_event_game_sessions。
drop function if exists public.join_game(text, text, text);

create or replace function public.join_game(
  p_join_code    text,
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
  table_no int,
  player_id uuid
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_team public.teams;
  v_session public.game_sessions;
  v_player public.game_players;
  v_participant_id uuid;
begin
  select * into v_team from public.teams t
   where t.join_code = upper(btrim(p_join_code));

  if v_team.id is null then
    raise exception 'TEAM_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_team.session_id;

  if v_session.status = 'finished' then
    raise exception 'SESSION_FINISHED';
  end if;

  -- 若這台裝置已經在這場活動畫過角色，遊戲中就用那個角色
  select p.id into v_participant_id
    from public.participants p
   where p.event_id = v_session.event_id
     and p.device_token = p_device_token
   limit 1;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;

  if v_player.id is null then
    insert into public.game_players
      (session_id, team_id, device_token, display_name, participant_id)
    values
      (v_session.id, v_team.id, p_device_token, btrim(p_display_name), v_participant_id)
    returning * into v_player;
  else
    -- 換桌：更新隊伍與姓名，觸發器會同步兩邊人數
    update public.game_players
       set team_id = v_team.id,
           display_name = btrim(p_display_name),
           participant_id = coalesce(v_participant_id, participant_id)
     where id = v_player.id
    returning * into v_player;
  end if;

  return query
    select v_session.id, v_session.status, v_session.game_key,
           v_team.id, v_team.name, v_team.color, v_team.table_no, v_player.id;
end;
$$;

revoke execute on function public.join_game(text, text, text) from public;
grant execute on function public.join_game(text, text, text) to anon, authenticated;

-- ============================================================
-- 查詢
-- ============================================================

-- 隊伍清單與人數，供大螢幕與主持人使用。不含 device_token。
drop function if exists public.list_session_teams(uuid);

create or replace function public.list_session_teams(p_session_id uuid)
returns table (
  id uuid,
  table_no int,
  name text,
  join_code text,
  color text,
  player_count int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select t.id, t.table_no, t.name, t.join_code, t.color, t.player_count
    from public.teams t
   where t.session_id = p_session_id
   order by t.table_no;
$$;

revoke execute on function public.list_session_teams(uuid) from public;
grant execute on function public.list_session_teams(uuid) to anon, authenticated;

-- 某一隊的成員，讓玩家在手機上看到隊友已就位
drop function if exists public.list_team_players(uuid);

create or replace function public.list_team_players(p_team_id uuid)
returns table (id uuid, display_name text, participant_id uuid)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select gp.id, gp.display_name, gp.participant_id
    from public.game_players gp
   where gp.team_id = p_team_id
   order by gp.joined_at;
$$;

revoke execute on function public.list_team_players(uuid) from public;
grant execute on function public.list_team_players(uuid) to anon, authenticated;

-- 主持人的場次清單。
-- 先 drop 再建：後續 migration 若調整過回傳欄位，create or replace 會直接失敗
--（Postgres 不允許改變既有函式的回傳型別），整份腳本就重跑不了。
drop function if exists public.list_event_game_sessions(uuid);

create or replace function public.list_event_game_sessions(p_event_id uuid)
returns table (
  id uuid,
  game_key text,
  name text,
  status text,
  round_no int,
  config jsonb,
  team_count bigint,
  player_count bigint,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    s.id, s.game_key, s.name, s.status, s.round_no, s.config,
    (select count(*) from public.teams t where t.session_id = s.id),
    (select count(*) from public.game_players gp where gp.session_id = s.id),
    s.created_at
  from public.game_sessions s
  where s.event_id = p_event_id
    and exists (select 1 from public.events e where e.id = p_event_id and e.host_id = auth.uid())
  order by s.created_at desc;
$$;

revoke execute on function public.list_event_game_sessions(uuid) from public;
grant execute on function public.list_event_game_sessions(uuid) to authenticated;


-- ############################################################
-- 來源：20260728090000_g1_rhythm
-- ############################################################

-- G1：對時與回合節拍
--
-- 節奏遊戲的一切都建立在「每支手機都同意現在幾點」之上。
-- 手機的系統時間可能差好幾秒（沒對時、時區設錯、使用者自己改過），
-- 直接拿 Date.now() 判定節拍會讓整桌人明明划得很準卻全是 Miss。
--
-- 作法：
-- 1. server_now() 回傳伺服器的 epoch 毫秒，手機量測往返時間後推算時差。
-- 2. 回合的起始時間由 start_round() 在伺服器端寫入，
--    絕不能讓主持人的裝置決定——主持人的時鐘一樣不可信。
-- 3. started_at 刻意設在未來（前導時間），手機拿到後自己倒數，
--    不需要第二次寫入來把狀態從「倒數」翻成「進行中」。
--
-- 此檔可重複執行。

-- ============================================================
-- 伺服器時間
-- ============================================================

-- 用 clock_timestamp() 而非 now()：now() 是交易開始時間，
-- 在連線池排隊時會偏早，那正是我們要量測的誤差來源。
create or replace function public.server_now()
returns bigint
language sql
volatile
set search_path = public, pg_temp
as $$
  select (extract(epoch from clock_timestamp()) * 1000)::bigint;
$$;

revoke execute on function public.server_now() from public;
grant execute on function public.server_now() to anon, authenticated;

-- ============================================================
-- 回合控制
-- ============================================================

-- 開始新回合。started_at 設在 p_lead_in_ms 之後，
-- 讓所有手機有時間收到、對時、把手擺好，並在畫面上一起倒數。
create or replace function public.start_round(
  p_session_id  uuid,
  p_lead_in_ms  int default 6000
)
returns public.game_sessions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_lead_in int := least(greatest(coalesce(p_lead_in_ms, 6000), 0), 60000);
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  update public.game_sessions s
     set round_no   = s.round_no + 1,
         started_at = clock_timestamp() + make_interval(secs => v_lead_in / 1000.0),
         status     = 'playing'
   where s.id = p_session_id
     and exists (
       select 1 from public.events e
        where e.id = s.event_id and e.host_id = auth.uid()
     )
  returning * into v_session;

  if v_session.id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  perform realtime.send(
    jsonb_build_object(
      'session_id', v_session.id,
      'round_no',   v_session.round_no,
      'game_key',   v_session.game_key,
      'started_at_ms', (extract(epoch from v_session.started_at) * 1000)::bigint,
      'config',     v_session.config
    ),
    'round:started',
    'game:' || v_session.id,
    false
  );

  return v_session;
end;
$$;

revoke execute on function public.start_round(uuid, int) from public;
grant execute on function public.start_round(uuid, int) to authenticated;

-- 收回本回合，回到大廳。主持人喊卡、或是要重跑一次時用。
create or replace function public.end_round(p_session_id uuid)
returns public.game_sessions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  update public.game_sessions s
     set started_at = null,
         status     = 'lobby'
   where s.id = p_session_id
     and exists (
       select 1 from public.events e
        where e.id = s.event_id and e.host_id = auth.uid()
     )
  returning * into v_session;

  if v_session.id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  perform realtime.send(
    jsonb_build_object('session_id', v_session.id, 'round_no', v_session.round_no),
    'round:ended',
    'game:' || v_session.id,
    false
  );

  return v_session;
end;
$$;

revoke execute on function public.end_round(uuid) from public;
grant execute on function public.end_round(uuid) to authenticated;

-- ============================================================
-- 手機端的回合狀態
-- ============================================================

-- 手機在大廳輪詢這一支，知道「開始了沒、第幾回合、第 0 拍是什麼時候」。
-- 時間一律以 epoch 毫秒回傳，與 server_now() 同一個單位，
-- 手機那端不必再處理時區字串。
create or replace function public.get_play_state(p_session_id uuid)
returns table (
  status        text,
  round_no      int,
  game_key      text,
  started_at_ms bigint,
  config        jsonb,
  server_ms     bigint
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    s.status,
    s.round_no,
    s.game_key,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    s.config,
    (extract(epoch from clock_timestamp()) * 1000)::bigint
  from public.game_sessions s
  where s.id = p_session_id;
$$;

revoke execute on function public.get_play_state(uuid) from public;
grant execute on function public.get_play_state(uuid) to anon, authenticated;

-- ============================================================
-- 主持人場次清單：補上 started_at
-- ============================================================

-- 回傳型別變了，Postgres 不允許用 create or replace 改，必須先移除。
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
  created_at timestamptz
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
    s.created_at
  from public.game_sessions s
  where s.event_id = p_event_id
    and exists (select 1 from public.events e where e.id = p_event_id and e.host_id = auth.uid())
  order by s.created_at desc;
$$;

revoke execute on function public.list_event_game_sessions(uuid) from public;
grant execute on function public.list_event_game_sessions(uuid) to authenticated;


-- ############################################################
-- 來源：20260728150000_g1b_team_creatures
-- ############################################################

-- G1b：每一隊一種海洋生物
--
-- 大螢幕上有幾組就有幾隻海洋生物，各自從起點游向終點的貓。
-- 生物種類存在隊伍上，手機與大螢幕才會畫出同一隻。
--
-- 沿用抽獎端既有的 11 種範本（src/lib/creatures/ocean.ts），
-- 不另外定義一套：同一場活動裡，參與者畫過的生物與遊戲中的生物
-- 是同一個世界的東西。
--
-- 此檔可重複執行。

alter table public.teams
  add column if not exists creature_key text not null default 'fish';

-- ============================================================
-- 建立場次時分配生物與顏色
-- ============================================================

create or replace function public.create_game_session(
  p_event_id   uuid,
  p_game_key   text,
  p_name       text,
  p_team_count int,
  p_config     jsonb default '{}'::jsonb
)
returns public.game_sessions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session public.game_sessions;
  v_colors constant text[] := array[
    '#4fc3d9', '#f2963a', '#4caf6d', '#e8574c', '#8e5fd0',
    '#f4d03f', '#2f5fd0', '#f083b0', '#7ce0b8', '#ffb066'
  ];
  -- 順序刻意讓相鄰的兩桌長得很不一樣，大螢幕上才分得出誰是誰
  v_creatures constant text[] := array[
    'whale', 'crab', 'seahorse', 'shark', 'jellyfish',
    'turtle', 'pufferfish', 'octopus', 'starfish', 'fish'
  ];
  i int;
begin
  if auth.uid() is null then
    raise exception 'AUTH_REQUIRED';
  end if;

  if not exists (
    select 1 from public.events e where e.id = p_event_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  insert into public.game_sessions (event_id, game_key, name, config, status)
  values (p_event_id, p_game_key, btrim(p_name), coalesce(p_config, '{}'::jsonb), 'setup')
  returning * into v_session;

  for i in 1..greatest(1, least(coalesce(p_team_count, 1), 100)) loop
    insert into public.teams (session_id, table_no, name, join_code, color, creature_key)
    values (
      v_session.id,
      i,
      '第 ' || i || ' 桌',
      public.generate_team_code(),
      v_colors[1 + ((i - 1) % array_length(v_colors, 1))],
      v_creatures[1 + ((i - 1) % array_length(v_creatures, 1))]
    );
  end loop;

  return v_session;
end;
$$;

revoke execute on function public.create_game_session(uuid, text, text, int, jsonb) from public;
grant execute on function public.create_game_session(uuid, text, text, int, jsonb) to authenticated;

-- ============================================================
-- 查詢：補上 creature_key
-- ============================================================

-- 回傳型別變了，必須先移除才能重建
drop function if exists public.list_session_teams(uuid);

create or replace function public.list_session_teams(p_session_id uuid)
returns table (
  id uuid,
  table_no int,
  name text,
  join_code text,
  color text,
  creature_key text,
  player_count int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select t.id, t.table_no, t.name, t.join_code, t.color, t.creature_key, t.player_count
    from public.teams t
   where t.session_id = p_session_id
   order by t.table_no;
$$;

revoke execute on function public.list_session_teams(uuid) from public;
grant execute on function public.list_session_teams(uuid) to anon, authenticated;

-- ============================================================
-- 入座：回傳這一隊的生物
-- ============================================================

drop function if exists public.join_game(text, text, text);

create or replace function public.join_game(
  p_join_code    text,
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
security definer
set search_path = public, pg_temp
as $$
declare
  v_team public.teams;
  v_session public.game_sessions;
  v_player public.game_players;
  v_participant_id uuid;
begin
  select * into v_team from public.teams t
   where t.join_code = upper(btrim(p_join_code));

  if v_team.id is null then
    raise exception 'TEAM_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_team.session_id;

  if v_session.status = 'finished' then
    raise exception 'SESSION_FINISHED';
  end if;

  -- 若這台裝置已經在這場活動畫過角色，遊戲中就用那個角色
  select p.id into v_participant_id
    from public.participants p
   where p.event_id = v_session.event_id
     and p.device_token = p_device_token
   limit 1;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;

  if v_player.id is null then
    insert into public.game_players
      (session_id, team_id, device_token, display_name, participant_id)
    values
      (v_session.id, v_team.id, p_device_token, btrim(p_display_name), v_participant_id)
    returning * into v_player;
  else
    -- 換桌：更新隊伍與姓名，觸發器會同步兩邊人數
    update public.game_players
       set team_id = v_team.id,
           display_name = btrim(p_display_name),
           participant_id = coalesce(v_participant_id, participant_id)
     where id = v_player.id
    returning * into v_player;
  end if;

  return query
    select v_session.id, v_session.status, v_session.game_key,
           v_team.id, v_team.name, v_team.color, v_team.creature_key,
           v_team.table_no, v_player.id;
end;
$$;

revoke execute on function public.join_game(text, text, text) from public;
grant execute on function public.join_game(text, text, text) to anon, authenticated;


-- ############################################################
-- 來源：20260728180000_q0_quiz
-- ############################################################

-- Q0：海洋問答（Kahoot 形式）
--
-- 主持人出題，大螢幕顯示題目與四個選項，玩家在手機上按對應的海洋生物。
-- 可以個人計分，也可以按桌加總成分組競賽。
--
-- 三個不可退讓的設計：
--
-- 1. 正確答案在公布之前絕對不能送到手機。任何人打開開發者工具就看得到
--    網路回應，因此 quiz_questions 對匿名端完全關閉，一切走 RPC，
--    而給手機的 RPC 在公布前不回傳 correct_index。
--
-- 2. 作答時間由伺服器計算，手機不送時間戳。讓前端報時間等於把計分權
--    交給玩家——改一下系統時間就永遠滿分。
--
-- 3. 作答視窗以題目的 started_at 推算，與 phase 無關。主持人晚一點按
--    「公布答案」不該讓遲到的作答變成有效，phase 只管畫面顯示。
--
-- 此檔可重複執行。
--
-- 所有 returns table 的函式一律先 drop 再建：Postgres 不允許用
-- create or replace 改變回傳型別，只要後面的 migration 加了一個欄位，
-- 這一份第二次執行就會整個中斷。

-- ============================================================
-- 題目
-- ============================================================

create table if not exists public.quiz_questions (
  id             uuid primary key default gen_random_uuid(),
  session_id     uuid not null references public.game_sessions(id) on delete cascade,
  ordinal        int  not null,                 -- 出題順序（position 是 Postgres 保留字，不能當欄位名用在 order by）
  prompt         text not null,
  options        text[] not null,               -- 固定四個，對應四種海洋生物
  correct_index  int  not null,                 -- 0~3
  prep_seconds   int  not null default 5,       -- 開始作答前的準備時間
  answer_seconds int  not null default 20,
  points         int  not null default 1000,    -- 秒答的滿分
  created_at     timestamptz not null default now(),

  unique (session_id, ordinal),
  constraint quiz_questions_options_count
    check (array_length(options, 1) = 4),
  constraint quiz_questions_correct_range
    check (correct_index between 0 and 3),
  constraint quiz_questions_prompt_length
    check (char_length(btrim(prompt)) between 1 and 300),
  constraint quiz_questions_prep_range
    check (prep_seconds between 0 and 60),
  constraint quiz_questions_answer_range
    check (answer_seconds between 5 and 180),
  constraint quiz_questions_points_range
    check (points between 100 and 10000)
);

create index if not exists quiz_questions_session_idx
  on public.quiz_questions (session_id, ordinal);

-- ============================================================
-- 作答
-- ============================================================

create table if not exists public.quiz_answers (
  id          uuid primary key default gen_random_uuid(),
  session_id  uuid not null references public.game_sessions(id) on delete cascade,
  question_id uuid not null references public.quiz_questions(id) on delete cascade,
  player_id   uuid not null references public.game_players(id) on delete cascade,
  team_id     uuid not null references public.teams(id) on delete cascade,
  choice_index int not null,
  elapsed_ms  int  not null,                    -- 從開放作答到按下去的毫秒
  is_correct  boolean not null,
  points      int  not null default 0,
  answered_at timestamptz not null default now(),

  -- 一題只能答一次，按下去就不能改
  unique (question_id, player_id),
  constraint quiz_answers_choice_range check (choice_index between 0 and 3)
);

create index if not exists quiz_answers_question_idx
  on public.quiz_answers (question_id);
create index if not exists quiz_answers_session_player_idx
  on public.quiz_answers (session_id, player_id);

-- ============================================================
-- 場次上的問答進度
-- ============================================================

alter table public.game_sessions
  add column if not exists current_question_id uuid
    references public.quiz_questions(id) on delete set null;

alter table public.game_sessions
  add column if not exists phase text not null default 'idle';

/*
  not valid：這條只是中繼狀態。

  後面的 q2 會多一個 'auto'、c37 再多一個 'awards'，最後那一條才是
  真正生效的。setup_all.sql 把所有 migration 接起來重複執行時，
  走到這裡的資料庫可能已經有 phase = 'awards' 的場次了——
  用一般的 add constraint 會當場擋下來，整份安裝檔停在這一行，
  而錯誤訊息指向一筆主持人根本不知道存在的舊資料。

  not valid 只管之後寫進來的，不回頭檢查既有的。
  真正的驗證由 c37 那一條負責。
*/
do $$
begin
  alter table public.game_sessions
    add constraint game_sessions_phase_valid
    check (phase in ('idle', 'prep', 'answer', 'reveal', 'scoreboard'))
    not valid;
exception when duplicate_object then null;
end $$;

-- ============================================================
-- RLS
-- ============================================================

alter table public.quiz_questions enable row level security;
alter table public.quiz_answers   enable row level security;

drop policy if exists quiz_questions_host_all on public.quiz_questions;
drop policy if exists quiz_answers_host_read  on public.quiz_answers;

-- 題目只有主持人能碰。匿名端連 select 都不給——
-- 開放讀取就等於把正確答案公開，遊戲直接失去意義。
create policy quiz_questions_host_all on public.quiz_questions
  for all to authenticated
  using (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()))
  with check (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()));

-- 作答紀錄同理：能讀就能反推別人選什麼
create policy quiz_answers_host_read on public.quiz_answers
  for select to authenticated
  using (exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = session_id and e.host_id = auth.uid()));

-- ============================================================
-- 出題（主持人）
-- ============================================================

drop function if exists public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int);

create or replace function public.upsert_quiz_question(
  p_session_id     uuid,
  p_question_id    uuid,
  p_prompt         text,
  p_options        text[],
  p_correct_index  int,
  p_prep_seconds   int default 5,
  p_answer_seconds int default 20,
  p_points         int default 1000
)
returns public.quiz_questions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.quiz_questions;
  v_ordinal int;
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

  if p_question_id is not null then
    update public.quiz_questions
       set prompt         = btrim(p_prompt),
           options        = p_options,
           correct_index  = p_correct_index,
           prep_seconds   = p_prep_seconds,
           answer_seconds = p_answer_seconds,
           points         = p_points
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
    (session_id, ordinal, prompt, options, correct_index,
     prep_seconds, answer_seconds, points)
  values
    (p_session_id, v_ordinal, btrim(p_prompt), p_options, p_correct_index,
     p_prep_seconds, p_answer_seconds, p_points)
  returning * into v_row;

  return v_row;
end;
$$;

revoke execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int) from public;
grant execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int) to authenticated;

-- 刪題之後把順序補回連續，否則之後新增的題目會插在奇怪的位置
create or replace function public.delete_quiz_question(p_question_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session_id uuid;
begin
  select q.session_id into v_session_id
    from public.quiz_questions q
    join public.game_sessions s on s.id = q.session_id
    join public.events e on e.id = s.event_id
   where q.id = p_question_id and e.host_id = auth.uid();

  if v_session_id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  delete from public.quiz_questions where id = p_question_id;

  with renumbered as (
    select id, row_number() over (order by ordinal) as rn
      from public.quiz_questions where session_id = v_session_id
  )
  update public.quiz_questions q
     set ordinal = r.rn
    from renumbered r
   where q.id = r.id and q.ordinal is distinct from r.rn;
end;
$$;

revoke execute on function public.delete_quiz_question(uuid) from public;
grant execute on function public.delete_quiz_question(uuid) to authenticated;

-- 上下移動一題
create or replace function public.move_quiz_question(
  p_question_id uuid,
  p_direction   int
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_session_id uuid;
  v_ordinal int;
  v_other_id uuid;
  v_other_ordinal int;
begin
  select q.session_id, q.ordinal into v_session_id, v_ordinal
    from public.quiz_questions q
    join public.game_sessions s on s.id = q.session_id
    join public.events e on e.id = s.event_id
   where q.id = p_question_id and e.host_id = auth.uid();

  if v_session_id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  if p_direction < 0 then
    select id, ordinal into v_other_id, v_other_ordinal
      from public.quiz_questions
     where session_id = v_session_id and ordinal < v_ordinal
     order by ordinal desc limit 1;
  else
    select id, ordinal into v_other_id, v_other_ordinal
      from public.quiz_questions
     where session_id = v_session_id and ordinal > v_ordinal
     order by ordinal asc limit 1;
  end if;

  if v_other_id is null then
    return;  -- 已經在頭或尾，不是錯誤
  end if;

  -- 唯一索引擋著不能直接對調，先借一個不會撞到的暫時值
  update public.quiz_questions set ordinal = -1 where id = p_question_id;
  update public.quiz_questions set ordinal = v_ordinal where id = v_other_id;
  update public.quiz_questions set ordinal = v_other_ordinal where id = p_question_id;
end;
$$;

revoke execute on function public.move_quiz_question(uuid, int) from public;
grant execute on function public.move_quiz_question(uuid, int) to authenticated;

-- 主持人的題目清單（含正確答案）
drop function if exists public.list_quiz_questions(uuid);

create or replace function public.list_quiz_questions(p_session_id uuid)
returns table (
  id uuid,
  ordinal int,
  prompt text,
  options text[],
  correct_index int,
  prep_seconds int,
  answer_seconds int,
  points int,
  answer_count bigint
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.ordinal, q.prompt, q.options, q.correct_index,
    q.prep_seconds, q.answer_seconds, q.points,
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
grant execute on function public.list_quiz_questions(uuid) to authenticated;

-- ============================================================
-- 出題進行（主持人）
-- ============================================================

-- 開始某一題。started_at 是這一題的時間原點：
-- 準備時間結束才開放作答，全部由 started_at 推算，
-- 因此一次寫入就涵蓋「準備」與「作答」兩個階段。
drop function if exists public.start_quiz_question(uuid, uuid);

create or replace function public.start_quiz_question(
  p_session_id  uuid,
  p_question_id uuid
)
returns table (started_at_ms bigint, server_ms bigint)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_started timestamptz;
begin
  if not exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = p_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  if not exists (
    select 1 from public.quiz_questions q
     where q.id = p_question_id and q.session_id = p_session_id
  ) then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  v_started := clock_timestamp();

  update public.game_sessions
     set current_question_id = p_question_id,
         phase = 'prep',
         started_at = v_started,
         status = 'playing'
   where id = p_session_id;

  perform realtime.send(
    jsonb_build_object(
      'session_id', p_session_id,
      'question_id', p_question_id,
      'started_at_ms', (extract(epoch from v_started) * 1000)::bigint
    ),
    'quiz:question', 'game:' || p_session_id, false);

  return query select
    (extract(epoch from v_started) * 1000)::bigint,
    (extract(epoch from clock_timestamp()) * 1000)::bigint;
end;
$$;

revoke execute on function public.start_quiz_question(uuid, uuid) from public;
grant execute on function public.start_quiz_question(uuid, uuid) to authenticated;

-- 切換顯示階段：公布答案、看排行榜、回到待機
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
  if p_phase not in ('idle', 'prep', 'answer', 'reveal', 'scoreboard') then
    raise exception 'INVALID_PHASE';
  end if;

  update public.game_sessions s
     set phase = p_phase
   where s.id = p_session_id
     and exists (
       select 1 from public.events e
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

-- ============================================================
-- 作答（匿名）
-- ============================================================

-- 作答時間一律由伺服器算。前端只送「選了哪一個」，
-- 送出時間戳等於把計分權交給玩家。
drop function if exists public.submit_quiz_answer(uuid, text, int);

create or replace function public.submit_quiz_answer(
  p_question_id  uuid,
  p_device_token text,
  p_choice_index int
)
returns table (accepted boolean, elapsed_ms int)
language plpgsql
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
  v_correct boolean;
  v_points int;
begin
  if p_choice_index is null or p_choice_index < 0 or p_choice_index > 3 then
    raise exception 'INVALID_CHOICE';
  end if;

  select * into v_q from public.quiz_questions q where q.id = p_question_id;
  if v_q.id is null then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_q.session_id;

  -- 只有「正在進行的那一題」能作答，不能挑舊題目補答
  if v_session.current_question_id is distinct from p_question_id
     or v_session.started_at is null then
    raise exception 'QUESTION_NOT_ACTIVE';
  end if;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  v_open_at := v_session.started_at + make_interval(secs => v_q.prep_seconds);
  v_limit := v_q.answer_seconds * 1000;
  v_elapsed := floor(
    extract(epoch from (clock_timestamp() - v_open_at)) * 1000
  )::int;

  if v_elapsed < -150 then
    raise exception 'ANSWER_NOT_OPEN';
  end if;

  -- 給一點寬限，網路延遲不該讓壓線的作答被丟掉
  if v_elapsed > v_limit + 1500 then
    raise exception 'TOO_LATE';
  end if;

  v_elapsed := least(greatest(v_elapsed, 0), v_limit);
  v_correct := p_choice_index = v_q.correct_index;

  -- 答對的得分隨時間遞減：秒答滿分，壓線答對拿一半。
  -- 全有全無會讓慢答的人乾脆亂猜，遞減才會逼人快一點又不敢亂按。
  v_points := case
    when v_correct then greatest(1, round(v_q.points * (1 - 0.5 * v_elapsed::numeric / v_limit))::int)
    else 0
  end;

  -- 按下去就不能改。on conflict do nothing 讓重送不會報錯，
  -- 現場網路不穩時手機重試很常見。
  insert into public.quiz_answers
    (session_id, question_id, player_id, team_id, choice_index,
     elapsed_ms, is_correct, points)
  values
    (v_session.id, p_question_id, v_player.id, v_player.team_id, p_choice_index,
     v_elapsed, v_correct, v_points)
  on conflict (question_id, player_id) do nothing;

  return query select true, v_elapsed;
end;
$$;

revoke execute on function public.submit_quiz_answer(uuid, text, int) from public;
grant execute on function public.submit_quiz_answer(uuid, text, int) to anon, authenticated;

-- ============================================================
-- 手機端狀態
-- ============================================================

-- 給手機的狀態。
--
-- 題目與選項文字手機上也要有：現場一定會有長輩、坐後排、
-- 或視力不好的人，只靠大螢幕等於把他們排除在遊戲外。
-- 選項文字本來就會出現在大螢幕上，送到手機不洩漏任何東西——
-- 真正不能提早送的只有 correct_index。
drop function if exists public.get_quiz_play_state(uuid, text);

create or replace function public.get_quiz_play_state(
  p_session_id   uuid,
  p_device_token text
)
returns table (
  phase          text,
  question_id    uuid,
  question_no    int,
  question_total int,
  prompt         text,
  options        text[],
  prep_seconds   int,
  answer_seconds int,
  started_at_ms  bigint,
  server_ms      bigint,
  my_choice      int,
  correct_index  int,
  my_points      int,
  my_total       int
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    s.phase,
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    case when s.phase = 'idle' then null else q.prompt end,
    case when s.phase = 'idle' then null else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    a.choice_index,
    case when s.phase = 'reveal' or s.phase = 'scoreboard'
         then q.correct_index else null end,
    case when s.phase = 'reveal' or s.phase = 'scoreboard'
         then a.points else null end,
    (select coalesce(sum(t.points), 0)::int
       from public.quiz_answers t
      where t.session_id = s.id and t.player_id = gp.id)
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  left join public.game_players gp
         on gp.session_id = s.id and gp.device_token = p_device_token
  left join public.quiz_answers a
         on a.question_id = q.id and a.player_id = gp.id
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_play_state(uuid, text) from public;
grant execute on function public.get_quiz_play_state(uuid, text) to anon, authenticated;

-- ============================================================
-- 大螢幕狀態
-- ============================================================

-- 大螢幕要題目與選項文字，還要作答進度。
-- 正確答案同樣只在公布之後才回傳——大螢幕是匿名身分，
-- 提早送出去等於任何人都能先看到。
drop function if exists public.get_quiz_stage_state(uuid);

create or replace function public.get_quiz_stage_state(p_session_id uuid)
returns table (
  phase          text,
  session_name   text,
  mode           text,
  question_id    uuid,
  question_no    int,
  question_total int,
  prompt         text,
  options        text[],
  prep_seconds   int,
  answer_seconds int,
  started_at_ms  bigint,
  server_ms      bigint,
  answered_count int,
  player_count   int,
  correct_index  int,
  option_counts  int[]
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    s.phase,
    s.name,
    coalesce(s.config->>'mode', 'team'),
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    -- 題目在準備階段就要出現在大螢幕，那正是給大家讀題的時間
    case when s.phase = 'idle' then null else q.prompt end,
    case when s.phase = 'idle' then null else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    (select count(*)::int from public.quiz_answers a where a.question_id = q.id),
    (select count(*)::int from public.game_players gp where gp.session_id = s.id),
    case when s.phase in ('reveal', 'scoreboard') then q.correct_index else null end,
    -- count(a.id) 而不是 count(*)：left join 沒配對到時仍會產生一列，
    -- count(*) 會把那個空列算成 1，沒人選的選項就變成 1 票
    case when s.phase in ('reveal', 'scoreboard') then array(
      select count(a.id)::int from generate_series(0, 3) g
       left join public.quiz_answers a
              on a.question_id = q.id and a.choice_index = g
       group by g order by g
    ) else null end
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_stage_state(uuid) from public;
grant execute on function public.get_quiz_stage_state(uuid) to anon, authenticated;

-- ============================================================
-- 排行榜
-- ============================================================

drop function if exists public.quiz_individual_leaderboard(uuid, int);

create or replace function public.quiz_individual_leaderboard(
  p_session_id uuid,
  p_limit int default 10
)
returns table (
  player_id uuid,
  display_name text,
  team_name text,
  team_color text,
  total_points int,
  correct_count int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    gp.id, gp.display_name, t.name, t.color,
    coalesce(sum(a.points), 0)::int,
    coalesce(sum(case when a.is_correct then 1 else 0 end), 0)::int
  from public.game_players gp
  join public.teams t on t.id = gp.team_id
  left join public.quiz_answers a on a.player_id = gp.id
  where gp.session_id = p_session_id
  group by gp.id, gp.display_name, t.name, t.color
  order by 5 desc, 6 desc, gp.display_name
  limit greatest(1, least(coalesce(p_limit, 10), 50));
$$;

revoke execute on function public.quiz_individual_leaderboard(uuid, int) from public;
grant execute on function public.quiz_individual_leaderboard(uuid, int) to anon, authenticated;

drop function if exists public.quiz_team_leaderboard(uuid);

create or replace function public.quiz_team_leaderboard(p_session_id uuid)
returns table (
  team_id uuid,
  table_no int,
  name text,
  color text,
  creature_key text,
  player_count int,
  total_points int,
  correct_count int
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    t.id, t.table_no, t.name, t.color, t.creature_key, t.player_count,
    coalesce(sum(a.points), 0)::int,
    coalesce(sum(case when a.is_correct then 1 else 0 end), 0)::int
  from public.teams t
  left join public.quiz_answers a on a.team_id = t.id
  where t.session_id = p_session_id
  group by t.id, t.table_no, t.name, t.color, t.creature_key, t.player_count
  order by 7 desc, 8 desc, t.table_no;
$$;

revoke execute on function public.quiz_team_leaderboard(uuid) from public;
grant execute on function public.quiz_team_leaderboard(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260728200000_q1_quiz_images
-- ############################################################

-- Q1：題目可以配圖
--
-- 圖片放在既有的 assets 儲存桶（M8 建立，公開讀取、只有主持人能寫）。
-- 資料庫只存公開網址，不存圖片本身——與角色圖同一個原則。
--
-- 回傳欄位變了的函式一律先 drop 再建：
-- Postgres 不允許用 create or replace 改變回傳型別。
--
-- 此檔可重複執行。

alter table public.quiz_questions
  add column if not exists image_url text;

-- ============================================================
-- 出題
-- ============================================================

-- 舊簽章少一個參數，留著會變成多載，PostgREST 會不知道要呼叫哪一個
drop function if exists public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int);

create or replace function public.upsert_quiz_question(
  p_session_id     uuid,
  p_question_id    uuid,
  p_prompt         text,
  p_options        text[],
  p_correct_index  int,
  p_prep_seconds   int default 5,
  p_answer_seconds int default 20,
  p_points         int default 1000,
  p_image_url      text default null
)
returns public.quiz_questions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.quiz_questions;
  v_ordinal int;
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

  if p_question_id is not null then
    update public.quiz_questions
       set prompt         = btrim(p_prompt),
           options        = p_options,
           correct_index  = p_correct_index,
           prep_seconds   = p_prep_seconds,
           answer_seconds = p_answer_seconds,
           points         = p_points,
           image_url      = nullif(btrim(coalesce(p_image_url, '')), '')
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
    (session_id, ordinal, prompt, options, correct_index,
     prep_seconds, answer_seconds, points, image_url)
  values
    (p_session_id, v_ordinal, btrim(p_prompt), p_options, p_correct_index,
     p_prep_seconds, p_answer_seconds, p_points,
     nullif(btrim(coalesce(p_image_url, '')), ''))
  returning * into v_row;

  return v_row;
end;
$$;

revoke execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int, text) from public;
grant execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int, text) to authenticated;

-- ============================================================
-- 查詢：補上 image_url
-- ============================================================

drop function if exists public.list_quiz_questions(uuid);

create or replace function public.list_quiz_questions(p_session_id uuid)
returns table (
  id uuid,
  ordinal int,
  prompt text,
  image_url text,
  options text[],
  correct_index int,
  prep_seconds int,
  answer_seconds int,
  points int,
  answer_count bigint
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    q.id, q.ordinal, q.prompt, q.image_url, q.options, q.correct_index,
    q.prep_seconds, q.answer_seconds, q.points,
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
grant execute on function public.list_quiz_questions(uuid) to authenticated;

drop function if exists public.get_quiz_play_state(uuid, text);

create or replace function public.get_quiz_play_state(
  p_session_id   uuid,
  p_device_token text
)
returns table (
  phase          text,
  question_id    uuid,
  question_no    int,
  question_total int,
  prompt         text,
  image_url      text,
  options        text[],
  prep_seconds   int,
  answer_seconds int,
  started_at_ms  bigint,
  server_ms      bigint,
  my_choice      int,
  correct_index  int,
  my_points      int,
  my_total       int
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    s.phase,
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    case when s.phase = 'idle' then null else q.prompt end,
    case when s.phase = 'idle' then null else q.image_url end,
    case when s.phase = 'idle' then null else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    a.choice_index,
    case when s.phase = 'reveal' or s.phase = 'scoreboard'
         then q.correct_index else null end,
    case when s.phase = 'reveal' or s.phase = 'scoreboard'
         then a.points else null end,
    (select coalesce(sum(t.points), 0)::int
       from public.quiz_answers t
      where t.session_id = s.id and t.player_id = gp.id)
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  left join public.game_players gp
         on gp.session_id = s.id and gp.device_token = p_device_token
  left join public.quiz_answers a
         on a.question_id = q.id and a.player_id = gp.id
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_play_state(uuid, text) from public;
grant execute on function public.get_quiz_play_state(uuid, text) to anon, authenticated;

drop function if exists public.get_quiz_stage_state(uuid);

create or replace function public.get_quiz_stage_state(p_session_id uuid)
returns table (
  phase          text,
  session_name   text,
  mode           text,
  question_id    uuid,
  question_no    int,
  question_total int,
  prompt         text,
  image_url      text,
  options        text[],
  prep_seconds   int,
  answer_seconds int,
  started_at_ms  bigint,
  server_ms      bigint,
  answered_count int,
  player_count   int,
  correct_index  int,
  option_counts  int[]
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    s.phase,
    s.name,
    coalesce(s.config->>'mode', 'team'),
    q.id,
    q.ordinal,
    (select count(*)::int from public.quiz_questions x where x.session_id = s.id),
    case when s.phase = 'idle' then null else q.prompt end,
    case when s.phase = 'idle' then null else q.image_url end,
    case when s.phase = 'idle' then null else q.options end,
    q.prep_seconds,
    q.answer_seconds,
    case when s.started_at is null then null
         else (extract(epoch from s.started_at) * 1000)::bigint end,
    (extract(epoch from clock_timestamp()) * 1000)::bigint,
    (select count(*)::int from public.quiz_answers a where a.question_id = q.id),
    (select count(*)::int from public.game_players gp where gp.session_id = s.id),
    case when s.phase in ('reveal', 'scoreboard') then q.correct_index else null end,
    -- count(a.id) 而不是 count(*)：left join 沒配對到時仍會產生一列，
    -- count(*) 會把那個空列算成 1，沒人選的選項就變成 1 票
    case when s.phase in ('reveal', 'scoreboard') then array(
      select count(a.id)::int from generate_series(0, 3) g
       left join public.quiz_answers a
              on a.question_id = q.id and a.choice_index = g
       group by g order by g
    ) else null end
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_stage_state(uuid) from public;
grant execute on function public.get_quiz_stage_state(uuid) to anon, authenticated;


-- ############################################################
-- 來源：20260728220000_q2_auto_phase
-- ############################################################

-- Q2：階段自動推進
--
-- 原本主持人要按三次：開始 → 公布答案 → 看排行榜。
-- 現場主持人一手拿麥克風、一手拿手機、面對兩百個人，
-- 記得按第二第三下這件事本身就是設計缺陷。
--
-- 改成：主持人只按「下一題」，之後全部由時間推進：
--   讀題倒數 → 作答 → 自動公布正確答案 → 自動顯示各組分數
--
-- 關鍵設計：階段不再是資料庫裡的一個狀態，而是從 started_at「算」出來的。
-- 這樣手機、大螢幕、主持人後台三邊永遠一致，中間也不需要任何人
-- 在正確的時間點寫入資料庫——那個寫入一旦漏掉（分頁被切到背景、
-- 網路斷一下），全場就卡在作答畫面出不來。
--
-- 儲存的 phase 只剩一個用途：主持人強制回到待機畫面。
--
-- 此檔可重複執行。

-- 公布正確答案要停留多久才跳到分數
alter table public.quiz_questions
  add column if not exists reveal_seconds int not null default 6;

do $$
begin
  alter table public.quiz_questions
    add constraint quiz_questions_reveal_range
    check (reveal_seconds between 2 and 60);
exception when duplicate_object then null;
end $$;

-- ============================================================
-- 由時間推算階段
-- ============================================================

-- 作答截止之後的寬限期。
--
-- 存在的理由：有人在最後一刻按下去，但封包晚了兩百毫秒才到伺服器，
-- 那一下不該被丟掉。
--
-- 但寬限期一定要落在「公布答案」之前——否則大螢幕已經把正解打出來，
-- 卻還收得到作答，那就不是寬容而是漏洞。所以判定與畫面共用這一個值。
create or replace function public.quiz_answer_grace_ms()
returns int
language sql
immutable
set search_path = public, pg_temp
as $$ select 1500 $$;

revoke execute on function public.quiz_answer_grace_ms() from public;
grant execute on function public.quiz_answer_grace_ms() to anon, authenticated;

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
-- 作答檢查改用共用的寬限期
-- ============================================================

drop function if exists public.submit_quiz_answer(uuid, text, int);

create or replace function public.submit_quiz_answer(
  p_question_id  uuid,
  p_device_token text,
  p_choice_index int
)
returns table (accepted boolean, elapsed_ms int)
language plpgsql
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
  v_correct boolean;
  v_points int;
begin
  if p_choice_index is null or p_choice_index < 0 or p_choice_index > 3 then
    raise exception 'INVALID_CHOICE';
  end if;

  select * into v_q from public.quiz_questions q where q.id = p_question_id;
  if v_q.id is null then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_q.session_id;

  -- 只有「正在進行的那一題」能作答，不能挑舊題目補答
  if v_session.current_question_id is distinct from p_question_id
     or v_session.started_at is null then
    raise exception 'QUESTION_NOT_ACTIVE';
  end if;

  -- 主持人按了回到待機就不再收
  if v_session.phase = 'idle' then
    raise exception 'QUESTION_NOT_ACTIVE';
  end if;

  select * into v_player from public.game_players gp
   where gp.session_id = v_session.id and gp.device_token = p_device_token;
  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  v_open_at := v_session.started_at + make_interval(secs => v_q.prep_seconds);
  v_limit := v_q.answer_seconds * 1000;
  v_elapsed := floor(
    extract(epoch from (clock_timestamp() - v_open_at)) * 1000
  )::int;

  if v_elapsed < -150 then
    raise exception 'ANSWER_NOT_OPEN';
  end if;

  -- 與 quiz_phase_at 共用同一個寬限期，畫面與判定才不會各說各話：
  -- 大螢幕跳出正解的那一刻，就是這裡開始拒收的那一刻
  if v_elapsed > v_limit + public.quiz_answer_grace_ms() then
    raise exception 'TOO_LATE';
  end if;

  v_elapsed := least(greatest(v_elapsed, 0), v_limit);
  v_correct := p_choice_index = v_q.correct_index;

  -- 答對的得分隨時間遞減：秒答滿分，壓線答對拿一半
  v_points := case
    when v_correct then greatest(1, round(v_q.points * (1 - 0.5 * v_elapsed::numeric / v_limit))::int)
    else 0
  end;

  insert into public.quiz_answers
    (session_id, question_id, player_id, team_id, choice_index,
     elapsed_ms, is_correct, points)
  values
    (v_session.id, p_question_id, v_player.id, v_player.team_id, p_choice_index,
     v_elapsed, v_correct, v_points)
  on conflict (question_id, player_id) do nothing;

  return query select true, v_elapsed;
end;
$$;

revoke execute on function public.submit_quiz_answer(uuid, text, int) from public;
grant execute on function public.submit_quiz_answer(uuid, text, int) to anon, authenticated;

-- ============================================================
-- 提前結束作答
-- ============================================================

-- 主持人想早點收的時候用。作法是把 started_at 往前挪，
-- 讓「已經過了作答時間」這件事對所有人同時成立——
-- 包含 submit_quiz_answer 的時間檢查，所以早收之後就再也送不進來。
-- 若改成寫一個 phase 旗標，作答檢查與畫面顯示會用兩套規則，
-- 那正是「畫面說結束了但還收得到答案」的來源。
create or replace function public.end_answer_early(p_session_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_q public.quiz_questions;
  v_session public.game_sessions;
begin
  select * into v_session from public.game_sessions s
   where s.id = p_session_id
     and exists (select 1 from public.events e
                  where e.id = s.event_id and e.host_id = auth.uid());

  if v_session.id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  select * into v_q from public.quiz_questions q
   where q.id = v_session.current_question_id;

  if v_q.id is null or v_session.started_at is null then
    return;
  end if;

  update public.game_sessions
     set started_at = clock_timestamp()
                    - make_interval(secs => v_q.prep_seconds + v_q.answer_seconds)
   where id = p_session_id;

  perform realtime.send(
    jsonb_build_object('session_id', p_session_id, 'phase', 'reveal'),
    'quiz:phase', 'game:' || p_session_id, false);
end;
$$;

revoke execute on function public.end_answer_early(uuid) from public;
grant execute on function public.end_answer_early(uuid) to authenticated;

-- ============================================================
-- 出題：補上 reveal_seconds
-- ============================================================

drop function if exists public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int, text);

create or replace function public.upsert_quiz_question(
  p_session_id     uuid,
  p_question_id    uuid,
  p_prompt         text,
  p_options        text[],
  p_correct_index  int,
  p_prep_seconds   int default 5,
  p_answer_seconds int default 20,
  p_points         int default 1000,
  p_image_url      text default null,
  p_reveal_seconds int default 6
)
returns public.quiz_questions
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_row public.quiz_questions;
  v_ordinal int;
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

  if p_question_id is not null then
    update public.quiz_questions
       set prompt         = btrim(p_prompt),
           options        = p_options,
           correct_index  = p_correct_index,
           prep_seconds   = p_prep_seconds,
           answer_seconds = p_answer_seconds,
           reveal_seconds = p_reveal_seconds,
           points         = p_points,
           image_url      = nullif(btrim(coalesce(p_image_url, '')), '')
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
    (session_id, ordinal, prompt, options, correct_index,
     prep_seconds, answer_seconds, reveal_seconds, points, image_url)
  values
    (p_session_id, v_ordinal, btrim(p_prompt), p_options, p_correct_index,
     p_prep_seconds, p_answer_seconds, p_reveal_seconds, p_points,
     nullif(btrim(coalesce(p_image_url, '')), ''))
  returning * into v_row;

  return v_row;
end;
$$;

revoke execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int, text, int) from public;
grant execute on function public.upsert_quiz_question(uuid, uuid, text, text[], int, int, int, int, text, int) to authenticated;

drop function if exists public.list_quiz_questions(uuid);

create or replace function public.list_quiz_questions(p_session_id uuid)
returns table (
  id uuid,
  ordinal int,
  prompt text,
  image_url text,
  options text[],
  correct_index int,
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
    q.id, q.ordinal, q.prompt, q.image_url, q.options, q.correct_index,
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
grant execute on function public.list_quiz_questions(uuid) to authenticated;

-- ============================================================
-- 手機端狀態：階段由時間算
-- ============================================================

drop function if exists public.get_quiz_play_state(uuid, text);

create or replace function public.get_quiz_play_state(
  p_session_id   uuid,
  p_device_token text
)
returns table (
  phase          text,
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
  my_total       int
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    p.effective,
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
    a.choice_index,
    case when p.effective in ('reveal', 'scoreboard')
         then q.correct_index else null end,
    case when p.effective in ('reveal', 'scoreboard')
         then a.points else null end,
    (select coalesce(sum(t.points), 0)::int
       from public.quiz_answers t
      where t.session_id = s.id and t.player_id = gp.id)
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
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_play_state(uuid, text) from public;
grant execute on function public.get_quiz_play_state(uuid, text) to anon, authenticated;

-- ============================================================
-- 大螢幕狀態：階段由時間算
-- ============================================================

drop function if exists public.get_quiz_stage_state(uuid);

create or replace function public.get_quiz_stage_state(p_session_id uuid)
returns table (
  phase          text,
  session_name   text,
  mode           text,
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
  answered_count int,
  player_count   int,
  correct_index  int,
  option_counts  int[]
)
language sql
volatile
security definer
set search_path = public, pg_temp
as $$
  select
    p.effective,
    s.name,
    coalesce(s.config->>'mode', 'team'),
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
    (select count(*)::int from public.game_players gp where gp.session_id = s.id),
    case when p.effective in ('reveal', 'scoreboard') then q.correct_index else null end,
    -- count(a.id) 而不是 count(*)：left join 沒配對到時仍會產生一列，
    -- count(*) 會把那個空列算成 1，沒人選的選項就變成 1 票
    case when p.effective in ('reveal', 'scoreboard') then array(
      select count(a.id)::int from generate_series(0, 3) g
       left join public.quiz_answers a
              on a.question_id = q.id and a.choice_index = g
       group by g order by g
    ) else null end
  from public.game_sessions s
  left join public.quiz_questions q on q.id = s.current_question_id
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
grant execute on function public.get_quiz_stage_state(uuid) to anon, authenticated;

-- ============================================================
-- 開始一題時把強制待機解除
-- ============================================================

drop function if exists public.start_quiz_question(uuid, uuid);

create or replace function public.start_quiz_question(
  p_session_id  uuid,
  p_question_id uuid
)
returns table (started_at_ms bigint, server_ms bigint)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_started timestamptz;
begin
  if not exists (
    select 1 from public.game_sessions s
      join public.events e on e.id = s.event_id
     where s.id = p_session_id and e.host_id = auth.uid()
  ) then
    raise exception 'NOT_EVENT_HOST';
  end if;

  if not exists (
    select 1 from public.quiz_questions q
     where q.id = p_question_id and q.session_id = p_session_id
  ) then
    raise exception 'QUESTION_NOT_FOUND';
  end if;

  v_started := clock_timestamp();

  -- phase 寫成 'auto' 代表「照時間走」，只有 'idle' 會強制回待機
  update public.game_sessions
     set current_question_id = p_question_id,
         phase = 'auto',
         started_at = v_started,
         status = 'playing'
   where id = p_session_id;

  perform realtime.send(
    jsonb_build_object(
      'session_id', p_session_id,
      'question_id', p_question_id,
      'started_at_ms', (extract(epoch from v_started) * 1000)::bigint
    ),
    'quiz:question', 'game:' || p_session_id, false);

  return query select
    (extract(epoch from v_started) * 1000)::bigint,
    (extract(epoch from clock_timestamp()) * 1000)::bigint;
end;
$$;

revoke execute on function public.start_quiz_question(uuid, uuid) from public;
grant execute on function public.start_quiz_question(uuid, uuid) to authenticated;

-- 'auto' 是新的合法值，舊的檢查約束會擋下來
alter table public.game_sessions drop constraint if exists game_sessions_phase_valid;

/*
  這裡要用 not valid。

  setup_all.sql 是把所有 migration 接起來一次跑完的，而且會被
  重複執行。後面的 c37 又會把這條約束放寬，多一個 'awards'。

  所以在一個已經用過頒獎功能的資料庫上重跑時，順序會變成：
  先走到這裡、把 c37 那條寬的刪掉、換成這條窄的——然後資料庫裡
  那筆 phase = 'awards' 的場次就會讓整份安裝檔停在這一行。
  現場的症狀是主持人完全裝不起來，而且錯誤訊息指向一筆
  他根本不知道存在的舊資料。

  not valid 的意思是「從現在起寫進來的要符合，既有的不回頭檢查」。
  這條只是中繼狀態，幾千行之後就會被 c37 換成完整的那一條，
  由那一條負責真正的驗證。
*/
alter table public.game_sessions
  add constraint game_sessions_phase_valid
  check (phase in ('idle', 'auto', 'prep', 'answer', 'reveal', 'scoreboard'))
  not valid;


-- ############################################################
-- 來源：20260729090000_q3_captain_mode
-- ############################################################

-- Q3：隊長代表賽
--
-- 第三種計分方式：每桌推派一位隊長，只有隊長的手機能按，
-- 隊長的分數就是全桌的分數。
--
-- 三種模式的差別只在「誰能按」與「分數怎麼加總」，題目、計時、
-- 公布流程完全共用：
--   individual 每個人自己按，看個人排行
--   team       每個人自己按，同桌加總
--   captain    只有隊長能按，隊長的分數就是該桌的分數
--
-- 隊長採先搶先贏：現場沒有人有空等主持人一桌一桌指定，
-- 而「誰先按誰就是」本身就是很自然的推派方式。主持人仍然可以改。
--
-- 此檔可重複執行。

alter table public.game_players
  add column if not exists is_captain boolean not null default false;

-- 一桌只能有一位隊長。用部分唯一索引而不是檢查約束：
-- 這是跨列的限制，只有索引擋得住兩支手機同時搶的競態。
create unique index if not exists game_players_one_captain_per_team
  on public.game_players (team_id)
  where is_captain;

-- ============================================================
-- 搶隊長（匿名）
-- ============================================================

-- 回傳這一桌目前的隊長是誰。搶輸了不算錯誤——
-- 現場兩個人同時按是常態，跳錯誤訊息只會讓人以為壞掉。
create or replace function public.claim_captain(
  p_session_id   uuid,
  p_device_token text
)
returns table (captain_player_id uuid, captain_name text, i_am_captain boolean)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_player public.game_players;
  v_existing public.game_players;
begin
  select * into v_player from public.game_players gp
   where gp.session_id = p_session_id and gp.device_token = p_device_token;

  if v_player.id is null then
    raise exception 'NOT_SEATED';
  end if;

  select * into v_existing from public.game_players gp
   where gp.team_id = v_player.team_id and gp.is_captain;

  if v_existing.id is null then
    begin
      update public.game_players set is_captain = true where id = v_player.id;
      v_existing := v_player;
    exception when unique_violation then
      -- 同一瞬間有人搶贏了，重讀一次即可
      select * into v_existing from public.game_players gp
       where gp.team_id = v_player.team_id and gp.is_captain;
    end;
  end if;

  return query select
    v_existing.id,
    v_existing.display_name,
    v_existing.id = v_player.id;
end;
$$;

revoke execute on function public.claim_captain(uuid, text) from public;
grant execute on function public.claim_captain(uuid, text) to anon, authenticated;

-- 主持人改派隊長。現場常見的狀況是隊長手機沒電或臨時離席。
create or replace function public.set_team_captain(p_player_id uuid)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_team_id uuid;
begin
  select gp.team_id into v_team_id
    from public.game_players gp
    join public.game_sessions s on s.id = gp.session_id
    join public.events e on e.id = s.event_id
   where gp.id = p_player_id and e.host_id = auth.uid();

  if v_team_id is null then
    raise exception 'NOT_EVENT_HOST';
  end if;

  -- 先卸任再上任，否則會撞到「一桌一位」的唯一索引
  update public.game_players set is_captain = false
   where team_id = v_team_id and is_captain;
  update public.game_players set is_captain = true where id = p_player_id;
end;
$$;

revoke execute on function public.set_team_captain(uuid) from public;
grant execute on function public.set_team_captain(uuid) to authenticated;

-- ============================================================
-- 換桌時卸任
-- ============================================================

-- 隊長換到別桌時要先卸任，否則新桌若已有隊長會撞到唯一索引，
-- 整個 join_game 會失敗——現場表現為「掃了碼卻進不去」。
drop function if exists public.join_game(text, text, text);

create or replace function public.join_game(
  p_join_code    text,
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
security definer
set search_path = public, pg_temp
as $$
declare
  v_team public.teams;
  v_session public.game_sessions;
  v_player public.game_players;
  v_participant_id uuid;
  v_keep_captain boolean;
begin
  select * into v_team from public.teams t
   where t.join_code = upper(btrim(p_join_code));

  if v_team.id is null then
    raise exception 'TEAM_NOT_FOUND';
  end if;

  select * into v_session from public.game_sessions s where s.id = v_team.session_id;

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

  if v_player.id is null then
    insert into public.game_players
      (session_id, team_id, device_token, display_name, participant_id)
    values
      (v_session.id, v_team.id, p_device_token, btrim(p_display_name), v_participant_id)
    returning * into v_player;
  else
    -- 先算好再寫。不能在 set 裡直接寫 team_id：這支函式的回傳欄位
    -- 也叫 team_id，PL/pgSQL 分不出你指的是欄位還是回傳變數，
    -- 會直接報 ambiguous 而讓整個入座失敗——現場表現為「掃了碼卻進不去」。
    v_keep_captain := v_player.team_id = v_team.id and v_player.is_captain;

    update public.game_players
       set team_id = v_team.id,
           display_name = btrim(p_display_name),
           participant_id = coalesce(v_participant_id, participant_id),
           is_captain = v_keep_captain
     where id = v_player.id
    returning * into v_player;
  end if;

  return query
    select v_session.id, v_session.status, v_session.game_key,
           v_team.id, v_team.name, v_team.color, v_team.creature_key,
           v_team.table_no, v_player.id;
end;
$$;

revoke execute on function public.join_game(text, text, text) from public;
grant execute on function public.join_game(text, text, text) to anon, authenticated;

-- ============================================================
-- 隊員清單補上隊長標記
-- ============================================================

drop function if exists public.list_team_players(uuid);

create or replace function public.list_team_players(p_team_id uuid)
returns table (
  id uuid,
  display_name text,
  participant_id uuid,
  is_captain boolean
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select gp.id, gp.display_name, gp.participant_id, gp.is_captain
    from public.game_players gp
   where gp.team_id = p_team_id
   order by gp.is_captain desc, gp.joined_at;
$$;

revoke execute on function public.list_team_players(uuid) from public;
grant execute on function public.list_team_players(uuid) to anon, authenticated;

-- ============================================================
-- 作答資格
-- ============================================================

drop function if exists public.submit_quiz_answer(uuid, text, int);

create or replace function public.submit_quiz_answer(
  p_question_id  uuid,
  p_device_token text,
  p_choice_index int
)
returns table (accepted boolean, elapsed_ms int)
language plpgsql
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
  v_correct boolean;
  v_points int;
begin
  if p_choice_index is null or p_choice_index < 0 or p_choice_index > 3 then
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
  v_correct := p_choice_index = v_q.correct_index;

  v_points := case
    when v_correct then greatest(1, round(v_q.points * (1 - 0.5 * v_elapsed::numeric / v_limit))::int)
    else 0
  end;

  insert into public.quiz_answers
    (session_id, question_id, player_id, team_id, choice_index,
     elapsed_ms, is_correct, points)
  values
    (v_session.id, p_question_id, v_player.id, v_player.team_id, p_choice_index,
     v_elapsed, v_correct, v_points)
  on conflict (question_id, player_id) do nothing;

  return query select true, v_elapsed;
end;
$$;

revoke execute on function public.submit_quiz_answer(uuid, text, int) from public;
grant execute on function public.submit_quiz_answer(uuid, text, int) to anon, authenticated;

-- ============================================================
-- 手機端狀態：補上模式與隊長資訊
-- ============================================================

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
  my_total       int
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
    case when p.effective = 'idle' then null else q.prompt end,
    case when p.effective = 'idle' then null else q.image_url end,
    case when p.effective = 'idle' then null else q.options end,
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
    end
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
  where s.id = p_session_id;
$$;

revoke execute on function public.get_quiz_play_state(uuid, text) from public;
grant execute on function public.get_quiz_play_state(uuid, text) to anon, authenticated;

-- ============================================================
-- 大螢幕：作答進度要按模式計算分母
-- ============================================================

drop function if exists public.get_quiz_stage_state(uuid);

create or replace function public.get_quiz_stage_state(p_session_id uuid)
returns table (
  phase          text,
  session_name   text,
  mode           text,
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
  answered_count int,
  player_count   int,
  correct_index  int,
  option_counts  int[]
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
    case when p.effective in ('reveal', 'scoreboard') then q.correct_index else null end,
    case when p.effective in ('reveal', 'scoreboard') then array(
      select count(a.id)::int from generate_series(0, 3) g
       left join public.quiz_answers a
              on a.question_id = q.id and a.choice_index = g
       group by g order by g
    ) else null end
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
grant execute on function public.get_quiz_stage_state(uuid) to anon, authenticated;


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


-- ############################################################
-- 來源：20261221200000_q4_quiz_multi
-- ############################################################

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
