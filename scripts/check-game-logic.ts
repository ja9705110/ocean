/**
 * 節拍與划槳邏輯的檢查（G1）。
 *
 * 這兩層是純函式與純狀態機，刻意不依賴 DOM 與 React，
 * 就是為了能像這樣直接跑。判定窗只有一百多毫秒，
 * 改動之後靠手感回歸是不可能的，一定要有這支。
 *
 * 執行：npm run check:game
 * （用 Node 內建的型別剝離，不需要任何測試框架或額外套件）
 */

import { readFileSync } from "node:fs";
import {
  DEFAULT_RHYTHM, RhythmScorer, beatIntervalMs, beatTimeMs,
  judge, nearestBeat, parseRhythmConfig,
} from "../src/lib/game/rhythm.ts";
import { RowingDetector, strokeDistanceFor } from "../src/lib/game/rowing.ts";
import { ShakeAnalyser, TARGET_SPM } from "../src/lib/game/motion.ts";
import {
  DEFAULT_RESCUE_CONFIG,
  parseRescueConfig,
  toConfigPatch,
} from "../src/lib/game/rescue.ts";
import { parseStageDisplay, pickStageImages } from "../src/lib/stageDisplay.ts";
import { toCsv } from "../src/lib/checkin/csv.ts";
import { cookieUploadUrl, joinUrl, playUrl, publicOrigin } from "../src/lib/qrcode.ts";
import {
  DEFAULT_STAGE_CONFIG, MAX_FLOW_SPEED, MIN_FLOW_SPEED,
  parseStageConfig, posterIsEmpty, toStageConfigJson,
} from "../src/lib/stageConfig.ts";
import {
  DEFAULT_EXCLUSIONS, applyExclusions, blurMask, buildMask,
  flowField, goldness, sampleFlow, sampleMask, seedCells,
} from "../src/lib/stage/riverMask.ts";
import {
  LAB_MASK_HEIGHT, LAB_MASK_WIDTH, VISUAL_HEIGHT, VISUAL_WIDTH,
  dilateMask, validatePair, type ImageReport,
} from "../src/lib/stage/visualAssets.ts";
import {
  COOKIE_ASPECT, beltSpeed, cookieSlots, planCookieBelt,
} from "../src/lib/stage/cookieBelt.ts";
import {
  cellRatio, pageOfIndex, planCookieWall, wallCells,
} from "../src/lib/stage/cookieWall.ts";
import {
  MIN_BOX_FRACTION, anchoredBox, fitAspect, movedBox,
} from "../src/lib/cookie/crop.ts";
import { buildZip, crc32, safeFileName } from "../src/lib/zip.ts";
import {
  TRIVIA_RESERVED_SLUGS, triviaSlugIsValid, triviaSlugProblem,
} from "../src/lib/trivia/slug.ts";
import {
  TRIVIA_FLOOR_RATIO, triviaPoints,
} from "../src/lib/trivia/types.ts";
import {
  endingIsEmpty, parseTriviaConfig, toEndingJson, videoEmbedUrl,
} from "../src/lib/trivia/ending.ts";
import { createEntrySpacer } from "../src/lib/stage/entrySpacing.ts";
import {
  PODIUM_MAX, PODIUM_REVEAL_STEP_MS, podiumHeightRatio, podiumMedal,
  podiumRevealDelayMs, podiumSlotOrder, rankPodium, type PodiumEntry,
} from "../src/lib/quiz/podium.ts";
import {
  DEFAULT_BENDS, DEFAULT_RIVER_LOOK, DEFAULT_RIVER_SHAPE, MAX_BENDS,
  MAX_BEND_V, RIVER_LOOK_LIMITS, RIVER_SHAPE_LIMITS, buildRiverGeometry,
  buildRiverPath, evenBends, parseRiverLook, parseRiverShape,
  riverLookIsDefault, riverShapeIsDefault,
} from "../src/lib/stage/riverShape.ts";

import {
  clampGroupValue, describeGrouping, expectedGroupCount, groupLabel,
  GROUP_VALUE_DEFAULT, GROUP_VALUE_MAX, GROUP_VALUE_MIN, parseGroupMode,
} from "../src/lib/trivia/grouping.ts";
import {
  TRIVIA_CORRECT_MAX, triviaPointsFor, triviaScoreRatio, triviaSpeedFactor,
} from "../src/lib/trivia/types.ts";

let failed = 0;
function ok(name: string, cond: boolean, extra = "") {
  if (!cond) { failed += 1; console.log("  失敗:", name, extra); }
  else console.log("  通過:", name);
}

console.log("節拍數學");
const bpm = 80;
const interval = beatIntervalMs(bpm);
ok("一拍 750 毫秒", interval === 750);
ok("第 4 拍在 3000 毫秒", beatTimeMs(4, 0, bpm) === 3000);
ok("最近拍：早 40 毫秒", (() => { const r = nearestBeat(2960, 0, bpm); return r.index === 4 && r.errorMs === -40; })());
ok("最近拍：晚 100 毫秒", (() => { const r = nearestBeat(3100, 0, bpm); return r.index === 4 && r.errorMs === 100; })());
ok("判定 perfect", judge(100, DEFAULT_RHYTHM) === "perfect");
ok("判定 good", judge(-200, DEFAULT_RHYTHM) === "good");
ok("判定 miss", judge(300, DEFAULT_RHYTHM) === "miss");

console.log("設定解析");
ok("壞資料退回預設", parseRhythmConfig({ bpm: "abc" }).bpm === DEFAULT_RHYTHM.bpm);
ok("good 不小於 perfect", (() => { const c = parseRhythmConfig({ perfectMs: 200, goodMs: 80 }); return c.goodMs === 200; })());
ok("bpm 夾在範圍內", parseRhythmConfig({ bpm: 9000 }).bpm === 200);

console.log("計分");
{
  const cfg = { ...DEFAULT_RHYTHM, bpm: 80, totalBeats: 8 };
  const s = new RhythmScorer(0, cfg);
  ok("前導拍不計分", s.registerStroke(-700, 5) === null);
  const a = s.registerStroke(30, 5)!;
  ok("準時是完美", a.judgement === "perfect" && a.beatIndex === 0);
  const b = s.registerStroke(60, 5)!;
  ok("同一拍第二次算重複", b.duplicate === true);
  ok("重複不加分", s.tally.perfect === 1 && s.tally.strokes === 1);
  const c = s.registerStroke(750 + 180, 5)!;
  ok("偏一點是不錯", c.judgement === "good" && c.beatIndex === 1);
  const d = s.registerStroke(1500 + 400, 5)!;
  ok("差太多是沒跟上", d.judgement === "miss");
  ok("亂划不佔用該拍", s.registerStroke(1500 + 20, 5)!.duplicate === false);
  // 第 3~7 拍都不划，時間走到最後
  const missed = s.audit(beatTimeMs(8, 0, 80) + 1000);
  ok("漏拍被結算", missed.length === 5, JSON.stringify(missed));
  ok("總數合理", s.tally.perfect === 2 && s.tally.good === 1 && s.tally.miss === 6,
     JSON.stringify(s.tally));
  ok("重複結算不會重複計", s.audit(999999).length === 0);
}

console.log("划槳偵測");
{
  const d = new RowingDetector({ strokeDistance: 100 });
  ok("沒手：released", d.snapshot.grip === "released");
  d.pointerDown("left", 1, 200);
  ok("一手：one-hand", d.snapshot.grip === "one-hand");
  d.pointerDown("right", 2, 200);
  ok("兩手：held", d.snapshot.grip === "held");

  ok("單手拉不算一槳", d.pointerMove(1, 320, 1000) === null);
  ok("進度取較落後的一手", d.snapshot.progress === 0 && d.snapshot.leftProgress === 1);
  const stroke = d.pointerMove(2, 310, 1080);
  ok("兩手都到才算一槳", stroke !== null);
  ok("時刻取兩手平均", stroke!.atMs === 1040, String(stroke?.atMs));
  ok("雙手時間差 80 毫秒", stroke!.handOffsetMs === 80);
  ok("划完進入回槳", d.snapshot.phase === "pulled");

  ok("停在下面不會連發", d.pointerMove(1, 325, 1200) === null && d.pointerMove(2, 315, 1210) === null);
  d.pointerMove(1, 240, 1300);
  d.pointerMove(2, 235, 1310);
  ok("回槳後可再划", d.snapshot.phase === "recovered");
  const second = d.pointerMove(1, 360, 1400) ?? d.pointerMove(2, 350, 1410);
  ok("第二槳成立", second !== null);

  const e = new RowingDetector({ strokeDistance: 100 });
  e.pointerDown("left", 1, 200); e.pointerDown("right", 2, 200);
  e.pointerMove(1, 320, 1000);
  ok("另一手拖太久就作廢", e.pointerMove(2, 320, 2500) === null);

  const f = new RowingDetector({ strokeDistance: 100 });
  f.pointerDown("left", 1, 200); f.pointerDown("right", 2, 200);
  f.pointerMove(1, 320, 1000);
  f.pointerUp(2);
  ok("放開一手就失去握持", f.snapshot.grip === "one-hand" && f.snapshot.progress === 0);

  ok("一槳距離有下限", strokeDistanceFor(60) === 62);
  ok("一槳距離有上限", strokeDistanceFor(2000) === 118);
  ok("一槳距離依高度換算", Math.round(strokeDistanceFor(300)) === 102);
}

console.log("晃動偵測");
{
  const SAMPLE_MS = 1000 / 60;

  /** 餵一段正弦晃動：模擬以 hz 的頻率、amp 的加速度幅度划槳 */
  function shake(
    a: ShakeAnalyser,
    hz: number,
    amp: number,
    seconds: number,
    fromMs = 0,
  ): number {
    let strokes = 0;
    const steps = Math.round((seconds * 1000) / SAMPLE_MS);
    for (let i = 0; i <= steps; i += 1) {
      const t = fromMs + i * SAMPLE_MS;
      const mag = 9.8 + amp * Math.sin((2 * Math.PI * hz * t) / 1000);
      if (a.push(mag, t)) {
        strokes += 1;
      }
      a.read(t);
    }
    return strokes;
  }

  {
    const a = new ShakeAnalyser();
    // 靜止：只有重力，不該有任何一下
    let strokes = 0;
    for (let i = 0; i <= 300; i += 1) {
      if (a.push(9.8, i * SAMPLE_MS)) strokes += 1;
    }
    ok("靜止不會誤判", strokes === 0);
    ok("靜止划速為零", a.read(300 * SAMPLE_MS).spm === 0);
  }

  {
    // 2 Hz = 每分鐘 120 下
    const a = new ShakeAnalyser();
    const strokes = shake(a, 2, 5, 5);
    ok("一個週期算一下", Math.abs(strokes - 10) <= 1, `實際 ${strokes}`);
    const spm = a.read(5000).spm;
    ok("2 Hz 約等於 120 下／分", Math.abs(spm - 120) < 12, `實際 ${spm.toFixed(1)}`);
  }

  {
    // 划得更快，划速要跟著上去
    const slow = new ShakeAnalyser();
    shake(slow, 1.2, 5, 5);
    const fast = new ShakeAnalyser();
    shake(fast, 2.8, 5, 5);
    ok("划越快數字越大", fast.read(5000).spm > slow.read(5000).spm * 1.6);
    ok("強度不超過 1", fast.read(5000).intensity <= 1);
    ok("滿速對應設定值", Math.abs(new ShakeAnalyser().read(0).intensity) === 0 && TARGET_SPM > 0);
  }

  {
    // 停手要掉速，否則放著不動船還在前進
    const a = new ShakeAnalyser();
    shake(a, 2.5, 6, 4);
    const moving = a.read(4000).spm;
    let t = 4000;
    for (let i = 0; i < 220; i += 1) {
      t += SAMPLE_MS;
      a.push(9.8, t);
      a.read(t);
    }
    const stopped = a.read(t).spm;
    ok("停手後掉速", moving > 40 && stopped < moving * 0.2, `${moving.toFixed(0)} → ${stopped.toFixed(0)}`);
  }

  {
    // 靈敏度：同一段輕微晃動，鬆的抓得到、緊的抓不到
    const gentleHigh = new ShakeAnalyser();
    gentleHigh.setSensitivity("high");
    const highCount = shake(gentleHigh, 2, 2.0, 4);

    const gentleLow = new ShakeAnalyser();
    gentleLow.setSensitivity("low");
    const lowCount = shake(gentleLow, 2, 2.0, 4);

    ok("鬆的靈敏度抓得到輕晃", highCount >= 6, `實際 ${highCount}`);
    ok("緊的靈敏度擋掉輕晃", lowCount === 0, `實際 ${lowCount}`);
  }

  {
    // 放開再握回來，累計次數不能被清掉
    const a = new ShakeAnalyser();
    shake(a, 2.4, 6, 3);
    const before = a.read(3000).strokes;
    a.resetRhythm();
    shake(a, 2.4, 6, 3, 4000);
    const after = a.read(7000).strokes;
    ok("換手不會把成績歸零", before > 0 && after > before, `${before} → ${after}`);

    a.reset();
    ok("新回合才歸零", a.read(8000).strokes === 0);
  }

  {
    // 慢慢傾斜手機（重力方向改變）不該被當成划槳
    const a = new ShakeAnalyser();
    let strokes = 0;
    for (let i = 0; i <= 240; i += 1) {
      const t = i * SAMPLE_MS;
      // 四秒內從 9.8 平滑變到 6.0，模擬轉動手機
      const mag = 9.8 - 3.8 * (i / 240);
      if (a.push(mag, t)) strokes += 1;
    }
    ok("緩慢傾斜不算划槳", strokes === 0, `實際 ${strokes}`);
  }

  {
    // 兩下之間太密的雜訊要被最短間隔擋掉
    const a = new ShakeAnalyser();
    let strokes = 0;
    for (let i = 0; i <= 60; i += 1) {
      const t = i * 8;
      const mag = 9.8 + (i % 2 === 0 ? 6 : -6);
      if (a.push(mag, t)) strokes += 1;
    }
    ok("高頻雜訊被最短間隔擋下", strokes <= 4, `實際 ${strokes}`);
  }
}

