"use client";

import { videoEmbedUrl, type EndingBlock, type TriviaEnding } from "@/lib/trivia/ending";

/**
 * 排行榜底下的週年回顧（T1）。
 *
 * 排行榜看完就關掉網頁太可惜——那一刻是整場裡注意力最集中的幾秒：
 * 他剛知道自己第幾名，手指還停在螢幕上。所以底下再接一段故事。
 *
 * 內容全部由後台填，這裡一個字都不預設。公會的歷史只有公會自己知道。
 *
 * 四種積木：一段文字、一張照片、一支影片、一個連結。
 * 刻意不做富文本編輯器——那會變成一個要維護的小型 CMS，
 * 而真正需要的只是「照順序放幾塊東西」。
 */

interface EndingStoryProps {
  readonly ending: TriviaEnding;
}

export function EndingStory({ ending }: EndingStoryProps) {
  return (
    <section className="mt-14">
      <div className="flex items-center gap-3">
        <span className="h-px flex-1 bg-gradient-to-r from-transparent to-[#2a4a78]" />
        <span className="text-[0.7rem] tracking-[0.4em] text-[#7fa0c8] uppercase">
          Story
        </span>
        <span className="h-px flex-1 bg-gradient-to-l from-transparent to-[#2a4a78]" />
      </div>

      {ending.title ? (
        <h2
          className="mt-6 text-center text-2xl leading-snug font-medium"
          // 燙金：跟大螢幕的標題、餅乾照片牆是同一道漸層
          style={{
            backgroundImage:
              "linear-gradient(160deg,#fff3d6 0%,#f2c063 42%,#b9822b 72%,#ffeec4 100%)",
            WebkitBackgroundClip: "text",
            backgroundClip: "text",
            color: "transparent",
          }}
        >
          {ending.title}
        </h2>
      ) : null}

      {ending.intro ? (
        <p className="mt-4 text-center text-sm leading-loose whitespace-pre-line text-[#9fbde0]">
          {ending.intro}
        </p>
      ) : null}

      <div className="mt-8 space-y-6">
        {ending.blocks.map((block, index) => (
          <Block key={`${block.kind}-${index}`} block={block} />
        ))}
      </div>
    </section>
  );
}

function Block({ block }: { readonly block: EndingBlock }) {
  if (block.kind === "image") {
    return (
      <figure className="overflow-hidden rounded-xl border border-[#1d3a63] bg-[#08152b]">
        {/* eslint-disable-next-line @next/next/no-img-element */}
        <img
          src={block.url}
          alt={block.title}
          loading="lazy"
          className="w-full object-cover"
        />
        {block.title ? (
          <figcaption className="px-4 py-3 text-xs leading-relaxed text-[#9fbde0]">
            {block.title}
          </figcaption>
        ) : null}
      </figure>
    );
  }

  if (block.kind === "video") {
    const embed = videoEmbedUrl(block.url);

    /*
      認不出來的網址退回一個普通連結。

      絕對不能把使用者貼的字串原封不動丟進 iframe 的 src——
      那等於讓後台的任何一個人把任意網頁嵌進所有玩家的畫面裡。
      videoEmbedUrl 只認 YouTube 與 Vimeo，而且只取出影片編號重組網址。
    */
    if (embed === null) {
      return <LinkBlock block={block} note="影片" />;
    }

    return (
      <figure className="overflow-hidden rounded-xl border border-[#1d3a63] bg-[#08152b]">
        <div className="relative aspect-video w-full">
          <iframe
            src={embed}
            title={block.title || "週年影片"}
            loading="lazy"
            allow="accelerometer; clipboard-write; encrypted-media; gyroscope; picture-in-picture"
            allowFullScreen
            className="absolute inset-0 size-full border-0"
          />
        </div>
        {block.title ? (
          <figcaption className="px-4 py-3 text-xs leading-relaxed text-[#9fbde0]">
            {block.title}
          </figcaption>
        ) : null}
      </figure>
    );
  }

  if (block.kind === "link") {
    return <LinkBlock block={block} note="前往" />;
  }

  return (
    <article className="rounded-xl border border-[#1d3a63] bg-[#08152b] px-5 py-5">
      {block.title ? (
        <h3 className="text-base font-medium text-[#ffeccb]">{block.title}</h3>
      ) : null}
      {block.body ? (
        <p
          className={`text-sm leading-loose whitespace-pre-line text-[#cfe4ff]/90 ${
            block.title ? "mt-3" : ""
          }`}
        >
          {block.body}
        </p>
      ) : null}
    </article>
  );
}

function LinkBlock({
  block,
  note,
}: {
  readonly block: EndingBlock;
  readonly note: string;
}) {
  return (
    <a
      href={block.url}
      target="_blank"
      // noreferrer 一定要有：少了它，被連過去的網站能透過 window.opener 動這一頁
      rel="noopener noreferrer"
      className="flex items-center gap-4 rounded-xl border border-[#1d3a63] bg-[#08152b] px-5 py-4 transition-colors duration-300 active:border-[#f2c063]"
    >
      <span className="min-w-0 flex-1">
        <span className="block text-sm font-medium text-[#ffeccb]">
          {block.title || block.url}
        </span>
        {block.body ? (
          <span className="mt-1 block text-xs leading-relaxed text-[#7fa0c8]">
            {block.body}
          </span>
        ) : null}
      </span>
      <span className="shrink-0 text-xs text-[#f2c063]">{note} →</span>
    </a>
  );
}
