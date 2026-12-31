import { useLayoutEffect, useRef, useState } from "react";
import type { Plot } from "./charts";
import { lasting, roughly, startTime } from "./format";
import type { Stretch } from "./reading";

const gap = 14;

/** The middle of each label, as near its bar as the ones beside it allow; none where they don't all fit. */
export function arrange(bars: number[], widths: number[], min: number, max: number): number[] | undefined {
  // How far each label's middle stands from the first one's when they are packed.
  const packed: number[] = [];
  widths.forEach((width, i) => packed.push(i ? packed[i - 1]! + (widths[i - 1]! + width) / 2 + gap : 0));
  const first = min + (widths[0] ?? 0) / 2, last = max - (widths.at(-1) ?? 0) / 2 - (packed.at(-1) ?? 0);
  if (first > last) return;
  // Labels that would overlap join one group, centred over its bars.
  const groups: { sum: number; count: number }[] = [];
  bars.forEach((bar, i) => {
    let group = { sum: bar - packed[i]!, count: 1 };
    while (groups.length && groups.at(-1)!.sum / groups.at(-1)!.count > group.sum / group.count) {
      const before = groups.pop()!;
      group = { sum: before.sum + group.sum, count: before.count + group.count };
    }
    groups.push(group);
  });
  return groups.flatMap(({ sum, count }) => Array<number>(count).fill(Math.max(first, Math.min(last, sum / count))))
    .map((start, i) => start + packed[i]!);
}

/** The same for as many as fit, the longest stretches first; none for the rest. */
export function longest(bars: number[], widths: number[], minutes: number[], min: number, max: number): (number | undefined)[] {
  const kept = new Set(bars.keys()), shortest = [...kept].sort((a, b) => minutes[a]! - minutes[b]!);
  for (const next of shortest) {
    const shown = [...kept], at = arrange(shown.map(i => bars[i]!), shown.map(i => widths[i]!), min, max);
    if (at) return bars.map((_, i) => at[shown.indexOf(i)]);
    kept.delete(next);
  }
  return bars.map(() => undefined);
}

/** What each stretch costs, how long it lasts and when it starts, one over the other above its bar. Too many to fit go
 * without the start, then the shortest go without a label. */
export function Callouts({ stretches, now, plot: { x, width, height, top } }: { stretches: Stretch[]; now: number; plot: Plot }) {
  const group = useRef<SVGGElement>(null);
  const [widths, measure] = useState<number[][]>([]);
  useLayoutEffect(() => {
    measure([...group.current!.children].map(label =>
      [...label.querySelectorAll("text")].map(text => text.getBoundingClientRect().width)));
  }, [stretches, width, height]);
  const bars = stretches.map(({ from, to }) => (x(from) + x(to)) / 2);
  const widest = (from: number) => stretches.map((_, i) => Math.max(0, ...(widths[i] ?? []).slice(from)));
  const full = arrange(bars, widest(0), 2, width - 2), at = full ?? longest(bars, widest(1), stretches.map(s => s.minutes), 2, width - 2);
  return <g ref={group} className={full ? "callouts" : "callouts short"}>
    {stretches.map(({ from, minutes, open, paid, cost }, i) => <g key={i} className={paid ? undefined : "out"}>
      <text x={at[i]} y="-5" visibility={full ? undefined : "hidden"}>
        {from <= now ? "Now" : startTime(from)}</text>
      <text className="length" x={at[i]} y="-5" visibility={at[i] === undefined ? "hidden" : undefined}>
        {lasting(minutes)}{open && "+"} {paid ? "paid" : "out"}</text>
      {cost && <text className="cost" x={at[i]} y="-5" visibility={at[i] === undefined ? "hidden" : undefined}>{roughly(cost, open)}</text>}
      {at[i] !== undefined && <path d={`M${at[i]} 0L${bars[i]} ${top - 4}V${top}`} />}
    </g>)}
  </g>;
}
