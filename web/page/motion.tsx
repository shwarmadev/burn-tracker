import { useEffect, useLayoutEffect, useRef, useState, useSyncExternalStore, type RefObject } from "react";

const ease = "cubic-bezier(.2,.75,.25,1)";
export function canMove() {
  return !document.hidden && !document.documentElement.hasAttribute("data-hidden")
    && typeof Element.prototype.animate === "function" && !window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
}

/** Whether the Mac is dark, while the window follows it. */
const dark = () => window.matchMedia?.("(prefers-color-scheme: dark)");
function onDark(change: () => void) {
  const media = dark();
  media?.addEventListener("change", change);
  return () => media?.removeEventListener("change", change);
}
export const useDark = () => useSyncExternalStore(onDark, () => !!dark()?.matches);

export function installMotion() {
  const preference = window.matchMedia?.("(prefers-reduced-motion: reduce)");
  function update() {
    const hidden = document.hidden || document.documentElement.hasAttribute("data-occluded");
    document.documentElement.toggleAttribute("data-hidden", hidden);
    if (hidden || preference?.matches) {
      for (const a of document.getAnimations?.() ?? []) a.cancel();
      document.dispatchEvent(new Event("burn-rest"));
    }
  }
  document.addEventListener("visibilitychange", update);
  document.addEventListener("burn-visibility", update);
  preference?.addEventListener("change", update);
  update();
}

export function Roll({ value }: { value: string }) {
  const ref = useRef<HTMLSpanElement>(null);
  const previous = useRef(value);
  useLayoutEffect(() => {
    const before = previous.current;
    previous.current = value;
    const el = ref.current;
    if (!el || before === value || !canMove()) return;
    const distance = /\d/.test(before) && /\d/.test(value) ? "100%" : "0%";
    const options = { duration: 310, easing: ease };
    const from = { opacity: 0, transform: `translateY(${distance})` };
    const resting = { opacity: 1, transform: "translateY(0)" };
    const incoming = el.animate([from, resting], options);
    const old = document.createElement("span");
    old.setAttribute("aria-hidden", "true");
    old.textContent = before;
    el.after(old);
    const outgoing = old.animate([resting, { opacity: 0, transform: `translateY(-${distance})` }], options);
    outgoing.onfinish = outgoing.oncancel = () => old.remove();
    return () => { incoming.cancel(); outgoing.cancel(); old.remove(); };
  }, [value]);
  return <span className="roll"><span ref={ref}>{value}</span></span>;
}

// Keep the dialog inert while it reverses. Reopening mid-transition reuses
// the same element, so the browser interpolates from its current position.
export function usePanel(open: boolean, panel: RefObject<HTMLElement | null>) {
  const [present, setPresent] = useState(false);
  useLayoutEffect(() => {
    if (open) { setPresent(true); return; }
    const el = panel.current;
    if (!el || !canMove()) { setPresent(false); return; }
    let current = true;
    void Promise.allSettled(el.getAnimations().map(a => a.finished)).then(() => {
      if (current) setPresent(false);
    });
    return () => { current = false; };
  }, [open, panel]);
  return open || present;
}

// Keep a visual copy only for a departing report row. Never copy a form,
// keep an interactive element alive or change the measured content height.
export function leaving(el: HTMLElement | null) {
  if (!el) return;
  return () => {
    const parent = el.closest("main");
    if (!parent || !canMove() || !el.offsetHeight) return;
    const copy = el.cloneNode(true) as HTMLElement;
    copy.querySelector(".list")?.remove();
    copy.inert = true;
    copy.setAttribute("aria-hidden", "true");
    Object.assign(copy.style, { position: "absolute", left: el.offsetLeft + "px", top: el.offsetTop + "px",
      width: el.offsetWidth + "px", height: el.offsetHeight + "px", pointerEvents: "none" });
    parent.append(copy);
    const a = copy.animate([{ opacity: .85 }, { opacity: 0, transform: "translateY(-5px)" }],
      { duration: 140, easing: ease, fill: "forwards" });
    a.onfinish = a.oncancel = () => copy.remove();
  };
}

export function useRows() {
  const ref = useRef<HTMLElement>(null);
  const positions = useRef(new Map<Element, number>());
  useEffect(() => {
    const clear = () => positions.current.clear();
    window.addEventListener("resize", clear);
    return () => window.removeEventListener("resize", clear);
  }, []);
  useLayoutEffect(() => {
    const next = new Map<Element, number>();
    for (const el of ref.current?.querySelectorAll<HTMLElement>(".stack:not(.skeleton) article, button.unit, .alerts") ?? []) {
      const y = el.offsetTop;
      const previous = positions.current.get(el);
      if (previous !== undefined && previous !== y && canMove()) {
        el.animate([{ transform: `translateY(${previous - y}px)` }, { transform: "none" }], { duration: 240, easing: ease });
      }
      next.set(el, y);
    }
    positions.current = next;
  });
  return ref;
}
