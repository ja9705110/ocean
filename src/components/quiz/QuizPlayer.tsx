"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { CreatureMark } from "@/components/quiz/CreatureMark";
import { BuildWatch } from "@/components/common/BuildWatch";
import { PlayerRanking } from "@/components/quiz/PlayerRanking";
import { TableChat } from "@/components/quiz/TableChat";
import { subscribeQuizSession } from "@/lib/quiz/realtime";
import {
  claimCaptain,
  getQuizPlayState,
  getSessionTheme,
  submitQuizAnswer,
} from "@/lib/quiz/api";
import { paletteVars, quizTheme } from "@/lib/quiz/themes";
import type { QuizTheme } from "@/lib/quiz/themes";

import { ANSWER_GRACE_MS, timeline } from "@/lib/quiz/types";
import type { QuizMode, QuizPlayState } from "@/lib/quiz/types";
import { getServerClock } from "@/lib/game/clock";
import { hapticCountdown, hapticStroke } from "@/lib/game/haptics";

/**
 * 問答的手機端（Q0）。
 *
 * 題目與選項文字手機上也有。Kahoot 的原版刻意只給顏色形狀、逼人抬頭，
 * 但現場會有長輩、坐後排、視力不好的人——把他們排除在遊戲外，
 * 省下的那點「儀式感」完全不值得。
 *
 * 輪詢節奏是刻意設計的：階段轉換（讀題→作答→時間到）手機自己從
 * started_at 推算，不必問伺服器。真正需要問的只有「換題了沒」與
 * 「公布了沒」，因此作答視窗中間那段完全不打伺服器——
 * 那正是三百支手機同時最忙的時候。
 */

/** 待機與公布後的輪詢間隔 */
const IDLE_POLL_MS = 2500;
/** 作答視窗結束後，等公布答案的輪詢間隔 */
const WAIT_POLL_MS = 1500;

interface QuizPlayerProps {
  readonly sessionId: string;
  readonly deviceToken: string;
  readonly teamName: string;
  readonly teamColor: string;
}

