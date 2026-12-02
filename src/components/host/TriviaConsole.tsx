"use client";

import { useEffect, useState } from "react";
import Link from "next/link";
import { listMyEvents } from "@/lib/host/api";
import type { HostEvent } from "@/lib/host/api";
import { TriviaPanel } from "@/components/host/TriviaPanel";

/**
 * 後台的冷知識測驗分頁（T1）。
 *
 * 跟餅乾照片、簽名那幾頁一樣，從活動代碼找出活動本身再交給面板。
 * 測驗的設定比大螢幕那一整組短得多，但它有「題目」與「週年回顧」
 * 兩塊會長得很長的列表，放在主控台裡會把其他東西擠到看不見。
 */
export function TriviaConsole({ code }: { readonly code: string }) {
  const [event, setEvent] = useState<HostEvent | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      await Promise.resolve();
      try {
        const all = await listMyEvents();
        const found = all.find((item) => item.code === code) ?? null;
        if (cancelled) {
          return;
        }
        setEvent(found);
        if (!found) {
          setError("找不到這場活動，或它不是你建立的。");
        }
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : String(e));
        }
      } finally {
        if (!cancelled) {
          setLoaded(true);
        }
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, [code]);

  return (
    <main className="host-light mx-auto min-h-dvh max-w-4xl bg-ink-950 px-6 py-10">
      <div className="flex flex-wrap items-baseline justify-between gap-3">
        <h1 className="text-lg font-light text-ink-100">
          冷知識測驗
          {event ? (
            <span className="ml-3 text-sm text-ink-500">{event.name}</span>
          ) : null}
        </h1>
        <Link
          href={`/host/${code}`}
          className="text-xs text-ink-500 underline-offset-4 hover:underline"
        >
          ← 回主控台
        </Link>
      </div>

      <div className="mt-8">
        {!loaded ? (
          <p className="text-sm text-ink-400">載入中…</p>
        ) : error !== null ? (
          <p className="text-sm text-alert-500">{error}</p>
        ) : event !== null ? (
          <TriviaPanel event={event} />
        ) : null}
      </div>
    </main>
  );
}
