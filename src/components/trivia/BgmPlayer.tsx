"use client";

import { useCallback, useEffect, useRef, useState } from "react";

/**
 * 測驗的背景音樂與開關（T1）。
 *
 * 三件事決定了它長這樣：
 *
 * 1. 瀏覽器不准網頁一打開就自己出聲。必須由使用者的一次點擊帶起來，
 *    所以音樂是在按下「開始測驗」的那一刻才播——那正好是一次點擊。
 *    在那之前先播會被瀏覽器擋掉，而且擋掉之後不會有任何錯誤訊息，
 *    只是沒聲音，很難查。
 *
 * 2. 開關要一直看得到。有人在辦公室打開這一頁，突然出聲是很尷尬的事；
 *    「關掉的按鈕在哪」不能需要找。所以它固定在角落，每一頁都在。
 *
 * 3. 選擇要記住。關過一次之後重新整理又開始播，比一開始就播還惹人厭。
 */

const MUTE_KEY = "iwd:trivia-muted";

function readMuted(): boolean {
  try {
    return window.localStorage.getItem(MUTE_KEY) === "1";
  } catch {
    // 無痕模式等環境讀不到 localStorage，當成沒關過
    return false;
  }
}

function writeMuted(muted: boolean): void {
  try {
    window.localStorage.setItem(MUTE_KEY, muted ? "1" : "0");
  } catch {
    // 記不住就算了，不值得為它中斷任何事
  }
}

interface BgmPlayerProps {
  readonly url: string;
  /** 使用者已經按過「開始」了，可以出聲 */
  readonly started: boolean;
}

export function BgmPlayer({ url, started }: BgmPlayerProps) {
  const audioRef = useRef<HTMLAudioElement | null>(null);
  const [muted, setMuted] = useState(false);
  const [ready, setReady] = useState(false);

  // 讀偏好設定要脫離 effect 的同步階段，否則掛載當下就連鎖重繪
  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      await Promise.resolve();
      if (!cancelled) {
        setMuted(readMuted());
        setReady(true);
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, []);

  useEffect(() => {
    const audio = audioRef.current;
    if (!audio || !ready) {
      return;
    }

    audio.muted = muted;

    if (started && !muted) {
      /*
        play() 回傳的 Promise 被拒絕是正常情況，不是錯誤：
        使用者還沒互動、分頁在背景、系統靜音模式都會拒絕。
        吞掉它——真的需要聲音時使用者會自己按那個開關。
      */
      void audio.play().catch(() => undefined);
    } else {
      audio.pause();
    }
  }, [started, muted, ready]);

  const toggle = useCallback(() => {
    setMuted((current) => {
      const next = !current;
      writeMuted(next);
      return next;
    });
  }, []);

  if (url === "") {
    return null;
  }

  return (
    <>
      <audio ref={audioRef} src={url} loop preload="auto" />

      <button
        type="button"
        onClick={toggle}
        aria-label={muted ? "開啟背景音樂" : "關閉背景音樂"}
        aria-pressed={!muted}
        className="fixed top-[max(0.75rem,env(safe-area-inset-top))] right-3 z-30 flex size-11 items-center justify-center rounded-full border border-[#1d3a63] bg-[#061020]/85 text-[#f2c063] backdrop-blur-sm transition-colors duration-300 active:border-[#f2c063]"
      >
        {muted ? <MutedIcon /> : <SoundIcon />}
      </button>
    </>
  );
}

/*
  圖示自己畫，不拉圖示庫。

  兩個字形而已，為它多一個相依套件不划算；而且 currentColor
  讓它跟著按鈕的顏色走，不必為了換色另外存一份檔案。
*/
function SoundIcon() {
  return (
    <svg viewBox="0 0 24 24" className="size-5" fill="none" stroke="currentColor" strokeWidth="1.6">
      <path d="M4 9v6h3.5L12 19V5L7.5 9H4z" strokeLinejoin="round" />
      <path d="M16 9.2a4 4 0 0 1 0 5.6" strokeLinecap="round" />
      <path d="M18.4 6.6a7.5 7.5 0 0 1 0 10.8" strokeLinecap="round" />
    </svg>
  );
}

function MutedIcon() {
  return (
    <svg viewBox="0 0 24 24" className="size-5" fill="none" stroke="currentColor" strokeWidth="1.6">
      <path d="M4 9v6h3.5L12 19V5L7.5 9H4z" strokeLinejoin="round" />
      <path d="M16.5 10l4 4m0-4l-4 4" strokeLinecap="round" />
    </svg>
  );
}
