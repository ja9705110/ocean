"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import {
  deleteTriviaQuestion,
  getTriviaGroupLeaderboard,
  getTriviaLeaderboard,
  listTriviaQuestions,
  moveTriviaQuestion,
  resetTriviaRuns,
  saveTriviaQuestion,
  saveTriviaQuiz,
  uploadTriviaAsset,
  type TriviaQuiz,
  type TriviaQuestionRow,
} from "@/lib/trivia/api";
import {
  EMPTY_ENDING_BLOCK,
  videoEmbedUrl,
  type EndingBlock,
  type EndingBlockKind,
  type TriviaConfig,
} from "@/lib/trivia/ending";
import {
  clampGroupValue,
  describeGrouping,
  expectedGroupCount,
  groupLabel,
  GROUP_VALUE_MAX,
  GROUP_VALUE_MIN,
  type TriviaGroupMode,
} from "@/lib/trivia/grouping";
import {
  NEW_TRIVIA_QUESTION,
  TRIVIA_CORRECT_MAX,
  type TriviaGroupRow,
  type TriviaLeaderboardRow,
  type TriviaQuestionInput,
} from "@/lib/trivia/types";
import { publicOrigin } from "@/lib/qrcode";

/**
 * 線上冷知識測驗的後台（T1）。
 *
 * 四區：連結、設定、題目、結束後的週年回顧。排行榜在最下面。
 *
 * 題目全部由主持人自己打。程式不預設任何一題——
 * 公會的冷知識只有公會自己知道，而把編出來的東西放上去
 * 比沒有題目更糟。
 */

const FIELD =
  "mt-2 w-full rounded-lg border border-ink-700 bg-ink-950 px-4 py-2.5 text-sm text-ink-100 outline-none transition-colors duration-300 ease-world placeholder:text-ink-600 focus:border-signal-500";
const BTN =
  "rounded-lg border border-ink-700 px-4 py-2 text-xs text-ink-300 transition-colors duration-300 ease-world hover:bg-ink-800 disabled:opacity-40";
const PRIMARY =
  "rounded-lg bg-signal-500 px-5 py-2.5 text-xs font-medium text-ink-950 transition-opacity duration-300 ease-world disabled:opacity-40";

const GROUP_MODES: readonly {
  key: TriviaGroupMode;
  label: string;
  hint: string;
}[] = [
  {
    key: "none",
    label: "不分組",
    hint: "只比個人成績，排行榜就是一份名單。",
  },
  {
    key: "count",
    label: "固定分成幾組",
    hint: "例如分 6 組。不管來幾個人都攤進這 6 組，人數最多差一個人。場地桌數固定的時候用這個。",
  },
  {
    key: "size",
    label: "每組固定人數",
    hint: "例如每組 8 人。湊滿一組才開下一組，來幾個人就開幾組，最後一組可能不滿。人數抓不準的時候用這個。",
  },
];

const BLOCK_KINDS: readonly {
  key: EndingBlockKind;
  label: string;
  hint: string;
}[] = [
  { key: "text", label: "一段文字", hint: "小標與內文。內文可以換行。" },
  { key: "image", label: "一張照片", hint: "上傳照片，底下那一行是圖說。" },
  {
    key: "video",
    label: "一支影片",
    hint: "貼 YouTube 或 Vimeo 的網址，會直接嵌在頁面裡播。",
  },
  { key: "link", label: "一個連結", hint: "連到官網、相簿或任何地方。" },
];

interface TriviaPanelProps {
  readonly quiz: TriviaQuiz;
}

