/**
 * 測驗的隨機分組（T4）。
 *
 * 主持人在後台選一種：
 *
 *   none   不分組，只有個人排行榜
 *   count  固定分幾組。來多少人都攤進這幾組，人數最多差一個人
 *   size   每組固定人數。先把一組湊滿才開下一組
 *
 * 組別是在每個人「按開始」那一刻決定的，不是主持人按一個鈕
 * 全場一起分。測驗是隨到隨玩、各走各的進度，根本沒有一個
 * 全場共同的開始時間可以綁。
 *
 * 真正配組的是資料庫的 trivia_pick_group()，這裡只放
 * 兩邊都要用的規則與文案。數值的上下限兩邊要一致，
 * 不然後台顯示「分 80 組」而資料庫存成 50，主持人會對不上。
 */

export type TriviaGroupMode = "none" | "count" | "size";

/** 低於 2 就不叫分組了；高於 50 現場唱名也唱不完 */
export const GROUP_VALUE_MIN = 2;
export const GROUP_VALUE_MAX = 50;

/** 後台預設值：選了分組但還沒改數字時用這個 */
export const GROUP_VALUE_DEFAULT = 6;

export function parseGroupMode(value: unknown): TriviaGroupMode {
  return value === "count" || value === "size" ? value : "none";
}

export function clampGroupValue(value: unknown): number {
  const parsed =
    typeof value === "number"
      ? value
      : Number.parseInt(String(value ?? ""), 10);

  if (!Number.isFinite(parsed)) {
    return GROUP_VALUE_DEFAULT;
  }
  return Math.min(
    Math.max(Math.round(parsed), GROUP_VALUE_MIN),
    GROUP_VALUE_MAX,
  );
}

/** 「第 3 組」。大螢幕與手機上都用同一種叫法，不要一邊寫 Group 3 */
export function groupLabel(groupNo: number): string {
  return `第 ${groupNo} 組`;
}

/**
 * 以目前人數推算會開幾組，給後台即時預覽用。
 *
 * 要跟 trivia_pick_group() 的結果一致：
 *   count 模式永遠是設定的組數（人不夠時有些組會是空的）
 *   size  模式是「人數除以每組人數，無條件進位」
 */
export function expectedGroupCount(
  mode: TriviaGroupMode,
  value: number,
  people: number,
): number {
  if (mode === "none" || people <= 0) {
    return 0;
  }
  if (mode === "count") {
    return clampGroupValue(value);
  }
  return Math.ceil(people / clampGroupValue(value));
}

/**
 * 後台那一行說明文字。
 *
 * 寫成完整句子而不是「count / 6」，因為主持人要在活動前一晚
 * 自己看懂這個設定會發生什麼事，沒有人可以問。
 */
export function describeGrouping(mode: TriviaGroupMode, value: number): string {
  const n = clampGroupValue(value);
  if (mode === "count") {
    return `大家進來之後會被隨機平均分成 ${n} 組，每組人數最多差一個人。`;
  }
  if (mode === "size") {
    return `每 ${n} 個人一組，湊滿一組才開下一組，所以來幾個人就開幾組。`;
  }
  return "不分組，只比個人成績。";
}
