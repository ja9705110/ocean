import type { Metadata } from "next";
import { TriviaPlay } from "@/components/trivia/TriviaPlay";

export const metadata: Metadata = {
  title: "冷知識測驗",
};

/**
 * 某一間遊戲間（T2）。
 *
 * 網址上的那一段就是主持人自己取的名字。玩的人不必註冊,
 * 點開、取個暱稱就能玩——要登入的只有出題的那一方。
 */
export default async function TriviaRoomPage({
  params,
}: PageProps<"/trivia/[slug]">) {
  const { slug } = await params;
  return <TriviaPlay slug={slug.toLowerCase()} />;
}
