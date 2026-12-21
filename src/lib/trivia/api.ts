"use client";

import { getSupabaseBrowserClient } from "@/lib/supabase/client";
import {
  DEFAULT_TRIVIA_CONFIG,
  parseTriviaConfig,
  toEndingJson,
  type TriviaConfig,
} from "@/lib/trivia/ending";
import type {
  TriviaGroupRow,
  TriviaLeaderboardRow,
  TriviaOutcome,
  TriviaQuestion,
  TriviaQuestionInput,
} from "@/lib/trivia/types";

/**
 * 線上冷知識測驗的資料存取（T1）。
 *
 * 這一套不認識活動、不認識活動代碼——它是一個獨立的平台，
 * 網址就是 /trivia。slug 預設是 'main'，整個專案只有一份測驗；
 * 留著這個參數只是為了以後想同時辦第二份時不必改介面。
 */

export const DEFAULT_SLUG = "main";

function translateRpcError(message: string): string {
  if (
    message.includes("schema cache") ||
    message.includes("Could not find the function") ||
    message.includes("does not exist")
  ) {
    return "這個資料庫還沒安裝測驗功能。請到 Supabase 的 SQL Editor 執行 setup_trivia.sql（貼上後按 Ctrl/Cmd + A 全選再 Run），完成後重新整理這一頁。";
  }
  if (message.includes("TRIVIA_CLOSED")) {
    return "這場測驗已經結束了。";
  }
  if (message.includes("NO_QUESTIONS")) {
    return "這場測驗還沒有題目。";
  }
  if (message.includes("NICKNAME_REQUIRED")) {
    return "請先輸入一個暱稱。";
  }
  if (message.includes("QUIZ_NOT_FOUND")) {
    return "找不到這場測驗。";
  }
  if (message.includes("NOT_QUIZ_OWNER")) {
    return "這份測驗不是你建立的，所以改不了。";
  }
  if (message.includes("NOT_SIGNED_IN")) {
    return "請先登入。";
  }
  if (message.includes("SLUG_TAKEN")) {
    return "這個網址名稱已經有人用了,換一個。";
  }
  if (message.includes("BAD_SLUG")) {
    return "網址名稱只能用小寫英文、數字與連字號,至少三個字,而且不能用 host、admin 這類保留字。";
  }
  if (message.includes("TOO_MANY_QUIZZES")) {
    return "一個帳號最多 20 個遊戲間。刪掉用不到的再建新的。";
  }
  if (message.includes("RUN_NOT_FOUND")) {
    return "這一輪已經失效了，請重新開始。";
  }
  return message;
}

function toNumber(value: unknown, fallback = 0): number {
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : fallback;
}

// ============================================================
// 開場
// ============================================================

export interface TriviaIntro {
  readonly quizId: string;
  readonly config: TriviaConfig;
  readonly questionTotal: number;
  readonly playerCount: number;
}

export async function getTriviaIntro(
  slug: string = DEFAULT_SLUG,
): Promise<TriviaIntro | null> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("get_trivia_intro", {
    p_slug: slug,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      quiz_id: string;
      title: string;
      intro: string;
      bgm_url: string;
      is_open: boolean;
      ending: unknown;
      question_total: number | string;
      player_count: number | string;
      group_mode: string;
      group_value: number | string;
    }[]
  )[0];

  if (!row) {
    return null;
  }

  return {
    quizId: row.quiz_id,
    config: parseTriviaConfig({
      title: row.title,
      intro: row.intro,
      bgmUrl: row.bgm_url,
      isOpen: row.is_open,
      groupMode: row.group_mode,
      groupValue: toNumber(row.group_value),
      ending: row.ending,
    }),
    questionTotal: toNumber(row.question_total),
    playerCount: toNumber(row.player_count),
  };
}

// ============================================================
// 玩
// ============================================================

