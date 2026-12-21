import type { Metadata } from "next";
import Link from "next/link";
import { HostAuthGate } from "@/components/host/HostAuthGate";
import { TriviaQuizList } from "@/components/host/TriviaQuizList";

export const metadata: Metadata = {
  title: "我的遊戲間",
};

/**
 * 主持人的第一頁（T2）。
 *
 * 註冊、登入之後就在這裡:建立自己的遊戲間,拿到專屬網址發出去。
 */
export default function TriviaQuizListPage() {
  return (
    <HostAuthGate>
      <main className="host-light mx-auto min-h-dvh max-w-4xl bg-ink-950 px-6 py-10">
        <div className="flex flex-wrap items-baseline justify-between gap-3">
          <h1 className="text-lg font-light text-ink-100">冷知識測驗</h1>
          <Link
            href="/"
            className="text-xs text-ink-500 underline-offset-4 hover:underline"
          >
            回首頁
          </Link>
        </div>
        <div className="mt-8">
          <TriviaQuizList />
        </div>
      </main>
    </HostAuthGate>
  );
}
