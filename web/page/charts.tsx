import { useLayoutEffect, useRef, useState, type ReactNode, type RefObject } from "react";
import { dayOf, onHour, rate, shortTime, week, zoned } from "./format";
import { Crosshair, useInspection } from "./Inspection";
import { Learning } from "./Learning";
import { useMorph } from "./morph";
import { averaged, averageName, empty, horizon, runs, valueAt, type Point } from "./reading";
import { names, type Week } from "./types";

/** Whether the plans last the week at the last day's rate, or when they run out. `short` is for the drop-down. */
export function outlook(w: Week): { text: string; short?: string; tone?: "afloat" | "out" | "spending" } {
  if (w.signedOut) return { text: "Signed out" };
  if (w.stale) return { text: "Old reading" };
  if (w.due) return { text: "Resets any minute", short: "Any minute" };
  const [first] = empty(w);
  if (first?.paid && first.from <= w.now) return { text: "On paid credits now", short: "On paid", tone: "spending" };
  if (w.roomReturns !== undefined) return { text: "Out until " + shortTime(w.roomReturns), short: "Until " + dayOf(w.roomReturns), tone: "out" };
  if (w.left === undefined) return { text: "Usage unknown" };
  if (w.day === undefined) return { text: "Learning your burn rate", short: "Learning" };
  if (!first || first.from > w.now + week) return { text: "Afloat all week", short: "Afloat", tone: "afloat" };
  if (w.needsTopUp && first.from <= w.now) return { text: "Paid credit is empty", short: "Top up now", tone: "out" };
  if (w.needsTopUp && first.paid) return { text: "Top up paid credit by " + shortTime(first.from), short: "Top up by " + dayOf(first.from), tone: "out" };
  return first.paid ? { text: "Paid credits from " + shortTime(first.from), short: "Paid from " + dayOf(first.from), tone: "spending" }
    : { text: "Out " + shortTime(first.from), short: "Out " + onHour(first.from), tone: "out" };
}

const date = zoned("en-GB", { day: "numeric" });
const day = 86_400_000;
const dayName = (at: number) => `${dayOf(at)} ${date().format(at)}`;
export const plural = (count: number, word: string) => `${count} ${word}${count === 1 ? "" : "s"}`;

/** How far the forecast goes, in words. */
export const ahead = (w: Week) => plural(Math.round((horizon(w) - w.now) / week), "week");

/** A chart's size as drawn, and where a time and a value fall in it. */
export type Plot = {
  graph: RefObject<SVGSVGElement | null>; width: number; height: number; left: number; right: number; top: number; bottom: number;
  from: number; to: number; x: (at: number) => number; y: (value: number) => number;
};
export function usePlot(from: number, to: number, high: number, margin: number): Plot {
  const graph = useRef<SVGSVGElement>(null);
  const [{ width, height }, resize] = useState({ width: 1042, height: 213 });
  useLayoutEffect(() => {
    if (!graph.current || typeof ResizeObserver === "undefined") return;
    // Measure before the first paint. The observer handles later window and row changes.
    resize({ width: graph.current.clientWidth, height: graph.current.clientHeight });
    const observer = new ResizeObserver(([entry]) => {
      if (entry) resize({ width: entry.contentRect.width, height: entry.contentRect.height });
    });
    observer.observe(graph.current);
    return () => observer.disconnect();
  }, []);
  const left = 44, right = Math.max(left, width - margin), top = 17, bottom = Math.max(top, height - 32);
  return {
    graph, width, height, left, right, top, bottom, from, to,
    x: at => left + Math.min(1, Math.max(0, (at - from) / (to - from))) * (right - left),
    y: value => bottom - value * (bottom - top) / high,
  };
}

const line = (points: Required<Point>[], { x, y }: Plot) => points.map(p => `${x(p.at)},${y(p.y)}`).join(" ");

/** The past, broken where nothing was read. */
export function Trace({ points, plot }: { points: Point[]; plot: Plot }) {
  return runs(points).map((run, i) => {
    // An hour alone between two breaks is a dot: a line needs two points to draw.
    const drawn = line(run.length > 1 ? run : [run[0]!, run[0]!], plot);
    return <g key={i}>
      <polygon points={`${plot.x(run[0]!.at)},${plot.bottom} ${drawn} ${plot.x(run.at(-1)!.at)},${plot.bottom}`} />
      <polyline points={drawn} />
    </g>;
  });
}

/** One each of these days from now, named by the day it falls on. */
export function Days({ days, now, plot }: { days: number[]; now: number; plot: Plot }) {
  return days.map(i => {
    const x = plot.x(now + i * day);
    return <text key={i} x={x} y={plot.height - 9} className={i ? undefined : "now"}
      textAnchor={x >= plot.right ? "end" : i === -7 ? "start" : "middle"}>{i ? dayName(now + i * day) : "Now"}</text>;
  });
}

