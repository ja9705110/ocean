/**
 * 伺服器上現在跑的是哪一版（C43）。
 *
 * 這個值在建置時就寫死進程式裡（見 next.config.ts），所以不需要
 * 去問任何外部服務。重點是「這段程式是新部署的那一份」——
 * 瀏覽器裡開著的舊頁面拿到的是它自己載入時的版本，兩邊一比
 * 就知道該不該重新整理。
 */

// 絕對不能被快取。被 CDN 快住的話，整個機制就永遠回報舊版本
export const dynamic = "force-dynamic";
export const revalidate = 0;

export async function GET() {
  return Response.json(
    { buildId: process.env.NEXT_PUBLIC_BUILD_ID ?? "unknown" },
    {
      headers: {
        "cache-control": "no-store, no-cache, must-revalidate",
      },
    },
  );
}
