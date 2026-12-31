import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { outlook } from "./charts";
import { PacePage } from "./Page";
import { clock, fixture, type State } from "../samples/fixture";
import { snapshot } from "./parse";

function report(state: State) {
  return snapshot(fixture(state), clock);
}
afterEach(() => {
  cleanup();
  vi.useRealTimers();
});

it("keeps the same moment on a new report and consumes only the first Escape", () => {
  vi.useFakeTimers();
  const { container, rerender } = render(<PacePage data={report("quiet")} />);
  fireEvent.keyDown(document, { key: "c" });
  const chart = screen.getByRole("img", { name: /^Claude room left/ });
  chart.focus();
  fireEvent.keyDown(chart, { key: "ArrowRight" });
  fireEvent.keyDown(chart, { key: "ArrowRight", shiftKey: true });
  for (let hours = 0; hours < 9; hours++) fireEvent.keyDown(chart, { key: "ArrowRight" });
  expect(container.querySelectorAll(".guide")).toHaveLength(3);
  expect(container.querySelector(".guide")?.textContent).toContain("Sat 26 Dec, 3am");
  rerender(<PacePage data={report("paid")} />);
  expect(container.querySelector(".guide")?.textContent).toContain("On paid credits");
  const region = container.querySelector("[aria-live]")!;
  expect(region.textContent).toBe("");
  act(() => vi.advanceTimersByTime(300));
  expect(region.textContent).toContain("On paid credits");
  const key = vi.fn();
  document.addEventListener("keydown", key);
  fireEvent.keyDown(chart, { key: "Escape" });
  expect(key).not.toHaveBeenCalled();
  expect(region.textContent).toBe("");
  fireEvent.keyDown(chart, { key: "Escape" });
  expect(key).toHaveBeenCalledOnce();
  document.removeEventListener("keydown", key);
});

it("takes focus from the keyboard, never from a click", () => {
  render(<PacePage data={report("quiet")} />);
  const [first, second] = screen.getAllByRole("img");
  expect(fireEvent.mouseDown(second!)).toBe(false);
  first!.focus();
  fireEvent.mouseDown(first!);
  expect(document.activeElement).toBe(first);
  // The arrow keys must not go on moving the chart you left.
  fireEvent.mouseDown(second!);
  expect(document.activeElement).toBe(document.body);
});

it("lets the window handle the first Escape while hovering a chart", () => {
  vi.useFakeTimers();
  const { container } = render(<PacePage data={report("quiet")} />);
  const chart = screen.getAllByRole("img")[0]!;
  vi.spyOn(chart, "getBoundingClientRect").mockReturnValue(new DOMRect(0, 0, 900, 240));
  fireEvent.pointerMove(chart, { clientX: 460 });
  act(() => vi.advanceTimersByTime(20));
  // The past is on every chart.
  expect(container.querySelectorAll(".guide")).toHaveLength(3);
  const key = vi.fn();
  document.addEventListener("keydown", key);
  fireEvent.keyDown(document, { key: "Escape" });
  document.removeEventListener("keydown", key);
  expect(key).toHaveBeenCalledOnce();
});

it("skips the skeleton on a fast reply and removes it as soon as a pending load resolves", () => {
  vi.useFakeTimers();
  const { container, rerender } = render(<PacePage />);
  act(() => vi.advanceTimersByTime(100));
  expect(container.querySelector(".skeleton")).toBeNull();
  rerender(<PacePage data={report("quiet")} />);
  act(() => vi.advanceTimersByTime(100));
  expect(container.querySelector(".skeleton")).toBeNull();
  rerender(<PacePage />);
  act(() => vi.advanceTimersByTime(151));
  expect(container.querySelectorAll(".skeleton article")).toHaveLength(3);
  rerender(<PacePage data={report("waiting")} />);
  expect(container.querySelector(".skeleton")).toBeNull();
});

