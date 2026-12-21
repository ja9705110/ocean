/**
 * 測驗結束之後的那一段（T1）。
 *
 * 排行榜看完就關掉網頁，太可惜了——那一刻是整個活動裡
 * 注意力最集中的幾秒：他剛知道自己第幾名，手指還停在螢幕上。
 * 所以排行榜底下再接一段週年回顧：故事、照片、影片、連結。
 *
 * 內容全部由後台自己填。這裡不預設任何一個字——
 * 公會的歷史只有公會自己知道，程式不該替它編。
 */

import {
  clampGroupValue,
  GROUP_VALUE_DEFAULT,
  parseGroupMode,
  type TriviaGroupMode,
} from "@/lib/trivia/grouping";

export type EndingBlockKind = "text" | "image" | "video" | "link";

export interface EndingBlock {
  readonly kind: EndingBlockKind;
  /** text 的小標、image 的圖說、video 與 link 的標題 */
  readonly title: string;
  /** text 用，可多行 */
  readonly body: string;
  /** image / video / link 用 */
  readonly url: string;
}

export const EMPTY_ENDING_BLOCK: EndingBlock = {
  kind: "text",
  title: "",
  body: "",
  url: "",
};

export interface TriviaEnding {
  /** 這一段的大標，例如「關於這二十五年」 */
  readonly title: string;
  /** 大標底下的一段引言 */
  readonly intro: string;
  readonly blocks: readonly EndingBlock[];
}

export const EMPTY_ENDING: TriviaEnding = {
  title: "",
  intro: "",
  blocks: [],
};

/** 整段都沒填就不顯示，而不是留一塊空白在排行榜底下 */
export function endingIsEmpty(ending: TriviaEnding): boolean {
  return (
    ending.title === "" && ending.intro === "" && ending.blocks.length === 0
  );
}

export interface TriviaConfig {
  /** 測驗本身的標題，例如「社工師公會冷知識」 */
  readonly title: string;
  /** 開場那一段說明 */
  readonly intro: string;
  /** 背景音樂的檔案網址。空字串就是不放音樂 */
  readonly bgmUrl: string;
  /** 關起來之後連結仍然打得開，但不能作答——活動結束後留著看排行榜 */
  readonly isOpen: boolean;
  /** 隨機分組的方式。規則在 grouping.ts */
  readonly groupMode: TriviaGroupMode;
  /** count 模式是組數，size 模式是每組人數 */
  readonly groupValue: number;
  readonly ending: TriviaEnding;
}

export const DEFAULT_TRIVIA_CONFIG: TriviaConfig = {
  title: "",
  intro: "",
  bgmUrl: "",
  isOpen: true,
  groupMode: "none",
  groupValue: GROUP_VALUE_DEFAULT,
  ending: EMPTY_ENDING,
};

/** 上限不是為了防呆，是為了版面：手機上塞不下比這更長的東西 */
const LIMITS = {
  title: 30,
  intro: 200,
  blockTitle: 60,
  blockBody: 1200,
  url: 500,
  blocks: 30,
} as const;

function text(value: unknown, max: number): string {
  return typeof value === "string" ? value.trim().slice(0, max) : "";
}

/**
 * 只收 http(s)。
 *
 * 這些網址會直接進 <img src> 與 <a href>，
 * javascript: 與 data: 不能放行。
 */
function safeUrl(value: unknown): string {
  const raw = text(value, LIMITS.url);
  return /^https?:\/\//i.test(raw) ? raw : "";
}

function parseKind(value: unknown): EndingBlockKind {
  return value === "image" || value === "video" || value === "link"
    ? value
    : "text";
}

function parseBlock(value: unknown): EndingBlock {
  const raw = (value ?? {}) as Record<string, unknown>;
  return {
    kind: parseKind(raw.kind),
    title: text(raw.title, LIMITS.blockTitle),
    body: text(raw.body, LIMITS.blockBody),
    url: safeUrl(raw.url),
  };
}

/** 一塊什麼都沒有的積木不要留著佔位 */
export function blockIsEmpty(block: EndingBlock): boolean {
  return block.title === "" && block.body === "" && block.url === "";
}