export async function startTriviaRun(
  slug: string,
  deviceToken: string,
  nickname: string,
): Promise<{
  readonly runId: string;
  readonly questionTotal: number;
  /** 沒分組時是 null */
  readonly groupNo: number | null;
}> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("start_trivia_run", {
    p_slug: slug,
    p_device_token: deviceToken,
    p_nickname: nickname,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      run_id: string;
      question_total: number;
      group_no: number | string | null;
    }[]
  )[0];
  if (!row) {
    throw new Error("開始失敗，請再試一次。");
  }
  return {
    runId: row.run_id,
    questionTotal: toNumber(row.question_total),
    groupNo: row.group_no === null ? null : toNumber(row.group_no),
  };
}

/**
 * 拿下一題。全部答完時回 null。
 *
 * 回傳值裡沒有正解——那是伺服器在答完之後才會給的東西。
 */
export async function nextTriviaQuestion(
  runId: string,
  deviceToken: string,
): Promise<TriviaQuestion | null> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("trivia_next_question", {
    p_run_id: runId,
    p_device_token: deviceToken,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      ordinal: number;
      total: number;
      prompt: string;
      options: string[];
      seconds: number;
      points: number;
      served_at_ms: number | string;
      server_ms: number | string;
      multi: boolean | null;
      correct_total: number | string | null;
    }[]
  )[0];

  if (!row) {
    return null;
  }

  return {
    ordinal: toNumber(row.ordinal),
    total: toNumber(row.total),
    prompt: row.prompt,
    options: row.options,
    seconds: toNumber(row.seconds, 20),
    points: toNumber(row.points, 1000),
    servedAtMs: toNumber(row.served_at_ms),
    serverMs: toNumber(row.server_ms),
    multi: row.multi === true,
    correctTotal: toNumber(row.correct_total, 1),
  };
}

/**
 * 送出這一題的答案。
 *
 * 單選題送一個元素的陣列，複選題送勾起來的那幾個，
 * 沒作答（時間到）送空陣列。計分與正解一律由伺服器決定。
 */
export async function submitTriviaAnswer(
  runId: string,
  deviceToken: string,
  choiceIndexes: readonly number[],
): Promise<TriviaOutcome> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("submit_trivia_answer", {
    p_run_id: runId,
    p_device_token: deviceToken,
    p_choice_indexes: [...choiceIndexes],
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      is_correct: boolean;
      correct_indexes: number[] | null;
      hit_count: number | string | null;
      correct_total: number | string | null;
      points: number;
      explanation: string;
      total_points: number;
      is_last: boolean;
    }[]
  )[0];

  if (!row) {
    throw new Error("這一題送不出去，請再試一次。");
  }

  const correctIndexes = row.correct_indexes ?? [];

  return {
    correct: row.is_correct,
    correctIndexes,
    hitCount: toNumber(row.hit_count),
    correctTotal: toNumber(row.correct_total, correctIndexes.length),
    points: toNumber(row.points),
    explanation: row.explanation ?? "",
    totalPoints: toNumber(row.total_points),
    isLast: row.is_last,
  };
}

// ============================================================
// 排行榜
// ============================================================

