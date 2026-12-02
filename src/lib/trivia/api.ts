"use client";

import { getSupabaseBrowserClient } from "@/lib/supabase/client";
import {
  DEFAULT_TRIVIA_CONFIG,
  parseTriviaConfig,
  type TriviaConfig,
} from "@/lib/trivia/ending";
import type {
  TriviaLeaderboardRow,
  TriviaOutcome,
  TriviaQuestion,
  TriviaQuestionInput,
} from "@/lib/trivia/types";

/** 線上冷知識測驗的資料存取（T1） */

function translateRpcError(message: string): string {
  if (
    message.includes("schema cache") ||
    message.includes("Could not find the function")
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
  if (message.includes("EVENT_NOT_FOUND")) {
    return "找不到這場活動。";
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
  readonly eventId: string;
  readonly eventName: string;
  readonly config: TriviaConfig;
  readonly questionTotal: number;
  readonly playerCount: number;
}

export async function getTriviaIntro(code: string): Promise<TriviaIntro | null> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("get_trivia_intro", {
    p_code: code,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = ((data ?? []) as {
    event_id: string;
    event_name: string;
    config: unknown;
    question_total: number | string;
    player_count: number | string;
  }[])[0];

  if (!row) {
    return null;
  }

  return {
    eventId: row.event_id,
    eventName: row.event_name,
    config: parseTriviaConfig(row.config),
    questionTotal: toNumber(row.question_total),
    playerCount: toNumber(row.player_count),
  };
}

// ============================================================
// 玩
// ============================================================

export async function startTriviaRun(
  code: string,
  deviceToken: string,
  nickname: string,
): Promise<{ readonly runId: string; readonly questionTotal: number }> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("start_trivia_run", {
    p_code: code,
    p_device_token: deviceToken,
    p_nickname: nickname,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = ((data ?? []) as { run_id: string; question_total: number }[])[0];
  if (!row) {
    throw new Error("開始失敗，請再試一次。");
  }
  return { runId: row.run_id, questionTotal: toNumber(row.question_total) };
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

  const row = ((data ?? []) as {
    ordinal: number;
    total: number;
    prompt: string;
    options: string[];
    seconds: number;
    points: number;
    served_at_ms: number | string;
    server_ms: number | string;
  }[])[0];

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
  };
}

export async function submitTriviaAnswer(
  runId: string,
  deviceToken: string,
  choiceIndex: number,
): Promise<TriviaOutcome> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("submit_trivia_answer", {
    p_run_id: runId,
    p_device_token: deviceToken,
    p_choice_index: choiceIndex,
  });

  if (error) {
    throw new Error(translateRpcError(error.message));
  }

  const row = ((data ?? []) as {
    is_correct: boolean;
    correct_index: number;
    points: number;
    explanation: string;
    total_points: number;
    is_last: boolean;
  }[])[0];

  if (!row) {
    throw new Error("這一題送不出去，請再試一次。");
  }

  return {
    correct: row.is_correct,
    correctIndex: toNumber(row.correct_index),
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
  code: string,
  deviceToken: string | null,
  limit = 20,
): Promise<TriviaLeaderboardRow[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("trivia_leaderboard", {
    p_code: code,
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

  const row = ((data ?? []) as {
    rank: number;
    player_count: number;
    total_points: number;
    correct_count: number;
    total_ms: number | string;
    nickname: string;
  }[])[0];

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
// 出題（主持人）
// ============================================================

export interface TriviaQuestionRow extends TriviaQuestionInput {
  readonly id: string;
  readonly ordinal: number;
  readonly answerCount: number;
}

export async function listTriviaQuestions(
  eventId: string,
): Promise<TriviaQuestionRow[]> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("list_trivia_questions", {
    p_event_id: eventId,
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
      correct_index: number;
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
    correctIndex: row.correct_index,
    explanation: row.explanation ?? "",
    seconds: row.seconds,
    points: row.points,
    answerCount: toNumber(row.answer_count),
  }));
}

export async function saveTriviaQuestion(
  eventId: string,
  input: TriviaQuestionInput,
): Promise<void> {
  const supabase = getSupabaseBrowserClient();
  const { error } = await supabase.rpc("upsert_trivia_question", {
    p_event_id: eventId,
    p_question_id: input.id,
    p_prompt: input.prompt,
    p_options: input.options,
    p_correct_index: input.correctIndex,
    p_explanation: input.explanation,
    p_seconds: input.seconds,
    p_points: input.points,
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
  eventId: string,
  confirmName: string,
): Promise<number> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase.rpc("reset_trivia_runs", {
    p_event_id: eventId,
    p_confirm: confirmName,
  });

  if (error) {
    if (error.message.includes("NAME_MISMATCH")) {
      throw new Error("活動名稱不符，沒有清除任何東西。");
    }
    throw new Error(translateRpcError(error.message));
  }
  return toNumber(data);
}

/** 後台讀目前的測驗設定 */
export async function fetchTriviaConfig(eventId: string): Promise<TriviaConfig> {
  const supabase = getSupabaseBrowserClient();
  const { data, error } = await supabase
    .from("events")
    .select("trivia_config")
    .eq("id", eventId)
    .single();

  if (error) {
    // 還沒跑過 T1 的資料庫沒有這一欄，退回預設值而不是讓整頁開不起來
    return DEFAULT_TRIVIA_CONFIG;
  }

  return parseTriviaConfig((data as { trivia_config?: unknown }).trivia_config);
}
