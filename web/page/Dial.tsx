import type { Level } from "./types";

const levels: Level[] = ["idle", "low", "medium", "ideal", "over", "wayOver"];
export const levelWords = { idle: "idle", low: "low", medium: "medium", ideal: "ideal", over: "over", wayOver: "way over" };

const reach = 120, spacing = 45, half = 22;
/** Along the dial's edge between two angles, clockwise from straight up. */
function arc(from: number, to: number) {
  const point = (angle: number) => {
    const turn = angle * Math.PI / 180;
    return `${(10 + 8.5 * Math.sin(turn)).toFixed(3)} ${(10 - 8.5 * Math.cos(turn)).toFixed(3)}`;
  };
  return `M${point(from)}A8.5 8.5 0 ${to - from > 180 ? 1 : 0} 1 ${point(to)}`;
}

/** The menu bar's speed dial (MenuImage.swift): the zone the rate is in, and a needle unless it is idle. */
export function Dial({ level }: { level?: Level }) {
  const zone = level ? levels.indexOf(level) : 0;
  const angle = (zone - 3) * spacing;
  return <svg className={"dial " + (level ?? "")} aria-hidden="true" viewBox="0 0 20 16" width={20} height={16}
    fill="none" strokeWidth="2.75" strokeLinecap="round">
    <path d={arc(-reach, reach)} stroke={level === "idle" ? "currentColor" : "var(--rail)"} />
    {zone > 0 && <>
      <path d={arc(zone === 1 ? -reach : angle - half, zone === 5 ? reach : angle + half)} stroke="currentColor" />
      <g fill="var(--t)" stroke="none">
        <path d="M8.55 10L9.08 5.25Q9.15 4.35 10 4.35Q10.85 4.35 10.92 5.25L11.45 10Z" transform={`rotate(${angle} 10 10)`} />
        <circle cx="10" cy="10" r="2" />
      </g>
    </>}
  </svg>;
}
