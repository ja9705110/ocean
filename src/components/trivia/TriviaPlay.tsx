"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { FlowBackdrop } from "@/components/trivia/FlowBackdrop";
import { BuildWatch } from "@/components/common/BuildWatch";
import { BgmPlayer } from "@/components/trivia/BgmPlayer";
import { EndingStory } from "@/components/trivia/EndingStory";
import { getOrCreateDeviceToken } from "@/lib/device";
import {
  DEFAULT_SLUG,
  getTriviaGroupLeaderboard,
  getTriviaIntro,
  getTriviaLeaderboard,
  getTriviaStanding,
  nextTriviaQuestion,
  startTriviaRun,
  submitTriviaAnswer,
  type TriviaIntro,
  type TriviaStanding,
} from "@/lib/trivia/api";
import { endingIsEmpty } from "@/lib/trivia/ending";
import { groupLabel } from "@/lib/trivia/grouping";
import {
  NICKNAME_MAX,
  triviaPoints,
  type TriviaGroupRow,
  type TriviaLeaderboardRow,
  type TriviaOutcome,
  type TriviaQuestion,
} from "@/lib/trivia/types";

/**
 * 線上冷知識測驗（T1）。
 *
 * 一頁走完：填暱稱 → 一題一題答 → 看分數與名次 → 看週年回顧。
 *
 * 時間一律以伺服器為準。題目送出的時刻由資料庫記下，倒數是用
 * 「伺服器時間 − 送出時刻」算的，不是用手機自己的時鐘——
 * 手機的時鐘可能差好幾分鐘，而且改得動。前端這邊只是把同一套算式
 * 跑給畫面看，分數最後還是伺服器說了算。
 */

const SHELL = "relative z-10 mx-auto w-full max-w-md px-6";
const PANEL = "rounded-xl border border-[#1d3a63] bg-[#08152b]/90";
const GOLD_TEXT = {
  backgroundImage:
    "linear-gradient(160deg,#fff3d6 0%,#f2c063 42%,#b9822b 72%,#ffeec4 100%)",
  WebkitBackgroundClip: "text" as const,
  backgroundClip: "text" as const,
  color: "transparent",
};

type Phase = "loading" | "cover" | "question" | "reveal" | "result";

interface TriviaPlayProps {
  /**
   * 哪一份測驗。現在整個站只有一份（'main'），
   * 留著這個參數是為了以後想同時辦第二份時不必改這個元件。
   */
  readonly slug?: string;
}

