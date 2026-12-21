/**
 * 遊戲間的網址名稱（T2）。
 *
 * 這份規則在兩個地方各存在一次:這裡,以及資料庫的
 * trivia_slug_is_valid()。兩邊都要有,原因不同:
 *
 *   資料庫那份是真的在擋。前端擋得住的只有誠實的使用者。
 *   這一份是為了在打字的當下就告訴他哪裡不對——
 *   送出去才被拒絕,他得自己猜是哪個字出問題。
 *
 * 兩份不一致的話會出現最糟的情況:畫面說可以,按下去說不行。
 * check:game 有一條在比對它們認可的字串是否完全相同。
 */

/**
 * 三個字以上,開頭與結尾必須是英數字。
 *
 * 下限三個字是刻意的:一兩個字的名稱會被先搶先贏搶光,
 * 而且短到看不出那是什麼活動。
 */
export const TRIVIA_SLUG_SHAPE = /^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$/;

/**
 * 保留字。
 *
 * 這些之後可能會變成平台自己的頁面。先被佔走的話,
 * 那個人的遊戲間有一天會突然打不開——而那時候已經來不及換了。
 */
export const TRIVIA_RESERVED_SLUGS: readonly string[] = [
  "host",
  "admin",
  "api",
  "new",
  "edit",
  "login",
  "signup",
  "about",
  "help",
  "trivia",
  "settings",
  "account",
  "dashboard",
];

const RESERVED = new Set(TRIVIA_RESERVED_SLUGS);

export function triviaSlugIsValid(slug: string): boolean {
  return TRIVIA_SLUG_SHAPE.test(slug) && !RESERVED.has(slug);
}

/**
 * 哪裡不對,用看得懂的話講。
 *
 * 還沒開始打字時回 null——空白的輸入框不該先紅一片。
 */
export function triviaSlugProblem(slug: string): string | null {
  if (slug === "") {
    return null;
  }
  if (RESERVED.has(slug)) {
    return "這是保留字,換一個。";
  }
  if (!TRIVIA_SLUG_SHAPE.test(slug)) {
    return "只能用小寫英文、數字與連字號,至少三個字,開頭結尾不能是連字號。";
  }
  return null;
}