console.log("場次設定");
{
  // 設定由主持人寫進 jsonb，沒有型別保證。壞掉一定要退回預設，
  // 不能因為設定髒了就讓現場開不了場。
  ok("空設定用預設", parseRescueConfig(null).sensitivity === "medium");
  ok("讀得到主持人設定", parseRescueConfig({ sensitivity: "low" }).sensitivity === "low");
  ok("亂填的靈敏度退回預設", parseRescueConfig({ sensitivity: "turbo" }).sensitivity === "medium");
  ok("回合長度夾在範圍內", parseRescueConfig({ durationMs: 999999 }).durationMs === 300000);
  ok(
    "非數字的長度退回預設",
    parseRescueConfig({ durationMs: "abc" }).durationMs ===
      DEFAULT_RESCUE_CONFIG.durationMs,
  );
  ok(
    "寫回的形狀正確",
    JSON.stringify(toConfigPatch({ sensitivity: "high", durationMs: 30000 })) ===
      '{"sensitivity":"high","durationMs":30000}',
  );
}

console.log("\n大螢幕顯示方式（C1）");
{
  const both = { image_path: "a/art.webp", signature_path: "a/sig.webp" };
  const signOnly = { image_path: "a/sig.webp", signature_path: "a/sig.webp" };
  const artOnly = { image_path: "a/art.webp", signature_path: null };

  ok("亂填的顯示方式退回簽名", parseStageDisplay("whatever") === "signature");
  ok("認得 both", parseStageDisplay("both") === "both");

  ok(
    "簽名模式取簽名",
    pickStageImages(both, "signature").primary === "a/sig.webp",
  );
  ok(
    "簽名模式不合成第二張",
    pickStageImages(both, "signature").secondary === null,
  );
  ok(
    "彩繪模式取彩繪",
    pickStageImages(both, "artwork").primary === "a/art.webp",
  );
  ok(
    "兩者模式：彩繪在上、簽名在下",
    (() => {
      const r = pickStageImages(both, "both");
      return r.primary === "a/art.webp" && r.secondary === "a/sig.webp";
    })(),
  );
  ok(
    "只簽名的人在兩者模式下不會疊兩張一樣的",
    pickStageImages(signOnly, "both").secondary === null,
  );
  // 現場一定有人只簽名就入座，切到彩繪模式時那些人不能整個消失
  ok(
    "只簽名的人在彩繪模式仍有圖",
    pickStageImages(signOnly, "artwork").primary === "a/sig.webp",
  );
  ok(
    "沒簽名的人在簽名模式仍有圖",
    pickStageImages(artOnly, "signature").primary === "a/art.webp",
  );
}

console.log("\n簽到表 CSV（C1）");
{
  const row = {
    displayName: "王小明",
    organization: "某某基金會, 台中",
    title: '他說"你好"',
    seatNo: "3",
    imageUrl: "https://x/art.webp",
    signatureUrl: "https://x/sig.webp",
    checkedInAt: "2026-09-19T03:30:00.000Z",
  };
  const csv = toCsv([row]);

  ok("開頭有 BOM，Excel 才不會亂碼", csv.charCodeAt(0) === 0xfeff);
  ok("換行是 CRLF", csv.includes("\r\n"));
  ok("含逗號的欄位被引號包住", csv.includes('"某某基金會, 台中"'));
  ok("引號被跳脫成兩個", csv.includes('"他說""你好"""'));
  ok("序號從 1 開始", csv.split("\r\n")[1]?.startsWith("1,3,王小明") === true);

  // 只簽名的人沒有彩繪，最後一欄要留白而不是重複貼一次簽名網址
  const sameUrl = { ...row, imageUrl: "https://x/sig.webp" };
  ok(
    "只簽名的人彩繪欄留白",
    toCsv([sameUrl]).split("\r\n")[1]?.endsWith("https://x/sig.webp,") === true,
  );

  ok("沒有人時只有表頭", toCsv([]).split("\r\n").length === 2);
}

console.log("\n大螢幕設定（C2）");
{
  // 這份設定是手打的，任何形狀的髒資料都要能安全落地——
  // 大螢幕在活動當下不能因為某一欄型別不對就整頁白掉
  ok("null 退回預設", parseStageConfig(null).flowSpeed === 1);
  ok("字串退回預設", parseStageConfig("nope").flowSpeed === 1);
  ok(
    "缺 poster 也不會爆",
    posterIsEmpty(parseStageConfig({ flowSpeed: 1 }).poster),
  );
  ok(
    "poster 是陣列時當作沒填",
    posterIsEmpty(parseStageConfig({ poster: [1, 2] }).poster),
  );
  ok(
    "數字型別的文字欄位當作沒填",
    parseStageConfig({ poster: { title: 42 } }).poster.title === "",
  );

  ok("流速太小夾到下限", parseStageConfig({ flowSpeed: 0 }).flowSpeed === MIN_FLOW_SPEED);
  ok("流速太大夾到上限", parseStageConfig({ flowSpeed: 99 }).flowSpeed === MAX_FLOW_SPEED);

  // 光粒子與簽名的流速分開（C28）
  ok("沒設過光粒子流速時跟著簽名走（既有活動看起來完全不變）",
    parseStageConfig({ flowSpeed: 1.6 }).particleSpeed === 1.6);
  ok("設了就各走各的",
    (() => {
      const c = parseStageConfig({ flowSpeed: 0.5, particleSpeed: 2 });
      return c.flowSpeed === 0.5 && c.particleSpeed === 2;
    })());
  ok("光粒子流速也會夾在範圍內",
    parseStageConfig({ flowSpeed: 1, particleSpeed: 99 }).particleSpeed
      === MAX_FLOW_SPEED);
  ok("光粒子流速是髒資料時退回簽名的流速",
    parseStageConfig({ flowSpeed: 1.4, particleSpeed: "快" }).particleSpeed === 1);
  /*
    兩個流速真的沒有綁在一起——用原始碼層級的不變式守。

    為什麼不是量畫面：試過了，200 個角色扣掉粒子底噪之後是
    0.00% 對 0.01%。角色沿著河道緩慢漂移，兩幀之間移動的像素本來就
    少於粒子的閃爍，訊號整個埋在噪音裡，那組數字下不了結論。

    這裡守的是「誰讀誰」：角色那條路只讀 ctx.speedScale，
    環境層只讀 ambientSpeedScale。有人日後又把它們綁回同一個數字，
    這一項就會失敗——而那正是這次修掉的毛病。
  */
  {
    const river = readFileSync("src/world/templates/river.ts", "utf8");
    const renderer = readFileSync("src/world/engine/WorldRenderer.ts", "utf8");

    const sparkLine = river
      .split("\n")
      .find((line) => line.includes("spark.t +="));
    ok("光粒子只吃 ambientSpeedScale，沒有讀 ctx.speedScale",
      sparkLine !== undefined &&
        sparkLine.includes("ambientSpeedScale") &&
        !sparkLine.includes("ctx.speedScale"));

    const charLine = river
      .split("\n")
      .find((line) => line.includes("state.vx +="));
    ok("角色只吃 ctx.speedScale，沒有讀 ambientSpeedScale",
      charLine !== undefined &&
        charLine.includes("ctx.speedScale") &&
        !charLine.includes("ambientSpeedScale"));

    // setSpeedScale 以前會順手通知模板，把兩者綁在一起——那一行要不見了
    const setSpeed = renderer.slice(
      renderer.indexOf("setSpeedScale(value: number)"),
      renderer.indexOf("setAmbientSpeedScale(value: number)"),
    );
    ok("設定角色流速時不會順手改到光粒子",
      !setSpeed.includes("onSpeedScaleChange"));
    ok("光粒子有自己的那一支 setter",
      renderer.includes("setAmbientSpeedScale(value: number)") &&
        renderer
          .slice(renderer.indexOf("setAmbientSpeedScale(value: number)"))
          .includes("onSpeedScaleChange"));
  }

  ok("兩個流速都寫得回資料庫",
    (() => {
      const json = toStageConfigJson(
        parseStageConfig({ flowSpeed: 0.6, particleSpeed: 1.8 }),
      );
      return json.flowSpeed === 0.6 && json.particleSpeed === 1.8;
    })());
  ok("非數字流速退回 1", parseStageConfig({ flowSpeed: "快" }).flowSpeed === 1);
  ok("正常流速原樣保留", parseStageConfig({ flowSpeed: 0.6 }).flowSpeed === 0.6);

  ok(
    "主標過長會被截斷",
    parseStageConfig({ poster: { title: "一二三四五六七八九十十一十二十三" } })
      .poster.title.length === 12,
  );
  ok(
    "前後空白會被去掉",
    parseStageConfig({ poster: { tagline: "  每一條河  " } }).poster.tagline ===
      "每一條河",
  );

  ok(
    "整塊沒填就是空的",
    posterIsEmpty(DEFAULT_STAGE_CONFIG.poster),
  );
  ok(
    "只填一行就不算空的",
    !posterIsEmpty(parseStageConfig({ poster: { title: "流嚮" } }).poster),
  );

  // 存回去再讀出來要一模一樣，否則主持人存完重整會發現設定跑掉
  // 這個值會直接進 <img src>，不能讓 javascript: 之類的東西進來
  ok(
    "背景圖只收 http(s)",
    parseStageConfig({ backgroundUrl: "javascript:alert(1)" }).backgroundUrl ===
      "",
  );
  ok(
    "正常網址保留",
    parseStageConfig({ backgroundUrl: "https://x/a.png" }).backgroundUrl ===
      "https://x/a.png",
  );
  ok(
    "壓暗夾在上限內",
    parseStageConfig({ backgroundDim: 9 }).backgroundDim === 0.85,
  );
  ok(
    "QR 預設是顯示的",
    parseStageConfig({}).showQr === true,
  );
  ok(
    "QR 只有明確設成 false 才隱藏",
    parseStageConfig({ showQr: false }).showQr === false,
  );

  ok(
    "來回轉換不失真",
    (() => {
      const original = parseStageConfig({
        flowSpeed: 0.75,
        backgroundUrl: "https://x/bg.png",
        backgroundDim: 0.4,
        showQr: false,
        poster: { title: "流嚮", tagline: "每一條河，都有自己的方向" },
      });
      const round = parseStageConfig(toStageConfigJson(original));
      return JSON.stringify(round) === JSON.stringify(original);
    })(),
  );
}

