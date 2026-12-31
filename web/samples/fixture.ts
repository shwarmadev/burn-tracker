// Every page state, made in Swift from invented polls (PageStatesTests) and pushed through the same bridge as a native
// push. Never included in the app bundle.
import made from "./states.json" with { type: "json" };
import type { Report } from "../page/types";

export const clock = (made.quiet as Report).writtenAt;

export const states = ["loading", "waiting", "empty", "quiet", "paid", "limit", "top-up", "top-up-now", "attention", "one", "signed-out",
  "stale", "out", "nobudget", "staggered", "learning"] as const;
export type State = typeof states[number];

/** The report for `state`: undefined before the first push, null when there is no version 3 report to read. */
export function fixture(state: State): Report | null | undefined {
  if (state === "loading") return undefined;
  if (state === "waiting") return null;
  return structuredClone(made[state] as Report);
}
