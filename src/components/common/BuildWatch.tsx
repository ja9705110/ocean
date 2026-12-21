"use client";

import { useEffect, useState } from "react";

/**
 * 發現自己過期就重新整理（C43）。
 *
 * 大螢幕和手機常常一開就是一整晚。中途改版的話，那些開著的頁面
 * 還在跑舊程式，而且壞掉的樣子很難認——畫面看起來好好的，只有
 * 某一個功能悄悄失效。實際發生過：大螢幕的票數照跑，正解卻永遠
 * 不亮，因為欄位名稱從 correct_index 改成 correct_indexes。
 *
 * 重新整理的時機要挑。作答到一半被重整，那個人這一題就沒了，
 * 所以由呼叫端用 safe 告訴它「現在重整不會害到誰」——
 * 待機、看分數、看排行榜那種時候。一直不安全就一直等，
 * 等到安全為止；真的整場都沒有安全的空檔，那就維持舊版跑完，
 * 總比把人踢出作答畫面好。
 */

const POLL_MS = 60_000;

/** 這一份程式是建置時寫死的；伺服器回的是現在部署的那一版 */
const MY_BUILD = process.env.NEXT_PUBLIC_BUILD_ID ?? "";

/** 已經為了哪一版重整過。重整會清掉記憶體，但同一個分頁的這個會留著 */
const RELOADED_KEY = "iwd:reloaded-for-build";

interface BuildWatchProps {
  /**
   * 現在重新整理會不會害到人。
   *
   * 大螢幕傳「不在作答中」，手機傳「不在作答中」，
   * 純展示的畫面直接傳 true。
   */
  readonly safe: boolean;
  /**
   * 不自動重整，改成在角落顯示一個可以按的提示。
   * 後台用這個——主持人可能正在打字，不該被重整打斷。
   */
  readonly askFirst?: boolean;
}

export function BuildWatch({ safe, askFirst = false }: BuildWatchProps) {
  /** 伺服器上的新版本編號；null 代表自己就是最新的 */
  const [stale, setStale] = useState<string | null>(null);

  useEffect(() => {
    // 建置編號拿不到就整個不啟用，不要亂重整
    if (MY_BUILD === "") {
      return;
    }

    let cancelled = false;

    const check = async () => {
      try {
        const res = await fetch("/api/version", { cache: "no-store" });
        if (!res.ok) {
          return;
        }
        const data = (await res.json()) as { buildId?: string };
        const current = data.buildId ?? "";
        if (!cancelled && current !== "" && current !== MY_BUILD) {
          setStale(current);
        }
      } catch {
        // 連不到就算了。現場網路本來就會斷斷續續，
        // 這件事不值得在畫面上吵
      }
    };

    void check();
    const timer = setInterval(() => void check(), POLL_MS);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, []);

  useEffect(() => {
    if (stale === null || askFirst || !safe) {
      return;
    }

    /*
      同一個新版本只重整一次。

      沒有這道保險的話會變成無限迴圈：重整完如果伺服器回報的版本
      還是跟自己不一樣（兩個部署同時在線、CDN 還沒換過去、
      或是編號根本對不起來），它就會每兩秒重整一次——
      投影機在全場面前不停閃黑，比原本那個「正解不亮」糟得多。

      記在 sessionStorage：重整會洗掉記憶體裡的東西，
      但同一個分頁的 sessionStorage 會留著。
    */
    try {
      if (window.sessionStorage.getItem(RELOADED_KEY) === stale) {
        return;
      }
    } catch {
      // 無痕模式或擋了儲存：不做自動重整，寧可不動也不要迴圈
      return;
    }

    /*
      晚一點再重整。

      safe 剛變成 true 的那一瞬間，畫面通常正在切換（例如剛公布完
      要跳分數），立刻重整會看起來像當機閃一下。等兩秒再走。
    */
    const timer = setTimeout(() => {
      try {
        window.sessionStorage.setItem(RELOADED_KEY, stale);
      } catch {
        return;
      }
      window.location.reload();
    }, 2000);
    return () => clearTimeout(timer);
  }, [stale, safe, askFirst]);

  if (stale === null || !askFirst) {
    return null;
  }

  return (
    <button
      type="button"
      onClick={() => window.location.reload()}
      className="fixed bottom-4 left-4 z-50 rounded-full border border-signal-500 bg-ink-950/95 px-4 py-2 text-xs text-signal-400 shadow-lg"
    >
      有新版本 ── 點一下更新
    </button>
  );
}