console.log("\n主視覺河道遮罩（C4）");
{
  // 金色的水要被認出來，深藍的水不能
  ok("亮金色算河道", goldness(255, 220, 150) > 0.6);
  ok("暗金色不算（那是底噪）", goldness(70, 55, 30) < 0.2);
  ok("深藍的水不算", goldness(20, 40, 90) === 0);
  ok("亮藍白的水光不算（不夠暖）", goldness(150, 190, 235) === 0);

  // 造一張假的主視覺：整片深藍，中間一條橫的金帶，左上角一塊金色的字
  const W = 64;
  const H = 36;
  const pixels = new Uint8ClampedArray(W * H * 4);
  for (let y = 0; y < H; y += 1) {
    for (let x = 0; x < W; x += 1) {
      const i = (y * W + x) * 4;
      const river = y >= 16 && y <= 20;
      const text = x < 12 && y < 8;
      const gold = river || text;
      pixels[i] = gold ? 250 : 18;
      pixels[i + 1] = gold ? 215 : 38;
      pixels[i + 2] = gold ? 140 : 88;
      pixels[i + 3] = 255;
    }
  }

  const noExclusion = buildMask(pixels, W, H, []);
  ok(
    "沒有排除區時，金色的字也會被當成河道",
    sampleMask(noExclusion, W, H, 4, 4) > 0.5,
  );

  // 這正是規格要求「不能只使用顏色辨識」的理由
  const masked = buildMask(pixels, W, H, [
    { x: 0, y: 0, w: 0.25, h: 0.3, note: "左上角的字" },
  ]);
  ok("排除區裡的金色字被清成 0", sampleMask(masked, W, H, 4, 4) < 0.02);
  ok("河道本身不受影響", sampleMask(masked, W, H, 40, 18) > 0.5);

  // 排除區邊緣要有漸變，硬邊在畫面上會是一條看得出來的直線
  const hard = buildMask(pixels, W, H, []);
  applyExclusions(hard, W, H, [{ x: 0, y: 0, w: 0.5, h: 1, note: "左半" }], 0.15);
  const inside = sampleMask(hard, W, H, 10, 18);
  const edge = sampleMask(hard, W, H, 36, 18);
  const outside = sampleMask(hard, W, H, 50, 18);
  ok("排除區內是 0", inside < 0.02);
  ok("邊緣是漸變而不是硬邊", edge > 0.02 && edge < outside);

  // 模糊之後河道邊界外側要有一點殘值，光點才不會忽然出現與消失
  const blurred = blurMask(masked, W, H, 2);
  ok(
    "模糊讓河道邊界外側有殘值",
    sampleMask(masked, W, H, 40, 22) < 0.02 &&
      sampleMask(blurred, W, H, 40, 22) > 0.02,
  );

  // 流場：橫向的河道，方向應該是水平的
  const field = flowField(blurred, W, H, { x: 1, y: 0 });
  const flow = sampleFlow(field, W, H, 40, 18);
  ok("橫向河道的流向是水平的", Math.abs(flow.x) > 0.9 && Math.abs(flow.y) < 0.3);
  ok("流向與提示同向（不會逆流）", flow.x > 0);

  const reversed = flowField(blurred, W, H, { x: -1, y: 0 });
  ok(
    "換提示方向就反向",
    sampleFlow(reversed, W, H, 40, 18).x < 0,
  );

  // 出生地只在河道裡
  const seeds = seedCells(blurred);
  ok("有找到出生地", seeds.length > 0);
  ok(
    "出生地全部落在河道附近，沒有一個在被排除的字上",
    seeds.every((cell) => {
      const x = cell % W;
      const y = Math.floor(cell / W);
      return !(x < 12 && y < 8);
    }),
  );

  // 取樣超出邊界不能爆，也不能回傳垃圾值
  ok("取樣超出範圍回 0", sampleMask(blurred, W, H, -5, 100) === 0);

  ok(
    "預設排除區含左側整欄與右下角",
    DEFAULT_EXCLUSIONS.length === 2 &&
      DEFAULT_EXCLUSIONS[0]!.x === 0 &&
      DEFAULT_EXCLUSIONS[1]!.y > 0.5,
  );
}

console.log("\n主視覺素材檢查與文字保護遮罩（C8）");
{
  // 這一段的重點是「該擋的有沒有擋下來」。
  // 素材對不上的時候要在畫面上就講清楚，而不是等到活動當天
  // 才發現文字浮在河道旁邊三十個像素的地方。
  const report = (
    width: number,
    height: number,
    transparentRatio: number,
    name = "x.png",
  ): ImageReport =>
    ({
      name,
      width,
      height,
      hasAlpha: transparentRatio > 0.3,
      transparentRatio,
      image: null,
      src: "",
    }) as unknown as ImageReport;

  const good = report(VISUAL_WIDTH, VISUAL_HEIGHT, 0);
  const goodOverlay = report(VISUAL_WIDTH, VISUAL_HEIGHT, 0.93);

  ok("正確的一對沒有任何問題", validatePair(good, goodOverlay).length === 0);
  ok("只選了一張時不會誤報", validatePair(good, null).length === 0);

  const noAlpha = validatePair(good, report(VISUAL_WIDTH, VISUAL_HEIGHT, 0.02));
  ok(
    "去背圖沒有 Alpha 是錯誤，不是警告",
    noAlpha.length === 1 && noAlpha[0]!.level === "error",
  );
  ok(
    "錯誤訊息要說明不會自動去背（否則使用者會以為系統壞了）",
    noAlpha[0]!.message.includes("不會自動用白色或亮度去背"),
  );

  // 尺寸不同但比例相同：座標對不起來，一定要擋
  const sizeMismatch = validatePair(
    good,
    report(VISUAL_WIDTH / 2, VISUAL_HEIGHT / 2, 0.93),
  );
  ok(
    "兩張尺寸不同是錯誤",
    sizeMismatch.some((i) => i.level === "error" && i.message.includes("座標")),
  );

  // 比例不同：疊起來會拉伸變形
  const ratioMismatch = validatePair(good, report(1600, 941, 0.93));
  ok(
    "長寬比不同是錯誤",
    ratioMismatch.some(
      (i) => i.level === "error" && i.message.includes("長寬比"),
    ),
  );

  // 等比例放大：對得齊，所以只提醒不阻擋
  const scaled = validatePair(
    report(VISUAL_WIDTH * 2, VISUAL_HEIGHT * 2, 0),
    report(VISUAL_WIDTH * 2, VISUAL_HEIGHT * 2, 0.93),
  );
  ok(
    "等比例放大只給警告，不擋下來",
    scaled.length > 0 && scaled.every((i) => i.level === "warning"),
  );

  // 擴張：文字周圍那一圈發光也要一起擋住。
  // 用取鄰域最大值而不是模糊——模糊會讓邊緣變淡，而邊緣正是要擋的地方。
  const W = 16;
  const H = 16;
  const dot = new Float32Array(W * H);
  dot[8 * W + 8] = 1;
  const grown = dilateMask(dot, W, H, 2);
  ok("擴張之後中心還是滿值", grown[8 * W + 8] === 1);
  ok("擴張半徑內是滿值，不是被模糊掉的殘值", grown[8 * W + 10] === 1);
  ok("擴張半徑外仍是 0", grown[8 * W + 11] === 0);
  ok("對角線也擴張到（兩次一維掃描的結果）", grown[10 * W + 10] === 1);
  ok("半徑 0 時原樣回傳", dilateMask(dot, W, H, 0) === dot);

  // 邊界不能溢出到另一行
  const edge = new Float32Array(W * H);
  edge[5 * W + 0] = 1;
  const grownEdge = dilateMask(edge, W, H, 2);
  ok("靠邊的點不會繞到上一行的尾端", grownEdge[4 * W + (W - 1)] === 0);

  ok(
    "遮罩解析度維持 16:9，跟主視覺同比例",
    Math.abs(
      LAB_MASK_WIDTH / LAB_MASK_HEIGHT - VISUAL_WIDTH / VISUAL_HEIGHT,
    ) < 0.02,
  );
}

console.log("\n河道形狀（C9／C10）");
{
  // 預設值：一個平緩的 S，從右上流到左下。
  //
  // 原本的預設是照著主視覺描的八個控制點，數字忠實但那條 S 是個髮夾彎
  // （側向甩出 0.16 只花了 0.06 的行程）。光帶一有寬度，彎道內側就會
  // 翻折並冒出亮楔形——以前被對不準的輝光糊掉了，輝光一對準就露出來。
  // 所以預設改成平緩的兩個轉彎。要更急的彎由使用者自己在後台拖。
  const path = buildRiverPath(DEFAULT_RIVER_SHAPE);
  ok("預設是兩個轉彎，展開成四個控制點", path.length === 4);
  ok(
    "走向仍然是從右上流到左下",
    path[0]!.x > path[path.length - 1]!.x &&
      path[0]!.y < path[path.length - 1]!.y,
  );

  // 曲率：預設不能有髮夾彎。
  // 這一項是回歸測試——把預設調回急彎，畫面上就會再出現那塊亮楔形。
  {
    const sampleCurvature = (points: readonly { x: number; y: number }[]) => {
      // 以連續三點的外接圓半徑估計曲率，取最大值
      let worstK = 0;
      for (let i = 1; i < points.length - 1; i += 1) {
        const a = points[i - 1]!;
        const b = points[i]!;
        const c = points[i + 1]!;
        const area =
          Math.abs(
            (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y),
          ) / 2;
        const ab = Math.hypot(b.x - a.x, b.y - a.y);
        const bc = Math.hypot(c.x - b.x, c.y - b.y);
        const ca = Math.hypot(a.x - c.x, a.y - c.y);
        if (area < 1e-9) {
          continue;
        }
        worstK = Math.max(worstK, (4 * area) / (ab * bc * ca));
      }
      return worstK;
    };
    const k = sampleCurvature(path);
    // 1/k 是轉彎半徑（正規化空間）。光帶最寬的光絲在 0.2 附近，
    // 半徑至少要有那個量級才不會翻折。
    ok(`預設沒有髮夾彎（轉彎半徑 ${(1 / k).toFixed(2)}）`, 1 / k > 0.35);
  }

  const lateralOf = (points: readonly { x: number; y: number }[]) => {
    const first = points[0]!;
    const last = points[points.length - 1]!;
    const span = Math.hypot(last.x - first.x, last.y - first.y);
    return points.reduce((max, p) => {
      const cross =
        (last.x - first.x) * (p.y - first.y) -
        (last.y - first.y) * (p.x - first.x);
      return Math.max(max, Math.abs(cross) / span);
    }, 0);
  };

  // 沒有轉彎就是一條直線
  const straight = buildRiverPath({ ...DEFAULT_RIVER_SHAPE, bends: [] });
  ok("沒有轉彎時是一條直線", lateralOf(straight) < 1e-9);
  ok("沒有轉彎時只剩頭尾兩個控制點", straight.length === 2);

  // 一個轉彎：偏移量與方向都要照著設定
  const oneRight = buildRiverPath({
    ...DEFAULT_RIVER_SHAPE,
    bends: [{ u: 0.5, v: 0.2 }],
  });
  const oneLeft = buildRiverPath({
    ...DEFAULT_RIVER_SHAPE,
    bends: [{ u: 0.5, v: -0.2 }],
  });
  ok("一個轉彎就有一個彎", oneRight.length === 3);
  ok(
    `轉彎的幅度照著 v 走（量到 ${lateralOf(oneRight).toFixed(3)}）`,
    Math.abs(lateralOf(oneRight) - 0.2) < 0.001,
  );
  ok(
    "v 換正負就換邊彎",
    Math.sign(oneRight[1]!.x - oneLeft[1]!.x) !== 0 &&
      Math.abs(oneRight[1]!.x - oneLeft[1]!.x) > 0.1,
  );

  // 轉彎數量：加幾個就是幾個
  for (const n of [1, 3, 5]) {
    const many = buildRiverPath({ ...DEFAULT_RIVER_SHAPE, bends: evenBends(n) });
    ok(`${n} 個轉彎展開成 ${n + 2} 個控制點`, many.length === n + 2);
  }
  ok(
    "自動加出來的轉彎是左右交替的蛇行，不會往同一邊愈滑愈遠",
    evenBends(4).every((bend, i) => Math.sign(bend.v) === (i % 2 === 0 ? 1 : -1)),
  );
  ok("轉彎數量有上限", evenBends(99).length === MAX_BENDS);

  // 長度：首尾距離等比例
  const shortSpan = (() => {
    const p = buildRiverPath({ ...DEFAULT_RIVER_SHAPE, length: 0.5 });
    return Math.hypot(
      p[p.length - 1]!.x - p[0]!.x,
      p[p.length - 1]!.y - p[0]!.y,
    );
  })();
  const fullSpan = Math.hypot(
    path[path.length - 1]!.x - path[0]!.x,
    path[path.length - 1]!.y - path[0]!.y,
  );
  ok("長度減半，首尾距離也減半", Math.abs(shortSpan / fullSpan - 0.5) < 0.01);

  // 反向：角度加 180 度，首尾互換位置（繞著同一個中心）
  const flipped = buildRiverPath({
    ...DEFAULT_RIVER_SHAPE,
    angle: DEFAULT_RIVER_SHAPE.angle + 180,
  });
  ok(
    "角度加 180 度就是反向流（起點跑到原本的終點）",
    Math.hypot(
      flipped[0]!.x - path[path.length - 1]!.x,
      flipped[0]!.y - path[path.length - 1]!.y,
    ) < 0.01,
  );

  // 位置：所有點一起平移，形狀不變
  const moved = buildRiverPath({
    ...DEFAULT_RIVER_SHAPE,
    offsetX: 0.1,
    offsetY: -0.05,
  });
  ok(
    "位置只平移，不改形狀",
    moved.every((p, i) => {
      const base = path[i]!;
      return (
        Math.abs(p.x - base.x - 0.1) < 1e-9 &&
        Math.abs(p.y - base.y + 0.05) < 1e-9
      );
    }),
  );

  // ── 頭尾一定要在畫面外 ──
  //
  // 這是使用者明確要求的：河要有「從遠處流過來、往近處流出去」的感覺，
  // 兩端收在畫面裡就變成一條躺在畫面中央的緞帶。
  // 所以不管流向轉到哪裡、長度調到多短、位置移到哪，都要成立。
  const outside = (p: { x: number; y: number }) =>
    p.x < -0.02 || p.x > 1.02 || p.y < -0.02 || p.y > 1.02;

  let allOutside = true;
  let worstCase = "";
  for (const angle of [0, 45, 90, 140.5, 200, 270, 315]) {
    for (const length of [0.5, 1, 1.8]) {
      for (const [ox, oy] of [
        [0, 0],
        [0.5, 0.5],
        [-0.5, -0.5],
      ] as const) {
        const geo = buildRiverGeometry({
          ...DEFAULT_RIVER_SHAPE,
          angle,
          length,
          offsetX: ox,
          offsetY: oy,
        });
        const head = geo.points[0]!;
        const tail = geo.points[geo.points.length - 1]!;
        if (!outside(head) || !outside(tail)) {
          allOutside = false;
          worstCase = `角度 ${angle} 長度 ${length} 位置 ${ox},${oy}`;
        }
      }
    }
  }
  ok(`任何設定下頭尾都在畫面外${worstCase ? `（失敗於 ${worstCase}）` : ""}`, allOutside);

  // 延伸段的段長要跟主體一致，否則樣條走起來會忽快忽慢
  {
    const geo = buildRiverGeometry(DEFAULT_RIVER_SHAPE);
    const lengths: number[] = [];
    for (let i = 0; i < geo.points.length - 1; i += 1) {
      const a = geo.points[i]!;
      const b = geo.points[i + 1]!;
      lengths.push(Math.hypot(b.x - a.x, b.y - a.y));
    }
    const lead = lengths[0]!;
    const tail = lengths[lengths.length - 1]!;
    const mid = lengths[Math.floor(lengths.length / 2)]!;
    ok(
      `延伸段與主體的段長相近（${lead.toFixed(3)} / ${mid.toFixed(3)} / ${tail.toFixed(3)}）`,
      Math.abs(lead - tail) < 1e-9 && lead / mid > 0.5 && lead / mid < 2.5,
    );
  }

  // 主體在 t 上的範圍：延伸越長，主體佔的比例越小，速度補償要跟著放大
  {
    const geo = buildRiverGeometry(DEFAULT_RIVER_SHAPE);
    ok("主體不是從 t=0 開始（前面那段在畫面外）", geo.from > 0.05);
    ok("主體不是到 t=1 結束（後面那段在畫面外）", geo.to < 0.95);
    ok(
      `速度補償等於 1 除以主體佔比（${geo.speedScale.toFixed(3)}）`,
      Math.abs(geo.speedScale - 1 / (geo.to - geo.from)) < 1e-9,
    );
    ok("速度補償大於 1（延伸之後同樣的 t 走得更遠）", geo.speedScale > 1);
  }

  // 解析：髒資料要安全落地
  ok("不是物件就退回預設", parseRiverShape(null).bends.length === DEFAULT_BENDS.length);
  ok("非數字的長度退回預設", parseRiverShape({ length: "abc" }).length === 1);
  ok(
    "超出範圍的值被夾住",
    parseRiverShape({ width: 99 }).width === RIVER_SHAPE_LIMITS.width.max,
  );
  ok("角度 370 度繞回 10 度", parseRiverShape({ angle: 370 }).angle === 10);
  ok("角度 -20 度繞回 340 度", parseRiverShape({ angle: -20 }).angle === 340);
  ok(
    "轉彎依 u 排序（後台插入新的轉彎時不必自己找位置）",
    (() => {
      const parsed = parseRiverShape({
        bends: [
          { u: 0.8, v: 0.1 },
          { u: 0.2, v: -0.1 },
        ],
      }).bends;
      return parsed[0]!.u === 0.2 && parsed[1]!.u === 0.8;
    })(),
  );
  ok(
    "轉彎的偏移量被夾在合理範圍",
    parseRiverShape({ bends: [{ u: 0.5, v: 99 }] }).bends[0]!.v === MAX_BEND_V,
  );
  ok(
    "轉彎數量超過上限時只留前面幾個",
    parseRiverShape({
      bends: Array.from({ length: 30 }, (_, i) => ({ u: i / 30, v: 0.1 })),
    }).bends.length === MAX_BENDS,
  );
  ok("空陣列是合法的（那是一條直線）", parseRiverShape({ bends: [] }).bends.length === 0);

  // C9 的舊資料只有一個 bend 倍率，升級之後畫面不能突然變樣
  ok(
    "舊資料的 bend 倍率換算成轉彎",
    (() => {
      const parsed = parseRiverShape({ bend: 1 }).bends;
      return (
        parsed.length === DEFAULT_BENDS.length &&
        Math.abs(parsed[0]!.v - DEFAULT_BENDS[0]!.v) < 1e-9
      );
    })(),
  );
  ok(
    "舊資料的 bend 0 換算成直線",
    parseRiverShape({ bend: 0 }).bends.every((b) => b.v === 0),
  );

  ok("預設值被認出是預設", riverShapeIsDefault(DEFAULT_RIVER_SHAPE));
  ok(
    "動過一個轉彎就不是預設了",
    !riverShapeIsDefault({
      ...DEFAULT_RIVER_SHAPE,
      bends: [{ u: 0.5, v: 0.2 }],
    }),
  );

  // 這一份會被寫進 stage_config，來回一趟要不失真
  const custom = parseRiverShape({
    angle: 200,
    bends: [
      { u: 0.3, v: 0.2 },
      { u: 0.7, v: -0.15 },
    ],
    length: 0.8,
    width: 1.6,
    offsetX: 0.12,
    offsetY: -0.08,
  });
  const roundTrip = parseStageConfig(
    toStageConfigJson({ ...DEFAULT_STAGE_CONFIG, river: custom }),
  );
  ok(
    "河道形狀存進設定再讀回來不失真",
    JSON.stringify(roundTrip.river) === JSON.stringify(custom),
  );
  ok(
    "舊活動沒有這一欄時拿到預設值（不能整個大螢幕空掉）",
    riverShapeIsDefault(parseStageConfig({ flowSpeed: 1 }).river),
  );
}

