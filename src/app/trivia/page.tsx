import type { Metadata } from "next";
import Link from "next/link";

export const metadata: Metadata = {
  title: "冷知識測驗",
};

/**
 * 沒有指定遊戲間時的落地頁（T2）。
 *
 * 每一間都有自己的網址,所以這一頁本身沒有東西可以玩。
 * 它的工作是回答兩個人的問題:拿到連結卻少打一段的人,
 * 以及想自己開一間的人。
 */
export default function TriviaIndexPage() {
  return (
    <main className="mx-auto flex min-h-dvh max-w-md flex-col justify-center px-8 py-16">
      <h1 className="text-2xl font-light text-ink-100">冷知識測驗</h1>
      <p className="mt-5 text-sm leading-relaxed text-ink-400">
        每一場測驗都有自己的網址,看起來像這樣:
      </p>
      <p className="mt-3 font-mono text-xs break-all text-ink-500">
        /trivia/<span className="text-signal-400">主持人取的名字</span>
      </p>
      <p className="mt-5 text-sm leading-relaxed text-ink-400">
        如果你是來玩的,請用主持人給你的完整連結。
      </p>

      <Link
        href="/host/trivia"
        className="mt-12 inline-block rounded-lg border border-ink-700 px-5 py-2.5 text-sm text-ink-200 transition-colors duration-300 ease-world hover:bg-ink-800"
      >
        我要自己開一場
      </Link>
      <p className="mt-3 text-xs leading-relaxed text-ink-600">
        註冊一個帳號就能出題,建立好會拿到一個專屬網址發出去。
      </p>
    </main>
  );
}
