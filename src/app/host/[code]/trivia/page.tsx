import type { Metadata } from "next";
import { HostAuthGate } from "@/components/host/HostAuthGate";
import { TriviaConsole } from "@/components/host/TriviaConsole";

export const metadata: Metadata = {
  title: "冷知識測驗",
};

export default async function TriviaConsolePage({
  params,
}: PageProps<"/host/[code]/trivia">) {
  const { code } = await params;

  return (
    <HostAuthGate>
      <TriviaConsole code={code.toUpperCase()} />
    </HostAuthGate>
  );
}