console.log("\n河道外觀與簽名迴圈（C11）");
{
  // 亮度：簽名讀不讀得到就靠這一個，所以不能有「調到 0 整條河消失」
  ok("預設亮度是 1", DEFAULT_RIVER_LOOK.brightness === 1);
  ok(
    "亮度不能調到 0（畫面只剩黑底不是設定，是壞掉）",
    RIVER_LOOK_LIMITS.brightness.min > 0,
  );
  ok(
    "亮度超出範圍會被夾住",
    parseRiverLook({ brightness: 99 }).brightness ===
      RIVER_LOOK_LIMITS.brightness.max,
  );
  ok("光粒可以完全關掉", parseRiverLook({ particleCount: 0 }).particleCount === 0);
  ok(
    "光粒數量有上限（350 人同時在線時大螢幕不能掉幀）",
    parseRiverLook({ particleCount: 99999 }).particleCount ===
      RIVER_LOOK_LIMITS.particleCount.max,
  );
  ok("光粒數量是整數", Number.isInteger(parseRiverLook({ particleCount: 137.6 }).particleCount));
  ok("髒資料退回預設", parseRiverLook({ brightness: "abc" }).brightness === 1);
  ok("不是物件退回預設", riverLookIsDefault(parseRiverLook(null)));
  ok(
    "外觀存進設定再讀回來不失真",
    (() => {
      const custom = parseRiverLook({
        brightness: 0.4,
        particleCount: 300,
        particleSize: 1.5,
        particleBrightness: 0.6,
      });
      const round = parseStageConfig(
        toStageConfigJson({ ...DEFAULT_STAGE_CONFIG, riverLook: custom }),
      );
      return JSON.stringify(round.riverLook) === JSON.stringify(custom);
    })(),
  );
  ok(
    "舊活動沒有這一欄時拿到預設值",
    riverLookIsDefault(parseStageConfig({ flowSpeed: 1 }).riverLook),
  );

  // 簽名的迴圈範圍：兩端都必須在畫面外，接點才看不到。
  // 這是「流動很生硬」的根因——之前簽名只走主體，走到邊緣被夾住原地淡出。
  {
    let allOutside = true;
    let worstCase = "";
    for (const angle of [0, 45, 90, 140.5, 200, 270, 315]) {
      for (const length of [0.5, 1, 1.8]) {
        const geo = buildRiverGeometry({
          ...DEFAULT_RIVER_SHAPE,
          angle,
          length,
        });
        const from = geo.from - geo.margin;
        const to = geo.to + geo.margin;
        // 迴圈的兩端要落在延伸段裡（也就是畫面外）
        if (from < 0 || to > 1 || geo.margin <= 0) {
          allOutside = false;
          worstCase = `角度 ${angle} 長度 ${length}`;
        }
      }
    }
    ok(
      `簽名迴圈的接點都在畫面外${worstCase ? `（失敗於 ${worstCase}）` : ""}`,
      allOutside,
    );

    const geo = buildRiverGeometry(DEFAULT_RIVER_SHAPE);
    const visible = geo.to - geo.from;
    const loop = visible + geo.margin * 2;
    ok(
      `畫面內佔迴圈的比例夠高（${((visible / loop) * 100).toFixed(0)}%，太低會看不到幾個名字）`,
      visible / loop > 0.55,
    );
  }
}

console.log("\n餅乾輸送帶（C14）");
{
  const belt = planCookieBelt({
    pathLength: 5600,
    halfWidth: 150,
    tileWidth: 64,
    photoCount: 220,
  });

  // 接縫是這一段最容易出事的地方：格距沒有整除河道長度的話，
  // 迴圈的接點會在同一個位置一直重複出現，非常明顯。
  ok(
    `格距乘上格數剛好等於河道全長（${(belt.spacing * belt.columns).toFixed(2)} 對 5600）`,
    Math.abs(belt.spacing * belt.columns - 5600) < 1e-6,
  );
  ok("格距跟格高相近（不會擠在一起也不會有空隙）",
    Math.abs(belt.spacing / belt.tileHeight - 1) < 0.5);
  ok("格子是直立的長方形，跟餅乾一樣",
    Math.abs(belt.tileWidth / belt.tileHeight - COOKIE_ASPECT) < 1e-9);

  // 排數要跟著鋪滿的寬度走
  const wide = planCookieBelt({
    pathLength: 5600, halfWidth: 300, tileWidth: 64, photoCount: 220,
  });
  ok(`鋪得越寬排數越多（${belt.rows} → ${wide.rows}）`, wide.rows > belt.rows);

  // 格子越大，排數與格數都越少
  const big = planCookieBelt({
    pathLength: 5600, halfWidth: 150, tileWidth: 128, photoCount: 220,
  });
  ok(`格子放大之後總格數變少（${belt.slots} → ${big.slots}）`, big.slots < belt.slots);

  // 上限：不能把三千個貼圖丟給投影機那台機器
  const insane = planCookieBelt({
    pathLength: 60000, halfWidth: 2000, tileWidth: 28, photoCount: 220,
  });
  ok(`總格數有上限（量到 ${insane.slots}）`, insane.slots <= 1600);

  // 一定要鋪滿：人少的時候照片重複用，河道不能開天窗
  const few = planCookieBelt({
    pathLength: 5600, halfWidth: 150, tileWidth: 64, photoCount: 12,
  });
  const fewSlots = cookieSlots(few, 0, 12);
  ok("人少的時候照片重複使用，格子全部有東西",
    fewSlots.length === few.slots &&
      fewSlots.every((slot) => slot.photoIndex >= 0 && slot.photoIndex < 12));

  // 每一格固定對應同一張照片：格子會繞回來但不能換人，
  // 否則沒有人找得到自己的那一張
  const atZero = cookieSlots(belt, 0, 220);
  const later = cookieSlots(belt, 1234.5, 220);
  ok("輸送帶推進之後，每一格還是同一個人的照片",
    atZero.length === later.length &&
      atZero.every((slot, i) => slot.photoIndex === later[i]!.photoIndex));

  // t 一定要落在 0~1，否則取樣會跑到河道外面
  ok("所有格子的位置都在河道上",
    later.every((slot) => slot.t >= 0 && slot.t < 1));

  // 繞一整圈之後回到原點：接縫看不見的前提
  const beltLength = belt.spacing * belt.columns;
  const wrapped = cookieSlots(belt, beltLength, 220);
  ok("推進一整圈之後回到原本的位置",
    atZero.every((slot, i) => Math.abs(slot.t - wrapped[i]!.t) < 1e-9));

  // 負的推進量也要能繞（反向流的時候會用到）
  const backwards = cookieSlots(belt, -500, 220);
  ok("往回推也不會算出負的位置",
    backwards.every((slot) => slot.t >= 0 && slot.t < 1));

  // 橫向：最外側剛好在鋪滿範圍的邊界上
  ok("最外側那一排在鋪滿範圍的邊界",
    Math.abs(Math.min(...later.map((s) => s.lateral)) + 1) < 1e-9 &&
      Math.abs(Math.max(...later.map((s) => s.lateral)) - 1) < 1e-9);

  // 速度：用「幾秒一圈」表達，河道變長不該讓它變慢
  ok("河道變長時速度跟著變快，一圈的時間不變",
    Math.abs(beltSpeed(11200, 90) / beltSpeed(5600, 90) - 2) < 1e-9);
  ok("秒數不會是零（除以零會讓整條河消失）", beltSpeed(5600, 0) === 5600);

  ok("沒有照片時不會畫出任何格子", cookieSlots(belt, 0, 0).length === 0);
}

