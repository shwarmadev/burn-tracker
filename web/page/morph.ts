import { useLayoutEffect, useRef, type RefObject } from "react";
import { canMove } from "./motion";

// Only morph compatible outlines. A new gap or reset changes the topology,
// so reveal the new line as a unit instead of drawing through a missing run.
export function useMorph(graph: RefObject<SVGSVGElement | null>, width: number, height: number, report: object, now: number,
  inspection: { get: () => unknown; subscribe: (listener: () => void) => () => void }) {
  const previous = useRef(new Map<Element, string>());
  const size = useRef("");
  useLayoutEffect(() => {
    if (!graph.current) return;
    const dimensions = width + "/" + height;
    const animate = size.current === dimensions && canMove() && !inspection.get();
    size.current = dimensions;
    const next = new Map<Element, string>();
    const changes: ((fraction: number) => void)[] = [];
    const restore: (() => void)[] = [];
    for (const el of graph.current.querySelectorAll("polyline, polygon, .now-dot, .end-dot")) {
      const attribute = el.tagName === "circle" ? "cy" : "points";
      const target = el.getAttribute(attribute)!;
      next.set(el, target);
      const before = previous.current.get(el);
      if (!animate || before === target) continue;
      const a = before?.split(/[ ,]/).map(Number), b = target.split(/[ ,]/).map(Number);
      if (!a || a.length !== b.length) {
        el.animate([{ opacity: .2 }, {}], { duration: 210 });
        continue;
      }
      let drawn = "";
      changes.push(t => {
        drawn = b.map((value, i) => a[i]! + t * (value - a[i]!)).join(" ");
        el.setAttribute(attribute, drawn);
      });
      // React may skip writing an unchanged target during a second push.
      restore.push(() => {
        if (el.getAttribute(attribute) === drawn) el.setAttribute(attribute, target);
      });
    }
    previous.current = next;
    if (!changes.length) return;
    let frame = 0;
    const start = performance.now();
    function stop() {
      cancelAnimationFrame(frame);
      restore.forEach(finish => finish());
      unsubscribe();
      document.removeEventListener("burn-rest", stop);
    }
    const unsubscribe = inspection.subscribe(stop);
    document.addEventListener("burn-rest", stop);
    function draw(time: number) {
      const t = Math.min(1, Math.max(0, (time - start) / 360));
      if (t === 1) return stop();
      changes.forEach(change => change(1 - (1 - t) ** 3));
      frame = requestAnimationFrame(draw);
    }
    draw(start);
    return stop;
  }, [graph, width, height, inspection, report, now]);
}
