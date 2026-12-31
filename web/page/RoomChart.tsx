import { Callouts } from "./Callouts";
import { ahead, Days, EndLabel, isDrawn, keys, plural, Trace, usePlot, type Plot } from "./charts";
import { dayTime, lasting, percent, rate, roughly, startTime, week } from "./format";
import { Crosshair, useInspection } from "./Inspection";
import { Learning } from "./Learning";
import { useMorph } from "./morph";
import { averaged, averageName, empty, events, horizon, runs, valueAt, type Point } from "./reading";
import { names, type Room, type Week } from "./types";

const point = (r: Room): Point => ({ at: r.at, y: r.left });
const margin = 175;

export function RoomChart({ w }: { w: Week }) {
  const past = (w.room ?? []).filter(r => r.at >= w.now - week && r.at < w.now).map(point);
  if (w.left !== undefined) past.push({ at: w.now, y: w.left });
  const current = w.forecast.room?.map(point) ?? [], ideal = w.forecast.idealRoom?.map(point) ?? [];
  return <section className="room">
    {isDrawn(past) && past.length + current.length + ideal.length > 1
      ? <RoomPlot w={w} past={past} current={current} ideal={ideal} />
      : <div className="blank">{w.signedOut ? "Sign in to check your plans" : <Learning reading={w.readAt}>Waiting for a burn rate</Learning>}</div>}
  </section>;
}

/** `ink` is the name's colour: words are plain or green, whatever the line. */
type Projection = { points: Point[]; name: string; pace?: number; color: string; ink: string };

/** Separate coincident reset jumps without moving Now or the end. */
function projectionLine(points: Required<Point>[], { x, y, right }: Plot, now: number, offset: number) {
  return points.map(({ at, y: value }, i) => {
    const jump = points[i - 1]?.at === at || points[i + 1]?.at === at;
    const px = x(at), shift = Math.min(Math.abs(offset), px - x(now), right - px);
    return `${jump ? px + Math.sign(offset) * shift : px},${y(value)}`;
  }).join(" ");
}

/** Keep each two-line label in its own lane, even when both forecasts end on the same pixel. */
function Ends({ plot, projections, when }: { plot: Plot; projections: Projection[]; when: string }) {
  const { right, top, bottom, y } = plot;
  const ends = projections.flatMap(p => {
    const value = p.points.at(-1)?.y;
    return value === undefined ? [] : [{ ...p, value, at: y(value) }];
  }).sort((a, b) => a.at - b.at);
  const gap = 48, min = top + 2, max = bottom - 6;
  const spread = ends.length < 2 ? 0 : Math.max(0, gap - (ends[1]!.at - ends[0]!.at)) / 2;
  // By colour: the name changes as the average gains hours, and a changed key would redraw the line instead of moving it.
  return ends.map(({ name, pace, value, at, color, ink }, i) => {
    const center = Math.max(min + i * gap, Math.min(max - (ends.length - 1 - i) * gap, at + (i ? spread : -spread)));
    return <g key={color}>
      <circle className="end-dot open" style={{ stroke: color }} cx={right} cy={at} r="4" />
      <path d={`M${right + 6} ${at}L${right + 22} ${center}`} stroke={color} strokeWidth="1.15" />
      <EndLabel x={right + 30} y={center} ink={ink} name={<>{name}{pace !== undefined && " " + rate(pace) + "%/h"}</>}>{percent(value)} in {when}</EndLabel>
    </g>;
  });
}