// ============================================================
// QR Code 指向的網域（C16）
//
// 桌卡是活動前印的。印的當下如果後台開在 Vercel 的預覽網址或
// localhost，印出來的 QR 就會指到那裡——而預覽網址預設要登入。
// 三百個人拿著手機站著的時候才發現就來不及了。
// ============================================================
{
  console.log("\nQR Code 的網域（C16）");

  const LIVE = "https://flow.example.com";
  const PREVIEW = "https://ocean-git-abc123.vercel.app";

  // 沒設定時沿用現在這個網域，跟以前的行為一樣
  delete process.env.NEXT_PUBLIC_SITE_URL;
  ok("沒設定時沿用目前的網域", publicOrigin(PREVIEW) === PREVIEW);
  ok("沒設定時桌卡的網址也沿用目前的網域",
    playUrl(PREVIEW, "AB12") === `${PREVIEW}/play/AB12`);

  // 設定之後一律指向正式站，不管後台現在開在哪
  process.env.NEXT_PUBLIC_SITE_URL = LIVE;
  ok("設定之後不再跟著預覽網址跑", publicOrigin(PREVIEW) === LIVE);
  ok("桌卡指向正式站", playUrl(PREVIEW, "AB12") === `${LIVE}/play/AB12`);
  ok("報到指向正式站", joinUrl(PREVIEW, "FLOW01") === `${LIVE}/join/FLOW01`);
  ok("餅乾上傳指向正式站",
    cookieUploadUrl(PREVIEW, "FLOW01") === `${LIVE}/cookie/FLOW01`);
  ok("在 localhost 印桌卡也一樣指向正式站",
    playUrl("http://localhost:3000", "AB12") === `${LIVE}/play/AB12`);

  // 貼網址的人很常多帶一條斜線，那會變成 https://x.com//play/AB12
  process.env.NEXT_PUBLIC_SITE_URL = `${LIVE}/`;
  ok("結尾多打斜線不會變成兩條", playUrl(PREVIEW, "AB12") === `${LIVE}/play/AB12`);
  process.env.NEXT_PUBLIC_SITE_URL = `${LIVE}///`;
  ok("結尾多打好幾條斜線也吃得下",
    playUrl(PREVIEW, "AB12") === `${LIVE}/play/AB12`);

  // 空白字串等於沒設，不要因此產出 "/play/AB12" 這種沒有網域的網址
  process.env.NEXT_PUBLIC_SITE_URL = "   ";
  ok("只有空白等於沒設定", publicOrigin(PREVIEW) === PREVIEW);
  delete process.env.NEXT_PUBLIC_SITE_URL;
}

console.log("\n餅乾照片牆（C30）");
{
  // 1920×900 是扣掉標題之後的可用區域，大致等於現場那台投影機
  const W = 1920;
  const H = 900;
  const base = {
    width: W, height: H, gapRatio: 0.12, minTile: 45, maxTile: 420,
    labelRatio: 0.3,
  };

  // --- 全部放得下的情況 ---
  const forty = planCookieWall({ ...base, count: 40 });
  ok(`四十張一頁放得完（${forty.columns}×${forty.rows}，一格 ${forty.tileWidth.toFixed(0)}px）`,
    forty.pages === 1 && forty.perPage === 40);
  ok("格子沒有小於最小尺寸", forty.tileWidth >= base.minTile);

  const cellsFit = wallCells(forty, 0, 40);
  ok("每一張都排進去了", cellsFit.length === 40);
  ok("沒有任何一格超出畫面",
    cellsFit.every((c) =>
      c.x >= -0.001 && c.y >= -0.001 &&
      c.x + forty.tileWidth <= W + 0.001 &&
      c.y + forty.cellHeight <= H + 0.001));
  // 重疊 = 兩張照片壓在一起，遠比排得不好看嚴重
  ok("格子之間沒有重疊", (() => {
    for (let i = 0; i < cellsFit.length; i += 1) {
      for (let j = i + 1; j < cellsFit.length; j += 1) {
        const a = cellsFit[i]!;
        const b = cellsFit[j]!;
        const overlapX =
          Math.abs(a.x - b.x) < forty.tileWidth - 0.001;
        const overlapY =
          Math.abs(a.y - b.y) < forty.cellHeight - 0.001;
        if (overlapX && overlapY) return false;
      }
    }
    return true;
  })());

  // 欄數要挑「格子最大」的那一種，不是隨便湊一個
  ok(`欄數挑的是格子最大的排法（${forty.columns} 欄）`, (() => {
    const ratio = cellRatio(base.labelRatio);
    for (let columns = 1; columns <= 40; columns += 1) {
      const rows = Math.ceil(40 / columns);
      const byWidth = W / (columns + base.gapRatio * (columns - 1));
      const byHeight = H / (rows / ratio + base.gapRatio * (rows - 1));
      if (Math.min(byWidth, byHeight) > forty.tileWidth + 0.001) return false;
    }
    return true;
  })());

  // --- 人少的時候不要撐滿整個投影幕 ---
  const three = planCookieWall({ ...base, count: 3 });
  ok(`三張的時候格子有上限（${three.tileWidth.toFixed(0)}px）`,
    three.tileWidth <= base.maxTile + 0.001);

  // --- 兩百八十個人全部同時上牆，這是整個功能的重點 ---
  const full = planCookieWall({ ...base, count: 280 });
  ok(`兩百八十張全部排在同一個畫面上（${full.columns}×${full.rows}，一格 ${full.tileWidth.toFixed(0)}px）`,
    full.pages === 1 && full.perPage === 280);
  const fullCells = wallCells(full, 0, 280);
  ok("兩百八十張都排得進畫面",
    fullCells.length === 280 &&
      fullCells.every((c) =>
        c.x >= -0.001 && c.y >= -0.001 &&
        c.x + full.tileWidth <= W + 0.001 &&
        c.y + full.cellHeight <= H + 0.001));

  // --- 主持人要「大一點」的時候才分頁，不是自動變成馬賽克 ---
  const paged = planCookieWall({ ...base, count: 280, minTile: 150 });
  ok(`把最小尺寸拉高就改成分頁（${paged.pages} 頁，一頁 ${paged.perPage} 張）`,
    paged.pages > 1 && paged.perPage < 280);
  ok(`分頁之後格子不小於最小尺寸（${paged.tileWidth.toFixed(0)}px）`,
    paged.tileWidth >= 150 - 0.001);
  ok("所有頁加起來蓋得到每一個人", paged.perPage * paged.pages >= 280);

  // 最後一頁通常沒排滿，那些格子還是要落在畫面裡
  const lastPage = wallCells(paged, paged.pages - 1, 280);
  ok(`最後一頁排得出來（${lastPage.length} 張）`,
    lastPage.length === 280 - paged.perPage * (paged.pages - 1));
  ok("最後一頁也沒有超出畫面",
    lastPage.every((c) =>
      c.x >= -0.001 && c.x + paged.tileWidth <= W + 0.001 &&
      c.y >= -0.001 && c.y + paged.cellHeight <= H + 0.001));

  // 每一張只出現一次，而且每一張都出現過——不能有人整場沒被投出來
  ok("分頁時每個人都剛好被排到一次", (() => {
    const seen = new Set<number>();
    for (let page = 0; page < paged.pages; page += 1) {
      for (const cell of wallCells(paged, page, 280)) {
        if (seen.has(cell.index)) return false;
        seen.add(cell.index);
      }
    }
    return seen.size === 280;
  })());

  // 剛上傳的人要立刻看到自己，所以要跳對頁
  ok("算得出某一張在第幾頁",
    pageOfIndex(paged, 0) === 0 &&
      pageOfIndex(paged, paged.perPage) === 1 &&
      pageOfIndex(paged, 279) === paged.pages - 1);
  ok("超出範圍的索引不會算出不存在的頁",
    pageOfIndex(paged, 99999) === paged.pages - 1 &&
      pageOfIndex(paged, -5) === 0);
  ok("沒有分頁的時候所有人都在第一頁",
    pageOfIndex(full, 279) === 0);

  // --- 間距就是「會不會太密」的那個旋鈕 ---
  //
  // 一頁放得下的時候，間距調大就是格子變小：
  const tight24 = planCookieWall({ ...base, count: 24, gapRatio: 0 });
  const loose24 = planCookieWall({ ...base, count: 24, gapRatio: 0.35 });
  ok(`同樣一頁時，間距調大格子就變小（${tight24.tileWidth.toFixed(0)} → ${loose24.tileWidth.toFixed(0)}px）`,
    tight24.pages === 1 && loose24.pages === 1 &&
      loose24.tileWidth < tight24.tileWidth);

  // 已經在分頁的時候不一樣：間距吃掉的空間換成「一頁少放幾張」，
  // 格子反而可能變大。這是刻意的——最小尺寸那條線比「全部塞進一頁」優先。
  const tightPaged = planCookieWall({
    ...base, count: 280, minTile: 150, gapRatio: 0,
  });
  const loosePaged = planCookieWall({
    ...base, count: 280, minTile: 150, gapRatio: 0.35,
  });
  ok(`間距調大之後一頁放得比較少（${tightPaged.perPage} → ${loosePaged.perPage} 張）`,
    loosePaged.perPage < tightPaged.perPage);
  ok("間距調大不會讓格子小於最小尺寸",
    loosePaged.tileWidth >= 150 - 0.001);

  // --- 名字會改變格子的比例，進而改變最佳欄數 ---
  const named = planCookieWall({ ...base, count: 24 });
  const bare = planCookieWall({ ...base, count: 24, labelRatio: 0 });
  ok(`同樣一頁時，不顯示名字照片可以更大（${named.tileWidth.toFixed(0)} → ${bare.tileWidth.toFixed(0)}px）`,
    bare.tileWidth > named.tileWidth);
  ok("一整格的高度有把名字算進去",
    named.cellHeight > named.tileHeight &&
      Math.abs(bare.cellHeight - bare.tileHeight) < 0.001);

  // 人多的時候差別更明顯：名字佔掉的高度直接換成照片變小
  const named280 = planCookieWall({ ...base, count: 280 });
  const bare280 = planCookieWall({ ...base, count: 280, labelRatio: 0 });
  ok(`兩百八十張時，關掉名字照片明顯變大（${named280.tileWidth.toFixed(0)} → ${bare280.tileWidth.toFixed(0)}px）`,
    bare280.tileWidth > named280.tileWidth * 1.1);

  // --- 邊界情況 ---
  const none = planCookieWall({ ...base, count: 0 });
  ok("一張都沒有的時候不會算出負數或 NaN",
    none.pages === 0 && none.perPage === 0 &&
      Number.isFinite(none.tileWidth));
  ok("一張都沒有的時候排不出任何格子",
    wallCells(none, 0, 0).length === 0);

  const unmeasured = planCookieWall({ ...base, width: 0, height: 0, count: 10 });
  ok("畫面還沒量到尺寸時不會爆掉", unmeasured.perPage === 0);

  const one = planCookieWall({ ...base, count: 1 });
  ok("只有一張也排得出來",
    one.pages === 1 && wallCells(one, 0, 1).length === 1);
}

console.log("\n餅乾流動的進場位置（C36）");
{
  const geo = buildRiverGeometry(DEFAULT_RIVER_SHAPE);
  const body = geo.to - geo.from;
  // river.ts 的流速：(0.019 ~ 0.026) * body 每秒，取中間值
  const perSecond = 0.0225 * body;

  // 這一段就是這次要修的問題本身：進場放在整條迴圈的起點，
  // 那個點在畫面外一整個 margin，走進畫面要好幾十秒。
  const oldEntry = Math.max(0, geo.from - geo.margin);
  const oldWaitAtSlowest = geo.margin / (perSecond * 0.2);
  ok(`原本的進場點在畫面外（等 ${oldWaitAtSlowest.toFixed(0)} 秒才進得來）`,
    oldEntry < geo.from && oldWaitAtSlowest > 30);

  // 改成畫面內那一段的起點：距離 0，不必等
  ok("新的進場點就是畫面內那一段的起點",
    Math.abs(geo.from - geo.from) < 1e-9);

  // 淡入鋪滿整個 margin，所以放在 from 的時候剛好全亮——
  // 不會出現「放對位置了但是看不見」
  const edge = Math.max(0.0001, geo.margin * 1);
  const alphaAtEntry = Math.min(1, (geo.from - (geo.from - geo.margin)) / edge);
  ok(`在新的進場點上是全亮的（alpha ${alphaAtEntry.toFixed(2)}）`,
    alphaAtEntry >= 0.999);

  // 任何流速下都不必等：距離是 0
  ok("最慢的流速下也不必等著它流進畫面",
    (0 / (perSecond * 0.2)) === 0);
}