export function TriviaPanel({ quiz }: TriviaPanelProps) {
  const [config, setConfig] = useState<TriviaConfig>(quiz.config);
  const [questions, setQuestions] = useState<TriviaQuestionRow[]>([]);
  const [board, setBoard] = useState<TriviaLeaderboardRow[]>([]);
  const [groupBoard, setGroupBoard] = useState<TriviaGroupRow[]>([]);
  const [draft, setDraft] = useState<TriviaQuestionInput | null>(null);
  const [loaded, setLoaded] = useState(false);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const bgmRef = useRef<HTMLInputElement>(null);
  const imageRef = useRef<HTMLInputElement>(null);
  const imageTargetRef = useRef<number>(-1);

  /*
    NEXT_PUBLIC_SITE_URL 沒設時退回瀏覽器目前的網址。
    後台一定是在瀏覽器裡開的，所以這個退路一定拿得到東西。
  */
  const playUrl = `${publicOrigin(
    typeof window === "undefined" ? "" : window.location.origin,
  )}/trivia/${quiz.slug}`;

  const reload = useCallback(async () => {
    const [rows, leaderboard, groups] = await Promise.all([
      listTriviaQuestions(quiz.id).catch(() => []),
      getTriviaLeaderboard(quiz.slug, null, 50).catch(() => []),
      getTriviaGroupLeaderboard(quiz.slug, 50).catch(() => []),
    ]);
    setQuestions(rows);
    setBoard(leaderboard);
    setGroupBoard(groups);
  }, [quiz.id, quiz.slug]);

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      await Promise.resolve();
      try {
        await reload();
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
  }, [reload]);

  const run = useCallback(async (action: () => Promise<string>) => {
    setBusy(true);
    setError(null);
    setNotice(null);
    try {
      setNotice(await action());
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }, []);

  const saveConfig = useCallback(
    (next: TriviaConfig, message: string) => {
      setConfig(next);
      void run(async () => {
        await saveTriviaQuiz(quiz.id, next);
        return message;
      });
    },
    [quiz.id, run],
  );

  // ---- 題目 ----

  const commitQuestion = useCallback(() => {
    if (draft === null) {
      return;
    }
    void run(async () => {
      await saveTriviaQuestion(quiz.id, draft);
      await reload();
      setDraft(null);
      return "已儲存。";
    });
  }, [draft, quiz.id, run, reload]);

  // ---- 週年回顧 ----

  const setEnding = useCallback(
    (blocks: readonly EndingBlock[], message: string) => {
      saveConfig({ ...config, ending: { ...config.ending, blocks } }, message);
    },
    [config, saveConfig],
  );

  const patchBlock = useCallback(
    (index: number, patch: Partial<EndingBlock>) => {
      setConfig((current) => {
        const blocks = current.ending.blocks.map((block, i) =>
          i === index ? { ...block, ...patch } : block,
        );
        return { ...current, ending: { ...current.ending, blocks } };
      });
    },
    [],
  );

  const moveBlock = useCallback(
    (index: number, direction: -1 | 1) => {
      const target = index + direction;
      const blocks = [...config.ending.blocks];
      const a = blocks[index];
      const b = blocks[target];
      if (a === undefined || b === undefined) {
        return;
      }
      blocks[index] = b;
      blocks[target] = a;
      setEnding(blocks, "已調整順序。");
    },
    [config.ending.blocks, setEnding],
  );

  if (!loaded) {
    return (
      <section className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <p className="text-sm text-ink-400">載入中…</p>
      </section>
    );
  }

  return (
    <section className="space-y-8">
      {/* ---------- 連結 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <h2 className="text-sm text-ink-300">線上冷知識測驗</h2>
          {notice ? (
            <span className="text-xs text-signal-400">{notice}</span>
          ) : null}
        </div>

        {error ? (
          <p className="mt-4 text-xs leading-relaxed text-alert-500">{error}</p>
        ) : null}

        <p className="mt-4 text-xs leading-relaxed text-ink-500">
          把這個連結發出去，任何人點開就能玩。不必報到、不必掃桌卡。
        </p>
        <div className="mt-3 flex flex-wrap items-center gap-3">
          <code className="rounded-lg border border-ink-800 bg-ink-950 px-4 py-2.5 text-xs break-all text-signal-400">
            {playUrl}
          </code>
          <a
            href={`/trivia/${quiz.slug}`}
            target="_blank"
            rel="noreferrer"
            className={BTN}
          >
            開啟測驗
          </a>
        </div>
      </div>

      {/* ---------- 設定 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <h3 className="text-sm text-ink-300">開場</h3>

        <label
          htmlFor="trivia-title"
          className="mt-5 block text-xs text-ink-400"
        >
          測驗標題
        </label>
        <input
          id="trivia-title"
          value={config.title}
          maxLength={30}
          disabled={busy}
          onChange={(e) => setConfig({ ...config, title: e.target.value })}
          onBlur={() => saveConfig(config, "已更新標題。")}
          placeholder="社工師公會冷知識"
          className={FIELD}
        />

        <label
          htmlFor="trivia-intro"
          className="mt-5 block text-xs text-ink-400"
        >
          開場說明
        </label>
        <textarea
          id="trivia-intro"
          value={config.intro}
          maxLength={200}
          rows={3}
          disabled={busy}
          onChange={(e) => setConfig({ ...config, intro: e.target.value })}
          onBlur={() => saveConfig(config, "已更新說明。")}
          placeholder={"十題，答對又答得快分數越高。\n看看你對公會了解多少。"}
          className={FIELD}
        />

        {/* 背景音樂 */}
        <div className="mt-7 border-t border-ink-800 pt-6">
          <p className="text-xs text-ink-400">背景音樂（可選）</p>
          <p className="mt-2 text-xs leading-relaxed text-ink-500">
            上傳一個音檔（mp3 或 m4a）。玩的人按下「開始測驗」才會出聲，
            而且畫面右上角一直有一個喇叭按鈕可以關掉，選擇會被記住。
            <br />
            <strong className="text-ink-300">請使用你有權利使用的音檔</strong>
            ——YouTube 上的音樂不能直接拿來用。
          </p>
          <div className="mt-4 flex flex-wrap items-center gap-3">
            <input
              ref={bgmRef}
              type="file"
              accept="audio/*"
              hidden
              onChange={(e) => {
                const file = e.target.files?.[0];
                e.target.value = "";
                if (!file) {
                  return;
                }
                void run(async () => {
                  const url = await uploadTriviaAsset(quiz.id, file, "bgm");
                  const next = { ...config, bgmUrl: url };
                  setConfig(next);
                  await saveTriviaQuiz(quiz.id, next);
                  return "音樂已上傳。";
                });
              }}
            />
            <button
              type="button"
              disabled={busy}
              onClick={() => bgmRef.current?.click()}
              className={BTN}
            >
              {config.bgmUrl ? "換一個音檔" : "上傳音檔"}
            </button>
            {config.bgmUrl ? (
              <>
                <audio src={config.bgmUrl} controls className="h-9" />
                <button
                  type="button"
                  disabled={busy}
                  onClick={() =>
                    saveConfig({ ...config, bgmUrl: "" }, "已移除音樂。")
                  }
                  className="px-3 py-2 text-xs text-ink-500"
                >
                  移除
                </button>
              </>
            ) : null}
          </div>
        </div>

        {/* 開關 */}
        <label className="mt-7 flex items-start gap-3 border-t border-ink-800 pt-6 text-sm text-ink-300">
          <input
            type="checkbox"
            checked={config.isOpen}
            disabled={busy}
            onChange={(e) =>
              saveConfig(
                { ...config, isOpen: e.target.checked },
                e.target.checked ? "測驗已開放。" : "測驗已關閉。",
              )
            }
            className="mt-0.5 accent-signal-500"
          />
          <span>
            開放作答
            <span className="mt-1 block text-xs leading-relaxed text-ink-500">
              關掉之後連結還是打得開、排行榜還是看得到，只是不能再開始新的一輪。
              活動結束後關起來，大家還可以回去看自己第幾名。
            </span>
          </span>
        </label>
      </div>

      {/* ---------- 分組 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <h3 className="text-sm text-ink-300">分組</h3>
        <p className="mt-2 text-xs leading-relaxed text-ink-500">
          大家掃同一個 QR 進來，每個人按下開始的那一刻就會被隨機分到一組。
          分完之後排行榜會多一個「組別成績」。
        </p>

        <div className="mt-5 space-y-3">
          {GROUP_MODES.map((mode) => (
            <label
              key={mode.key}
              className="flex items-start gap-3 text-sm text-ink-300"
            >
              <input
                type="radio"
                name="trivia-group-mode"
                checked={config.groupMode === mode.key}
                disabled={busy}
                onChange={() =>
                  saveConfig(
                    { ...config, groupMode: mode.key },
                    mode.key === "none" ? "已取消分組。" : "分組方式已更新。",
                  )
                }
                className="mt-0.5 accent-signal-500"
              />
              <span>
                {mode.label}
                <span className="mt-1 block text-xs leading-relaxed text-ink-500">
                  {mode.hint}
                </span>
              </span>
            </label>
          ))}
        </div>

        {config.groupMode === "none" ? null : (
          <div className="mt-6 border-t border-ink-800 pt-6">
            <label
              htmlFor="trivia-group-value"
              className="block text-xs text-ink-400"
            >
              {config.groupMode === "count" ? "要分成幾組" : "每組幾個人"}
            </label>
            <input
              id="trivia-group-value"
              type="number"
              min={GROUP_VALUE_MIN}
              max={GROUP_VALUE_MAX}
              value={config.groupValue}
              disabled={busy}
              onChange={(e) =>
                setConfig({
                  ...config,
                  groupValue: clampGroupValue(e.target.value),
                })
              }
              onBlur={() => saveConfig(config, "分組設定已儲存。")}
              className={`${FIELD} max-w-32`}
            />
            <p className="mt-3 text-xs leading-relaxed text-signal-400">
              {describeGrouping(config.groupMode, config.groupValue)}
            </p>
            {config.groupMode === "size" && board.length > 0 ? (
              <p className="mt-2 text-xs leading-relaxed text-ink-500">
                目前有 {board.length} 個人完成，照這個設定會是{" "}
                {expectedGroupCount("size", config.groupValue, board.length)}{" "}
                組。
              </p>
            ) : null}
            <p className="mt-3 text-xs leading-relaxed text-ink-500">
              改分組方式不會動到已經分好的人。要重新分的話，
              按最下面排行榜那一區的「清空成績」。
            </p>
          </div>
        )}

        {groupBoard.length > 0 ? (
          <div className="mt-7 border-t border-ink-800 pt-6">
            <p className="text-xs text-ink-400">組別成績</p>
            <ol className="mt-4 space-y-2">
              {groupBoard.map((row) => (
                <li
                  key={row.groupNo}
                  className="flex items-center gap-4 rounded-lg border border-ink-800 bg-ink-950/60 px-4 py-2.5"
                >
                  <span className="w-7 text-sm text-ink-500 tabular-nums">
                    {row.rank}
                  </span>
                  <span className="flex-1 text-sm text-ink-200">
                    {groupLabel(row.groupNo)}
                    <span className="ml-2 text-xs text-ink-500">
                      {row.memberCount} 人
                    </span>
                  </span>
                  <span className="text-sm text-signal-400 tabular-nums">
                    平均 {row.avgPoints}
                  </span>
                  <span className="w-20 text-right text-xs text-ink-500 tabular-nums">
                    總分 {row.totalPoints}
                  </span>
                </li>
              ))}
            </ol>
          </div>
        ) : null}
      </div>

      {/* ---------- 題目 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <h3 className="text-sm text-ink-300">
            題目（{questions.length} 題）
          </h3>
          <button
            type="button"
            disabled={busy || draft !== null}
            onClick={() => setDraft(NEW_TRIVIA_QUESTION)}
            className={PRIMARY}
          >
            新增一題
          </button>
        </div>

        {questions.length === 0 && draft === null ? (
          <p className="mt-5 text-xs leading-relaxed text-ink-500">
            還沒有題目。按「新增一題」開始——建議十題左右，
            每一題記得填「答完顯示的說明」，那一段才是冷知識真正好看的地方。
          </p>
        ) : null}

        {draft !== null ? (
          <QuestionEditor
            draft={draft}
            busy={busy}
            onChange={setDraft}
            onCancel={() => setDraft(null)}
            onSave={commitQuestion}
          />
        ) : null}

        <ul className="mt-5 space-y-3">
          {questions.map((q, index) => (
            <li
              key={q.id}
              className="rounded-lg border border-ink-800 bg-ink-950/60 px-5 py-4"
            >
              <div className="flex flex-wrap items-start justify-between gap-3">
                <div className="min-w-0 flex-1">
                  <p className="text-xs text-ink-500">
                    第 {q.ordinal} 題 ｜ {q.multi ? "複選" : "單選"} ｜{" "}
                    {q.seconds} 秒 ｜ {q.points} 分
                    {q.answerCount > 0
                      ? ` ｜ 已經有 ${q.answerCount} 人答過`
                      : ""}
                  </p>
                  <p className="mt-2 text-sm text-ink-200">{q.prompt}</p>
                  <p className="mt-2 text-xs text-signal-400">
                    正解：
                    {q.correctIndexes
                      .map((i) => `${"ABCD"[i]} ${q.options[i] ?? ""}`)
                      .join("　／　")}
                  </p>
                </div>
                <div className="flex shrink-0 gap-2">
                  <button
                    type="button"
                    disabled={busy || index === 0}
                    onClick={() =>
                      void run(async () => {
                        await moveTriviaQuestion(q.id, -1);
                        await reload();
                        return "已往上移。";
                      })
                    }
                    className={BTN}
                  >
                    ↑
                  </button>
                  <button
                    type="button"
                    disabled={busy || index === questions.length - 1}
                    onClick={() =>
                      void run(async () => {
                        await moveTriviaQuestion(q.id, 1);
                        await reload();
                        return "已往下移。";
                      })
                    }
                    className={BTN}
                  >
                    ↓
                  </button>
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => setDraft({ ...q })}
                    className={BTN}
                  >
                    編輯
                  </button>
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => {
                      if (
                        !window.confirm(
                          `確定刪除第 ${q.ordinal} 題？已經答過的人的分數不會變。`,
                        )
                      ) {
                        return;
                      }
                      void run(async () => {
                        await deleteTriviaQuestion(q.id);
                        await reload();
                        return "已刪除，題號自動補齊。";
                      });
                    }}
                    className="rounded-lg border border-ink-800 px-4 py-2 text-xs text-ink-500 hover:text-alert-500"
                  >
                    刪除
                  </button>
                </div>
              </div>
            </li>
          ))}
        </ul>
      </div>

      {/* ---------- 週年回顧 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <h3 className="text-sm text-ink-300">看完排行榜之後</h3>
        <p className="mt-2 text-xs leading-relaxed text-ink-500">
          排行榜底下接的那一段。那一刻是整場注意力最集中的幾秒——
          他剛知道自己第幾名，手指還停在螢幕上。放故事、照片、影片都可以。
          <br />
          整段留空的話，排行榜底下就不會出現這一區。
        </p>

        <label
          htmlFor="ending-title"
          className="mt-5 block text-xs text-ink-400"
        >
          這一段的大標
        </label>
        <input
          id="ending-title"
          value={config.ending.title}
          maxLength={30}
          disabled={busy}
          onChange={(e) =>
            setConfig({
              ...config,
              ending: { ...config.ending, title: e.target.value },
            })
          }
          onBlur={() => saveConfig(config, "已更新。")}
          placeholder="關於這二十五年"
          className={FIELD}
        />

        <label
          htmlFor="ending-intro"
          className="mt-5 block text-xs text-ink-400"
        >
          大標底下的引言
        </label>
        <textarea
          id="ending-intro"
          value={config.ending.intro}
          maxLength={200}
          rows={2}
          disabled={busy}
          onChange={(e) =>
            setConfig({
              ...config,
              ending: { ...config.ending, intro: e.target.value },
            })
          }
          onBlur={() => saveConfig(config, "已更新。")}
          className={FIELD}
        />

        <input
          ref={imageRef}
          type="file"
          accept="image/*"
          hidden
          onChange={(e) => {
            const file = e.target.files?.[0];
            const target = imageTargetRef.current;
            e.target.value = "";
            if (!file || target < 0) {
              return;
            }
            void run(async () => {
              const url = await uploadTriviaAsset(quiz.id, file, "story");
              const blocks = config.ending.blocks.map((block, i) =>
                i === target ? { ...block, url } : block,
              );
              const next = {
                ...config,
                ending: { ...config.ending, blocks },
              };
              setConfig(next);
              await saveTriviaQuiz(quiz.id, next);
              return "照片已上傳。";
            });
          }}
        />

        <ul className="mt-6 space-y-4">
          {config.ending.blocks.map((block, index) => (
            <li
              key={index}
              className="rounded-lg border border-ink-800 bg-ink-950/60 px-5 py-4"
            >
              <div className="flex flex-wrap items-center justify-between gap-2">
                <select
                  value={block.kind}
                  disabled={busy}
                  onChange={(e) =>
                    patchBlock(index, {
                      kind: e.target.value as EndingBlockKind,
                    })
                  }
                  className="rounded-lg border border-ink-700 bg-ink-950 px-3 py-1.5 text-xs text-ink-200"
                >
                  {BLOCK_KINDS.map((k) => (
                    <option key={k.key} value={k.key}>
                      {k.label}
                    </option>
                  ))}
                </select>
                <div className="flex gap-2">
                  <button
                    type="button"
                    disabled={busy || index === 0}
                    onClick={() => moveBlock(index, -1)}
                    className={BTN}
                  >
                    ↑
                  </button>
                  <button
                    type="button"
                    disabled={busy || index === config.ending.blocks.length - 1}
                    onClick={() => moveBlock(index, 1)}
                    className={BTN}
                  >
                    ↓
                  </button>
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() =>
                      setEnding(
                        config.ending.blocks.filter((_, i) => i !== index),
                        "已刪除。",
                      )
                    }
                    className="rounded-lg border border-ink-800 px-4 py-2 text-xs text-ink-500 hover:text-alert-500"
                  >
                    刪除
                  </button>
                </div>
              </div>

              <p className="mt-3 text-xs text-ink-500">
                {BLOCK_KINDS.find((k) => k.key === block.kind)?.hint}
              </p>

              <input
                value={block.title}
                maxLength={60}
                disabled={busy}
                onChange={(e) => patchBlock(index, { title: e.target.value })}
                onBlur={() => saveConfig(config, "已儲存。")}
                placeholder={block.kind === "image" ? "圖說" : "標題"}
                className={FIELD}
              />

              {block.kind === "text" || block.kind === "link" ? (
                <textarea
                  value={block.body}
                  maxLength={1200}
                  rows={block.kind === "text" ? 5 : 2}
                  disabled={busy}
                  onChange={(e) => patchBlock(index, { body: e.target.value })}
                  onBlur={() => saveConfig(config, "已儲存。")}
                  placeholder={
                    block.kind === "text" ? "內文" : "說明（可留空）"
                  }
                  className={FIELD}
                />
              ) : null}

              {block.kind === "image" ? (
                <div className="mt-3 flex flex-wrap items-center gap-3">
                  <button
                    type="button"
                    disabled={busy}
                    onClick={() => {
                      imageTargetRef.current = index;
                      imageRef.current?.click();
                    }}
                    className={BTN}
                  >
                    {block.url ? "換一張" : "上傳照片"}
                  </button>
                  {block.url ? (
                    // eslint-disable-next-line @next/next/no-img-element
                    <img
                      src={block.url}
                      alt=""
                      className="h-16 w-auto rounded border border-ink-800"
                    />
                  ) : null}
                </div>
              ) : (
                <>
                  <input
                    value={block.url}
                    maxLength={500}
                    disabled={busy}
                    onChange={(e) => patchBlock(index, { url: e.target.value })}
                    onBlur={() => saveConfig(config, "已儲存。")}
                    placeholder="https://…"
                    className={FIELD}
                  />
                  {block.kind === "video" && block.url !== "" ? (
                    <p className="mt-2 text-xs text-ink-500">
                      {videoEmbedUrl(block.url) === null
                        ? "認不出這個影片網址，玩家那邊會顯示成一個可以點的連結。支援 YouTube 與 Vimeo。"
                        : "可以直接嵌在頁面裡播。"}
                    </p>
                  ) : null}
                </>
              )}
            </li>
          ))}
        </ul>

        <button
          type="button"
          disabled={busy}
          onClick={() =>
            setEnding(
              [...config.ending.blocks, EMPTY_ENDING_BLOCK],
              "已新增一塊。",
            )
          }
          className={`${BTN} mt-5`}
        >
          新增一塊內容
        </button>
      </div>

      {/* ---------- 排行榜 ---------- */}
      <div className="rounded-lg border border-ink-800 bg-ink-900/50 p-7">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <h3 className="text-sm text-ink-300">排行榜（{board.length} 人）</h3>
          <button
            type="button"
            disabled={busy || board.length === 0}
            onClick={() => {
              const confirmWith = config.title || quiz.slug;
              const typed = window.prompt(
                `清掉所有人的作答紀錄與排行榜，無法復原。\n確定的話請輸入測驗標題：${confirmWith}`,
              );
              if (typed === null) {
                return;
              }
              void run(async () => {
                const wiped = await resetTriviaRuns(quiz.id, typed);
                await reload();
                return `已清除 ${wiped} 筆。`;
              });
            }}
            className="rounded-lg border border-ink-800 px-4 py-2 text-xs text-ink-500 hover:text-alert-500 disabled:opacity-40"
          >
            清空排行榜
          </button>
        </div>

        {board.length === 0 ? (
          <p className="mt-5 text-xs text-ink-500">還沒有人完成測驗。</p>
        ) : (
          <ol className="mt-5 space-y-2">
            {board.map((row) => (
              <li
                key={`${row.rank}-${row.nickname}`}
                className="flex items-center gap-4 rounded-lg border border-ink-800 bg-ink-950/60 px-4 py-2.5"
              >
                <span className="w-7 text-sm text-ink-500 tabular-nums">
                  {row.rank}
                </span>
                <span className="min-w-0 flex-1 truncate text-sm text-ink-200">
                  {row.nickname}
                </span>
                <span className="text-xs text-ink-500">
                  答對 {row.correctCount} ｜ {(row.totalMs / 1000).toFixed(1)}{" "}
                  秒
                </span>
                <span className="w-16 text-right text-sm text-signal-400 tabular-nums">
                  {row.totalPoints}
                </span>
              </li>
            ))}
          </ol>
        )}
        <p className="mt-4 text-xs leading-relaxed text-ink-500">
          一台裝置只佔一個名次，取它最好的那一輪——有人玩十次也不會洗版。
        </p>
      </div>
    </section>
  );
}