/** What a line has come to, in two lines beside the chart's right edge, level with `y`. `ink` is the name's colour. */
export function EndLabel({ x, y, name, ink = "var(--t)", children }: { x: number; y: number; name: ReactNode; ink?: string; children: ReactNode }) {
  return <g className="end-label">
    <text x={x} y={y - 4} style={{ fill: ink }}>{name}</text>
    <text x={x} y={y + 16} className="now">{children}</text>
  </g>;
}

export const keys = "ArrowLeft ArrowRight Shift+ArrowLeft Shift+ArrowRight Escape";
export const isDrawn = (points: Point[]) => points.some(p => p.y !== undefined);
/** What one tool's burn rate has been, beside the rates that are just right. */
export function BurnChart({ w }: { w: Week }) {
  const past: Point[] = w.burn.filter(b => b.at >= w.now - week && b.at <= w.now).map(b => ({ at: b.at, y: b.pace }));
  const last = past.at(-1);
  if (w.day !== undefined && (!last || last.at < w.now || last.y === undefined)) past.push({ at: w.now, y: w.day });
  return <section className="burn">
    {isDrawn(past) ? <Burn w={w} past={past} /> : <div className="blank">
      {w.signedOut ? "No readings while signed out" : <Learning reading={w.readAt}>Waiting for an hour of readings</Learning>}
    </div>}
  </section>;
}

function Burn({ w, past }: { w: Week; past: Point[] }) {
  const { now, zone } = w, ideal = w.ideal || undefined, first = past[0]!.at;
  const peak = past.reduce((most, p) => Math.max(most, p.y ?? 0), zone?.high ?? ideal ?? 0);
  const tick = peak > 2 ? .5 : peak > .5 ? .25 : .05;
  const high = Number((Math.ceil(peak * 1.1 / tick) * tick).toFixed(2)) || 1;
  const plot = usePlot(now - week, now, high, 96);
  const { graph, width, height, left, right, top, bottom, x, y } = plot;
  const chart = w.tool + "-burn";
  const { store, handlers } = useInspection(chart, plot, now, []);
  useMorph(graph, width, height, w, now, store);
  const covered = averaged(w);
  const [above, below] = zone ? [y(zone.high), y(zone.low)] : [bottom, bottom];
  const noteAt = above - top > bottom - below ? (top + above) / 2 : (below + bottom) / 2;
  const step = Math.ceil(48 * 7 / Math.max(1, right - left));
  const label = [`${names[w.tool]} burn rate`, w.day !== undefined && `${rate(w.day)}%/h over ${plural(covered, "hour")}`,
    zone && `Goldilocks zone ${rate(zone.low)} to ${rate(zone.high)}%/h`].filter(Boolean).join(". ");
  return (
    <div className="slot"><svg {...handlers} ref={graph} className="graph" aria-keyshortcuts={keys} viewBox={`0 0 ${width} ${height}`} role="img" tabIndex={0} aria-label={label}>
      {Array.from({ length: 8 }, (_, i) => <path key={i} d={`M${x(now - i * day)} ${top}V${bottom}`} stroke="var(--rule)" />)}
      {[top, bottom].map(at => <path key={at} d={`M${left} ${at}H${right}`} stroke="var(--rule)" />)}
      <Days days={[-7, -6, -5, -4, -3, -2, -1, 0].filter(i => i % step === 0)} now={now} plot={plot} />
      {(ideal === undefined || bottom - y(ideal) > 16) && <text x={left - 9} y={bottom + 4} textAnchor="end">0</text>}
      {y(ideal ?? 0) - top > 18 && <text x={left - 9} y={top + 4} textAnchor="end">{high}</text>}
      {zone && <rect className="zone" x={left} y={y(zone.high)} width={right - left} height={y(zone.low) - y(zone.high)} />}
      {ideal !== undefined && <>
        <path className="best" d={`M${left} ${y(ideal)}H${right}`} />
        <text x={left - 9} y={y(ideal) + 4} textAnchor="end" className="afloat">{rate(ideal)}</text>
      </>}
      <g className="traces"><Trace points={past} plot={plot} /></g>
      {w.day !== undefined && <>
        <circle className="now-dot" cx={right} cy={y(w.day)} r="4.4" />
        <EndLabel x={right + 14} y={Math.min(bottom - 16, y(w.day))} name={averageName(w)}>{rate(w.day)}%/h</EndLabel>
      </>}
      {x(first) - left > 160 && <text x={(left + x(first)) / 2} y={noteAt} textAnchor="middle">
        Recording since {shortTime(first)}</text>}
      <Crosshair chart={chart} name={names[w.tool]} now={now} plot={plot} read={at => {
        const value = valueAt(past, at);
        return { value, lines: [{ text: value === undefined ? "No reading" : rate(value) + "%/h" }] };
      }} />
    </svg></div>
  );
}