export function parseTriviaConfig(value: unknown): TriviaConfig {
  if (typeof value !== "object" || value === null) {
    return DEFAULT_TRIVIA_CONFIG;
  }

  const raw = value as Record<string, unknown>;
  const ending = (raw.ending ?? {}) as Record<string, unknown>;
  const blocks = Array.isArray(ending.blocks) ? ending.blocks : [];

  return {
    title: text(raw.title, LIMITS.title),
    intro: text(raw.intro, LIMITS.intro),
    bgmUrl: safeUrl(raw.bgmUrl),
    // 沒設定過就是開著的：建好題目卻忘了開，連結發出去是一片關閉畫面
    isOpen: raw.isOpen !== false,
    groupMode: parseGroupMode(raw.groupMode),
    groupValue: clampGroupValue(raw.groupValue),
    ending: {
      title: text(ending.title, LIMITS.title),
      intro: text(ending.intro, LIMITS.intro),
      blocks: blocks
        .slice(0, LIMITS.blocks)
        .map(parseBlock)
        .filter((block) => !blockIsEmpty(block)),
    },
  };
}

// ============================================================
// 影片
// ============================================================

/**
 * 把分享用的網址換成可以嵌進頁面的網址。
 *
 * 一定要走白名單＋只取出影片編號，不能把使用者貼的字串原封不動
 * 丟進 iframe 的 src。那等於讓後台的任何一個人把任意網頁
 * 嵌進所有玩家的畫面裡。
 *
 * 認不出來的就回 null，呼叫端改成畫一個普通連結——
 * 那至少是安全的，而且使用者還是點得到。
 */
const YOUTUBE_HOSTS = new Set([
  "youtu.be",
  "youtube.com",
  "www.youtube.com",
  "m.youtube.com",
  "music.youtube.com",
]);

const VIMEO_HOSTS = new Set(["vimeo.com", "www.vimeo.com", "player.vimeo.com"]);

/** 影片編號只准這些字元，其餘一律當成認不出來 */
const YOUTUBE_ID = /^[A-Za-z0-9_-]{6,20}$/;
const VIMEO_ID = /^[0-9]{6,12}$/;

export function videoEmbedUrl(url: string): string | null {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    return null;
  }

  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    return null;
  }

  const host = parsed.hostname.toLowerCase();
  const segments = parsed.pathname.split("/").filter(Boolean);

  if (YOUTUBE_HOSTS.has(host)) {
    // youtu.be/VIDEOID
    let id = host === "youtu.be" ? (segments[0] ?? "") : "";
    // youtube.com/watch?v=VIDEOID
    if (id === "") {
      id = parsed.searchParams.get("v") ?? "";
    }
    // youtube.com/embed/VIDEOID、/shorts/VIDEOID、/live/VIDEOID
    if (id === "" && segments.length >= 2) {
      const first = segments[0];
      if (first === "embed" || first === "shorts" || first === "live") {
        id = segments[1] ?? "";
      }
    }
    return YOUTUBE_ID.test(id)
      ? `https://www.youtube-nocookie.com/embed/${id}`
      : null;
  }

  if (VIMEO_HOSTS.has(host)) {
    const id = segments[0] === "video" ? (segments[1] ?? "") : (segments[0] ?? "");
    return VIMEO_ID.test(id) ? `https://player.vimeo.com/video/${id}` : null;
  }

  return null;
}

/**
 * 週年回顧寫回資料庫的形狀。
 *
 * 一定要列出每一個欄位，不能直接把物件丟進去——漏掉一個就是
 * 「後台改了、按下去、回來還是原本那個」，而且不會報錯。
 * 這個專案在大螢幕的設定上已經犯過一次，所以 check:game 有一條
 * 在比對「存進去再讀出來」是不是原樣。
 */
export function toEndingJson(ending: TriviaEnding): Record<string, unknown> {
  return {
    title: ending.title,
    intro: ending.intro,
    blocks: ending.blocks.map((block) => ({
      kind: block.kind,
      title: block.title,
      body: block.body,
      url: block.url,
    })),
  };
}
