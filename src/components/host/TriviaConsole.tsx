"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { TriviaPanel } from "@/components/host/TriviaPanel";
import { getTriviaQuiz, type TriviaQuiz } from "@/lib/trivia/api";

/**
 * 編輯其中一間遊戲間（T2）。
 *
 * 進得來就代表是自己的:getTriviaQuiz 在資料庫那端就過濾了 owner,
 * 別人的 slug 一律回 null。所以這裡不必再做一次權限判斷,
 * 只要把「找不到」這件事說清楚。
 */
export function TriviaConsole({ slug }: { readonly slug: string }) {
  const [quiz, setQuiz] = useState<TriviaQuiz | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      // 讓狀態更新脫離 effect 的同步階段
      await Promise.resolve();
      try {
        const found = await getTriviaQuiz(slug);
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
  }, [slug]);

  return (
    <main className="host-light mx-auto min-h-dvh max-w-4xl bg-ink-950 px-6 py-10">
      <div className="flex flex-wrap items-baseline justify-between gap-3">
        <h1 className="text-lg font-light text-ink-100">
          {quiz?.config.title || slug}
        </h1>
        <Link
          href="/host/trivia"
          className="text-xs text-ink-500 underline-offset-4 hover:underline"
        >
          ← 我的遊戲間
        </Link>
      </div>

      <div className="mt-8">
        {!loaded ? (
          <p className="text-sm text-ink-400">載入中…</p>
        ) : error !== null ? (
          <p className="text-sm leading-relaxed text-alert-500">{error}</p>
        ) : quiz === null ? (
          <p className="text-sm leading-relaxed text-ink-400">
            找不到「{slug}」這個遊戲間,或者它不是你建立的。
            <br />
            如果是你自己的,請確認登入的帳號跟當初建立時是同一個。
          </p>
        ) : (
          <TriviaPanel quiz={quiz} />
        )}
      </div>
    </main>
  );
}
