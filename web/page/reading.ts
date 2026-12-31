import { week } from "./format";
import type { Cost, Span, Week } from "./types";

/** A place on a line. No `y` where the line breaks. */
export type Point = { at: number; y?: number };

/** The height of a drawn line at a time; none before it starts, after it ends or across a break. */
export function valueAt(points: Point[], at: number) {
  const exact = points.findLast(p => p.at === at);
  if (exact) return exact.y;
  const next = points.findIndex(p => p.at > at);
  const a = points[next - 1], b = points[next];
  return a?.y === undefined || b?.y === undefined ? undefined : a.y + (b.y - a.y) * (at - a.at) / (b.at - a.at);
}

/** The stretches of a line between its breaks. */
export function runs(points: Point[]) {
  return points.reduce<Required<Point>[][]>((runs, { at, y }, i) => {
    if (y === undefined) return runs;
    if (points[i - 1]?.y === undefined) runs.push([]);
    runs.at(-1)!.push({ at, y });
    return runs;
  }, []);
}

/** How many hours the last day's rate covers: fewer than 24 while Burn is new here. */
export const averaged = ({ burn, now }: Pick<Week, "burn" | "now">) =>
  Math.min(24, Math.max(1, burn.filter(b => b.at >= now - week && b.at <= now).length));

/** The last day's rate by name, the same beside the chart and on it. */
export function averageName(w: Pick<Week, "burn" | "now" | "day">): string {
  const hours = averaged(w);
  return w.day !== undefined && hours < 24 ? `${hours}h average` : "24 hours";
}

/** Where the forecast ends. A reading is a moment older than its report, so that much sooner than two weeks from now. */
export const horizon = ({ forecast, now }: Pick<Week, "forecast" | "now">) => forecast.room?.at(-1)?.at ?? now + 2 * week;

/** Time with no plan left. `paid`: work goes on as paid use, else it waits. `open` when it lasts past the forecast's end,
 * where it is cut. */
export type Stretch = { from: number; to: number; open: boolean; minutes: number; paid: boolean; cost?: Cost };

/** Another tool may have been read since this one, after a short stretch ended. */
const ahead = ({ from, to }: Span, now: number) => to === undefined || to > now;

/** Each stretch ahead with no plan left at the last day's rate. A block paid until its limit and then out is two. */
export function empty(w: Pick<Week, "forecast" | "now" | "due">): Stretch[] {
  if (w.due) return [];
  const { dry, paid } = w.forecast, end = horizon(w), minute = (at: number) => Math.round(at / 60_000);
  const stretches = (spans: Span[], paid: boolean) => spans.filter(span => ahead(span, w.now)).map(span => {
    const from = Math.max(w.now, span.from), to = span.to ?? end;
    // What is still ahead of a stretch already begun is its share of the cost.
    const cost = span.cost && { ...span.cost, amount: span.cost.amount * (to - from) / (to - span.from) };
    // Between whole minutes, so each one's length is the time between the times shown.
    return { from, to, open: span.to === undefined, minutes: minute(to) - minute(from), paid, cost };
  });
  return [...stretches(dry, false), ...stretches(paid, true)].sort((a, b) => a.from - b.from);
}

/** How long the stretches of one kind last together, and what they come to; none without any. */
export function total(stretches: Stretch[], paid: boolean) {
  const kind = stretches.filter(s => s.paid === paid), costs = kind.map(s => s.cost);
  if (!kind.length) return;
  return {
    minutes: kind.reduce((sum, s) => sum + s.minutes, 0),
    // One stretch with no price could be any share of it.
    cost: costs.every(c => c !== undefined) ? { amount: costs.reduce((sum, c) => sum + c.amount, 0), currency: costs[0]!.currency } : undefined,
  };
}

/** What happens at a time in the weeks ahead, or at a credit used before it. */
export function events({ forecast, now }: Pick<Week, "forecast" | "now">, credits: number[], at: number, tolerance = 0) {
  const near = (t: number) => Math.abs(t - at) <= tolerance;
  const inside = (span: Span) => ahead(span, now) && span.from <= at && (span.to === undefined || at < span.to);
  return {
    note: forecast.dry.some(inside) ? "No plan left" : forecast.paid.some(inside) ? "On paid credits" : undefined,
    reset: forecast.refills.some(near), credit: credits.some(near),
  };
}

// A marker usually lands between pointer coordinates. Resolve only the
// pixel containing the jump, independently of the wider annotation radius.
export function eventTime(at: number, events: number[], halfPixel: number) {
  let result = at;
  for (const event of events) {
    const distance = Math.abs(at - event);
    if (distance <= halfPixel) {
      halfPixel = distance;
      result = event;
    }
  }
  return result;
}
