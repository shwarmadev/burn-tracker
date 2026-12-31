import { expect, it } from "vitest";
import { arrange, longest } from "./Callouts";
import { lasting, roughly, setZone, startTime } from "./format";
import { empty, events, eventTime, runs, total, valueAt } from "./reading";

const line = [{ at: 60, y: 5 }, { at: 80, y: 1 }, { at: 100, y: 4 }];
const broken = [{ at: 60, y: 5 }, { at: 70 }, { at: 80, y: 1 }, { at: 100, y: 4 }];
const forecast = { dry: [], paid: [], refills: [], credits: [] };

it("follows a line between its points, and says nothing outside it", () => {
  expect([59, 60, 70, 100, 101].map(at => valueAt(line, at))).toEqual([undefined, 5, 3, 4, undefined]);
  expect(valueAt([], 100)).toBeUndefined();
});

it("says nothing across a break, and has what was read last at a time read twice", () => {
  expect([60, 65, 70, 75, 80].map(at => valueAt(broken, at))).toEqual([5, undefined, undefined, undefined, 1]);
  // A refill is two points at one time: the line falls to the first and goes on from the second.
  const refill = [{ at: 0, y: 40 }, { at: 10, y: 20 }, { at: 10, y: 100 }, { at: 20, y: 80 }];
  expect([5, 10, 15].map(at => valueAt(refill, at))).toEqual([30, 100, 90]);
});

it("splits a line at its breaks", () => {
  expect(runs(broken).map(run => run.map(p => p.at))).toEqual([[60], [80, 100]]);
  expect(runs([{ at: 1 }, { at: 2 }])).toEqual([]);
});

it("lists every stretch with no plan left, paid or out, in order", () => {
  const minute = 60_000, now = 100 * minute, at = (from: number, to?: number) => ({ from: from * minute, ...to && { to: to * minute } });
  const room = [{ at: now, left: 5 }, { at: 300 * minute, left: 0 }], both = [at(140, 160), at(200.4, 260.6)];
  expect(empty({ forecast, now, due: false })).toEqual([]);
  expect(empty({ forecast: { ...forecast, dry: both }, now, due: false })).toMatchObject([{ minutes: 20, paid: false }, { minutes: 61, paid: false }]);
  // Paid until the limit, then out: two that meet.
  const cost = { amount: 50, currency: "AUD" }, mixed = { ...forecast, dry: [at(160, 200)], paid: [{ ...at(140, 160), cost }, at(220, 230)] };
  expect(empty({ forecast: mixed, now, due: false }))
    .toMatchObject([{ minutes: 20, paid: true, cost }, { minutes: 40, paid: false }, { minutes: 10, paid: true }]);
  // One under way counts from now, and one with no end as far as the forecast goes.
  expect(empty({ forecast: { ...forecast, room, dry: [at(90, 130), at(280)] }, now, due: false }))
    .toMatchObject([{ ...at(100, 130), open: false, minutes: 30 }, { ...at(280, 300), open: true, minutes: 20 }]);
  // Half of a paid one has passed, and half of what it costs.
  expect(empty({ forecast: { ...forecast, paid: [{ ...at(80, 120), cost }] }, now, due: false })).toMatchObject([{ minutes: 20, cost: { amount: 25 } }]);
  // A reset is due: whether anything is out is not known until the next reading.
  expect(empty({ forecast: { ...forecast, dry: both }, now, due: true })).toEqual([]);
  // Another tool's later reading moves now past a stretch.
  expect(empty({ forecast: { ...forecast, dry: [at(-7, -5), ...both] }, now, due: false })).toHaveLength(2);
});

it("adds up each kind, with a cost only when every stretch has one", () => {
  const stretch = (minutes: number, paid: boolean, amount?: number) =>
    ({ from: 0, to: 0, open: false, minutes, paid, cost: amount === undefined ? undefined : { amount, currency: "AUD" } });
  const all = [stretch(10, true, 40), stretch(5, false), stretch(20, true, 60)];
  expect(total(all, true)).toEqual({ minutes: 30, cost: { amount: 100, currency: "AUD" } });
  expect(total(all, false)).toEqual({ minutes: 5, cost: undefined });
  expect(total([...all, stretch(1, true)], true)).toEqual({ minutes: 31, cost: undefined });
  expect(total([], true)).toBeUndefined();
});

