import { useSyncExternalStore } from "react";
import { createRoot } from "react-dom/client";
import { SignIn, type SignInView } from "./SignIn";
import { installMotion } from "../page/motion";
import { Chip } from "../page/Chip";
import { PacePage } from "../page/Page";
import { snapshot } from "../page/parse";
import type { Report, Snapshot, Theme } from "../page/types";
import "../page/page.css";

declare global {
  interface Window {
    burn: {
      refreshing: (busy: boolean) => void;
      visible: (shown: boolean) => void;
      signIn: (state: SignInView) => void;
      push: (report: Report | null | undefined) => void;
    };
    webkit?: { messageHandlers?: { burn?: { postMessage: (m: unknown) => void } } };
  }
}
const post = (m: unknown) => window.webkit?.messageHandlers?.burn?.postMessage(m);
const query = new URLSearchParams(location.search);
const mode = query.get("view");
const compact = mode === "compact";
let signIn: SignInView | undefined;
let current: Snapshot | undefined;
const listeners = new Set<() => void>();
const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};

// Swift pushes the latest report every minute, including after a failed read.
installMotion();
window.burn = {
  refreshing(busy) { document.documentElement.toggleAttribute("data-refreshing", busy); },
  visible(shown) {
    document.documentElement.toggleAttribute("data-occluded", !shown);
    document.dispatchEvent(new Event("burn-visibility"));
  },
  signIn(state) {
    signIn = state;
    for (const listener of listeners) listener();
  },
  push(report) {
    window.burn.refreshing(false);
    current = snapshot(report, Date.now());
    for (const listener of listeners) listener();
  },
};
if (compact || mode === "signin") {
  document.documentElement.classList.add(compact ? "burn-compact" : "burn-signin");
  new ResizeObserver(() => {
    const r = document.body.getBoundingClientRect();
    post({ width: Math.ceil(r.width), height: Math.ceil(r.height) });
  }).observe(document.body);
}
if (!compact) {
  document.addEventListener("keydown", e => {
    if (e.key === "Escape") post({ close: true });
  });
}
if (!compact && mode !== "signin") {
  // The header is the window's title bar: a press anywhere on it but a button moves the window, and a double click zooms it.
  document.addEventListener("mousedown", e => {
    if (e.button === 0 && e.target instanceof Element && e.target.closest("header") && !e.target.closest("button")) {
      post({ titleBar: e.detail });
    }
  });
}

function SignInWindow() {
  const state = useSyncExternalStore(subscribe, () => signIn);
  return state && <SignIn state={state} send={post} />;
}

// Swift makes the whole window light or dark, and the page follows it.
const onTheme = (theme: Theme) => post({ theme });

function App() {
  const data = useSyncExternalStore(subscribe, () => current);
  if (!compact) return <PacePage data={data} guide={query.has("guide")} onSeen={() => post({ guideSeen: true })} onTheme={onTheme}
    signIn={(tool, { id }) => post({ signIn: true, tool, id })} />;
  return <Chip data={data} open={() => post({ open: true })} signIn={() => post({ signIn: true })} />;
}

createRoot(document.getElementById("root")!).render(mode === "signin" ? <SignInWindow /> : <App />);
post({ ready: true });
