import type { Metadata } from "next";
import Link from "next/link";
import { connection } from "next/server";
import { TriviaPlay } from "@/components/trivia/TriviaPlay";
import { fetchEventByCode } from "@/lib/server/events";

export const metadata: Metadata = {
  title: "冷知識測驗",
};

/**
 * 線上冷知識測驗（T1）。
 *
 * 網址跟報到頁、餅乾上傳頁一樣是活動代碼——不必再記一組新的，
 * 也不必再發一次通知。印一張 QR Code 或把連結貼到群組就能玩。
 *
 * 這一頁只負責確認活動存在；設定、題數、排行榜全部由瀏覽器端
 * 自己去拿，因為那些東西在活動期間一直在變。
 */
export default async function TriviaPage({
  params,
}: PageProps<"/trivia/[code]">) {
  await connection();

  const { code } = await params;
  const normalizedCode = code.toUpperCase();
  const event = await fetchEventByCode(normalizedCode);

  if (!event) {
    return (
      <main className="mx-auto flex min-h-dvh max-w-md flex-col justify-center px-8 py-16">
        <h1 className="text-2xl font-light text-ink-100">找不到這場測驗</h1>
        <p className="mt-4 text-sm leading-relaxed text-ink-400">
          活動代碼「{normalizedCode}」不存在或尚未開放。
          請確認連結是否正確，或詢問主辦單位。
        </p>
        <Link
          href="/"
          className="mt-12 text-xs text-ink-600 underline-offset-4 hover:underline"
        >
          返回首頁
        </Link>
      </main>
    );
  }

  return <TriviaPlay code={normalizedCode} />;
}