export async function getTriviaLeaderboard(
  slug: string,
  deviceToken: string | null,
  limit = 20,
): Promise<TriviaLeaderboardRow[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("trivia_leaderboard", {
    p_slug: slug,
    p_limit: limit,
    p_device_token: deviceToken,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  return (
    (data ?? []) as {
      rank: number;
      nickname: string;
      total_points: number;
      correct_count: number;
      total_ms: number | string;
      mine: boolean;
    }[]
  ).map((row) => ({
    rank: toNumber(row.rank),
    nickname: row.nickname,
    totalPoints: toNumber(row.total_points),
    correctCount: toNumber(row.correct_count),
    totalMs: toNumber(row.total_ms),
    mine: row.mine === true,
  }));
}

/** 組別成績。沒開分組的話這一支一定是空的 */
export async function getTriviaGroupLeaderboard(
  slug: string,
  limit = 20,
): Promise<TriviaGroupRow[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("trivia_group_leaderboard", {
    p_slug: slug,
    p_limit: limit,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  return (
    (data ?? []) as {
      rank: number;
      group_no: number;
      member_count: number;
      total_points: number;
      avg_points: number;
      correct_count: number;
    }[]
  ).map((row) => ({
    rank: toNumber(row.rank),
    groupNo: toNumber(row.group_no),
    memberCount: toNumber(row.member_count),
    totalPoints: toNumber(row.total_points),
    avgPoints: toNumber(row.avg_points),
    correctCount: toNumber(row.correct_count),
  }));
}

export interface TriviaStanding {
  readonly rank: number;
  readonly playerCount: number;
  readonly totalPoints: number;
  readonly correctCount: number;
  readonly totalMs: number;
  readonly nickname: string;
}

export async function getTriviaStanding(
  runId: string,
  deviceToken: string,
): Promise<TriviaStanding | null> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("trivia_my_standing", {
    p_run_id: runId,
    p_device_token: deviceToken,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      rank: number;
      player_count: number;
      total_points: number;
      correct_count: number;
      total_ms: number | string;
      nickname: string;
    }[]
  )[0];

  if (!row) {
    return null;
  }

  return {
    rank: toNumber(row.rank),
    playerCount: toNumber(row.player_count),
    totalPoints: toNumber(row.total_points),
    correctCount: toNumber(row.correct_count),
    totalMs: toNumber(row.total_ms),
    nickname: row.nickname,
  };
}

// ============================================================
// 後台
// ============================================================

export interface TriviaQuiz {
  readonly id: string;
  readonly slug: string;
  readonly config: TriviaConfig;
}

/** 後台清單上的一列 */
export interface TriviaQuizSummary {
  readonly id: string;
  readonly slug: string;
  readonly title: string;
  readonly isOpen: boolean;
  readonly questionTotal: number;
  readonly playerCount: number;
  readonly createdAt: string;
}

/** 我建立的那幾間,最新的排前面 */
export async function listMyTriviaQuizzes(): Promise<TriviaQuizSummary[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("list_my_trivia_quizzes");

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  return (
    (data ?? []) as {
      id: string;
      slug: string;
      title: string;
      is_open: boolean;
      question_total: number | string;
      player_count: number | string;
      created_at: string;
    }[]
  ).map((row) => ({
    id: row.id,
    slug: row.slug,
    title: row.title,
    isOpen: row.is_open,
    questionTotal: toNumber(row.question_total),
    playerCount: toNumber(row.player_count),
    createdAt: row.created_at,
  }));
}

/**
 * 建立一間新的遊戲間。
 *
 * slug 就是網址上那一段,主持人自己取。取好之後整個網址就固定了,
 * 所以建立的當下要讓他看清楚自己打了什麼。
 */
export async function createTriviaQuiz(
  slug: string,
  title: string,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("create_trivia_quiz", {
    p_slug: slug,
    p_title: title,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }
}

export async function deleteTriviaQuiz(
  quizId: string,
  confirmSlug: string,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("delete_trivia_quiz", {
    p_quiz_id: quizId,
    p_confirm: confirmSlug,
  });

  if (error) {
    if (error.message.includes("NAME_MISMATCH")) {
      throw new Error("網址名稱不符,沒有刪除任何東西。");
    }
    throw new Error(translateRpcError(error.message));
  }
}

/** 打開其中一間來編輯。不是自己的會拿到 null */
export async function getTriviaQuiz(slug: string): Promise<TriviaQuiz | null> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("get_trivia_quiz", {
    p_slug: slug,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = (
    (data ?? []) as {
      id: string;
      slug: string;
      title: string;
      intro: string;
      bgm_url: string;
      is_open: boolean;
      ending: unknown;
      group_mode: string;
      group_value: number | string;
    }[]
  )[0];

  if (!row) {
    return null;
  }

  return {
    id: row.id,
    slug: row.slug,
    config: parseTriviaConfig({
      title: row.title,
      intro: row.intro,
      bgmUrl: row.bgm_url,
      isOpen: row.is_open,
      groupMode: row.group_mode,
      groupValue: toNumber(row.group_value),
      ending: row.ending,
    }),
  };
}

export async function saveTriviaQuiz(
  quizId: string,
  config: TriviaConfig,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("save_trivia_quiz", {
    p_quiz_id: quizId,
    p_title: config.title,
    p_intro: config.intro,
    p_bgm_url: config.bgmUrl,
    p_is_open: config.isOpen,
    p_ending: toEndingJson(config.ending),
    p_group_mode: config.groupMode,
    p_group_value: config.groupValue,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }
}

/**
 * 上傳照片或音檔。
 *
 * 測驗有自己的 bucket，不跟活動的素材混在一起——既有的 assets
 * bucket 政策是綁在 events 上的，而這一套不認識 events。
 */
export async function uploadTriviaAsset(
  quizId: string,
  file: File,
  kind: string,
): Promise<string> {
  const supabase = getSupabaseBrowserClient();
  const extension = file.name.split(".").pop()?.toLowerCase() ?? "bin";
  const path = `${quizId}/${kind}-${Date.now()}.${extension}`;

  const { error } = await supabase.storage
    .from("trivia")
    .upload(path, file, { upsert: true, contentType: file.type });

  if (error) {
    if (error.message.includes("Bucket not found")) {
      throw new Error(
        "找不到 trivia 這個儲存空間。請先到 Supabase 的 SQL Editor 執行 setup_trivia.sql。",
      );
    }
    if (error.message.includes("exceeded the maximum allowed size")) {
      throw new Error("檔案太大了，上限是 10MB。");
    }
    throw new Error(error.message);
  }

  const { data } = supabase.storage.from("trivia").getPublicUrl(path);
  return data.publicUrl;
}

// ============================================================
// 出題
// ============================================================

export interface TriviaQuestionRow extends TriviaQuestionInput {
  readonly id: string;
  readonly ordinal: number;
  readonly answerCount: number;
}

export async function listTriviaQuestions(
  quizId: string,
): Promise<TriviaQuestionRow[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("list_trivia_questions", {
    p_quiz_id: quizId,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  return (
    (data ?? []) as {
      id: string;
      ordinal: number;
      prompt: string;
      options: string[];
      correct_indexes: number[] | null;
      multi: boolean | null;
      explanation: string;
      seconds: number;
      points: number;
      answer_count: number | string;
    }[]
  ).map((row) => ({
    id: row.id,
    ordinal: row.ordinal,
    prompt: row.prompt,
    options: row.options,
    // 舊資料若還沒搬完，至少讓後台開得起來而不是整頁壞掉
    correctIndexes: row.correct_indexes ?? [0],
    multi: row.multi === true,
    explanation: row.explanation ?? "",
    seconds: row.seconds,
    points: row.points,
    answerCount: toNumber(row.answer_count),
  }));
}

export async function saveTriviaQuestion(
  quizId: string,
  input: TriviaQuestionInput,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("upsert_trivia_question", {
    p_quiz_id: quizId,
    p_question_id: input.id,
    p_prompt: input.prompt,
    p_options: input.options,
    p_correct_indexes: [...input.correctIndexes],
    p_explanation: input.explanation,
    p_seconds: input.seconds,
    p_points: input.points,
    p_multi: input.multi,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }
}

export async function deleteTriviaQuestion(questionId: string): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("delete_trivia_question", {
    p_question_id: questionId,
  });
  if (error) {
    throw new Error(translateRpcError(error.message));
  }
}

export async function moveTriviaQuestion(
  questionId: string,
  direction: -1 | 1,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("move_trivia_question", {
    p_question_id: questionId,
    p_direction: direction,
  });
  if (error) {
    throw new Error(translateRpcError(error.message));
  }
}

export async function resetTriviaRuns(
  quizId: string,
  confirmTitle: string,
): Promise<number> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("reset_trivia_runs", {
    p_quiz_id: quizId,
    p_confirm: confirmTitle,
  });

  if (error) {
    if (error.message.includes("NAME_MISMATCH")) {
      throw new Error("標題不符，沒有清除任何東西。");
    }
    throw new Error(translateRpcError(error.message));
  }
  return toNumber(data);
}

export { DEFAULT_TRIVIA_CONFIG };
