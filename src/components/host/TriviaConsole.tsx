"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { TriviaPanel } from "@/components/host/TriviaPanel";
import { ensureTriviaQuiz, type TriviaQuiz } from "@/lib/trivia/api";

/**
 * 冷知識測驗的後台（T1）。
 *
 * 不屬於任何一場活動——這是一個獨立的平台，所以後台也獨立。
 *
 * 第一次有人登入進來時會自動建立那一份測驗，並把擁有權記在他身上。
 * 之後其他人也看得到這一頁，但改不動任何東西（伺服器那端擋）。
 */
export function TriviaConsole() {
  const [quiz, setQuiz] = useState<TriviaQuiz | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      // 讓狀態更新脫離 effect 的同步階段
      await Promise.resolve();
      try {
        const found = await ensureTriviaQuiz();
        if (!cancelled) {
          setQuiz(found);
        }
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : String(e));
        }
      } finally {
        if (!cancelled) {
          setLoaded(true);
        }
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, []);

  return (
    <main className="host-light mx-auto min-h-dvh max-w-4xl bg-ink-950 px-6 py-10">
      <div className="flex flex-wrap items-baseline justify-between gap-3">
        <h1 className="text-lg font-light text-ink-100">冷知識測驗</h1>
        {/*
          不連回 /host:那一頁是活動平台的主控台,而測驗可以裝在一個
          只有測驗的資料庫上——那時候 /host 會因為找不到 list_my_events
          而整頁報錯。連到玩家畫面才是這裡真正會想去的地方。
        */}
        <Link
          href="/trivia"
          target="_blank"
          className="text-xs text-ink-500 underline-offset-4 hover:underline"
        >
          開啟玩家畫面 →
        </Link>
      </div>

      <div className="mt-8">
        {!loaded ? (
          <p className="text-sm text-ink-400">載入中…</p>
        ) : error !== null ? (
          <p className="text-sm leading-relaxed text-alert-500">{error}</p>
        ) : quiz === null ? null : !quiz.isMine ? (
          <p className="text-sm leading-relaxed text-ink-400">
            這份測驗是別人建立的，你看得到但改不動。
            <br />
            如果這是你自己的部署，請用當初第一次登入的那個帳號。
          </p>
        ) : (
          <TriviaPanel quiz={quiz} />
        )}
      </div>
    </main>
  );
}