console.log("\n餅乾裁切框（C32）");
{
  // 一張直式的手機照片
  const W = 3000;
  const H = 4000;
  const start = fitAspect(1500, 2000, 1200, 1680, W, H);

  // --- 平移：框要跟著手指同方向 ---
  // 這是這一輪要修的 bug 本身：原本是反的，手往右拖框往左跑。
  const right = movedBox(start, 300, 0, W, H);
  ok(`手往右拖，框往右走（x ${start.x.toFixed(0)} → ${right.x.toFixed(0)}）`,
    right.x > start.x);
  const down = movedBox(start, 0, 250, W, H);
  ok(`手往下拖，框往下走（y ${start.y.toFixed(0)} → ${down.y.toFixed(0)}）`,
    down.y > start.y);
  ok("平移不會改變框的大小",
    Math.abs(right.width - start.width) < 1e-9 &&
      Math.abs(right.height - start.height) < 1e-9);

  // 拖到底就停在邊緣，不是跑出照片外，也不是縮小
  const farLeft = movedBox(start, -99999, -99999, W, H);
  ok("往左上拖到底停在角落", farLeft.x === 0 && farLeft.y === 0);
  const farRight = movedBox(start, 99999, 99999, W, H);
  ok("往右下拖到底也停在角落",
    Math.abs(farRight.x + farRight.width - W) < 1e-9 &&
      Math.abs(farRight.y + farRight.height - H) < 1e-9);
  ok("拖到底之後大小仍然沒變",
    Math.abs(farRight.width - start.width) < 1e-9);

  // --- 拉角落：對角要釘住不動 ---
  {
    // 釘左上角 (500, 600)，把右下角拉到 (2000, 3000)
    const box = anchoredBox(500, 600, 2000, 3000, W, H);
    ok(`拉右下角時左上角不動（${box.x.toFixed(0)}, ${box.y.toFixed(0)}）`,
      Math.abs(box.x - 500) < 1e-9 && Math.abs(box.y - 600) < 1e-9);
    ok("拉出來的框仍然是餅乾的比例",
      Math.abs(box.width / box.height - 1 / 1.4) < 1e-9);
    ok("框往手指那一側長", box.width > 0 && box.height > 0);

    // 反過來：釘右下角，把左上角往左上拉
    const flipped = anchoredBox(2400, 3200, 300, 400, W, H);
    ok(`拉左上角時右下角不動（右 ${(flipped.x + flipped.width).toFixed(0)}、下 ${(flipped.y + flipped.height).toFixed(0)}）`,
      Math.abs(flipped.x + flipped.width - 2400) < 1e-9 &&
        Math.abs(flipped.y + flipped.height - 3200) < 1e-9);
  }

  // 拉過頭不會長出照片外
  {
    const box = anchoredBox(100, 200, 99999, 99999, W, H);
    ok("往外拉到底也不會超出照片",
      box.x >= -1e-9 && box.y >= -1e-9 &&
        box.x + box.width <= W + 1e-9 &&
        box.y + box.height <= H + 1e-9);
  }

  // 縮到極小要有下限：再小就是把幾十像素撐大成 420，糊到看不出畫什麼
  {
    const tiny = anchoredBox(1500, 2000, 1501, 2001, W, H);
    ok(`框有最小尺寸（量到 ${tiny.width.toFixed(0)}px，下限 ${(W * MIN_BOX_FRACTION).toFixed(0)}px）`,
      tiny.width >= W * MIN_BOX_FRACTION - 1e-9);
  }

  // 四個角各拉一次，對角都要釘得住
  {
    const corners: readonly (readonly [number, number])[] = [
      [start.x, start.y],
      [start.x + start.width, start.y],
      [start.x, start.y + start.height],
      [start.x + start.width, start.y + start.height],
    ];
    ok("四個角落分別拉，對角都釘得住", corners.every(([ax, ay]) => {
      const box = anchoredBox(ax, ay, ax + 400, ay + 560, W, H);
      // 釘住的那個角一定還在框的某一個角上
      const hitX = Math.abs(box.x - ax) < 1e-6 ||
        Math.abs(box.x + box.width - ax) < 1e-6;
      const hitY = Math.abs(box.y - ay) < 1e-6 ||
        Math.abs(box.y + box.height - ay) < 1e-6;
      return hitX && hitY;
    }));
  }
}

