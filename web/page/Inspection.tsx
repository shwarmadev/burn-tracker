import { createContext, useContext, useEffect, useRef, useState, useSyncExternalStore, type ReactNode } from "react";
import type { Plot } from "./charts";
import { dayTime } from "./format";
import { eventTime } from "./reading";

type Cursor = { chart: string; offset: number; keyboard: boolean };
const hour = 3_600_000;

// Only the overlays subscribe. Store a time relative to Now so a report
// can't move the crosshair out from under a stationary pointer.
function inspection() {
  let current: Cursor | null = null;
  let frame = 0;
  const listeners = new Set<() => void>();
  const notify = () => {
    frame = 0;
    for (const listener of listeners) listener();
  };
  return {
    get: () => current,
    subscribe(listener: () => void) {
      listeners.add(listener);
      return () => { listeners.delete(listener); };
    },
    set(cursor: Cursor | null) {
      current = cursor;
      if (cursor && !cursor.keyboard) {
        if (!frame) frame = requestAnimationFrame(notify);
      } else {
        if (frame) cancelAnimationFrame(frame);
        notify();
      }
    },
  };
}
const Context = createContext<ReturnType<typeof inspection> | null>(null);

export function Inspection({ children }: { children: ReactNode }) {
  const [store] = useState(inspection);
  useEffect(() => {
    function escape(e: KeyboardEvent) {
      if (e.key === "Escape" && store.get()?.keyboard) {
        e.stopPropagation();
        store.set(null);
      }
    }
    const clear = () => store.set(null);
    window.addEventListener("keydown", escape, true);
    document.addEventListener("burn-rest", clear);
    return () => {
      window.removeEventListener("keydown", escape, true);
      document.removeEventListener("burn-rest", clear);
      clear();
    };
  }, [store]);
  return <Context.Provider value={store}>
    {children}
    <div className="sr" aria-live="polite" aria-atomic="true" id="chart-reading" />
  </Context.Provider>;
}

/** Moves the one crosshair every chart shares from this chart. */
export function useInspection(chart: string, { width, left, right, from, to }: Plot, now: number, events: number[]) {
  const store = useContext(Context)!;
  const bound = (at: number) => Math.min(to, Math.max(from, Math.round(at))) - now;
  useEffect(() => () => {
    if (store.get()?.chart === chart) store.set(null);
  }, [store, chart]);
  return {
    store,
    handlers: {
      // Only the keyboard focuses a chart: focus left by a click came back as an outline with the window.
      onMouseDown(e: React.MouseEvent) {
        e.preventDefault();
        const focused = document.activeElement;
        if (focused !== e.currentTarget && focused instanceof SVGElement) focused.blur();
      },
      onPointerMove(e: React.PointerEvent<SVGSVGElement>) {
        const box = e.currentTarget.getBoundingClientRect();
        if (!box.width || left === right) return;
        const x = (e.clientX - box.left) * width / box.width;
        const perUnit = (to - from) / (right - left);
        const at = eventTime(from + (x - left) * perUnit, events, perUnit * width / (2 * box.width));
        store.set({ chart, offset: bound(at), keyboard: false });
      },
      onPointerLeave() {
        const cursor = store.get();
        if (cursor?.chart === chart && !cursor.keyboard) store.set(null);
      },
      onBlur() {
        if (store.get()?.chart === chart) store.set(null);
      },
      onKeyDown(e: React.KeyboardEvent) {
        if (e.key !== "ArrowLeft" && e.key !== "ArrowRight") return;
        e.preventDefault();
        const step = (e.shiftKey ? 24 : 1) * hour * (e.key === "ArrowLeft" ? -1 : 1);
        store.set({ chart, offset: bound(now + (store.get()?.offset ?? 0) + step), keyboard: true });
      },
    },
  };
}

type Line = { text: string; color?: string };
/** The crosshair on one chart: everything known at its time on the chart it is moved from, and only the value on the rest. */
export function Crosshair({ chart, name, now, plot: { left, right, top, bottom, from, to, x, y }, read }: {
  chart: string; name: string; now: number; plot: Plot;
  read: (at: number, tolerance: number) => { value?: number; lines: [Line, ...Line[]] };
}) {
  const store = useContext(Context)!;
  const cursor = useSyncExternalStore(store.subscribe, store.get);
  const last = useRef<Cursor | null>(null);
  useEffect(() => { if (cursor) last.current = cursor; }, [cursor]);
  const position = cursor ?? last.current;
  const active = position?.chart === chart;
  const at = now + (position?.offset ?? 0);
  const { value, lines: [first, ...rest] } = read(at, (to - from) * 6 / Math.max(1, right - left));
  const main = { ...first, color: value === undefined ? undefined : "var(--t)" };
  const lines: Line[] = active ? [{ text: dayTime(at) }, main, ...rest] : value === undefined ? [] : [main];
  const message = active && cursor ? name + ". " + lines.map(l => l.text).join(". ") : "";
  useEffect(() => {
    if (!message) return;
    const region = document.getElementById("chart-reading");
    const timer = setTimeout(() => { if (region) region.textContent = message; }, 260);
    return () => { clearTimeout(timer); if (region) region.textContent = ""; };
  }, [message]);
  if (!position || at < from || at > to) return null;
  const px = x(at), w = active ? 166 : 72, h = lines.length * 18 + 12;
  // Beside the line where there is room for it, and never past the chart's edge.
  const dx = Math.max(-px, px + w + 22 < right ? 18 : -w - 14);
  const dy = Math.max(top - 4, Math.min(bottom - h + 4, y(value ?? 0) - h / 2));
  return <g className="guide" aria-hidden="true" style={{ opacity: cursor ? 1 : 0 }} transform={`translate(${px} 0)`}>
    <path d={`M0 ${top - 5}V${bottom}`} stroke="var(--t)" opacity={active ? .65 : .28} />
    {value !== undefined && <circle cy={y(value)} r={active ? 5 : 4} fill="var(--t)" />}
    {!!lines.length && <g transform={`translate(${dx} ${dy})`} opacity={active ? 1 : .9}>
      <rect width={w} height={h} rx="7" stroke="var(--edge)" fill="var(--panel)" />
      {lines.map(({ text, color }, i) => <text key={i} x={active ? 11 : w / 2} textAnchor={active ? "start" : "middle"}
        y={19 + i * 18} style={{ fill: color ?? "var(--s)", fontWeight: color ? 610 : 450 }}>{text}</text>)}
    </g>}
  </g>;
}