function RoomPlot({ w, past, current, ideal }: { w: Week; past: Point[]; current: Point[]; ideal: Point[] }) {
  const { now, left: level } = w, { refills, credits: planned } = w.forecast, stretches = empty(w);
  const plot = usePlot(now - week, horizon(w), 100, margin);
  const { graph, width, height, left, right, top, bottom, x, y } = plot, middle = x(now);
  const markers = [...new Set([...w.creditsUsed, ...planned].filter(t => t >= now - week && t <= plot.to))];
  const chart = w.tool + "-room";
  const { store, handlers } = useInspection(chart, plot, now, [now, ...refills, ...markers, ...stretches.map(s => s.from)]);
  useMorph(graph, width, height, w, now, store);
  const projections = [
    { points: current, name: averageName(w), pace: w.day, color: "var(--brand)", ink: "var(--t)" },
    { points: ideal, name: "Just right", pace: w.ideal || undefined, color: "var(--green)", ink: "var(--green)" },
  ];
  const when = ahead(w), stripes = chart + "-paid";
  // Now's percent moves left of a bar or a reset too near for it.
  const next = Math.min(right, ...[...refills, ...stretches.map(s => s.from)].map(x)) - middle;
  const levelAt = middle + Math.min(11, next - percent(level).length * 8.5 - 4);
  const end = current.at(-1)?.y, best = ideal.at(-1)?.y;
  const summary = [plural(refills.length, "reset"), planned.length && plural(planned.length, "reset credit")].filter(Boolean).join(", ") + " ahead";
  const unused = w.unused !== undefined && (Math.round(w.unused) >= 1 ? percent(w.unused) + " unused at this week's resets" : "No unused room at this week's resets");
  const label = [`${names[w.tool]} room left`, level !== undefined && percent(level) + " now", 
    ...stretches.map(({ from, minutes, open, paid, cost }) =>
      `${paid ? "On paid credits" : "Out"} ${from <= now ? "now" : "from " + startTime(from)} for ${open ? "at least " : ""}${lasting(minutes)}${cost ? ", " + roughly(cost, open) : ""}`),
    end !== undefined && percent(end) + " in " + when,
    ...markers.map(t => "Reset credit " + dayTime(t)), ...refills.map(t => "Reset " + dayTime(t)),
    best !== undefined && "Just right " + percent(best) + " in " + when, end !== undefined && summary, unused,
    w.day !== undefined && averaged(w) < 24 && `At the ${averageName(w)}`].filter(Boolean).join(". ");
  return <div className="slot"><svg {...handlers} ref={graph} className="graph" aria-keyshortcuts={keys}
    viewBox={`0 0 ${width} ${height}`} role="img" tabIndex={0} aria-label={label}>
    {[0, 50, 100].map(value => <g key={value}>
      <path d={`M${left} ${y(value)}H${right}`} stroke="var(--rule)" />
      <text x={left - 8} y={y(value) + 4} textAnchor="end">{value}%</text>
    </g>)}
    <Days days={[-7, -4, 0, 4, 7, 11, 14].filter(i => i <= Math.round((plot.to - now) / week * 7))} now={now} plot={plot} />
    {stretches.some(s => s.paid) && <pattern id={stripes} width="6" height="6" patternUnits="userSpaceOnUse" patternTransform="rotate(30)">
      <rect width="6" height="6" fill="var(--panel)" /><path d="M1 0V6" stroke="var(--s)" strokeWidth="1.5" />
    </pattern>}
    {stretches.map(({ from, to, paid }, i) => <rect key={i} className="gap" x={x(from)} y={top}
      width={Math.max(3, x(to) - x(from))} height={bottom - top} fill={paid ? `url(#${stripes})` : "var(--stop)"} opacity={paid ? .62 : undefined} />)}
    <path d={`M${middle} ${top - 4}V${bottom}`} stroke="var(--m)" />
    <g className="traces">
      <Trace points={past} plot={plot} />
      {projections.map(({ points, color }, i) => runs(points).map((run, j) =>
        <polyline key={color + j} className="ahead" style={{ stroke: color }} strokeDashoffset={i * 5}
          points={projectionLine(run, plot, now, ideal.length ? (i ? -1.55 : 1.55) : 0)} />))}
    </g>
    {past.length === 1 && <text x={(left + middle) / 2} y={y(29)} textAnchor="middle">No earlier readings</text>}
    {!current.length && !ideal.length && level !== undefined && !stretches.length &&
      <text x={(middle + right) / 2} y={y(29)} textAnchor="middle">Waiting for a burn rate</text>}
    {markers.map(at => <path key={at} transform={`translate(${x(at)} ${y(valueAt(at <= now ? past : current, at) ?? 100)})`}
      d="M0 -6L6 0L0 6L-6 0Z" fill="var(--green)" stroke="var(--bg)"><title>Reset credit · {dayTime(at)}</title></path>)}
    <Ends projections={projections} plot={plot} when={when} />
    {level !== undefined && <>
      <circle className="now-dot" cx={middle} cy={y(level)} r="4.8" />
      <text className="now halo" x={levelAt} y={y(level) + (y(level) < 50 ? 23 : -15)}>{percent(level)}</text>
    </>}
    {!!stretches.length && <Callouts stretches={stretches} now={now} plot={plot} />}
    <Crosshair chart={chart} name={names[w.tool]} now={now} plot={plot} read={(at, tolerance) => {
      const value = valueAt(at <= now ? past : current, at), target = valueAt(ideal, at);
      const { note, reset, credit } = events(w, markers, at, tolerance);
      return { value, lines: [
        { text: value === undefined ? at <= now ? "No reading" : "No forecast" : percent(value) + " left" },
        ...target !== undefined ? [{ text: "Just right " + percent(target), color: "var(--green)" }] : [],
        ...note ? [{ text: note, color: note === "No plan left" ? "var(--red)" : "var(--t)" }] : [],
        ...reset ? [{ text: "Reset" }] : [],
        ...credit ? [{ text: "Reset credit used", color: "var(--green)" }] : [],
      ] };
    }} />
  </svg></div>;
}