export function TriviaPlay({ slug = DEFAULT_SLUG }: TriviaPlayProps = {}) {
  const [phase, setPhase] = useState<Phase>("loading");
  const [intro, setIntro] = useState<TriviaIntro | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const [nickname, setNickname] = useState("");
  const [runId, setRunId] = useState<string | null>(null);
  const [question, setQuestion] = useState<TriviaQuestion | null>(null);
  const [outcome, setOutcome] = useState<TriviaOutcome | null>(null);
  /** 這一題勾了哪幾個。單選題永遠是 0 或 1 個 */
  const [picked, setPicked] = useState<readonly number[]>([]);

  const [standing, setStanding] = useState<TriviaStanding | null>(null);
  const [board, setBoard] = useState<TriviaLeaderboardRow[]>([]);
  const [groupBoard, setGroupBoard] = useState<TriviaGroupRow[]>([]);
  /** 這一輪被分到第幾組。沒開分組時是 null */
  const [groupNo, setGroupNo] = useState<number | null>(null);

  const deviceRef = useRef<string>("");
  /**
   * 伺服器時間減手機時間。倒數全部用它校正過才算。
   *
   * 放 state 不放 ref：這個值會參與畫面的計算（倒數秒數），
   * 而 render 期間讀 ref 是不允許的——它不會觸發重繪，
   * 畫面可能停在上一題的校正值上。它跟題目同時設定，不會多一次重繪。
   */
  const [offset, setOffset] = useState(0);
  /** 這一題已經送出去了，避免倒數歸零時又送一次 */
  const sentRef = useRef(false);

  const [tick, setTick] = useState(() => Date.now());

  // 開場：抓設定與題數
  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      await Promise.resolve();
      try {
        const found = await getTriviaIntro(slug);
        if (cancelled) {
          return;
        }
        deviceRef.current = getOrCreateDeviceToken();
        setIntro(found);
        setPhase("cover");
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : String(e));
          setPhase("cover");
        }
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, [slug]);

  // 倒數要走，畫面就得定期重繪。只在答題中跑，其餘時候不必
  useEffect(() => {
    if (phase !== "question") {
      return;
    }
    const timer = setInterval(() => setTick(Date.now()), 100);
    return () => clearInterval(timer);
  }, [phase]);

  const loadQuestion = useCallback(async (id: string) => {
    const next = await nextTriviaQuestion(id, deviceRef.current);
    if (next === null) {
      return null;
    }
    // 校時：伺服器說現在幾點，減掉手機說的現在幾點
    setOffset(next.serverMs - Date.now());
    sentRef.current = false;
    setQuestion(next);
    setPicked([]);
    setOutcome(null);
    setPhase("question");
    setTick(Date.now());
    return next;
  }, []);

  const loadResult = useCallback(
    async (id: string) => {
      const [mine, rows, groups] = await Promise.all([
        getTriviaStanding(id, deviceRef.current).catch(() => null),
        getTriviaLeaderboard(slug, deviceRef.current, 20).catch(() => []),
        getTriviaGroupLeaderboard(slug, 20).catch(() => []),
      ]);
      setStanding(mine);
      setBoard(rows);
      setGroupBoard(groups);
      setPhase("result");
    },
    [slug],
  );

  const begin = useCallback(async () => {
    setBusy(true);
    setError(null);
    try {
      const started = await startTriviaRun(slug, deviceRef.current, nickname);
      setRunId(started.runId);
      setGroupNo(started.groupNo);
      await loadQuestion(started.runId);
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }, [slug, nickname, loadQuestion]);

  const answer = useCallback(
    async (choices: readonly number[]) => {
      if (runId === null || sentRef.current) {
        return;
      }
      sentRef.current = true;
      setPicked(choices);
      setBusy(true);
      try {
        const result = await submitTriviaAnswer(
          runId,
          deviceRef.current,
          choices,
        );
        setOutcome(result);
        setPhase("reveal");
      } catch (e) {
        // 送不出去就把閘門打開，讓他再按一次
        sentRef.current = false;
        setError(e instanceof Error ? e.message : String(e));
      } finally {
        setBusy(false);
      }
    },
    [runId],
  );

  /**
   * 勾選／取消一個選項（複選題用）。
   *
   * 單選題不會走到這裡——那邊點下去就直接送出，
   * 保留原本「一下就過」的節奏。
   */
  const toggle = useCallback((index: number) => {
    setPicked((current) =>
      current.includes(index)
        ? current.filter((i) => i !== index)
        : [...current, index].sort((a, b) => a - b),
    );
  }, []);

  const advance = useCallback(async () => {
    if (runId === null) {
      return;
    }
    setBusy(true);
    try {
      const next = await loadQuestion(runId);
      if (next === null) {
        await loadResult(runId);
      }
    } catch (e) {
      setError(e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  }, [runId, loadQuestion, loadResult]);

  // ---- 倒數 ----
  const limitMs = question ? question.seconds * 1000 : 0;
  const elapsedMs = question
    ? Math.max(0, tick + offset - question.servedAtMs)
    : 0;
  const leftMs = Math.max(0, limitMs - elapsedMs);
  const secondsLeft = Math.ceil(leftMs / 1000);
  const livePoints = question
    ? triviaPoints(question.points, elapsedMs, limitMs, true)
    : 0;

  /*
    時間到就自動交卷。

    沒有這一段的話，畫面會停在最後一題不動，使用者以為當掉了。
    送 -1 代表「沒有作答」，伺服器那邊算 0 分。
  */
  useEffect(() => {
    if (phase === "question" && leftMs <= 0 && !sentRef.current) {
      // 空陣列＝沒作答。伺服器算 0 分
      void answer([]);
    }
  }, [phase, leftMs, answer]);

  const config = intro?.config ?? null;
  const musicUrl = config?.bgmUrl ?? "";
  const started = phase !== "loading" && phase !== "cover";

  return (
    <main className="relative min-h-dvh bg-[#050c1c] pb-16 text-[#ffeccb]">
      <FlowBackdrop />
      {/*
        改版之後自己重整（C43）。答題中不動——
        那一下重整等於把人踢出這一題。
      */}
      <BuildWatch safe={phase === "cover" || phase === "result"} />
      {musicUrl ? <BgmPlayer url={musicUrl} started={started} /> : null}

      <div className="pt-[max(1.5rem,env(safe-area-inset-top))]">
        {groupNo !== null && started ? (
          <div className={`${SHELL} mb-4`}>
            <p className="text-center">
              <span className="inline-block rounded-full border border-[#f2c063]/50 bg-[#f2c063]/10 px-4 py-1.5 text-xs tracking-[0.2em] text-[#f2c063]">
                {groupLabel(groupNo)}
              </span>
            </p>
          </div>
        ) : null}

        {phase === "loading" ? (
          <div className={SHELL}>
            <p className="pt-24 text-center text-sm text-[#7fa0c8]">載入中…</p>
          </div>
        ) : phase === "cover" ? (
          <Cover
            intro={intro}
            nickname={nickname}
            onNickname={setNickname}
            onStart={() => void begin()}
            busy={busy}
            error={error}
          />
        ) : phase === "question" && question ? (
          <Question
            question={question}
            secondsLeft={secondsLeft}
            progress={limitMs > 0 ? leftMs / limitMs : 0}
            livePoints={livePoints}
            picked={picked}
            busy={busy}
            onPick={(index) => void answer([index])}
            onToggle={toggle}
            onSubmit={() => void answer(picked)}
          />
        ) : phase === "reveal" && question && outcome ? (
          <Reveal
            question={question}
            outcome={outcome}
            picked={picked}
            busy={busy}
            onNext={() => void advance()}
          />
        ) : phase === "result" ? (
          <Result
            intro={intro}
            standing={standing}
            board={board}
            groupBoard={groupBoard}
            groupNo={groupNo}
            onReplay={() => {
              setPhase("cover");
              setRunId(null);
              setStanding(null);
              setBoard([]);
              setGroupBoard([]);
              // groupNo 不清：重玩會留在原本那一組，資料庫也是這樣算的
            }}
          />
        ) : null}
      </div>
    </main>
  );
}

// ============================================================
// 開場
// ============================================================

function Cover({
  intro,
  nickname,
  onNickname,
  onStart,
  busy,
  error,
}: {
  readonly intro: TriviaIntro | null;
  readonly nickname: string;
  readonly onNickname: (value: string) => void;
  readonly onStart: () => void;
  readonly busy: boolean;
  readonly error: string | null;
}) {
  if (intro === null) {
    return (
      <div className={SHELL}>
        <p className="pt-24 text-center text-sm leading-relaxed text-[#9fbde0]">
          {error ?? "找不到這場測驗。請確認連結是否正確。"}
        </p>
      </div>
    );
  }

  const { config, questionTotal, playerCount } = intro;
  const closed = !config.isOpen;
  const empty = questionTotal === 0;
  const ready = nickname.trim().length > 0 && !closed && !empty;

  return (
    <div className={SHELL}>
      <div className="pt-[8vh] text-center">
        <p className="text-[0.7rem] tracking-[0.45em] text-[#7fa0c8] uppercase">
          Trivia
        </p>
        <h1
          className="mt-4 text-[clamp(1.9rem,9vw,2.6rem)] leading-tight font-medium break-words"
          style={GOLD_TEXT}
        >
          {config.title || "冷知識測驗"}
        </h1>
      </div>

      {config.intro ? (
        <p className="mt-8 text-center text-sm leading-loose whitespace-pre-line text-[#cfe4ff]/90">
          {config.intro}
        </p>
      ) : null}

      <div className={`${PANEL} mt-8 px-5 py-5`}>
        <div className="flex items-center justify-around text-center">
          <Stat label="題數" value={`${questionTotal}`} />
          <span className="h-8 w-px bg-[#1d3a63]" />
          <Stat label="玩過的人" value={`${playerCount}`} />
        </div>
        <p className="mt-4 text-center text-xs leading-relaxed text-[#7fa0c8]">
          答對才有分，而且<span className="text-[#f2c063]">越快分數越高</span>。
          <br />
          答完可以看排行榜。
        </p>
      </div>

      {closed ? (
        <p className="mt-8 text-center text-sm text-[#f2c063]">
          這場測驗已經結束了，謝謝參加。
        </p>
      ) : empty ? (
        <p className="mt-8 text-center text-sm text-[#9fbde0]">
          題目還在準備中，請稍後再來。
        </p>
      ) : (
        <div className="mt-8">
          <label
            htmlFor="trivia-nickname"
            className="block text-sm text-[#9fbde0]"
          >
            取一個暱稱
          </label>
          <input
            id="trivia-nickname"
            value={nickname}
            maxLength={NICKNAME_MAX}
            onChange={(e) => onNickname(e.target.value)}
            placeholder="排行榜上會顯示這個名字"
            className="mt-2 w-full rounded-lg border border-[#1d3a63] bg-[#061020] px-4 py-3 text-base text-[#ffeccb] outline-none transition-colors duration-300 placeholder:text-[#4a6c9a] focus:border-[#f2c063]"
          />
          <button
            type="button"
            disabled={!ready || busy}
            onClick={onStart}
            className="mt-5 w-full rounded-lg bg-[#f2c063] py-3.5 text-base font-medium text-[#08152b] transition-opacity duration-300 disabled:opacity-30"
          >
            {busy ? "準備中…" : "開始測驗"}
          </button>
        </div>
      )}

      {error ? (
        <p className="mt-5 text-center text-sm text-[#ff9b7a]">{error}</p>
      ) : null}
    </div>
  );
}

function Stat({
  label,
  value,
}: {
  readonly label: string;
  readonly value: string;
}) {
  return (
    <span className="px-4">
      <span className="block text-2xl font-medium text-[#f2c063] tabular-nums">
        {value}
      </span>
      <span className="mt-1 block text-[0.7rem] tracking-widest text-[#7fa0c8]">
        {label}
      </span>
    </span>
  );
}

// ============================================================
// 答題
// ============================================================

function Question({
  question,
  secondsLeft,
  progress,
  livePoints,
  picked,
  busy,
  onPick,
  onToggle,
  onSubmit,
}: {
  readonly question: TriviaQuestion;
  readonly secondsLeft: number;
  readonly progress: number;
  readonly livePoints: number;
  readonly picked: readonly number[];
  readonly busy: boolean;
  readonly onPick: (index: number) => void;
  readonly onToggle: (index: number) => void;
  readonly onSubmit: () => void;
}) {
  // 剩不到四分之一就轉紅，讓人用餘光也知道要快了
  const urgent = progress <= 0.25;
  /*
    單選題點下去就送出，所以一旦有選擇就要把按鈕鎖起來。
    複選題相反：按送出之前都還能改。
  */
  const locked = !question.multi && picked.length > 0;

  return (
    <div className={SHELL}>
      <div className="flex items-baseline justify-between text-xs tracking-widest text-[#7fa0c8]">
        <span>
          第 {question.ordinal} 題 ／ 共 {question.total} 題
        </span>
        <span className="tabular-nums">
          答對可得 <span className="text-sm text-[#f2c063]">{livePoints}</span>{" "}
          分
        </span>
      </div>

      {/* 倒數條。數字與長度一起走，看哪一個都知道還剩多少 */}
      <div className="mt-3 flex items-center gap-3">
        <span
          className={`w-7 text-right text-lg font-medium tabular-nums ${
            urgent ? "text-[#ff9b7a]" : "text-[#ffeccb]"
          }`}
        >
          {secondsLeft}
        </span>
        <div className="h-1.5 flex-1 overflow-hidden rounded-full bg-[#0f2440]">
          <div
            className={`h-full rounded-full transition-[width] duration-100 ease-linear ${
              urgent ? "bg-[#ff9b7a]" : "bg-[#f2c063]"
            }`}
            style={{ width: `${Math.round(progress * 100)}%` }}
          />
        </div>
      </div>

      <h2 className="mt-8 text-xl leading-relaxed font-medium text-[#ffeccb]">
        {question.prompt}
      </h2>

      {/*
        複選題一定要先講清楚。不講的話大家會照單選的習慣點一個就等，
        結果時間到只拿到一半的分數，而且會覺得是系統壞了。
      */}
      {question.multi ? (
        <p className="mt-3 rounded-lg border border-[#f2c063]/40 bg-[#f2c063]/10 px-4 py-2.5 text-sm text-[#f2c063]">
          複選題 ── 選 {question.correctTotal} 個，選完要按下面的送出
        </p>
      ) : null}

      <div className="mt-7 space-y-3">
        {question.options.map((option, index) => {
          const chosen = picked.includes(index);
          return (
            <button
              key={index}
              type="button"
              disabled={busy || locked}
              onClick={() => (question.multi ? onToggle(index) : onPick(index))}
              className={`w-full rounded-xl border px-5 py-4 text-left text-base leading-relaxed transition-colors duration-200 ${
                chosen
                  ? "border-[#f2c063] bg-[#f2c063]/15 text-[#ffeccb]"
                  : "border-[#1d3a63] bg-[#08152b] text-[#cfe4ff] active:border-[#f2c063]"
              } disabled:opacity-60`}
            >
              {/*
                複選題用方框、單選題用原本的字母。
                形狀不一樣，不用讀說明也知道這題可以多選。
              */}
              {question.multi ? (
                <span
                  className={`mr-3 inline-block h-4 w-4 shrink-0 rounded border align-[-2px] ${
                    chosen
                      ? "border-[#f2c063] bg-[#f2c063]"
                      : "border-[#3c5f91]"
                  }`}
                />
              ) : (
                <span className="mr-3 text-xs text-[#7fa0c8]">
                  {"ABCD"[index]}
                </span>
              )}
              {option}
            </button>
          );
        })}
      </div>

      {question.multi ? (
        <>
          <button
            type="button"
            disabled={busy || picked.length === 0}
            onClick={onSubmit}
            className="mt-6 w-full rounded-lg bg-[#f2c063] py-3.5 text-base font-medium text-[#08152b] transition-opacity duration-300 disabled:opacity-30"
          >
            送出（已選 {picked.length} 個）
          </button>
          <p className="mt-3 text-center text-[0.7rem] leading-relaxed text-[#4a6c9a]">
            選錯會扣掉選對的，所以全部都勾不會拿到分數。
          </p>
        </>
      ) : null}
    </div>
  );
}

// ============================================================
// 公布
// ============================================================

function Reveal({
  question,
  outcome,
  picked,
  busy,
  onNext,
}: {
  readonly question: TriviaQuestion;
  readonly outcome: TriviaOutcome;
  readonly picked: readonly number[];
  readonly busy: boolean;
  readonly onNext: () => void;
}) {
  const noAnswer = picked.length === 0;
  /*
    複選題有第三種結果：對了一部分。
    把它寫成「答對了／答錯了」兩種的話，拿到一半分數的人
    會看到紅色的「答錯了」配上一個正的分數，自相矛盾。
  */
  const partial = !outcome.correct && outcome.points > 0;

  return (
    <div className={SHELL}>
      <div className="pt-4 text-center">
        <p
          className={`text-3xl font-medium ${
            outcome.correct
              ? "text-[#7fd4a8]"
              : partial
                ? "text-[#f2c063]"
                : "text-[#ff9b7a]"
          }`}
        >
          {outcome.correct
            ? "答對了"
            : noAnswer
              ? "時間到"
              : partial
                ? "對了一部分"
                : "答錯了"}
        </p>
        {question.multi && !noAnswer ? (
          <p className="mt-2 text-sm text-[#9fbde0] tabular-nums">
            選對 {outcome.hitCount} 個 ／ 共 {outcome.correctTotal} 個正解
          </p>
        ) : null}
        <p className="mt-2 text-sm text-[#9fbde0] tabular-nums">
          這一題 <span className="text-[#f2c063]">+{outcome.points}</span> 分
          　｜　目前 {outcome.totalPoints} 分
        </p>
      </div>

      <div className="mt-7 space-y-3">
        {question.options.map((option, index) => {
          const isAnswer = outcome.correctIndexes.includes(index);
          const isMine = picked.includes(index);
          return (
            <div
              key={index}
              className={`rounded-xl border px-5 py-4 text-base leading-relaxed ${
                isAnswer
                  ? "border-[#7fd4a8] bg-[#7fd4a8]/12 text-[#ffeccb]"
                  : isMine
                    ? "border-[#ff9b7a] bg-[#ff9b7a]/10 text-[#ffd9c9]"
                    : "border-[#14294a] bg-[#08152b] text-[#5f82ad]"
              }`}
            >
              <span className="mr-3 text-xs opacity-70">{"ABCD"[index]}</span>
              {option}
              {/*
                複選題要分得出「正解而且我選了」跟「正解但我漏掉」。
                兩者都標「正解」的話，看不出自己到底錯在哪裡。
              */}
              {isAnswer && isMine ? (
                <span className="ml-2 text-xs text-[#7fd4a8]">
                  正解・你選的
                </span>
              ) : isAnswer ? (
                <span className="ml-2 text-xs text-[#7fd4a8]">
                  正解{question.multi ? "・沒選到" : ""}
                </span>
              ) : isMine ? (
                <span className="ml-2 text-xs text-[#ff9b7a]">你選的</span>
              ) : null}
            </div>
          );
        })}
      </div>

      {/*
        這一段才是「冷知識」的重點。
        答對答錯只是遊戲機制，真正要帶走的是這幾行字。
      */}
      {outcome.explanation ? (
        <div className={`${PANEL} mt-6 px-5 py-5`}>
          <p className="text-[0.7rem] tracking-[0.35em] text-[#f2c063] uppercase">
            冷知識
          </p>
          <p className="mt-3 text-sm leading-loose whitespace-pre-line text-[#cfe4ff]">
            {outcome.explanation}
          </p>
        </div>
      ) : null}

      <button
        type="button"
        disabled={busy}
        onClick={onNext}
        className="mt-7 w-full rounded-lg bg-[#f2c063] py-3.5 text-base font-medium text-[#08152b] transition-opacity duration-300 disabled:opacity-30"
      >
        {outcome.isLast ? "看結果" : "下一題"}
      </button>
    </div>
  );
}

// ============================================================
// 結果與排行榜
// ============================================================

function Result({
  intro,
  standing,
  board,
  groupBoard,
  groupNo,
  onReplay,
}: {
  readonly intro: TriviaIntro | null;
  readonly standing: TriviaStanding | null;
  readonly board: readonly TriviaLeaderboardRow[];
  readonly groupBoard: readonly TriviaGroupRow[];
  readonly groupNo: number | null;
  readonly onReplay: () => void;
}) {
  const ending = intro?.config.ending ?? null;
  /*
    沒開分組的話連分頁都不要出現，不然畫面上多一個永遠是空的按鈕。
  */
  const hasGroups = groupNo !== null && groupBoard.length > 0;
  const [tab, setTab] = useState<"solo" | "group">("solo");
  const showGroup = hasGroups && tab === "group";

  return (
    <div className={SHELL}>
      <div className="pt-[4vh] text-center">
        <p className="text-[0.7rem] tracking-[0.45em] text-[#7fa0c8] uppercase">
          Result
        </p>
        <p
          className="mt-4 text-[3.4rem] leading-none font-medium tabular-nums"
          style={GOLD_TEXT}
        >
          {standing?.totalPoints ?? 0}
        </p>
        <p className="mt-2 text-sm text-[#9fbde0]">分</p>

        {standing ? (
          <p className="mt-5 text-sm text-[#cfe4ff]">
            第{" "}
            <span className="text-xl text-[#f2c063] tabular-nums">
              {standing.rank}
            </span>{" "}
            名 ／ 共 {standing.playerCount} 人
            <br />
            <span className="text-xs text-[#7fa0c8]">
              答對 {standing.correctCount} 題　｜　總共花了{" "}
              {(standing.totalMs / 1000).toFixed(1)} 秒
            </span>
          </p>
        ) : null}
      </div>

      <section className="mt-10">
        <div className="flex items-baseline justify-between gap-3">
          <p className="text-[0.7rem] tracking-[0.35em] text-[#7fa0c8] uppercase">
            Leaderboard
          </p>
          {hasGroups ? (
            <div className="flex gap-1 rounded-full border border-[#14294a] p-1">
              <button
                type="button"
                onClick={() => setTab("solo")}
                className={`rounded-full px-3 py-1 text-[0.7rem] transition-colors duration-300 ${
                  tab === "solo"
                    ? "bg-[#f2c063]/15 text-[#f2c063]"
                    : "text-[#5f82ad]"
                }`}
              >
                個人
              </button>
              <button
                type="button"
                onClick={() => setTab("group")}
                className={`rounded-full px-3 py-1 text-[0.7rem] transition-colors duration-300 ${
                  tab === "group"
                    ? "bg-[#f2c063]/15 text-[#f2c063]"
                    : "text-[#5f82ad]"
                }`}
              >
                組別
              </button>
            </div>
          ) : null}
        </div>

        {showGroup ? (
          <>
            <ul className="mt-4 space-y-2">
              {groupBoard.map((row) => (
                <li
                  key={row.groupNo}
                  className={`flex items-center gap-3 rounded-xl border px-4 py-3 ${
                    row.groupNo === groupNo
                      ? "border-[#f2c063] bg-[#f2c063]/12"
                      : "border-[#14294a] bg-[#08152b]"
                  }`}
                >
                  <span
                    className={`w-7 text-center text-sm font-medium tabular-nums ${
                      row.rank <= 3 ? "text-[#f2c063]" : "text-[#5f82ad]"
                    }`}
                  >
                    {row.rank}
                  </span>
                  <span className="min-w-0 flex-1 truncate text-sm text-[#ffeccb]">
                    {groupLabel(row.groupNo)}
                    {row.groupNo === groupNo ? (
                      <span className="ml-2 text-[0.65rem] text-[#f2c063]">
                        你這組
                      </span>
                    ) : null}
                  </span>
                  <span className="shrink-0 text-[0.7rem] text-[#5f82ad] tabular-nums">
                    {row.memberCount} 人
                  </span>
                  <span className="w-14 shrink-0 text-right text-sm text-[#f2c063] tabular-nums">
                    {row.avgPoints}
                  </span>
                </li>
              ))}
            </ul>
            <p className="mt-4 text-center text-[0.7rem] leading-relaxed text-[#4a6c9a]">
              組別比的是平均分，不是總分——人多的那一組不會因為人多就贏。
            </p>
          </>
        ) : (
          <>
            <ul className="mt-4 space-y-2">
              {board.map((row) => (
                <li
                  key={`${row.rank}-${row.nickname}`}
                  className={`flex items-center gap-3 rounded-xl border px-4 py-3 ${
                    row.mine
                      ? "border-[#f2c063] bg-[#f2c063]/12"
                      : "border-[#14294a] bg-[#08152b]"
                  }`}
                >
                  <span
                    className={`w-7 text-center text-sm font-medium tabular-nums ${
                      row.rank <= 3 ? "text-[#f2c063]" : "text-[#5f82ad]"
                    }`}
                  >
                    {row.rank}
                  </span>
                  <span className="min-w-0 flex-1 truncate text-sm text-[#ffeccb]">
                    {row.nickname}
                    {row.mine ? (
                      <span className="ml-2 text-[0.65rem] text-[#f2c063]">
                        你
                      </span>
                    ) : null}
                  </span>
                  <span className="shrink-0 text-[0.7rem] text-[#5f82ad] tabular-nums">
                    答對 {row.correctCount}
                  </span>
                  <span className="w-14 shrink-0 text-right text-sm text-[#f2c063] tabular-nums">
                    {row.totalPoints}
                  </span>
                </li>
              ))}
            </ul>
            {board.length === 0 ? (
              <p className="mt-4 text-center text-sm text-[#7fa0c8]">
                還沒有人完成，你是第一個。
              </p>
            ) : null}
          </>
        )}
      </section>

      {ending && !endingIsEmpty(ending) ? (
        <EndingStory ending={ending} />
      ) : null}

      <button
        type="button"
        onClick={onReplay}
        className="mt-12 w-full rounded-lg border border-[#2a4a78] py-3 text-sm text-[#9fbde0] transition-colors duration-300 active:border-[#f2c063]"
      >
        再玩一次
      </button>
      <p className="mt-3 text-center text-[0.7rem] leading-relaxed text-[#4a6c9a]">
        排行榜只留你最好的那一次，重玩不會把自己擠掉。
      </p>
    </div>
  );
}