export function QuizPlayer({
  sessionId,
  deviceToken,
  teamName,
  teamColor,
}: QuizPlayerProps) {
  const [state, setState] = useState<QuizPlayState | null>(null);
  /** 已經送出、還在等伺服器回聲的那一組答案 */
  const [pending, setPending] = useState<readonly number[] | null>(null);
  /** 複選題勾起來但還沒按送出的 */
  const [draft, setDraft] = useState<readonly number[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [claiming, setClaiming] = useState(false);
  const [tick, setTick] = useState(0);

  // 全站共用的對時時鐘。用 useState 惰性取得而不是 useRef，
  // 是因為算剩餘秒數要在 render 裡讀它。
  const [clock] = useState(() => getServerClock());
  // 主題在一場遊戲中不會變，掛載時查一次就好
  const [theme, setTheme] = useState<QuizTheme>(() => quizTheme(null));

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      const found = await getSessionTheme(sessionId).catch(() => null);
      if (!cancelled && found) {
        setTheme(found);
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, [sessionId]);
  const lastCountdownRef = useRef(-1);

  useEffect(() => {
    void clock.sync().catch(() => undefined);
  }, [clock]);

  const refresh = useCallback(async () => {
    const next = await getQuizPlayState(sessionId, deviceToken);
    if (next) {
      setState(next);
    }
  }, [sessionId, deviceToken]);

  // 換題就清掉本機的暫存選擇
  const questionId = state?.questionId ?? null;
  useEffect(() => {
    let cancelled = false;
    const reset = async () => {
      await Promise.resolve();
      if (!cancelled) {
        setPending(null);
        setError(null);
        /*
          複選題勾到一半的也要清掉。不清的話，上一題勾的格子會
          留在下一題上，而且在「看題目」那幾秒就已經亮著——
          看起來像系統幫你選好了。
        */
        setDraft([]);
      }
    };
    void reset();
    return () => {
      cancelled = true;
    };
  }, [questionId]);

  // 畫面每秒重算一次剩餘時間；階段轉換不需要問伺服器
  useEffect(() => {
    const timer = setInterval(() => setTick((n) => n + 1), 250);
    return () => clearInterval(timer);
  }, []);

  // 最新狀態放進 ref 給輪詢迴圈讀。
  // 若把 state 放進下面那個 effect 的相依陣列，每收到一次回應就會重建
  // 迴圈並立刻再打一次，變成無限迴圈。
  const stateRef = useRef<QuizPlayState | null>(null);
  useEffect(() => {
    stateRef.current = state;
  });

  // 輪詢：作答視窗進行中完全不打伺服器
  useEffect(() => {
    let cancelled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;

    const loop = (delay: number) => {
      timer = setTimeout(() => {
        if (cancelled) {
          return;
        }
        if (document.visibilityState === "visible") {
          void refresh().catch(() => undefined);
        }
        loop(nextPollDelay(stateRef.current, clock.now()));
      }, delay);
    };

    // 第一次也走同一條路，避免在 effect 內同步觸發狀態更新
    loop(0);
    return () => {
      cancelled = true;
      if (timer !== null) {
        clearTimeout(timer);
      }
    };
  }, [refresh, clock]);

  /*
    換題與跳階段直接推過來（C23）。

    輪詢那一段是刻意設計的——作答視窗中間完全不打伺服器，因為階段
    轉換手機自己從 started_at 算得出來。問題出在「主持人按下一題」
    那一刻：手機正睡在作答視窗裡，最慢要等整個作答時間跑完才醒來，
    現場看起來就是這支手機卡住了。

    廣播補的就是那一刻。收到就立刻重拉一次，內容還是自己去拉——
    這樣不會有人從廣播裡讀到還不該看見的正解。輪詢留著當保險，
    WebSocket 斷了照樣玩得下去，只是慢一點。
  */
  useEffect(() => {
    return subscribeQuizSession(sessionId, {
      onChanged: () => {
        void refresh().catch(() => undefined);
      },
      onSubscribed: () => {
        void refresh().catch(() => undefined);
      },
    });
  }, [sessionId, refresh]);

  /*
    已經作答的那一組。伺服器回來的優先，還沒回來就用本地剛送出的，
    都沒有就是 null（還沒答）。
  */
  const answered: readonly number[] | null =
    state && state.myChoices.length > 0 ? state.myChoices : pending;
  const phase = timeline(
    clock.now(),
    state?.startedAtMs ?? null,
    state?.prepSeconds ?? 5,
    state?.answerSeconds ?? 20,
  );

  // 讀題倒數的最後三秒給一下震動，低頭的人也知道要準備了
  useEffect(() => {
    if (
      phase.stage === "prep" &&
      phase.secondsLeft <= 3 &&
      phase.secondsLeft > 0
    ) {
      if (lastCountdownRef.current !== phase.secondsLeft) {
        lastCountdownRef.current = phase.secondsLeft;
        hapticCountdown(false);
      }
    }
  }, [phase.stage, phase.secondsLeft]);

  const claim = useCallback(async () => {
    setClaiming(true);
    setError(null);
    try {
      await claimCaptain(sessionId, deviceToken);
      await refresh();
    } catch (claimError) {
      setError(
        claimError instanceof Error ? claimError.message : String(claimError),
      );
    } finally {
      setClaiming(false);
    }
  }, [sessionId, deviceToken, refresh]);

  const choose = useCallback(
    async (choices: readonly number[]) => {
      if (!state?.questionId || answered !== null || choices.length === 0) {
        return;
      }
      setPending(choices);
      setError(null);
      hapticStroke(1);
      try {
        await submitQuizAnswer(state.questionId, deviceToken, choices);
      } catch (submitError) {
        setPending(null);
        setError(
          submitError instanceof Error
            ? submitError.message
            : String(submitError),
        );
      }
    },
    [state, answered, deviceToken],
  );

  /** 複選題：勾選／取消。單選題點下去就直接送出，不會走到這裡 */
  const toggle = useCallback((index: number) => {
    setDraft((current) =>
      current.includes(index)
        ? current.filter((i) => i !== index)
        : [...current, index].sort((a, b) => a - b),
    );
  }, []);

  // 隊長代表賽時只有隊長按得動。伺服器端也會擋，這裡只是不要給錯的期待。
  const mayAnswer = state?.mode !== "captain" || state.iAmCaptain;
  const open =
    phase.stage === "answer" && state?.phase !== "reveal" && mayAnswer;
  const revealed = state?.phase === "reveal" || state?.phase === "scoreboard";
  void tick;

  return (
    <main
      style={paletteVars(theme.palette)}
      /*
        h-dvh 而不是 min-h-dvh，而且整層 overflow-hidden（C24）。

        min-h-dvh 的意思是「至少一個視窗高，內容更多就長更高」——
        於是聊天訊息一多，整頁就跟著變長，使用者要捲整個網頁才看得到
        輸入框，選項也跟著被推上去。手機跟電腦都一樣。

        改成固定一個視窗高之後，能捲的只剩訊息那一段：
        上面的選項不動、下面的輸入框永遠貼在畫面最底部。

        dvh 而不是 vh：手機鍵盤跳出來時 dvh 會跟著縮，
        vh 不會——用 vh 的話輸入框會被鍵盤蓋住。
      */
      className="flex h-dvh justify-center bg-[var(--q-bg)] text-[var(--q-text)]"
    >
      {/*
        用筆電開的時候夾在中間一欄。整片攤到 1280px 寬，訊息會變成
        一行一句橫跨整個螢幕，四顆貼圖也各自拉成一條長方形——
        這是給手機用的版面，寬度就照手機給。
      */}
      {/*
        改版之後自己重整（C43）。作答中不動——
        那一下重整等於把人踢出這一題。
      */}
      <BuildWatch
        safe={
          state === null ||
          state.phase === "idle" ||
          state.phase === "scoreboard"
        }
      />
      <div className="flex h-full w-full max-w-md flex-col overflow-hidden">
        {/* 抬頭：隊伍與累計分數 */}
        <header className="flex shrink-0 items-center justify-between px-5 pt-4 text-sm">
          <span className="flex items-center gap-2">
            <span
              className="size-2.5 rounded-full"
              style={{ backgroundColor: teamColor }}
            />
            {teamName}
          </span>
          <span className="flex items-center gap-3">
            <span className="tabular-nums text-[var(--q-text-soft)]">
              {state?.myTotal ?? 0} 分
            </span>
          </span>
        </header>

        {/*
        公布分數這一段，手機上的主角就是排行榜，不是題目。

        上一版把它接在選項底下，但選項那一格是 flex-1——它會把剩下的
        空間全部吃掉，排行榜整塊被推到畫面外，要往下捲才看得到。
        手機上沒有人會想到要捲。所以這裡直接換掉整頁，跟大螢幕一致。
      */}
        {/*
        頒獎中（C37）。主角在大螢幕上，手機這邊要做的是
        「叫大家抬頭」，順便讓沒被念到名字的人看得到自己排第幾——
        那正是這一刻最多人想知道的事。
      */}
        {state?.phase === "awards" ? (
          <div className="flex min-h-0 flex-1 flex-col">
            <section className="shrink-0 px-5 pt-6 pb-2 text-center">
              <p className="text-xl font-medium text-[var(--q-text)]">頒獎中</p>
              <p className="mt-1 text-sm text-[var(--q-text-soft)]">
                抬頭看大螢幕
              </p>
            </section>
            <PlayerRanking
              sessionId={sessionId}
              mode={state.mode}
              teamName={teamName}
              teamColor={teamColor}
              myTotal={state.myTotal}
            />
          </div>
        ) : state !== null &&
          state.phase === "scoreboard" &&
          state.questionId !== null ? (
          <PlayerRanking
            sessionId={sessionId}
            mode={state.mode}
            teamName={teamName}
            teamColor={teamColor}
            myTotal={state.myTotal}
          />
        ) : state === null || state.phase === "idle" || !state.questionId ? (
          <Waiting
            theme={theme}
            mode={state?.mode ?? "captain"}
            iAmCaptain={state?.iAmCaptain ?? false}
            captainName={state?.captainName ?? null}
            claiming={claiming}
            onClaim={() => void claim()}
          />
        ) : (
          <>
            {/*
            題目要不要出現在手機上，由後台那個勾選框決定（C26）。

            預設是不出現：題目只在大螢幕，手機是「動作」的地方。
            兩邊都放的話，全場會低頭盯著自己的手機讀題，
            那個共同抬頭看同一面牆的時刻就沒有了。

            但看不清楚大螢幕的人確實存在，所以留了開關。
            關掉時後端根本不送題目文字，這裡也就沒有東西可以顯示。
          */}
            <section className="flex shrink-0 items-baseline justify-between px-5 pt-3">
              <p className="text-xs tracking-widest text-[var(--q-text-soft)]">
                第 {state.questionNo} 題 ／ 共 {state.questionTotal} 題
              </p>
              {state.showPrompt ? null : (
                <p className="text-xs text-[var(--q-text-soft)]">
                  題目看大螢幕
                </p>
              )}
            </section>

            {state.showPrompt && state.prompt ? (
              <section className="shrink-0 px-5 pt-2">
                <h1 className="text-lg leading-snug font-medium text-[var(--q-text)]">
                  {state.prompt}
                </h1>
                {state.imageUrl ? (
                  // eslint-disable-next-line @next/next/no-img-element
                  <img
                    src={state.imageUrl}
                    alt=""
                    className="mt-2 max-h-[18vh] w-full rounded-xl object-contain"
                  />
                ) : null}
              </section>
            ) : null}

            <div className="shrink-0 px-5 pt-2">
              <TimerBar
                stage={phase.stage}
                secondsLeft={phase.secondsLeft}
                progress={phase.progress}
                answered={answered !== null}
              />
            </div>

            {error ? (
              <p className="shrink-0 px-5 pt-3 text-sm text-[#c2410c]">
                {error}
              </p>
            ) : null}

            {/*
            選項只給按得下去的人（C23）。

            隊長代表賽裡，九個人看著四顆自己按不動的按鈕沒有意義——
            那只會讓人一直去戳它。他們該做的事是討論，所以整片畫面
            都讓給聊天室；桌長則是上半選項、下半聊天室，
            一邊看大家的意見一邊按。

            team／individual 模式裡人人都能按，那就人人都有選項。
          */}
            {!state.showOptions ? (
              /*
              主持人把選項關掉了（C26）。這時候手機上沒有任何按鈕，
              整場就只剩下大螢幕與討論——那是主持人刻意選的玩法，
              所以這裡講清楚是「關掉了」，不是壞了。
            */
              <div className="mx-5 mt-3 shrink-0 rounded-xl bg-[var(--q-surface)] px-4 py-3 text-sm text-[var(--q-text-soft)]">
                這一輪不在手機上作答，請看大螢幕。
              </div>
            ) : !mayAnswer ? (
              <div className="mx-5 mt-3 shrink-0 rounded-xl bg-[var(--q-surface)] px-4 py-3 text-sm text-[var(--q-text-soft)]">
                {state.captainName
                  ? `這一桌由 ${state.captainName} 代表作答。在下面跟他說你想選哪一個。`
                  : "這一桌還沒有桌長。先在下面討論，推一個人出來按。"}
              </div>
            ) : phase.stage === "prep" ? (
              /*
              讀題時不給選項（C22）。那幾秒是要大家看大螢幕上的題目，
              選項一起出現就會變成邊讀邊猜，而且會有人手指懸在按鈕上
              完全沒在讀題。
            */
              <div className="flex shrink-0 flex-col items-center justify-center px-8 py-6">
                <span className="text-6xl leading-none font-semibold text-[var(--q-accent)] tabular-nums">
                  {phase.secondsLeft}
                </span>
                <span className="mt-3 text-center text-sm leading-relaxed text-[var(--q-text-soft)]">
                  先看大螢幕上的題目
                  <br />
                  倒數結束才會出現選項
                </span>
              </div>
            ) : (
              <div className="grid shrink-0 grid-cols-2 gap-2.5 px-4 pt-3 pb-2">
                {theme.options.map((option, index) => {
                  const text = state.options?.[index] ?? "";
                  // 送出之前看 draft，送出之後看 answered
                  const chosen =
                    answered !== null
                      ? answered.includes(index)
                      : draft.includes(index);
                  const isCorrect =
                    revealed &&
                    (state.correctIndexes?.includes(index) ?? false);
                  const isWrong = revealed && chosen && !isCorrect;

                  return (
                    <button
                      key={option.creatureKey}
                      type="button"
                      disabled={!open || answered !== null}
                      onClick={() =>
                        state.multi ? toggle(index) : void choose([index])
                      }
                      className={[
                        "flex flex-col items-center justify-center gap-1.5 rounded-2xl border-2 px-3 py-2.5 text-center transition-all duration-200",
                        // 公布之後：正確的放大、選錯的變灰，其餘淡出
                        isCorrect
                          ? "scale-[1.03] border-current shadow-lg"
                          : isWrong
                            ? // 自己選錯的那一張留著邊框、不打灰：
                              // 公布之後他要找的就是「我按了哪一個」
                              "border-current opacity-90"
                            : revealed
                              ? "border-transparent opacity-30 grayscale"
                              : chosen
                                ? "scale-[1.03] border-current shadow-lg"
                                : open
                                  ? "border-transparent active:scale-95"
                                  : "border-transparent opacity-45",
                      ].join(" ")}
                      style={{
                        color: option.color,
                        backgroundColor: option.surface,
                      }}
                    >
                      <CreatureMark
                        creatureKey={option.creatureKey}
                        size={46}
                        color={option.color}
                      />
                      <span className="text-sm leading-tight font-medium text-[var(--q-text)]">
                        {text}
                      </span>
                      {/*
                    正解與「你選的」是兩件事，要分開標，而且可以同時出現。
                    只標正解的話，答錯的人看不出自己按了哪一個——
                    公布之後最想確認的偏偏就是這件事。
                  */}
                      {revealed && (isCorrect || chosen) ? (
                        <span className="text-xs leading-tight font-medium">
                          {isCorrect ? "正確答案" : null}
                          {isCorrect && chosen ? " ・ " : null}
                          {chosen ? "你選的" : null}
                          {/* 複選題要看得出自己漏了哪一個 */}
                          {isCorrect && !chosen && state.multi
                            ? " ・ 沒選到"
                            : null}
                        </span>
                      ) : null}
                    </button>
                  );
                })}
              </div>
            )}

            {/*
            複選題的送出鍵。單選題沒有這一顆——點下去就送出，
            維持原本「一下就過」的節奏。
          */}
            {state.multi && open && answered === null ? (
              <div className="shrink-0 px-4 pb-1">
                <button
                  type="button"
                  disabled={draft.length === 0}
                  onClick={() => void choose(draft)}
                  className="w-full rounded-xl border-2 border-current bg-[var(--q-accent)] py-3 text-base font-semibold text-[var(--q-bg)] transition-opacity duration-200 disabled:opacity-30"
                >
                  送出（已選 {draft.length} 個）
                </button>
              </div>
            ) : null}

            <footer className="shrink-0 px-5 pt-1 pb-2 text-center text-sm leading-snug">
              {revealed ? (
                <RevealNote
                  myPoints={state.myPoints}
                  answered={answered !== null}
                  correct={
                    answered !== null &&
                    state.correctIndexes !== null &&
                    answered.length === state.correctIndexes.length &&
                    answered.every((i) => state.correctIndexes?.includes(i))
                  }
                  myAnswer={labelOf(answered, state.options)}
                  correctAnswer={labelOf(state.correctIndexes, state.options)}
                />
              ) : answered !== null ? (
                <span className="text-[var(--q-text-soft)]">
                  已送出「{labelOf(answered, state.options)}」，等大家答完
                </span>
              ) : state.mode === "captain" && !state.iAmCaptain ? (
                <span className="text-[var(--q-bg)]0">等隊長按下答案</span>
              ) : open ? (
                <span className="text-[var(--q-text-soft)]">
                  {state.multi
                    ? `選 ${state.correctTotal} 個 —— 選錯會抵銷選對的`
                    : "選一個 —— 越快答對分數越高"}
                </span>
              ) : phase.stage === "prep" ? (
                <span className="text-[var(--q-text-soft)]">
                  先看題目，時間到才能按
                </span>
              ) : (
                <span className="text-[var(--q-bg)]0">時間到了</span>
              )}
            </footer>

            {/*
            下半部是聊天室，可以由主持人關掉（C26）。

            關掉時整個元件不掛上去——不是藏起來。掛著等於那 280 支手機
            還在各自訂閱與輪詢自己那一桌，關了卻沒省到，等於白花。
          */}
            {state.showChat ? (
              <TableChat
                sessionId={sessionId}
                deviceToken={deviceToken}
                theme={theme}
              />
            ) : (
              <div className="min-h-0 flex-1" />
            )}
          </>
        )}
      </div>
    </main>
  );
}

interface WaitingProps {
  readonly theme: QuizTheme;
  readonly mode: QuizMode;
  readonly iAmCaptain: boolean;
  readonly captainName: string | null;
  readonly claiming: boolean;
  readonly onClaim: () => void;
}

/**
 * 把一組選項編號變成看得懂的字。
 *
 * 複選題會有兩個答案，所以不能只取 options[index]——
 * 公布時寫「正確答案是 海龜」而實際上有兩個，會被當成系統錯了。
 */
function labelOf(
  indexes: readonly number[] | null,
  options: readonly string[] | null,
): string | null {
  if (indexes === null || indexes.length === 0) {
    return null;
  }
  const names = indexes
    .map((i) => options?.[i] ?? "")
    .filter((name) => name !== "");
  return names.length === 0 ? null : names.join("、");
}

function Waiting({
  theme,
  mode,
  iAmCaptain,
  captainName,
  claiming,
  onClaim,
}: WaitingProps) {
  return (
    <div className="flex min-h-0 flex-1 flex-col items-center justify-center overflow-y-auto px-8 text-center">
      <div className="flex gap-3">
        {theme.options.map((option) => (
          <CreatureMark
            key={option.creatureKey}
            creatureKey={option.creatureKey}
            size={44}
            color={option.color}
          />
        ))}
      </div>
      <p className="mt-8 text-lg text-[var(--q-text)]">等主持人出題</p>
      <p className="mt-3 text-sm leading-relaxed text-[var(--q-text-soft)]">
        題目會同時出現在大螢幕和這裡。
        <br />
        每一題都是這四個圖案，位置固定不會變。
      </p>

      {/* 隊長要在開始前推派好，題目出來才搶就來不及了 */}
      {mode === "captain" ? (
        <div className="mt-8 w-full max-w-xs">
          {iAmCaptain ? (
            <p className="rounded-xl bg-[var(--q-surface)] px-4 py-3 text-sm text-[var(--q-text-soft)]">
              你是這一桌的隊長，等一下由你按答案
            </p>
          ) : captainName ? (
            <p className="rounded-xl bg-[var(--q-surface)] px-4 py-3 text-sm text-[var(--q-text-soft)]">
              這一桌由 {captainName} 代表作答
            </p>
          ) : (
            <>
              <button
                type="button"
                disabled={claiming}
                onClick={onClaim}
                className="w-full rounded-xl bg-[var(--q-text-soft)] py-3.5 text-base font-medium text-white disabled:opacity-40"
              >
                {claiming ? "推派中" : "我當這桌的隊長"}
              </button>
              <p className="mt-3 text-xs leading-relaxed text-[var(--q-bg)]0">
                這一場由每桌一位隊長代表按答案。
                <br />
                先按的人就是隊長，桌上先講好再按。
              </p>
            </>
          )}
        </div>
      ) : null}
    </div>
  );
}

interface TimerBarProps {
  readonly stage: "prep" | "answer" | "closed";
  readonly secondsLeft: number;
  readonly progress: number;
  readonly answered: boolean;
}

function TimerBar({ stage, secondsLeft, progress, answered }: TimerBarProps) {
  const label =
    stage === "prep"
      ? `${secondsLeft} 秒後開放作答`
      : stage === "answer"
        ? answered
          ? "已作答"
          : `剩 ${secondsLeft} 秒`
        : "時間到";

  return (
    <div>
      <div className="flex items-baseline justify-between text-sm text-[var(--q-text-soft)]">
        <span>{label}</span>
        {stage === "answer" && !answered ? (
          <span className="text-2xl font-medium text-[var(--q-text-soft)] tabular-nums">
            {secondsLeft}
          </span>
        ) : null}
      </div>
      <div className="mt-2 h-2 overflow-hidden rounded-full bg-[var(--q-line)]">
        <div
          className={
            stage === "prep"
              ? "h-full rounded-full bg-[var(--q-accent)] transition-[width] duration-200 ease-linear"
              : "h-full rounded-full bg-[var(--q-text-soft)] transition-[width] duration-200 ease-linear"
          }
          style={{
            width: `${Math.round((1 - Math.min(Math.max(progress, 0), 1)) * 100)}%`,
          }}
        />
      </div>
    </div>
  );
}

/**
 * 公布之後手機上的那一行。
 *
 * 答錯的時候一定要把兩個答案都寫出來——正解是什麼、自己按了什麼。
 * 選項卡上有顏色標示，但那要對照四張卡才看得懂；
 * 一行字直接講完，坐在後排低頭看手機的人一眼就知道。
 */
function RevealNote({
  myPoints,
  answered,
  correct,
  myAnswer,
  correctAnswer,
}: {
  readonly myPoints: number | null;
  readonly answered: boolean;
  readonly correct: boolean;
  readonly myAnswer: string | null;
  readonly correctAnswer: string | null;
}) {
  if (!answered) {
    return (
      <span className="text-[var(--q-text-soft)]">
        這題沒有作答
        {correctAnswer ? `，正解是「${correctAnswer}」` : ""}
      </span>
    );
  }
  if (correct) {
    return (
      <span className="font-medium text-[#1f9d5c]">
        答對了，這題 +{myPoints ?? 0} 分
      </span>
    );
  }
  return (
    <span className="text-[var(--q-text-soft)]">
      {myAnswer ? `你選了「${myAnswer}」，` : ""}
      {correctAnswer ? `正解是「${correctAnswer}」` : "這題答錯了"}
      <br />
      下一題追回來
    </span>
  );
}

/**
 * 下一次該隔多久問伺服器。
 *
 * 作答視窗進行中不必問——階段自己算得出來，題目也不會換。
 * 那段時間正是全場手機最忙的時候，省下的是最貴的那幾秒。
 */
function nextPollDelay(state: QuizPlayState | null, nowMs: number): number {
  if (!state || state.startedAtMs === null || !state.questionId) {
    return IDLE_POLL_MS;
  }

  const at = timeline(
    nowMs,
    state.startedAtMs,
    state.prepSeconds,
    state.answerSeconds,
  );

  if (at.stage === "answer") {
    // 睡到作答結束、再加上寬限期才醒來，中間完全不打伺服器。
    // 那正是全場手機最忙的時候，也是最不需要問伺服器的時候。
    return Math.max(600, at.secondsLeft * 1000 + ANSWER_GRACE_MS);
  }
  if (at.stage === "prep") {
    return Math.max(600, at.secondsLeft * 1000);
  }
  // 作答結束了。公布是自動的，這段要問得勤一點，不然正解會慢半拍才出現
  return state.phase === "reveal" || state.phase === "scoreboard"
    ? IDLE_POLL_MS
    : WAIT_POLL_MS;
}