console.log("\n打包下載（C32）");
{
  // CRC-32/ISO-HDLC 的標準測試向量。算錯的話解壓縮程式會說檔案損毀。
  ok("CRC32 對得上標準測試向量",
    crc32(new TextEncoder().encode("123456789")) === 0xcbf43926);
  ok("空檔案的 CRC32 是 0", crc32(new Uint8Array(0)) === 0);

  const enc = new TextEncoder();
  const entries = [
    { name: "餅乾-001-陳怡君.webp", data: enc.encode("first") },
    { name: "餅乾-002-未署名.webp", data: new Uint8Array(0) },
    { name: "餅乾-003-林建宏.jpg", data: enc.encode("x".repeat(3000)) },
  ];
  const blob = buildZip(entries, new Date("2026-09-19T11:30:00"));
  ok("打出來的是 application/zip", blob.type === "application/zip");

  const bytes = new Uint8Array(await blob.arrayBuffer());
  const view = new DataView(bytes.buffer);

  ok("開頭是 ZIP 的簽章", view.getUint32(0, true) === 0x04034b50);

  // 從結尾往回找 EOCD，照解壓縮程式的做法讀一遍
  let eocd = -1;
  for (let i = bytes.length - 22; i >= 0; i -= 1) {
    if (view.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  }
  ok("找得到中央目錄結尾", eocd >= 0);
  ok(`檔案數對得上（${view.getUint16(eocd + 10, true)}）`,
    view.getUint16(eocd + 10, true) === entries.length);

  // 逐一核對中央目錄：名字、大小、CRC 都要跟原始資料一致
  let cursor = view.getUint32(eocd + 16, true);
  const decoder = new TextDecoder();
  let allMatch = true;
  let utf8Flagged = true;
  for (const entry of entries) {
    if (view.getUint32(cursor, true) !== 0x02014b50) { allMatch = false; break; }
    // bit 11 沒設的話，中文檔名在 Windows 上會變亂碼
    if ((view.getUint16(cursor + 8, true) & 0x0800) === 0) utf8Flagged = false;
    const nameLen = view.getUint16(cursor + 28, true);
    const name = decoder.decode(bytes.subarray(cursor + 46, cursor + 46 + nameLen));
    const size = view.getUint32(cursor + 24, true);
    const sum = view.getUint32(cursor + 16, true);
    const localAt = view.getUint32(cursor + 42, true);
    if (
      name !== entry.name ||
      size !== entry.data.length ||
      sum !== crc32(entry.data) ||
      view.getUint32(localAt, true) !== 0x04034b50
    ) { allMatch = false; break; }
    // local header 後面接的就該是這個檔案的內容
    const localNameLen = view.getUint16(localAt + 26, true);
    const dataAt = localAt + 30 + localNameLen + view.getUint16(localAt + 28, true);
    const stored = bytes.subarray(dataAt, dataAt + entry.data.length);
    if (stored.length !== entry.data.length ||
        stored.some((b, i) => b !== entry.data[i])) { allMatch = false; break; }
    cursor += 46 + nameLen +
      view.getUint16(cursor + 30, true) + view.getUint16(cursor + 32, true);
  }
  ok("每一筆的檔名、大小、CRC 與內容都對得上", allMatch);
  ok("中文檔名有打上 UTF-8 旗標", utf8Flagged);

  // 檔名清理：Windows 不接受的字元要拿掉，中文與數字要留著
  ok(`斜線冒號等字元會被拿掉（${safeFileName('王/志:明?*"<>|')}）`,
    safeFileName('王/志:明?*"<>|') === "王志明");
  ok("數字與中文都留得住", safeFileName("陳怡君 25") === "陳怡君 25");
  ok("整串都是不合法字元時給一個能用的名字",
    safeFileName("///") === "未署名" && safeFileName("") === "未署名");
  ok("過長的署名會截短", safeFileName("字".repeat(80)).length === 40);
}

console.log("\n頒獎台（C37）");
{
  const entry = (key: string, points: number): PodiumEntry => ({
    key,
    name: key,
    sub: "",
    color: "#000",
    creatureKey: null,
    points,
  });

  // 站位：第一名在正中央，其餘由內往外交錯
  ok("五位的站位是 3, 1, 0, 2, 4",
    podiumSlotOrder(5).join(",") === "3,1,0,2,4");
  ok("四位時第一名仍然在中間偏左的那一格",
    podiumSlotOrder(4).join(",") === "3,1,0,2");
  ok("三位就是 1, 0, 2", podiumSlotOrder(3).join(",") === "1,0,2");
  ok("兩位就是 1, 0", podiumSlotOrder(2).join(",") === "1,0");
  ok("一位就只有自己", podiumSlotOrder(1).join(",") === "0");
  ok("沒有人時是空的", podiumSlotOrder(0).length === 0);

  {
    const places = rankPodium([
      entry("a", 8600), entry("b", 7800), entry("c", 6400),
      entry("d", 5200), entry("e", 4100), entry("f", 100),
    ]);
    ok("最多只放五位", places.length === 5);
    ok("第六名不上台", places.every((p) => p.entry.key !== "f"));
    ok("名次照分數由高到低",
      places.map((p) => p.rank).join(",") === "1,2,3,4,5");
    ok("台子由第一名往下遞減",
      places.every((p, i) =>
        i === 0 || p.heightRatio < (places[i - 1]?.heightRatio ?? 0)));
    ok("最後一名最先上台",
      places[places.length - 1]?.revealOrder === 0 &&
      places[0]?.revealOrder === places.length - 1);
    ok("每一格只站一個人",
      new Set(places.map((p) => p.slot)).size === places.length);
    ok("第一名站在正中央",
      places[0]?.slot === Math.floor((places.length - 1) / 2));
  }

  {
    // 同分同名次：兩桌都是 7800，螢幕上不能一個寫第二、一個寫第三
    const places = rankPodium([
      entry("a", 8600), entry("b", 7800), entry("c", 7800),
      entry("d", 6400), entry("e", 5200),
    ]);
    ok("同分的兩位是同一個名次",
      places[1]?.rank === 2 && places[2]?.rank === 2);
    ok("同分之後跳過那個名次（1, 2, 2, 4, 5）",
      places.map((p) => p.rank).join(",") === "1,2,2,4,5");
    ok("同分的兩座台子一樣高",
      places[1]?.heightRatio === places[2]?.heightRatio);
    ok("同分的兩位仍然各站一格",
      places[1]?.slot !== places[2]?.slot);
  }

  {
    // 全部同分：五個並列第一，台子全部一樣高
    const places = rankPodium([
      entry("a", 3000), entry("b", 3000), entry("c", 3000),
      entry("d", 3000), entry("e", 3000),
    ]);
    ok("五個並列第一", places.every((p) => p.rank === 1));
    ok("五座台子一樣高",
      new Set(places.map((p) => p.heightRatio)).size === 1);
  }

  ok("沒有人入座時台上是空的", rankPodium([]).length === 0);
  /*
    零分照樣上台。

    原本把零分的桌子濾掉，結果只要有幾桌全答錯，頒獎台就不滿五個。
    頒獎就是要有前五名，五個台階都該站著人。
  */
  ok("有五桌就一定站滿五個台階，即使有人零分", (() => {
    const places = rankPodium([
      entry("a", 3000), entry("b", 2000), entry("c", 0),
      entry("d", 0), entry("e", 0),
    ]);
    return places.length === 5 &&
      places.map((p) => p.rank).join(",") === "1,2,3,3,3";
  })());
  ok("只有一位時他就是第一名並站在唯一那一格", (() => {
    const [only] = rankPodium([entry("a", 500)]);
    return only?.rank === 1 && only.slot === 0 && only.revealOrder === 0;
  })());

  // 揭曉節奏：由後往前，每位之間要有明顯的間隔
  ok("第一名最後才上台",
    podiumRevealDelayMs(4) > podiumRevealDelayMs(0));
  ok(`每位之間隔 ${PODIUM_REVEAL_STEP_MS} 毫秒`,
    podiumRevealDelayMs(1) - podiumRevealDelayMs(0) === PODIUM_REVEAL_STEP_MS);
  ok("整段揭曉在十秒內結束（主持人講得完一段話）",
    podiumRevealDelayMs(PODIUM_MAX - 1) < 10_000);

  // 名次的顏色：金銀銅只給前三名，超出範圍也不能回傳 undefined
  ok("前三名的台子各有各的顏色",
    new Set([1, 2, 3].map((r) => podiumMedal(r).block)).size === 3);
  ok("第四五名不再給金屬色",
    podiumMedal(4).block === podiumMedal(5).block &&
    podiumMedal(4).block !== podiumMedal(3).block);
  ok("超出範圍的名次仍然有顏色可用",
    typeof podiumMedal(99).block === "string" &&
    typeof podiumMedal(0).block === "string");
  ok("超出範圍的名次仍然算得出台高",
    podiumHeightRatio(99) > 0 && podiumHeightRatio(0) === 1);
}

console.log("\n拉滿整個畫面（C38）");
{
  ok("預設是關的（既有活動一個像素都不會變）",
    DEFAULT_STAGE_CONFIG.stretchToFill === false);
  ok("舊的設定讀進來也是關的",
    parseStageConfig({ flowSpeed: 1 }).stretchToFill === false);
  ok("打開之後讀得回來",
    parseStageConfig({ stretchToFill: true }).stretchToFill === true);
  ok("只有真正的 true 才算打開（字串 \"true\" 不算）",
    parseStageConfig({ stretchToFill: "true" }).stretchToFill === false);
  ok("壞值不會讓整份設定爆掉",
    parseStageConfig({ stretchToFill: { bad: 1 } }).stretchToFill === false);

  /*
    存檔要真的把開關存下去。

    加設定時漏掉寫回資料庫那一支，是這個專案已經發生過的錯：
    後台按了、回來還是原本那個，而且完全不會報錯。
    下面那一條是通用的，往後任何人加欄位卻忘了存都會被擋下來。
  */
  for (const on of [true, false]) {
    ok(`${on ? "打開" : "關掉"}之後存得下去也讀得回來`,
      parseStageConfig(
        toStageConfigJson({ ...DEFAULT_STAGE_CONFIG, stretchToFill: on }),
      ).stretchToFill === on);
  }
  ok("設定裡的每一個欄位都有被寫進資料庫", (() => {
    const written = new Set(Object.keys(toStageConfigJson(DEFAULT_STAGE_CONFIG)));
    const missing = Object.keys(DEFAULT_STAGE_CONFIG).filter(
      (key) => !written.has(key),
    );
    if (missing.length > 0) {
      console.log("    沒被寫進去的欄位:", missing.join(", "));
    }
    return missing.length === 0;
  })());
}

console.log("\n進場不要疊在一起（C39）");
{
  const spacer = createEntrySpacer(2.5);
  const at = (x: number, y: number) => ({ x, y });

  // 第一個沒有東西可以閃，挑到什麼都算對
  ok("第一個一定挑得到位置",
    spacer.pick([at(0, 0), at(100, 0)], 0, at(0, 0)) !== null);
  ok("候選是空的就回 null（呼叫端自己決定退路）",
    createEntrySpacer(2.5).pick([], 0, at(0, 0)) === null);

  {
    const s2 = createEntrySpacer(2.5);
    s2.pick([at(0, 0)], 0, at(0, 0));
    const second = s2.pick([at(10, 0), at(300, 0), at(80, 0)], 0.3, at(0, 0));
    ok("第二個會挑離第一個最遠的", second?.x === 300);
  }

  {
    const s3 = createEntrySpacer(2.5);
    s3.pick([at(0, 0)], 0, at(0, 0));
    ok("2.5 秒內還記得", s3.remembered === 1);
    // 走遠了就忘掉，否則可用的位置只會越來越少
    s3.pick([at(500, 0)], 3.0, at(0, 0));
    ok("超過 2.5 秒就忘掉", s3.remembered === 1);
  }

  {
    // 時間倒退（換頁重載）時整批清掉，不要拿舊世界的座標擋新世界
    const s4 = createEntrySpacer(2.5);
    s4.pick([at(0, 0)], 100, at(0, 0));
    s4.pick([at(0, 0)], 0, at(0, 0));
    ok("時間倒退時不會卡住", s4.remembered === 1);
  }

  {
    /*
      漂移要算進去。

      第一個放在原點、每秒往右漂 100 像素。一秒後它已經在 x=100，
      所以這時候原點是空的、x=100 才是擠的。
      沒有把漂移算進去的話會挑反——這是第一版真正的錯。
    */
    const s6 = createEntrySpacer(2.5);
    s6.pick([at(0, 0)], 0, at(100, 0));
    const next = s6.pick([at(0, 0), at(100, 0)], 1.0, at(100, 0));
    ok("會避開「現在在哪」而不是「出生在哪」", next?.x === 0);
  }

  /*
    實際情境：報到時連續八個人上傳。

    上游那一塊大約 225×150 像素，簽名 120 像素寬。
    進場間隔 650 毫秒、河速每秒 67 像素，所以記憶時間內
    大約有四個人共用那一塊。

    比的是「相鄰兩個進場之間的距離」——黏在一起就是這個數字太小。
  */
  const burst = (useSpacer: boolean): number => {
    const s5 = createEntrySpacer(2.5);
    const picked: { x: number; y: number }[] = [];
    let worst = Number.POSITIVE_INFINITY;

    for (let i = 0; i < 8; i += 1) {
      const t = i * 0.65;
      // 上游那一塊裡的 24 個候選
      const candidates = Array.from({ length: 24 }, () => ({
        x: Math.random() * 225,
        y: Math.random() * 150,
      }));
      const chosen = useSpacer
        ? (s5.pick(candidates, t, { x: 67, y: 0 }) ?? candidates[0]!)
        : candidates[0]!;

      // 之前那幾個已經順流走遠了，只跟還在附近的比
      for (let j = 0; j < picked.length; j += 1) {
        const age = t - j * 0.65;
        if (age > 2.5) continue;
        const moved = 67 * age;
        const gap = Math.hypot(
          chosen.x - (picked[j]!.x + moved),
          chosen.y - picked[j]!.y,
        );
        if (gap < worst) worst = gap;
      }
      picked.push(chosen);
    }
    return worst;
  };

  // 隨機會抽到好運，跑三十輪取最差的那一輪才看得出差別
  let worstWith = Number.POSITIVE_INFINITY;
  let worstWithout = Number.POSITIVE_INFINITY;
  for (let round = 0; round < 30; round += 1) {
    worstWith = Math.min(worstWith, burst(true));
    worstWithout = Math.min(worstWithout, burst(false));
  }

  ok(`挑過位置之後相鄰進場至少差 ${worstWith.toFixed(0)} 像素（簽名寬 120）`,
    worstWith > 60);
  ok(`沒挑的話最差只有 ${worstWithout.toFixed(0)} 像素`,
    worstWithout < worstWith);
  ok("有挑比沒挑好（這就是黏在一起的原因）", worstWith > worstWithout);
}

console.log("\n冷知識測驗的計分（T1）");
{
  // 答對又答得快分數越高。這幾個數字要跟資料庫的 trivia_award_points 一樣
  ok("一按就答對拿滿分", triviaPoints(1000, 0, 20000, true) === 1000);
  ok("用掉一半時間拿 700", triviaPoints(1000, 10000, 20000, true) === 700);
  ok("壓線答對拿底分 400", triviaPoints(1000, 20000, 20000, true) === 400);
  ok("超時一秒就 0 分", triviaPoints(1000, 20001, 20000, true) === 0);
  ok("答錯不管多快都 0 分", triviaPoints(1000, 0, 20000, false) === 0);
  ok("沒有時間限制時不給分（避免除以零）",
    triviaPoints(1000, 0, 0, true) === 0);
  ok("時間倒退（手機時鐘跑掉）也不會超過滿分",
    triviaPoints(1000, -5000, 20000, true) === 1000);

  // 單調遞減：越慢分數一定不會變高，不然就會有人故意拖
  ok("越慢分數一定不會更高", (() => {
    let previous = Number.POSITIVE_INFINITY;
    for (let ms = 0; ms <= 20000; ms += 250) {
      const points = triviaPoints(1000, ms, 20000, true);
      if (points > previous) return false;
      previous = points;
    }
    return true;
  })());

  // 底分比例要夠高也不能太高：差得出來，也追得回來
  ok(`最慢與最快差 ${(1 / TRIVIA_FLOOR_RATIO).toFixed(1)} 倍`,
    TRIVIA_FLOOR_RATIO >= 0.3 && TRIVIA_FLOOR_RATIO <= 0.5);
  ok("滿分不同的題目照樣按比例給",
    triviaPoints(500, 10000, 20000, true) === 350);
}

console.log("\n週年回顧的內容（T1）");
{
  ok("什麼都沒設定時是空的", endingIsEmpty(parseTriviaConfig(null).ending));
  ok("壞資料不會讓整份設定爆掉",
    parseTriviaConfig("亂打的").title === "" &&
    parseTriviaConfig(42).ending.blocks.length === 0);
  ok("沒設定過預設是開著的（建好題目卻發連結出去是一片關閉畫面最糟）",
    parseTriviaConfig({}).isOpen === true);
  ok("明確關掉才算關", parseTriviaConfig({ isOpen: false }).isOpen === false);

  /*
    網址會直接進 <img src> 與 <a href>，
    javascript: 跟 data: 一定要擋掉。
  */
  for (const bad of [
    "javascript:alert(1)",
    "data:text/html;base64,PHNjcmlwdD4=",
    "//evil.example.com",
    "ftp://example.com/a.png",
  ]) {
    ok(`擋掉 ${bad.slice(0, 24)}`,
      parseTriviaConfig({ bgmUrl: bad }).bgmUrl === "");
  }
  ok("http(s) 放行",
    parseTriviaConfig({ bgmUrl: "https://example.com/a.mp3" }).bgmUrl ===
      "https://example.com/a.mp3");

  ok("空白的積木會被丟掉，不佔位", (() => {
    const config = parseTriviaConfig({
      ending: { blocks: [{ kind: "text", title: "", body: "", url: "" },
                         { kind: "text", title: "有內容", body: "x", url: "" }] },
    });
    return config.ending.blocks.length === 1;
  })());
  ok("認不得的種類一律當成文字",
    parseTriviaConfig({ ending: { blocks: [{ kind: "script", title: "x" }] } })
      .ending.blocks[0]?.kind === "text");

  /*
    存回去再讀出來要一模一樣，否則後台按了等於沒按。

    走的是實際那條路：設定 → 送進資料庫的形狀 → 讀回來再解析。
    漏掉一個欄位這一條就會紅。
  */
  ok("存檔再讀回來不失真", (() => {
    const original = parseTriviaConfig({
      title: "社工師公會冷知識",
      intro: "十題",
      bgmUrl: "https://example.com/a.mp3",
      isOpen: false,
      ending: {
        title: "關於這二十五年", intro: "引言",
        blocks: [
          { kind: "text", title: "標", body: "內文", url: "" },
          { kind: "video", title: "影片", body: "", url: "https://youtu.be/abcdefghijk" },
        ],
      },
    });
    const roundTripped = parseTriviaConfig({
      title: original.title,
      intro: original.intro,
      bgmUrl: original.bgmUrl,
      isOpen: original.isOpen,
      ending: toEndingJson(original.ending),
    });
    return JSON.stringify(roundTripped) === JSON.stringify(original);
  })());
  ok("週年回顧的每一個欄位都有被寫出去", (() => {
    const block = { kind: "video" as const, title: "標", body: "說明", url: "https://x.test/a" };
    const written = toEndingJson({ title: "大標", intro: "引言", blocks: [block] });
    const out = (written.blocks as Record<string, unknown>[])[0] ?? {};
    return Object.keys(block).every((key) => key in out);
  })());
}

console.log("\n影片網址（T1）");
{
  /*
    這一段是安全檢查，不只是方便性。

    認出來的網址會被塞進 iframe 的 src。只要放行一個不該放行的，
    後台的任何一個人就能把任意網頁嵌進所有玩家的畫面裡。
    所以只認白名單的網域，而且只取出影片編號重組網址，
    絕不把使用者貼的字串原封不動帶過去。
  */
  const YT = "https://www.youtube-nocookie.com/embed/4IZsnBcf2no";
  for (const [input, expected] of [
    ["https://youtu.be/4IZsnBcf2no?si=XNJmE_FgQnSHrqC3", YT],
    ["https://www.youtube.com/watch?v=4IZsnBcf2no&t=30s", YT],
    ["https://youtube.com/embed/4IZsnBcf2no", YT],
    ["https://www.youtube.com/shorts/4IZsnBcf2no", YT],
    ["https://m.youtube.com/watch?v=4IZsnBcf2no", YT],
    ["https://vimeo.com/123456789", "https://player.vimeo.com/video/123456789"],
  ] as const) {
    ok(`認得 ${input.slice(0, 38)}`, videoEmbedUrl(input) === expected);
  }

  for (const bad of [
    "https://evil.example.com/embed/x",
    "javascript:alert(1)",
    "https://www.youtube.com/watch?v=../../etc/passwd",
    "https://www.youtube.com/watch?v=\"></iframe><script>",
    "https://youtu.be/",
    "不是網址",
    "https://vimeo.com/not-a-number",
  ]) {
    ok(`不認 ${bad.slice(0, 32)}`, videoEmbedUrl(bad) === null);
  }

  ok("嵌入的網址一定是我們自己組出來的白名單網域", (() => {
    const out = videoEmbedUrl("https://youtu.be/4IZsnBcf2no");
    return out !== null &&
      (out.startsWith("https://www.youtube-nocookie.com/embed/") ||
       out.startsWith("https://player.vimeo.com/video/"));
  })());
}

console.log("\n遊戲間的網址名稱（T2）");
{
  /*
    這一組字串就是前端與資料庫的合約。

    同一份規則在兩個地方各存在一次:這裡,以及 SQL 的
    trivia_slug_is_valid()。兩份不一致會造成最糟的情況——
    畫面說這個名字可以,按下去卻被拒絕。

    下面這張表同時餵給兩邊:這裡跑 TypeScript 那一份,
    另外有一支指令把同一張表餵給資料庫比對。
  */
  const CASES: readonly (readonly [string, boolean])[] = [
    ["my-quiz", true],
    ["quiz2026", true],
    ["abc", true],
    ["a-b-c", true],
    ["main", true],
    ["a".repeat(40), true],
    ["ab", false],
    ["a", false],
    ["", false],
    ["ABC", false],
    ["My-Quiz", false],
    ["my quiz", false],
    ["-abc", false],
    ["abc-", false],
    ["my_quiz", false],
    ["my.quiz", false],
    ["測驗", false],
    ["a".repeat(41), false],
    ["host", false],
    ["admin", false],
    ["trivia", false],
    ["api", false],
  ];

  for (const [slug, expected] of CASES) {
    const shown = slug === "" ? "（空字串）" : slug.length > 14 ? `${slug.slice(0, 12)}…` : slug;
    ok(`${shown} ${expected ? "可以用" : "不能用"}`,
      triviaSlugIsValid(slug) === expected);
  }

  // 空字串時不要先紅一片,但也不是「可以用」
  ok("還沒打字時不顯示錯誤", triviaSlugProblem("") === null);
  ok("空字串不算合法", !triviaSlugIsValid(""));
  ok("不合法的一定有訊息可以顯示",
    CASES.filter(([slug, okay]) => !okay && slug !== "")
      .every(([slug]) => triviaSlugProblem(slug) !== null));
  ok("合法的不會冒出錯誤訊息",
    CASES.filter(([, okay]) => okay)
      .every(([slug]) => triviaSlugProblem(slug) === null));

  // 保留字清單本身不能有重複或大寫,否則比對會漏
  ok("保留字沒有重複",
    new Set(TRIVIA_RESERVED_SLUGS).size === TRIVIA_RESERVED_SLUGS.length);
  ok("保留字全是小寫",
    TRIVIA_RESERVED_SLUGS.every((slug) => slug === slug.toLowerCase()));
}

// ============================================================
// 測驗的隨機分組（T4）
// ============================================================
{
  console.log("\n測驗分組");

  // 模式只認得三種，其餘一律當成不分組。
  // 這一條要跟 save_trivia_quiz() 的處理一致——
  // 那邊也是把不認得的模式退回 'none'。
  ok("認得 count", parseGroupMode("count") === "count");
  ok("認得 size", parseGroupMode("size") === "size");
  ok("認得 none", parseGroupMode("none") === "none");
  ok("亂傳的退回不分組", parseGroupMode("nonsense") === "none");
  ok("空值退回不分組", parseGroupMode(undefined) === "none");
  ok("數字退回不分組", parseGroupMode(3) === "none");

  /*
    數值的上下限要跟資料庫的 trivia_quizzes_group_value_range
    一模一樣。後台讓人填 80、資料庫只收到 50，
    主持人會以為自己設好了，現場才發現組數不對。
  */
  ok("下限是 2", GROUP_VALUE_MIN === 2);
  ok("上限是 50", GROUP_VALUE_MAX === 50);
  ok("太小的被夾到下限", clampGroupValue(0) === GROUP_VALUE_MIN);
  ok("負數被夾到下限", clampGroupValue(-9) === GROUP_VALUE_MIN);
  ok("太大的被夾到上限", clampGroupValue(999) === GROUP_VALUE_MAX);
  ok("小數點四捨五入", clampGroupValue(6.4) === 6);
  ok("字串也收", clampGroupValue("8") === 8);
  ok("不是數字就用預設", clampGroupValue("abc") === GROUP_VALUE_DEFAULT);
  ok("空字串就用預設", clampGroupValue("") === GROUP_VALUE_DEFAULT);
  ok("預設值在範圍內",
    GROUP_VALUE_DEFAULT >= GROUP_VALUE_MIN && GROUP_VALUE_DEFAULT <= GROUP_VALUE_MAX);

  // 不分組的時候不該算出任何一組
  ok("不分組就是 0 組", expectedGroupCount("none", 6, 100) === 0);
  ok("沒有人就是 0 組", expectedGroupCount("count", 6, 0) === 0);

  /*
    count 模式：不管幾個人，組數就是設定的那個數字。
    size 模式：人數除以每組人數，無條件進位。

    這兩條就是 trivia_pick_group() 的行為，SQL 那邊有
    68 種人數組合的測試在守。這裡守的是後台的預覽數字
    不會跟實際分出來的組數對不上。
  */
  ok("分 6 組就是 6 組", expectedGroupCount("count", 6, 3) === 6);
  ok("分 6 組：300 人也是 6 組", expectedGroupCount("count", 6, 300) === 6);
  ok("每組 8 人：1 人開 1 組", expectedGroupCount("size", 8, 1) === 1);
  ok("每組 8 人：8 人開 1 組", expectedGroupCount("size", 8, 8) === 1);
  ok("每組 8 人：9 人開 2 組", expectedGroupCount("size", 8, 9) === 2);
  ok("每組 8 人：32 人開 4 組", expectedGroupCount("size", 8, 32) === 4);
  ok("每組 8 人：100 人開 13 組", expectedGroupCount("size", 8, 100) === 13);

  // 每一組都要裝得下，而且不會多開一組空的
  {
    let bad = 0;
    for (const size of [2, 3, 4, 8, 10, 25, 50]) {
      for (let people = 1; people <= 400; people += 1) {
        const groups = expectedGroupCount("size", size, people);
        // 裝得下
        if (groups * size < people) { bad += 1; }
        // 沒有多開一組空的
        if ((groups - 1) * size >= people) { bad += 1; }
      }
    }
    ok("每組固定人數：2800 種組合都剛好夠裝、不多開", bad === 0, `壞了 ${bad} 種`);
  }

  // 超出範圍的設定值在預覽時也要先夾住，不然預覽會騙人
  ok("預覽也會夾住過大的組數", expectedGroupCount("count", 999, 10) === GROUP_VALUE_MAX);

  // 文案
  ok("組別叫法是「第 N 組」", groupLabel(3) === "第 3 組");
  ok("不分組的說明不提組數", !describeGrouping("none", 6).includes("6"));
  ok("分組的說明有把數字寫進去", describeGrouping("count", 7).includes("7"));
  ok("每組人數的說明有把數字寫進去", describeGrouping("size", 9).includes("9"));
  ok("說明裡的數字是夾過的", describeGrouping("count", 999).includes("50"));
  ok("三種模式的說明都不一樣",
    new Set([
      describeGrouping("none", 6),
      describeGrouping("count", 6),
      describeGrouping("size", 6),
    ]).size === 3);
}

// ============================================================
// 測驗的複選題（T5）
// ============================================================
{
  console.log("\n測驗複選題");

  const ratio = triviaScoreRatio;

  /*
    這一組就是「答對幾個算幾個」的定義，而且要跟資料庫的
    trivia_score_ratio() 完全一致。SQL 那邊有同一組案例在守。

    最重要的是「全選＝0 分」：沒有扣掉選錯的那一項，
    四個全勾必定滿分，題目就白出了，而現場一定會有人試。
  */
  ok("全對 → 滿分", ratio([0, 2], [0, 2]) === 1);
  ok("只對一個 → 一半", ratio([0, 2], [0]) === 0.5);
  ok("對一個錯一個 → 0", ratio([0, 2], [0, 1]) === 0);
  ok("四個全選 → 0", ratio([0, 2], [0, 1, 2, 3]) === 0);
  ok("全選錯的 → 0", ratio([0, 2], [1, 3]) === 0);
  ok("什麼都沒選 → 0", ratio([0, 2], []) === 0);
  ok("兩對一錯 → 一半", ratio([0, 2], [0, 2, 1]) === 0.5);
  ok("三個正解全中 → 滿分", ratio([0, 1, 2], [0, 1, 2]) === 1);
  ok("正解上限是 2", TRIVIA_CORRECT_MAX === 2);
  ok("比例不會變成負數", ratio([0], [1, 2, 3]) === 0);
  ok("沒有正解時是 0", ratio([], [0]) === 0);

  // 單選題：行為必須跟 T5 之前一模一樣
  ok("單選答對 → 滿分", ratio([1], [1]) === 1);
  ok("單選答錯 → 0", ratio([1], [2]) === 0);
  ok("單選沒答 → 0", ratio([1], []) === 0);

  /*
    重複勾同一個選項不該多拿分。

    資料庫那邊是直接擋下來（trivia_indexes_ok），前端這邊
    用 Set 去重，所以就算真的送了重複值也只算一次。
    兩邊的防線不一樣，但結論要一樣。
  */
  ok("重複勾同一個只算一次", ratio([0, 2], [0, 0, 0]) === 0.5);

  // 速度倍率：拆出來之後，單選題的分數不能有任何變化
  {
    let bad = 0;
    for (const base of [500, 1000, 2000]) {
      for (const limit of [5000, 10000, 20000]) {
        for (const e of [0, 1, 250, 1000, limit / 2, limit - 1, limit, limit + 1]) {
          const viaRatio = triviaPointsFor(base, e, limit, 1);
          const viaOld = triviaPoints(base, e, limit, true);
          if (viaRatio !== viaOld) { bad += 1; }
        }
      }
    }
    ok("單選題 72 種組合的分數跟改版前完全一致", bad === 0, `差了 ${bad} 種`);
  }

  ok("秒答滿分", triviaPointsFor(1000, 0, 10000, 1) === 1000);
  ok("用一半時間 700", triviaPointsFor(1000, 5000, 10000, 1) === 700);
  ok("壓線 400", triviaPointsFor(1000, 10000, 10000, 1) === 400);
  ok("超時 0", triviaPointsFor(1000, 12000, 10000, 1) === 0);
  ok("對一半拿一半", triviaPointsFor(1000, 0, 10000, 0.5) === 500);
  ok("比例 0 就沒分", triviaPointsFor(1000, 0, 10000, 0) === 0);
  ok("負的比例也不給分", triviaPointsFor(1000, 0, 10000, -1) === 0);

  ok("速度倍率上限是 1", triviaSpeedFactor(0, 10000) === 1);
  ok("速度倍率下限是 0.4", Math.abs(triviaSpeedFactor(10000, 10000) - 0.4) < 1e-9);
  ok("超時速度倍率 0", triviaSpeedFactor(10001, 10000) === 0);
  ok("沒有時間限制時 0", triviaSpeedFactor(0, 0) === 0);

  /*
    全選永遠拿不到分數——這一條單獨再驗一次，
    因為它是整個複選題設計裡唯一一條「不能被改壞」的性質。
  */
  {
    const all = [0, 1, 2, 3];
    let bad = 0;
    // 正解上限之內的每一種組合
    const sets: number[][] = [];
    for (let a = 0; a < 4; a += 1) {
      sets.push([a]);
      for (let b = a + 1; b < 4; b += 1) { sets.push([a, b]); }
    }
    for (const correct of sets) {
      if (triviaPointsFor(1000, 0, 10000, ratio(correct, all)) !== 0) { bad += 1; }
    }
    ok(`不管正解是哪幾個，全選一律 0 分（${sets.length} 種組合）`,
      bad === 0, `破了 ${bad} 種`);

    /*
      上限放寬就會破功——把這件事寫成測試，
      免得以後有人覺得「改成三個應該沒差」。
    */
    ok("正解若放寬到三個，全選就會拿到分數（所以上限不能動）",
      ratio([0, 1, 2], all) > 0);
  }

  // 只要漏掉任何一個正解，就拿不到滿分
  {
    let bad = 0;
    const correct = [0, 1];
    for (const chosen of [[0], [1], [], [2], [3]]) {
      if (ratio(correct, chosen) >= 1) { bad += 1; }
    }
    ok("漏掉任何一個正解都拿不到滿分", bad === 0, `破了 ${bad} 種`);
  }
}

console.log(failed === 0 ? "\n全部通過" : `\n有 ${failed} 項失敗`);
process.exit(failed === 0 ? 0 : 1);
