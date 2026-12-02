import type { Metadata } from "next";
import Link from "next/link";
import { connection } from "next/server";
import { readSupabaseEnv } from "@/lib/env";

export const metadata: Metadata = {
  title: "連線診斷",
};

/**
 * info 不是「壞掉」，是「這個功能這個部署沒裝」。
 *
 * 需要它的原因：這個站上有兩套獨立的東西——活動平台（events 那一整套）
 * 與線上冷知識測驗。只裝其中一套是正常的用法，但舊版的診斷頁
 * 會把「沒有 events」畫成紅色，讓人以為裝壞了。
 */
type CheckStatus = "pass" | "fail" | "info";

interface CheckResult {
  readonly label: string;
  readonly status: CheckStatus;
  readonly detail: string;
}

/**
 * 描述部署中實際使用的 key，用來一眼分辨「新 key 沒部署上去」
 * 與「key 部署了但被拒絕」。anon / publishable key 本來就是公開資訊，
 * 顯示開頭片段沒有安全疑慮。
 */
function describeKey(anonKey: string): string {
  const kind = anonKey.startsWith("sb_publishable_")
    ? "新版 publishable key"
    : anonKey.startsWith("eyJ")
      ? "舊版 JWT anon key"
      : "無法辨識的格式";
  return `${kind}，開頭 ${anonKey.slice(0, 18)}…，長度 ${anonKey.length}`;
}

/**
 * 驗證連線、key 與 M1 migration，一次到位：直接查 events 表的示範活動。
 *
 * 刻意不打 PostgREST 根路徑：那是 OpenAPI 結構描述端點，新版 key 制度下
 * 只有 secret key 能存取（publishable key 會收到 401 Secret API key required），
 * 拿它當健康檢查會對正確的設定誤報失敗。
 *
 * 表不存在（未跑 migration）、種子不存在（未跑 seed）、key 被拒絕
 * 會各自給出不同提示。
 */
async function checkDatabaseReady(
  url: string,
  anonKey: string,
): Promise<CheckResult> {
  const label = "資料庫連線與資料表";

  try {
    const response = await fetch(
      `${url}/rest/v1/events?select=code,name,status,participant_count&code=eq.DEMO01`,
      {
        headers: { apikey: anonKey },
        cache: "no-store",
        signal: AbortSignal.timeout(8000),
      },
    );

    if (!response.ok) {
      const body = (await response.text()).slice(0, 160);

      if (response.status === 401 || response.status === 403) {
        return {
          label,
          status: "fail",
          detail: `HTTP ${response.status}：key 被拒絕。伺服器回應：${body || "(無內文)"}`,
        };
      }

      if (body.includes("PGRST205") || body.includes("does not exist")) {
        return {
          label,
          status: "info",
          detail:
            "沒有 events 表。只用冷知識測驗的話這是正常的；要用活動平台才需要執行 m1_reset_and_rebuild.sql。",
        };
      }

      return {
        label,
        status: "fail",
        detail: `HTTP ${response.status}，伺服器回應：${body || "(無內文)"}`,
      };
    }

    const rows: unknown = await response.json();

    if (!Array.isArray(rows) || rows.length === 0) {
      return {
        label,
        status: "info",
        detail:
          "events 表存在，但沒有示範活動 DEMO01。只用測驗的話不影響。",
      };
    }

    const event = rows[0] as {
      name?: string;
      status?: string;
      participant_count?: number;
    };

    return {
      label,
      status: "pass",
      detail: `DEMO01「${event.name ?? "?"}」status=${event.status ?? "?"}，${event.participant_count ?? 0} 位參與者`,
    };
  } catch (error) {
    return { label, status: "fail", detail: describeFetchFailure(error) };
  }
}

/**
 * 把 TypeError: Failed to fetch 翻成下一步。
 *
 * 瀏覽器對「連不上」只會給這一句，裡面沒有任何可以行動的資訊。
 * 但在這個專案裡它幾乎只有三個成因，而且都查得到，
 * 所以直接把三個都寫出來比留著原文有用。
 */
function describeFetchFailure(error: unknown): string {
  const message = error instanceof Error ? error.message : String(error);

  if (
    message.includes("Failed to fetch") ||
    message.includes("NetworkError") ||
    message.includes("fetch failed") ||
    message.includes("timed out") ||
    message.includes("ENOTFOUND")
  ) {
    return (
      "連不到 Supabase。三個常見原因：" +
      "(1) NEXT_PUBLIC_SUPABASE_URL 填錯（要用 Project Settings → API 的 Project URL，" +
      "不是後台網址）；" +
      "(2) 在 Vercel 改了環境變數但沒有重新部署——NEXT_PUBLIC_ 的值是建置時寫進去的；" +
      "(3) Supabase 專案被暫停了（免費方案閒置一段時間會自動暫停，" +
      "到 Supabase 後台按 Restore 即可）。" +
      `原始訊息：${message}`
    );
  }

  return `無法查詢：${message}`;
}