it("rounds an estimated cost to two figures", () => {
  expect([.2, 7.4, 1_149, 1_151].map(amount => roughly({ amount, currency: "AUD" }))).toEqual(["under A$1", "about A$7", "about A$1,100", "about A$1,200"]);
  expect(roughly({ amount: 940, currency: "USD" }, true)).toBe("$940+");
});

it("says how long something lasts", () => {
  expect([0, 1, 59, 60, 61, 1068].map(lasting)).toEqual(["<1m", "1m", "59m", "1h", "1h 1m", "17h 48m"]);
});

it("puts each label over its bar, or beside the ones it would overlap", () => {
  expect(arrange([], [], 0, 500)).toEqual([]);
  expect(arrange([100, 300], [80, 80], 0, 500)).toEqual([100, 300]);
  // Two bars 10 apart: the labels stand side by side around them, 14 apart.
  expect(arrange([200, 210, 400], [80, 80, 80], 0, 500)).toEqual([158, 252, 400]);
  // Held inside both edges, still apart.
  expect(arrange([5, 490], [80, 80], 0, 500)).toEqual([40, 460]);
  expect(arrange([480, 490], [80, 80], 0, 500)).toEqual([366, 460]);
  // The first group's move takes the next label along.
  expect(arrange([200, 210, 290], [80, 80, 80], 0, 500)!.map(Math.round)).toEqual([139, 233, 327]);
  expect(arrange([1, 2, 3], [80, 80, 80], 0, 260)).toBeUndefined();
});

it("drops the shortest stretch's label first when they don't all fit", () => {
  const bars = [50, 100, 150], widths = [80, 80, 80];
  expect(longest(bars, widths, [30, 10, 20], 0, 500)).toEqual(arrange(bars, widths, 0, 500));
  expect(longest(bars, widths, [30, 10, 20], 0, 180)).toEqual([46, undefined, 140]);
  expect(longest(bars, widths, [10, 20, 30], 0, 90)).toEqual([undefined, undefined, 50]);
  expect(longest(bars, widths, [10, 20, 30], 0, 40)).toEqual([undefined, undefined, undefined]);
});

it("says a start to the nearest minute, as its length is counted", () => {
  setZone("UTC");
  const at = Date.UTC(2026, 11, 29, 6, 40);
  expect([20_000, 40_000].map(more => startTime(at + more))).toEqual(["Tue 29 Dec, 6:40am", "Tue 29 Dec, 6:41am"]);
});

it("names resets and credits near the pointer", () => {
  const week = { now: 100, forecast: { ...forecast, refills: [120] } };
  expect(events(week, [130], 121, 2)).toMatchObject({ reset: true, credit: false });
  expect(events(week, [130], 129, 2)).toMatchObject({ reset: false, credit: true });
});

it("distinguishes paid and empty periods and excludes the refill boundary", () => {
  const week = { now: 100, forecast: { ...forecast, paid: [{ from: 110, to: 120 }], dry: [{ from: 120, to: 140 }] } };
  expect([115, 120, 140].map(at => events(week, [], at).note)).toEqual(["On paid credits", "No plan left", undefined]);
  expect(events({ now: 100, forecast: { ...forecast, dry: [{ from: 120 }] } }, [], 500).note).toBe("No plan left");
  // One that is over is history: the line shows what was left then.
  expect(events({ ...week, now: 140 }, [], 130).note).toBeUndefined();
});

it("selects a reset on its physical pixel, leaving adjacent times alone", () => {
  expect(eventTime(119.99, [100, 120], .5)).toBe(120);
  expect(eventTime(120.01, [100, 120], .5)).toBe(120);
  expect(eventTime(119, [100, 120], .5)).toBe(119);
});
