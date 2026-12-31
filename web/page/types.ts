export type Tool = "claude" | "codex" | "antigravity";
export type Provider = Exclude<Tool, "antigravity">;
export const names = { claude: "Claude", codex: "Codex", antigravity: "Antigravity" };
// What the report holds, version 3. Report.swift says what each value means, and leaves out a key whose value is nil.
// Times are Unix ms.

/** How a rate compares with the ideal one. Level.swift decides it. */
export type Level = "idle" | "low" | "medium" | "ideal" | "over" | "wayOver";
export type Burn = { at: number; pace?: number };
export type Room = { at: number; left?: number };
export type Cost = { amount: number; currency: string };
export type Span = { from: number; to?: number; cost?: Cost };
export type Target = { currency: string; amount: number; spent?: number; ends: number; behind?: boolean; balance?: number };
export type PaidCost = { low: number; high: number };
export type Forecast = { dry: Span[]; paid: Span[]; refills: number[]; credits: number[]; room?: Room[]; idealRoom?: Room[] };
export type Account = {
  id: string;
  email?: string;
  left?: number;
  resets?: number;
  note?: string;
  signIn: "ok" | "signIn" | "ownApp";
};

/** `mac`: light or dark as the Mac is. */
export type Theme = "mac" | "light" | "dark";

export type Report = {
  version: 3;
  page?: { chart: "rate" | "room"; theme: Theme; keys: { chart: string; details: string; theme: string } };
  writtenAt: number;
  zone: string;
  switchPoint: number;
  tools: ToolReport[];
  activity: Activity[];
  notices: string[];
  shortcut?: { label: string };
};
type Activity = { tool: Tool; action: "switch" | "credit"; account: string; at: number };
export type ToolReport = {
  tool: Tool;
  readAt?: number;
  pace: number;
  covers?: number;
  day?: number;
  week?: number;
  ideal: number;
  zone?: { low: number; high: number };
  level?: Level;
  dayLevel?: Level;
  roomReturns?: number;
  left?: number;
  unused?: number;
  nextReset?: number;
  accounts: Account[];
  credits?: { expires: number }[];
  target?: Target;
  paidCost?: PaidCost;
  usedElsewhere?: boolean;
  needsTopUp?: boolean;
  burn: Burn[];
  room?: Room[];
  forecast?: Forecast;
  reopen: string[];
  startAgain: string[];
};

/** One tool as the page draws it: its report, less what is no longer true. */
export type Week = Omit<ToolReport, "pace" | "ideal" | "forecast"> & {
  pace?: number;
  ideal?: number;
  forecast: Forecast;
  /** Older than ten minutes: no number, no forecast. */
  stale: boolean;
  /** The time room returns, or else the next reset, has passed and no new reading shows it yet. */
  due: boolean;
  signedOut: boolean;
  /** When the report was written, the chart's "now": it moves only with a new report. */
  now: number;
  creditsUsed: number[];
  lastActivity?: Activity;
};
export type Snapshot = {
  /** None before the first report, or in one written while config.json couldn't be read. */
  page?: Report["page"];
  shortcut?: { label: string };
  switchPoint?: number;
  weeks: Week[];
  /** "Reopen <app>…" and/or "Start Codex again in <app>…", as one line. */
  reopen?: string;
  notice?: string;
};
