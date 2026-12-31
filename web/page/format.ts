// The page's words for times, money and percent. Times read in the report's zone, or this Mac's until one is set.
import type { Cost, PaidCost } from "./types";

let zone: string | undefined;
const ownZone = new Intl.DateTimeFormat().resolvedOptions().timeZone;
/** A formatter in the current zone, made again only when the zone changes. */
export const zoned = (locale: string, o: Intl.DateTimeFormatOptions) => {
  let made: Intl.DateTimeFormat | undefined, madeFor: string | undefined;
  return () => {
    if (!made || madeFor !== zone) {
      made = new Intl.DateTimeFormat(locale, { ...o, timeZone: zone });
      madeFor = zone;
    }
    return made;
  };
};

/** Sets the zone times read in; one this machine does not know reads as its own. */
export function setZone(name: string) {
  try {
    zone = new Intl.DateTimeFormat("en-US", { timeZone: name }).resolvedOptions().timeZone;
  } catch {
    zone = undefined;
  }
}
/** The name of the zone times read in: "Melbourne", "New York". */
export const zoneName = () => (zone ?? ownZone).split("/").at(-1)!.replaceAll("_", " ");

export const money = (n: number, currency: string) =>
  n.toLocaleString("en-US", { style: "currency", currency, maximumFractionDigits: 0 });

/** An estimate, to two figures: "about A$1,100", or "A$1,100+" when more follows. */
export function roughly({ amount, currency }: Cost, open = false) {
  if (amount < 1) return `under ${money(1, currency)}`;
  const text = money(Number(amount.toPrecision(2)), currency);
  return open ? text + "+" : "about " + text;
}

const weekday = zoned("en-US", { weekday: "short" });
const date = zoned("en-GB", { day: "numeric", month: "short" });
// The target closes at midnight UTC, even where the next local month has begun.
const monthName = new Intl.DateTimeFormat("en-GB", { month: "long", timeZone: "UTC" });
const lastDay = new Intl.DateTimeFormat("en-GB", { day: "numeric", month: "short", timeZone: "UTC" });
const clock = zoned("en-US", { hour: "numeric", minute: "2-digit", hour12: true });
const time = (at: number) => clock().format(at).replace(":00", "").replace(/\s/g, "").toLowerCase();
export const dayOf = (at: number) => weekday().format(at);
export const shortTime = (at: number) => `${dayOf(at)} ${time(at)}`;
const hour = zoned("en-US", { hour: "numeric", hour12: true });
/** "Wed 10pm" for any time in that hour, where minutes don't fit. */
export const onHour = (at: number) => `${dayOf(at)} ${hour().format(at).replace(/\s/g, "").toLowerCase()}`;
export const targetMonth = (by: number) => ({ month: monthName.format(by - 1), end: lastDay.format(by - 1) });
const dayLabel = (at: number) => `${dayOf(at)} ${date().format(at)}`;
export const dayTime = (at: number) => `${dayLabel(at)}, ${time(at)}`;
export const activityTime = (at: number, now: number) => dayLabel(at) === dayLabel(now) ? `Today, ${time(at)}` : dayTime(at);
/** How long the charts look back. */
export const week = 7 * 86_400_000;
/** "45m", "3h" or "2d" from now, as the menu bar says it (MenuLabel.swift); null once it has passed. */
export function wait(at: number | undefined, now: number) {
  if (at === undefined) return;
  if (at <= now) return null;
  const minutes = Math.max(1, Math.ceil((at - now) / 60_000));
  if (minutes < 60) return minutes + "m";
  const hours = Math.round(minutes / 60);
  return hours < 48 ? hours + "h" : Math.round(hours / 24) + "d";
}
/** When a stretch starts, to the nearest minute, as its length is counted. */
export const startTime = (at: number) => dayTime(Math.round(at / 60_000) * 60_000);
/** "17h 48m": how long something lasts. */
export const lasting = (minutes: number) =>
  [minutes >= 60 && Math.floor(minutes / 60) + "h", minutes % 60 > 0 && minutes % 60 + "m"].filter(Boolean).join(" ") || "<1m";
/** A reset the report had ahead has passed: what is left is not known until the next reading. */
export const passed = (at?: number) => at !== undefined && at <= Date.now();
/** "US$60 to US$90 an hour". Cents only matter under ten dollars, and never read as nothing. */
export function hourly({ low, high }: PaidCost) {
  const [from, to] = [low, high].map(n => "US$" + Math.max(n, .01).toFixed((n < 1 ? n : high) < 9.995 ? 2 : 0));
  return `${from === to ? `about ${to}` : `${from} to ${to}`} an hour`;
}
/** A burn rate in %/h, to the hundredth, or the tenth from ten up. */
export const rate = (pace: number) => pace.toFixed(pace < 9.995 ? 2 : 1);
export const percent = (left?: number) => left === undefined ? "…" : `${Math.round(left)}%`;