// ============================================================
// 出題
// ============================================================

function QuestionEditor({
  draft,
  busy,
  onChange,
  onCancel,
  onSave,
}: {
  readonly draft: TriviaQuestionInput;
  readonly busy: boolean;
  readonly onChange: (next: TriviaQuestionInput) => void;
  readonly onCancel: () => void;
  readonly onSave: () => void;
}) {
  const ready =
    draft.prompt.trim() !== "" &&
    draft.options.every((option) => option.trim() !== "");

  return (
    <div className="mt-5 rounded-lg border border-signal-500/40 bg-ink-950/80 px-5 py-5">
      <label htmlFor="q-prompt" className="block text-xs text-ink-400">
        題目
      </label>
      <textarea
        id="q-prompt"
        value={draft.prompt}
        maxLength={300}
        rows={2}
        disabled={busy}
        onChange={(e) => onChange({ ...draft, prompt: e.target.value })}
        placeholder="台中市社工師公會是哪一年成立的？"
        className={FIELD}
      />

      {/*
        單選／複選的切換。

        放在選項上面而不是下面：主持人要先決定這一題是哪一種，
        才知道左邊那一排要點一個還是點好幾個。
      */}
      <label className="mt-5 flex items-start gap-3 text-sm text-ink-300">
        <input
          type="checkbox"
          checked={draft.multi}
          disabled={busy}
          onChange={(e) => {
            const multi = e.target.checked;
            onChange({
              ...draft,
              multi,
              // 從複選切回單選時只留第一個正解，否則存檔會被伺服器打回來
              correctIndexes: multi
                ? draft.correctIndexes
                : draft.correctIndexes.slice(0, 1),
            });
          }}
          className="mt-0.5 accent-signal-500"
        />
        <span>
          這一題是複選題
          <span className="mt-1 block text-xs leading-relaxed text-ink-500">
            正解最多 {TRIVIA_CORRECT_MAX} 個。玩的人會看到方框、勾完要按送出。
            選錯一個會抵銷一個選對的，所以全部都勾拿不到分數。
          </span>
        </span>
      </label>

      <p className="mt-5 text-xs text-ink-400">
        四個選項（
        {draft.multi
          ? `勾出正解，最多 ${TRIVIA_CORRECT_MAX} 個`
          : "點左邊的圓圈選出正解"}
        ）
      </p>
      <div className="mt-2 space-y-2">
        {draft.options.map((option, index) => (
          <label key={index} className="flex items-center gap-3">
            <input
              type={draft.multi ? "checkbox" : "radio"}
              name="correct"
              checked={draft.correctIndexes.includes(index)}
              disabled={busy}
              onChange={() =>
                onChange({
                  ...draft,
                  correctIndexes: draft.multi
                    ? draft.correctIndexes.includes(index)
                      ? draft.correctIndexes.filter((i) => i !== index)
                      : /*
                          已經滿兩個就把最早選的那個擠掉，而不是不理他。

                          按了沒反應的話，主持人會以為壞掉而一直按；
                          擠掉舊的至少看得出來「只能兩個」。
                        */
                        [
                          ...draft.correctIndexes.slice(
                            draft.correctIndexes.length >= TRIVIA_CORRECT_MAX
                              ? 1
                              : 0,
                          ),
                          index,
                        ].sort((a, b) => a - b)
                    : [index],
                })
              }
              className="accent-signal-500"
            />
            <span className="w-4 text-xs text-ink-500">{"ABCD"[index]}</span>
            <input
              value={option}
              maxLength={120}
              disabled={busy}
              onChange={(e) => {
                const options = [...draft.options];
                options[index] = e.target.value;
                onChange({ ...draft, options });
              }}
              className="w-full rounded-lg border border-ink-700 bg-ink-950 px-4 py-2 text-sm text-ink-100 outline-none focus:border-signal-500"
            />
          </label>
        ))}
      </div>

      <label htmlFor="q-explain" className="mt-5 block text-xs text-ink-400">
        答完顯示的說明
      </label>
      <textarea
        id="q-explain"
        value={draft.explanation}
        maxLength={600}
        rows={3}
        disabled={busy}
        onChange={(e) => onChange({ ...draft, explanation: e.target.value })}
        placeholder="這一段才是冷知識真正好看的地方——答對答錯只是遊戲機制，要帶走的是這幾行字。"
        className={FIELD}
      />

      <div className="mt-5 flex flex-wrap gap-5">
        <label className="text-xs text-ink-400">
          作答秒數
          <input
            type="number"
            min={5}
            max={120}
            value={draft.seconds}
            disabled={busy}
            onChange={(e) =>
              onChange({ ...draft, seconds: Number(e.target.value) })
            }
            className="mt-2 w-24 rounded-lg border border-ink-700 bg-ink-950 px-3 py-2 text-sm text-ink-100"
          />
        </label>
        <label className="text-xs text-ink-400">
          滿分
          <input
            type="number"
            min={100}
            max={5000}
            step={100}
            value={draft.points}
            disabled={busy}
            onChange={(e) =>
              onChange({ ...draft, points: Number(e.target.value) })
            }
            className="mt-2 w-24 rounded-lg border border-ink-700 bg-ink-950 px-3 py-2 text-sm text-ink-100"
          />
        </label>
      </div>
      <p className="mt-3 text-xs leading-relaxed text-ink-500">
        一按就答對拿滿分，拖到最後一秒拿四成，答錯或超時 0 分。
      </p>

      <div className="mt-6 flex gap-3">
        <button
          type="button"
          disabled={busy || !ready}
          onClick={onSave}
          className={PRIMARY}
        >
          儲存
        </button>
        <button
          type="button"
          disabled={busy}
          onClick={onCancel}
          className={BTN}
        >
          取消
        </button>
      </div>
    </div>
  );
}
