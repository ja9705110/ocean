"use client";

/**
 * 測驗頁的背景：深夜藍的水面與幾道流動的金色光帶（T1）。
 *
 * 這是把主視覺那張圖的語彙拆成會動的版本——不是把圖貼上來。
 * 原圖是 16:9 的橫幅，手機是直的，貼上去只會看到中間一小塊；
 * 而且整場測驗要停留好幾分鐘，一張靜止的圖會越看越悶。
 *
 * 用 SVG 而不是 canvas：三條曲線而已，瀏覽器自己畫比我每幀重畫省電。
 * 手機要撐完十題，背景不該是耗電的那一個。
 *
 * 只動 transform 與 opacity：這兩個不會觸發重新排版，
 * 在低階手機上也能維持在合成執行緒裡跑。
 */
export function FlowBackdrop() {
  return (
    <div aria-hidden className="pointer-events-none fixed inset-0 overflow-hidden">
      <style>{`
        @keyframes triviaDrift {
          from { transform: translate3d(-6%, 0, 0); }
          to   { transform: translate3d(6%, 0, 0); }
        }
        @keyframes triviaGlow {
          0%, 100% { opacity: 0.30; }
          50%      { opacity: 0.70; }
        }
        /* 動畫會讓部分裝置整頁晃。使用者說不要動，就真的不要動 */
        @media (prefers-reduced-motion: reduce) {
          .trivia-ribbon { animation: none !important; }
        }
      `}</style>

      {/* 水面本身：上深下淺，跟主視覺的漸層同一個方向 */}
      <div className="absolute inset-0 bg-[linear-gradient(180deg,#02040c_0%,#061020_42%,#0a1a33_100%)]" />

      {/* 星點。用兩層不同密度的徑向漸層疊出來，比畫幾百個 div 便宜 */}
      <div
        className="absolute inset-0 opacity-50"
        style={{
          backgroundImage:
            "radial-gradient(1px 1px at 18% 22%, #ffeccb 50%, transparent 50%)," +
            "radial-gradient(1px 1px at 72% 14%, #cfe4ff 50%, transparent 50%)," +
            "radial-gradient(1px 1px at 41% 63%, #ffeccb 50%, transparent 50%)," +
            "radial-gradient(1px 1px at 87% 71%, #9fbde0 50%, transparent 50%)," +
            "radial-gradient(1px 1px at 9% 84%, #ffeccb 50%, transparent 50%)",
          backgroundSize: "260px 260px, 310px 310px, 190px 190px, 420px 420px, 350px 350px",
        }}
      />

      <svg
        className="absolute inset-0 size-full"
        viewBox="0 0 400 900"
        preserveAspectRatio="xMidYMid slice"
      >
        <defs>
          {/* 燙金：跟大螢幕的標題、餅乾牆是同一套漸層 */}
          <linearGradient id="triviaGold" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stopColor="#fff3d6" stopOpacity="0" />
            <stop offset="32%" stopColor="#f2c063" stopOpacity="0.75" />
            <stop offset="68%" stopColor="#b9822b" stopOpacity="0.55" />
            <stop offset="100%" stopColor="#ffeec4" stopOpacity="0" />
          </linearGradient>
          <linearGradient id="triviaSilk" x1="0" y1="0" x2="1" y2="1">
            <stop offset="0%" stopColor="#9fbde0" stopOpacity="0" />
            <stop offset="50%" stopColor="#cfe4ff" stopOpacity="0.45" />
            <stop offset="100%" stopColor="#9fbde0" stopOpacity="0" />
          </linearGradient>
        </defs>

        {/*
          三條粗細不同、速度不同的光帶。

          速度刻意差很多（28／41／62 秒）：週期接近的話，
          它們會週期性地重疊成一條粗線，那一刻看起來像破圖。
        */}
        <g className="trivia-ribbon" style={{ animation: "triviaDrift 41s ease-in-out infinite alternate" }}>
          <path
            d="M-60,180 C80,120 150,300 260,250 C370,200 420,330 480,300"
            fill="none"
            stroke="url(#triviaGold)"
            strokeWidth="26"
            strokeLinecap="round"
          />
        </g>
        <g className="trivia-ribbon" style={{ animation: "triviaDrift 62s ease-in-out infinite alternate-reverse" }}>
          <path
            d="M-60,520 C60,470 140,620 250,560 C360,500 420,640 480,600"
            fill="none"
            stroke="url(#triviaGold)"
            strokeWidth="14"
            strokeLinecap="round"
            opacity="0.75"
          />
        </g>
        <g className="trivia-ribbon" style={{ animation: "triviaDrift 28s ease-in-out infinite alternate" }}>
          <path
            d="M-60,760 C70,700 170,840 280,790 C380,745 430,850 480,820"
            fill="none"
            stroke="url(#triviaSilk)"
            strokeWidth="8"
            strokeLinecap="round"
          />
        </g>
      </svg>

      {/*
        壓在光帶之上的一層暗幕。

        沒有它的時候量過一輪：金色光帶會直接穿過「第 7 名／共 147 人」
        那一行，金底上的淺藍字幾乎讀不出來；選項卡之間的縫隙也會
        露出一截金色，看起來像破圖而不是設計。

        壓暗之後光帶退成背景的質感，字永遠在它上面。
        暖光放在暗幕之上，所以中央該亮的地方還是亮的。
      */}
      <div className="absolute inset-0 bg-[#050c1c]/62" />

      {/* 中央的暖光。沒有它整頁偏冷，金色的字浮不起來 */}
      <div
        className="absolute inset-x-0 top-[18%] h-[46vh]"
        style={{
          background:
            "radial-gradient(60% 50% at 50% 40%, rgba(242,192,99,0.16), rgba(242,192,99,0) 72%)",
          animation: "triviaGlow 9s ease-in-out infinite",
        }}
      />

      {/* 底部壓暗，讓按鈕那一區的文字永遠讀得到 */}
      <div className="absolute inset-x-0 bottom-0 h-[30vh] bg-gradient-to-t from-[#02040c] to-transparent" />
    </div>
  );
}
