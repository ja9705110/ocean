import type { NextConfig } from "next";

/**
 * 這一次建置的編號（C43）。
 *
 * 大螢幕和手機常常一開就是一整晚。中途如果改版，那些開著的頁面
 * 還在跑舊程式，而且壞掉的樣子很難認——畫面看起來好好的，
 * 只有某一個功能悄悄失效（實際發生過：大螢幕的票數照跑，
 * 正解卻永遠不亮，因為欄位名稱改了）。
 *
 * 所以把建置編號寫死進前端，再由 /api/version 回報伺服器上
 * 現在是哪一版，兩邊對不起來就知道自己過期了。
 *
 * next.config 的 env 是「建置當下寫死進 JS」，所以瀏覽器裡那一份
 * 永遠是它載入時的版本；而伺服器上的程式是新部署的，回的是新版本。
 * 這個落差正好就是「這一頁該更新了」。
 *
 * Vercel 會給 VERCEL_GIT_COMMIT_SHA。本機開發沒有那個變數，
 * 就用建置時間，照樣能分辨前後兩次建置。
 */
const buildId =
  process.env.VERCEL_GIT_COMMIT_SHA ?? `local-${Date.now().toString(36)}`;

const nextConfig: NextConfig = {
  env: {
    NEXT_PUBLIC_BUILD_ID: buildId,
  },
};

export default nextConfig;
