import type { Metadata } from "next";
import { HostAuthGate } from "@/components/host/HostAuthGate";
import { TriviaConsole } from "@/components/host/TriviaConsole";

export const metadata: Metadata = {
  title: "出題與設定",
};

export default async function TriviaEditPage({
  params,
}: PageProps<"/host/trivia/[slug]">) {
  const { slug } = await params;

  return (
    <HostAuthGate>
      <TriviaConsole slug={slug.toLowerCase()} />
    </HostAuthGate>
  );
}
