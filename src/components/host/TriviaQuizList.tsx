"use client";

import { useCallback, useEffect, useState } from "react";
import Link from "next/link";
import {
  createTriviaQuiz,
  deleteTriviaQuiz,
  listMyTriviaQuizzes,
  type TriviaQuizSummary,
} from "@/lib/trivia/api";
import { publicOrigin } from "@/lib/qrcode";
import { triviaSlugProblem } from "@/lib/trivia/slug";

/**
 * 我的遊戲間（T2）。
 *
 * 註冊之後進來的第一頁。每一列是一間自己的測驗,各自有一個網址,
 * 發出去給誰誰就能玩——不必再開一個活動、也不必共用同一份題目。
 *
 * 刻意不做「公開的遊戲間列表」:主持人要的是把連結發給自己的人,
 * 不是被陌生人逛到。要給誰玩由他自己決定發給誰。
 */

const FIELD =
  "mt-2 w-full rounded-lg border border-ink-700 bg-ink-950 px-4 py-2.5 text-sm text-ink-100 outline-none transition-colors duration-300 ease-world placeholder:text-ink-600 focus:border-signal-500";
const PRIMARY =
  "rounded-lg bg-signal-500 px-5 py-2.5 text-xs font-medium text-ink-950 transition-opacity duration-300 ease-world disabled:opacity-40";
const BTN =
  "rounded-lg border border-ink-700 px-4 py-2 text-xs text-ink-300 transition-colors duration-300 ease-world hover:bg-ink-800 disabled:opacity-40";

