"use client";

import { useCallback, useEffect, useState } from "react";
import {
  listSessionRoster,
  movePlayerToTeam,
  type RosterPlayer,
} from "@/lib/game/api";
import type { Team } from "@/lib/game/types";

/**
 * 各組名單，可以把人搬到別組（C42）。
 *
 * 隨機分組分完之後，現場一定會有要手動調的情況：一家人想同一組、
 * 報到時走錯桌、某一組臨時少兩個人。沒有這個的話，主持人只能叫
 * 那個人重掃別人的桌卡。
 *
 * 搬動的方式刻意做兩種：
 *
 *   拖拉   滑鼠上最直覺，但手機與平板的瀏覽器對原生拖拉的支援
 *          很不一致，常常按半天沒反應。
 *   點兩下 先點人、再點要去的那一組。到哪裡都會動。
 *
 * 只做拖拉的話，主持人在現場拿平板操作時會以為壞掉；
 * 只做點兩下的話，坐在電腦前的人會覺得這介面很笨。所以兩種都給。
 */

interface TeamRosterProps {
  readonly sessionId: string;
  readonly teams: readonly Team[];
  /** 搬完之後讓外面重抓一次，隊伍人數才會跟著變 */
  readonly onMoved: () => void;
}

export function TeamRoster({ sessionId, teams, onMoved }: TeamRosterProps) {
  const [roster, setRoster] = useState<RosterPlayer[]>([]);
  const [picked, setPicked] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [note, setNote] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  const reload = useCallback(async () => {
    setRoster(await listSessionRoster(sessionId));
  }, [sessionId]);

  useEffect(() => {
    let cancelled = false;
    const load = async () => {
      // 讓狀態更新脫離 effect 的同步階段
      await Promise.resolve();
      try {
        const rows = await listSessionRoster(sessionId);
        if (!cancelled) {
          setRoster(rows);
        }
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : String(e));
        }
      } finally {
        if (!cancelled) {
          setLoaded(true);
        }
      }
    };
    void load();
    return () => {
      cancelled = true;
    };
  }, [sessionId]);

  const move = useCallback(
    (playerId: string, teamId: string) => {
      setBusy(true);
      setError(null);
      setNote(null);
      void (async () => {
        try {
          const done = await movePlayerToTeam(playerId, teamId);
          if (done.fromTableNo === done.toTableNo) {
            setNote(null);
          } else {
            setNote(
              `${done.displayName}：第 ${done.fromTableNo} 組 → 第 ${done.toTableNo} 組` +
                (done.wasCaptain ? "（他原本是隊長，標記已清掉）" : ""),
            );
          }
          setPicked(null);
          await reload();
          onMoved();
        } catch (e) {
          setError(e instanceof Error ? e.message : String(e));
        } finally {
          setBusy(false);
        }
      })();
    },
    [reload, onMoved],
  );

  if (!loaded) {
    return (
      <div className="mt-7 border-t border-ink-800 pt-6">
        <p className="text-xs text-ink-500">名單載入中…</p>
      </div>
    );
  }

  return (
    <div className="mt-7 border-t border-ink-800 pt-6">
      <div className="flex flex-wrap items-baseline justify-between gap-2">
        <p className="text-xs text-ink-400">各組名單（{roster.length} 人）</p>
        {picked ? (
          <span className="text-xs text-signal-400">
            已選起來，點一下要去的那一組
          </span>
        ) : null}
      </div>

      <p className="mt-2 text-xs leading-relaxed text-ink-500">
        把名字拖到別組就換組。用手機或平板的話改成點兩下：先點名字、
        再點那一組的標題。搬動時隊長標記會清掉，已經拿到的分數會跟著走。
      </p>

      {error ? (
        <p className="mt-3 text-xs leading-relaxed text-alert-500">{error}</p>
      ) : null}
      {note ? <p className="mt-3 text-xs text-signal-400">{note}</p> : null}

      {roster.length === 0 ? (
        <p className="mt-5 text-xs text-ink-500">
          還沒有人掃碼進來。大家進來之後這裡就會列出名單。
        </p>
      ) : (
        <div className="mt-5 grid gap-3 sm:grid-cols-2 lg:grid-cols-3">
          {teams.map((team) => {
            const members = roster.filter((p) => p.teamId === team.id);
            return (
              <div
                key={team.id}
                onDragOver={(e) => {
                  // 不擋掉預設行為的話，整個區塊不會被當成可以放的地方
                  e.preventDefault();
                }}
                onDrop={(e) => {
                  e.preventDefault();
                  const id = e.dataTransfer.getData("text/plain");
                  if (id !== "" && !busy) {
                    move(id, team.id);
                  }
                }}
                className="rounded-lg border border-ink-800 bg-ink-950/60 p-4"
              >
                <button
                  type="button"
                  disabled={busy || picked === null}
                  onClick={() => {
                    if (picked !== null) {
                      move(picked, team.id);
                    }
                  }}
                  className={`flex w-full items-center gap-2 rounded px-2 py-1.5 text-left transition-colors duration-300 ease-world ${
                    picked !== null
                      ? "cursor-pointer bg-signal-900/30 hover:bg-signal-900/60"
                      : ""
                  }`}
                >
                  <span
                    className="size-2.5 shrink-0 rounded-full"
                    style={{ backgroundColor: team.color }}
                  />
                  <span className="flex-1 text-sm text-ink-200">
                    {team.name}
                  </span>
                  <span className="text-xs text-ink-500 tabular-nums">
                    {members.length} 人
                  </span>
                </button>

                <ul className="mt-2 space-y-1">
                  {members.map((p) => (
                    <li key={p.playerId}>
                      <button
                        type="button"
                        draggable={!busy}
                        onDragStart={(e) => {
                          e.dataTransfer.setData("text/plain", p.playerId);
                          e.dataTransfer.effectAllowed = "move";
                        }}
                        disabled={busy}
                        onClick={() =>
                          setPicked((current) =>
                            current === p.playerId ? null : p.playerId,
                          )
                        }
                        className={`w-full cursor-grab rounded border px-3 py-1.5 text-left text-xs transition-colors duration-300 ease-world disabled:opacity-40 ${
                          picked === p.playerId
                            ? "border-signal-500 bg-signal-900/40 text-ink-100"
                            : "border-ink-800 bg-ink-900/60 text-ink-300 hover:border-ink-700"
                        }`}
                      >
                        {p.displayName}
                        {p.isCaptain ? (
                          <span className="ml-2 text-[0.65rem] text-signal-400">
                            隊長
                          </span>
                        ) : null}
                      </button>
                    </li>
                  ))}
                  {members.length === 0 ? (
                    <li className="px-3 py-1.5 text-xs text-ink-600">
                      （沒有人）
                    </li>
                  ) : null}
                </ul>
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
