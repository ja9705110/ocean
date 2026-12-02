import type { Metadata } from "next";
import { HostAuthGate } from "@/components/host/HostAuthGate";
import { TriviaConsole } from "@/components/host/TriviaConsole";

export const metadata: Metadata = {
  title: "冷知識測驗後台",
};

/**
 * 冷知識測驗的後台（T1）。
 *
 * 不在 /host/[code] 底下：測驗不屬於任何一場活動，
 * 它是一個獨立的東西，所以網址也獨立。
 */
export default function TriviaConsolePage() {
  return (
    <HostAuthGate>
      <TriviaConsole />
    </HostAuthGate>
  );
}