it("never says when a stretch ends that the forecast ends in", () => {
  const made = fixture("quiet")!, [tool] = made.tools;
  tool!.forecast = { ...tool!.forecast!, dry: [{ from: clock + 3_600_000 }], paid: [] };
  render(<PacePage data={snapshot(made, clock)} />);
  fireEvent.keyDown(document, { key: "c" });
  expect(screen.getByText("335h+ out")).toBeTruthy();
  expect(screen.getByRole("img", { name: /Out from Thu 24 Dec, 6pm for at least 335h\./ })).toBeTruthy();
});

it("says how many hours a short average covers, on screen and in speech", () => {
  const made = fixture("quiet")!, [tool] = made.tools, thisHour = Math.floor(clock / 3_600_000) * 3_600_000;
  tool!.burn = Array.from({ length: 12 }, (_, i) => ({ at: thisHour - (11 - i) * 3_600_000, pace: 2 }));
  const now = thisHour + 2_700_000;
  tool!.readAt = now;
  tool!.forecast = { ...tool!.forecast!, dry: [{ from: now + 30 * 3_600_000, to: now + 40 * 3_600_000 }], paid: [] };
  render(<PacePage data={snapshot({ ...made, writtenAt: now }, now)} />);
  expect(screen.getAllByText(/^\s*12h average/)).toHaveLength(2);
  expect(screen.getByRole("img", { name: /burn rate.*over 12 hours/ })).toBeTruthy();
  fireEvent.keyDown(document, { key: "c" });
  expect(screen.getByRole("img", { name: /room left.*At the 12h average/ })).toBeTruthy();
  expect(screen.getAllByText(/^\s*12h average/)).toHaveLength(2);
});

it("moves the same forecast lines when the average gains an hour", () => {
  const made = fixture("quiet")!, [tool] = made.tools, thisHour = Math.floor(clock / 3_600_000) * 3_600_000;
  const report = (hours: number) => {
    tool!.burn = Array.from({ length: hours }, (_, i) => ({ at: thisHour - i * 3_600_000, pace: 2 })).reverse();
    return <PacePage data={snapshot(made, clock)} />;
  };
  const view = render(report(12));
  fireEvent.keyDown(document, { key: "c" });
  const lines = () => [...view.container.querySelectorAll(".claude .ahead, .claude .end-dot")], before = lines();
  view.rerender(report(13));
  expect(screen.getByRole("img", { name: /room left.*At the 13h average/ })).toBeTruthy();
  expect(before.length).toBeGreaterThan(3);
  expect(lines()).toEqual(before);
  lines().forEach((line, i) => expect(line).toBe(before[i]));
});

it("tells the first whole hour from the last sixty minutes", () => {
  const made = fixture("quiet")!, [tool] = made.tools;
  tool!.burn = [{ at: Math.floor(clock / 3_600_000) * 3_600_000, pace: 0 }];
  tool!.day = 0;
  render(<PacePage data={snapshot(made, clock)} />);
  expect(screen.getAllByText("Last hour")).toHaveLength(3);
  expect(screen.getAllByText(/^\s*1h average/)).toHaveLength(2);
});

it("names no short average while there is none", () => {
  render(<PacePage data={snapshot(fixture("learning")!, clock)} />);
  expect(screen.getAllByText("24 hours", { selector: ".rates *" })).toHaveLength(2);
  expect(screen.queryByText(/^\s*1h average/)).toBeNull();
});

it("keeps the drop-down's words short whatever the minute", () => {
  const w = snapshot(fixture("quiet")!, clock).weeks[0]!, at = Date.UTC(2026, 0, 7, 12, 27);
  expect(outlook({ ...w, roomReturns: at }).short).toMatch(/^Until \w{3}$/);
  const forecast = { ...w.forecast, dry: [{ from: at }], paid: [] };
  expect(outlook({ ...w, now: at - 3_600_000, forecast }).short).toMatch(/^Out \w{3} \d+[ap]m$/);
  const topUp = { ...w, now: at - 3_600_000, forecast: { ...w.forecast, dry: [], paid: [{ from: at }] }, needsTopUp: true };
  expect(outlook(topUp).short).toMatch(/^Top up by \w{3}$/);
  // The headline is about this week. The chart dates what comes after it.
  expect(outlook({ ...w, now: at - 8 * 86_400_000, forecast }).text).toBe("Afloat all week");
});
