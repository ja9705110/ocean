import type { Metadata } from "next";
import { TriviaPlay } from "@/components/trivia/TriviaPlay";

export const metadata: Metadata = {
  title: "冷知識測驗",
};

/**
 * 線上冷知識測驗（T1）。
 *
 * 沒有活動代碼：它就是一個平台，網址固定是 /trivia，
 * 任何人點開、取個暱稱就能玩。
 *
 * 這一頁本身不查任何東西——標題、題數、排行榜全部由瀏覽器端
 * 自己去拿，因為那些在活動期間一直在變，而且預先算好也省不了什麼。
 */
export default function TriviaPage() {
  return <TriviaPlay />;
}
