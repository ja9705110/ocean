/**
 * 線上冷知識測驗的共用型別與計分（T1）。
 *
 * 跟既有的「海洋問答」是兩件不同的東西，所以分開做：
 *
 *   海洋問答  主持人按下一題、全場同時作答、分組計分、要先掃桌卡入座。
 *             它的節奏由台上那個人決定。
 *   冷知識測驗 任何人點連結就能玩、自己一題一題往下走、只要一個暱稱。
 *             它的節奏由玩的人自己決定。
 *
 * 硬把後者塞進前者會變成「一個沒有主持人的主持人模式」，
 * 每一支函式都要多一個 if。分開寫反而少。
 */

/** 固定四個選項：手機上一頁放得下，而且答題時不必捲動 */
export const TRIVIA_OPTION_COUNT = 4;

/** 沒有作答（時間到）時送出的選項編號 */
export const TRIVIA_NO_ANSWER = -1;

export const NICKNAME_MAX = 16;

// ============================================================
// 計分
// ============================================================

/**
 * 答對才有分，而且越快越高。
 *
 * 公式：base × (0.4 + 0.6 × 剩餘時間比例)
 *
 *   一按就答對   1000 分
 *   用掉一半時間  700 分
 *   快超時才答對  400 分
 *   答錯或沒答      0 分
 *
 * 為什麼下限是 0.4 而不是 0：
 * 想清楚才按的人不該跟完全沒答的人一樣。下限拉太低會變成
 * 「比誰手快」，冷知識就失去意義了；但沒有速度差又不好玩。
 * 四成到十成之間，快的人大概領先慢的人兩倍多，差得出來也追得回來。
 *
 * 這一份要跟資料庫的 trivia_award_points() 完全一致——
 * 伺服器才是算分的那一方，這裡只是讓手機上的「現在按值幾分」
 * 能即時跑。兩邊不一致的話，畫面寫 900、結算拿到 700，
 * 玩的人會覺得被坑。check:game 有一條專門比對這兩份。
 */
export const TRIVIA_FLOOR_RATIO = 0.4;

export function triviaPoints(
  basePoints: number,
  elapsedMs: number,
  limitMs: number,
  correct: boolean,
): number {
  if (!correct || limitMs <= 0) {
    return 0;
  }
  // 超時一律 0 分：留著畫面不答不該還有分數
  if (elapsedMs > limitMs) {
    return 0;
  }

  const used = Math.min(Math.max(elapsedMs, 0), limitMs);
  const left = 1 - used / limitMs;
  return Math.round(
    basePoints * (TRIVIA_FLOOR_RATIO + (1 - TRIVIA_FLOOR_RATIO) * left),
  );
}

// ============================================================
// 題目
// ============================================================

/** 送到手機上的題目。correctIndex 不在裡面——答完才由伺服器告訴你。 */
export interface TriviaQuestion {
  readonly ordinal: number;
  readonly total: number;
  readonly prompt: string;
  readonly options: readonly string[];
  readonly seconds: number;
  readonly points: number;
  /** 伺服器把這一題送出去的時間，倒數以它為準 */
  readonly servedAtMs: number;
  readonly serverMs: number;
}

/** 答完一題之後伺服器回來的東西 */
export interface TriviaOutcome {
  readonly correct: boolean;
  readonly correctIndex: number;
  readonly points: number;
  /** 答案後面的那段小知識，這才是「冷知識」的重點 */
  readonly explanation: string;
  readonly totalPoints: number;
  readonly isLast: boolean;
}

/** 後台在編的題目，含正解 */
export interface TriviaQuestionInput {
  readonly id: string | null;
  readonly prompt: string;
  readonly options: readonly string[];
  readonly correctIndex: number;
  readonly explanation: string;
  readonly seconds: number;
  readonly points: number;
}

export const NEW_TRIVIA_QUESTION: TriviaQuestionInput = {
  id: null,
  prompt: "",
  options: ["", "", "", ""],
  correctIndex: 0,
  explanation: "",
  seconds: 20,
  points: 1000,
};

/**
 * 組別成績的一列。
 *
 * 排名看的是 avgPoints 而不是 totalPoints：各組人數可能差一個人，
 * 比總分的話人多的那組先天就贏，玩的人一眼就會覺得不公平。
 */
export interface TriviaGroupRow {
  readonly rank: number;
  readonly groupNo: number;
  /** 這一組裡面答完的人數 */
  readonly memberCount: number;
  readonly totalPoints: number;
  readonly avgPoints: number;
  readonly correctCount: number;
}

export interface TriviaLeaderboardRow {
  readonly rank: number;
  readonly nickname: string;
  readonly totalPoints: number;
  readonly correctCount: number;
  readonly totalMs: number;
  /** 這一列是不是我自己 */
  readonly mine: boolean;
}