/**
 * 冷知識測驗裝好了沒。
 *
 * 跟上面那一支分開：測驗是獨立的一套，不需要 events。
 * 只裝測驗的專案在上面那一項會是 info，在這一項才該看結果。
 */
async function checkTriviaReady(
  url: string,
  anonKey: string,
): Promise<CheckResult> {
  const label = "冷知識測驗";

  try {
    const response = await fetch(
      `${url}/rest/v1/trivia_quizzes?select=slug,title&limit=1`,
      {
        headers: { apikey: anonKey },
        cache: "no-store",
        signal: AbortSignal.timeout(8000),
      },
    );

    if (!response.ok) {
      const body = (await response.text()).slice(0, 160);

      if (response.status === 401 || response.status === 403) {
        return {
          label,
          status: "fail",
          detail: `HTTP ${response.status}：key 被拒絕。伺服器回應：${body || "(無內文)"}`,
        };
      }

      if (body.includes("PGRST205") || body.includes("does not exist")) {
        return {
          label,
          status: "fail",
          detail:
            "找不到 trivia_quizzes 表：setup_trivia.sql 還沒在 Supabase 執行成功。",
        };
      }

      return {
        label,
        status: "fail",
        detail: `HTTP ${response.status}，伺服器回應：${body || "(無內文)"}`,
      };
    }

    const rows: unknown = await response.json();

    if (!Array.isArray(rows) || rows.length === 0) {
      return {
        label,
        status: "pass",
        detail: "SQL 已安裝，還沒建立測驗。到 /host/trivia 登入就會自動建立。",
      };
    }

    const quiz = rows[0] as { slug?: string; title?: string };
    return {
      label,
      status: "pass",
      detail: `已建立：${quiz.title || "(還沒取標題)"}（slug=${quiz.slug ?? "?"}）`,
    };
  } catch (error) {
    return { label, status: "fail", detail: describeFetchFailure(error) };
  }
}

export default async function HealthPage() {
  // 這一頁必須每次請求都重新檢查，不可在建置階段預先渲染
  await connection();

  const envResult = readSupabaseEnv();
  const checks: CheckResult[] = [];

  if (envResult.ok) {
    checks.push({
      label: "環境變數",
      status: "pass",
      detail: new URL(envResult.env.url).host,
    });
    // 本專案的 Supabase 停用了舊版 JWT key，部署中的 key 必須是
    // sb_publishable_ 開頭；看到舊格式即表示新值沒有存成功或尚未重新部署
    checks.push({
      label: "使用中的 key",
      status: envResult.env.anonKey.startsWith("sb_publishable_")
        ? "pass"
        : "fail",
      detail: describeKey(envResult.env.anonKey),
    });
    checks.push(
      await checkTriviaReady(envResult.env.url, envResult.env.anonKey),
    );
    checks.push(
      await checkDatabaseReady(envResult.env.url, envResult.env.anonKey),
    );
  } else {
    checks.push({
      label: "環境變數",
      status: "fail",
      detail: `缺少 ${envResult.missing.join("、")}`,
    });
  }

  // info 不算失敗：那是「這個功能沒裝」，不是「裝壞了」
  const allPassed = checks.every((check) => check.status !== "fail");

  return (
    <main className="mx-auto flex min-h-dvh max-w-2xl flex-col justify-center px-8 py-24">

      <h1 className="mt-6 text-3xl font-light text-ink-100">連線診斷</h1>
      <p className="mt-5 text-sm leading-relaxed text-ink-400">
        {allPassed
          ? "Supabase 連線正常。灰點代表那套功能這個專案沒裝，不是壞掉。"
          : "設定尚未完成。請依下方項目修正後重新整理。"}
      </p>

      <ul className="mt-12 divide-y divide-ink-800 border-y border-ink-800">
        {checks.map((check) => (
          <li
            key={check.label}
            className="flex items-baseline gap-4 py-4 text-sm"
          >
            <span
              className={`inline-block size-1.5 shrink-0 translate-y-[-0.15em] rounded-full ${
                check.status === "pass"
                  ? "bg-signal-500"
                  : check.status === "info"
                    ? "bg-ink-600"
                    : "bg-alert-500"
              }`}
              aria-hidden
            />
            <span className="w-40 shrink-0 text-ink-200">{check.label}</span>
            <span className="font-mono text-xs break-all text-ink-500">
              {check.detail}
            </span>
          </li>
        ))}
      </ul>

      {!envResult.ok ? (
        <p className="mt-8 text-xs leading-relaxed text-ink-500">
          本機開發請複製 .env.local.example 為 .env.local
          並填入值；部署環境請在 Vercel 專案的 Environment Variables 中設定。
          NEXT_PUBLIC_ 變數在建置階段內嵌，設定後需要重新部署才會生效。
        </p>
      ) : null}

      <Link
        href="/"
        className="mt-16 text-xs text-ink-600 underline-offset-4 transition-colors duration-300 ease-world hover:text-ink-300 hover:underline"
      >
        返回入口索引
      </Link>
    </main>
  );
}