export function TriviaQuizList() {
  const [rows, setRows] = useState<TriviaQuizSummary[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [creating, setCreating] = useState(false);
  const [slug, setSlug] = useState("");
  const [title, setTitle] = useState("");

  const origin =
    typeof window === "undefined" ? "" : window.location.origin;
  const base = `${publicOrigin(origin)}/trivia/`;

  const load = useCallback(async () => {
    setRows(await listMyTriviaQuizzes());
  }, []);

  useEffect(() => {
    let cancelled = false;
    const run = async () => {
      // 讓狀態更新脫離 effect 的同步階段
      await Promise.resolve();
      try {
        await load();
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : String(e));
          setRows([]);
        }
      }
    };
    void run();
    return () => {
      cancelled = true;
    };
  }, [load]);

  const create = useCallback(async () => {
    setBusy(true);
    setError(null);
    try {
      await createTriviaQuiz(slug.trim().toLowerCase(), title);
      setSlug("");
      setTitle("");
      setCreating(false);
      await load();
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }, [slug, title, load]);

  const remove = useCallback(
    async (row: TriviaQuizSummary) => {
      const typed = window.prompt(
        `刪掉「${row.title || row.slug}」。\n` +
          `題目與所有人的成績都會一起消失,無法復原。\n\n` +
          `確定的話請輸入網址名稱:${row.slug}`,
      );
      if (typed === null) {
        return;
      }
      setBusy(true);
      setError(null);
      try {
        await deleteTriviaQuiz(row.id, typed);
        await load();
      } catch (e) {
        setError(e instanceof Error ? e.message : String(e));
      } finally {
        setBusy(false);
      }
    },
    [load],
  );

  const typed = slug.trim().toLowerCase();
  const problem = triviaSlugProblem(typed);
  const ready = typed !== "" && problem === null;

  return (
    <section className="space-y-7">
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <div className="flex flex-wrap items-baseline justify-between gap-3">
          <h2 className="text-sm text-ink-300">我的遊戲間</h2>
          {!creating ? (
            <button
              type="button"
              disabled={busy}
              onClick={() => setCreating(true)}
              className={PRIMARY}
            >
              建立新的遊戲間
            </button>
          ) : null}
        </div>

        {error ? (
          <p className="mt-4 text-xs leading-relaxed text-alert-500">{error}</p>
        ) : null}

        {creating ? (
          <div className="mt-5 rounded-lg border border-signal-500/40 bg-ink-950/80 px-5 py-5">
            <label htmlFor="new-slug" className="block text-xs text-ink-400">
              網址名稱
            </label>
            <input
              id="new-slug"
              value={slug}
              maxLength={40}
              disabled={busy}
              onChange={(e) => setSlug(e.target.value)}
              placeholder="my-party-2026"
              className={FIELD}
            />
            {/*
              把完整網址即時寫出來。

              slug 決定的是一個發出去就收不回來的東西,
              建立的當下讓他看見「別人會看到什麼」比事後解釋有用。
            */}
            <p className="mt-2 text-xs break-all text-ink-500">
              {typed === "" ? (
                <>發出去的網址會長這樣:{base}<span className="text-ink-600">你取的名字</span></>
              ) : problem !== null ? (
                <span className="text-alert-500">{problem}</span>
              ) : (
                <>
                  發出去的網址:
                  <span className="text-signal-400">{base}{typed}</span>
                </>
              )}
            </p>

            <label htmlFor="new-title" className="mt-5 block text-xs text-ink-400">
              標題（之後還可以改）
            </label>
            <input
              id="new-title"
              value={title}
              maxLength={30}
              disabled={busy}
              onChange={(e) => setTitle(e.target.value)}
              placeholder="社工師公會冷知識"
              className={FIELD}
            />

            <div className="mt-5 flex gap-3">
              <button
                type="button"
                disabled={!ready || busy}
                onClick={() => void create()}
                className={PRIMARY}
              >
                建立
              </button>
              <button
                type="button"
                disabled={busy}
                onClick={() => {
                  setCreating(false);
                  setSlug("");
                  setTitle("");
                  setError(null);
                }}
                className={BTN}
              >
                取消
              </button>
            </div>
          </div>
        ) : null}

        {rows === null ? (
          <p className="mt-5 text-sm text-ink-400">載入中…</p>
        ) : rows.length === 0 && !creating ? (
          <div className="mt-5 rounded-lg border border-dashed border-ink-800 px-5 py-8 text-center">
            <p className="text-sm text-ink-300">還沒有任何遊戲間</p>
            <p className="mt-2 text-xs leading-relaxed text-ink-500">
              建立一個,出十題,然後把網址發給要玩的人。
              <br />
              他們不必註冊,點開取個暱稱就能玩。
            </p>
          </div>
        ) : (
          <ul className="mt-5 space-y-3">
            {rows.map((row) => (
              <li
                key={row.id}
                className="rounded-lg border border-ink-800 bg-ink-950/60 px-5 py-4"
              >
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div className="min-w-0 flex-1">
                    <p className="text-sm text-ink-100">
                      {row.title || "（還沒取標題）"}
                      {!row.isOpen ? (
                        <span className="ml-3 rounded-full border border-ink-700 px-2 py-0.5 text-[0.65rem] text-ink-500">
                          已關閉
                        </span>
                      ) : null}
                    </p>
                    <p className="mt-1.5 text-xs break-all text-signal-400">
                      {base}
                      {row.slug}
                    </p>
                    <p className="mt-1.5 text-xs text-ink-500">
                      {row.questionTotal} 題 ｜ {row.playerCount} 人玩過
                    </p>
                  </div>

                  <div className="flex shrink-0 flex-wrap gap-2">
                    <Link href={`/host/trivia/${row.slug}`} className={BTN}>
                      出題與設定
                    </Link>
                    <a
                      href={`/trivia/${row.slug}`}
                      target="_blank"
                      rel="noreferrer"
                      className={BTN}
                    >
                      試玩
                    </a>
                    <button
                      type="button"
                      disabled={busy}
                      onClick={() => void remove(row)}
                      className="rounded-lg border border-ink-800 px-4 py-2 text-xs text-ink-500 hover:text-alert-500 disabled:opacity-40"
                    >
                      刪除
                    </button>
                  </div>
                </div>
              </li>
            ))}
          </ul>
        )}
      </div>
    </section>
  );
}
