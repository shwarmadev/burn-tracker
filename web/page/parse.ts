import { dayTime, setZone } from "./format";
import { names, type Account, type Forecast, type Report, type Snapshot, type ToolReport, type Week } from "./types";

/** A tool last read longer ago than this has no number and no forecast: they are no longer true. */
const staleAfter = 10 * 60_000;
const nothingAhead = { dry: [], paid: [], refills: [], credits: [] };
export const accountName = (a: Account) => a.email ?? a.id;

/** Draws the report as given. The app hands over none until it has read one. */
export function snapshot(report: Report | null | undefined, now: number): Snapshot {
  if (!report) return { weeks: [], notice: "Waiting for Burn" };
  setZone(report.zone);
  const weeks = report.tools.map(t => week(t, report, now));
  const codex = report.tools.find(t => t.tool === "codex");
  const quiet = now - report.writtenAt > staleAfter ? ["Service not answering."] : [];
  return {
    weeks, page: report.page, shortcut: report.shortcut, switchPoint: report.switchPoint,
    notice: [...quiet, ...lastReads(weeks), ...report.notices].join(" ") || undefined,
    reopen: codex && reopenLine(codex.reopen, codex.startAgain),
  };
}

function week(t: ToolReport, report: Report, now: number): Week {
  const past = (at?: number) => at !== undefined && at <= now;
  // Nor is a reading ahead of the clock fresh: it was taken before the clock was put back.
  const stale = t.readAt === undefined || now - t.readAt > staleAfter || t.readAt > now;
  const signedOut = t.accounts.length > 0 && t.accounts.every(a => a.signIn !== "ok");
  // A reset has passed since the report: what was left, and all that was drawn from it, is no longer true.
  const refilled = past(t.nextReset);
  const activity = report.activity.filter(e => e.tool === t.tool);
  const accountOf = (e: { account: string }) => t.accounts.find(a => a.id === e.account);
  const last = activity.toSorted((a, b) => b.at - a.at).find(accountOf);
  return {
    ...t, stale, signedOut,
    due: !stale && (t.roomReturns === undefined ? refilled : past(t.roomReturns)),
    now: report.writtenAt,
    accounts: stale ? t.accounts.map(a => ({ ...a, left: undefined })) : t.accounts,
    nextReset: stale ? undefined : t.nextReset,
    ...(stale || refilled) && { left: undefined, unused: undefined },
    forecast: stale || signedOut || refilled || !t.forecast ? nothingAhead : t.needsTopUp ? unpaid(t.forecast, report.writtenAt) : t.forecast,
    ...stale || signedOut
      ? { pace: undefined, day: undefined, week: undefined, ideal: undefined, zone: undefined, covers: undefined, roomReturns: undefined,
        level: undefined, dayLevel: undefined, paidCost: undefined, usedElsewhere: undefined, needsTopUp: undefined }
      : t.covers === 0 && { pace: undefined },
    creditsUsed: activity.filter(e => e.action === "credit").map(e => e.at),
    lastActivity: last && { ...last, account: accountName(accountOf(last)!) },
  };
}

/** With no paid credit left, a stretch it was to pay for is out once its time comes. */
function unpaid(forecast: Forecast, now: number): Forecast {
  const due = forecast.paid.filter(span => span.from <= now);
  return { ...forecast, dry: [...due.map(({ from, to }) => ({ from, to })), ...forecast.dry], paid: forecast.paid.filter(span => span.from > now) };
}

/** When each old reading was made: one line for the tools read together, with no names if that is all of them. */
function lastReads(weeks: Week[]): string[] {
  const old = weeks.flatMap(w => w.stale && w.readAt !== undefined ? [{ name: names[w.tool], time: dayTime(w.readAt) }] : []);
  return [...new Set(old.map(o => o.time))].map(time => {
    const together = old.filter(o => o.time === time);
    return together.length === weeks.length ? `Last read ${time}.`
      : `${together.map(o => o.name).join(" and ")} last read ${time}.`;
  });
}

/**
 * Apps still on the Codex login from before the last login change (a switch, or signing in the
 * active account again), as one quiet line. Terminal runs (`startAgain`) are never told to reopen:
 * that would close the person's other work.
 */
export function reopenLine(apps: string[], shells: string[]): string | undefined {
  const which = (names: string[]) => names.length === 1 ? names[0] : names.length === 2 ? `${names[0]} and ${names[1]}` : `${names.length} apps`;
  if (apps.length && shells.length) return `Reopen ${which(apps)} and start Codex again in ${which(shells)} to use the new Codex login`;
  if (apps.length) return `Reopen ${which(apps)} to use the new Codex login`;
  if (shells.length) return `Start Codex again in ${which(shells)} to use the new Codex login`;
}
