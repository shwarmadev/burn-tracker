import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { PacePage } from "./Page";
import { clock, fixture } from "../samples/fixture";
import { snapshot } from "./parse";

afterEach(() => { cleanup(); vi.unstubAllGlobals(); });
const press = (key: string, options = {}) => fireEvent.keyDown(document, { key, ...options });
const standard = { ...fixture("quiet")!, page: { chart: "rate", theme: "mac", keys: { chart: "c", details: "d", theme: "l" } } } as const;
const charts = (name: RegExp) => expect(screen.getAllByRole("img", { name })).toHaveLength(3);

it("starts from the first report and keeps both choices through refreshes, until the setting changes", () => {
  const data = snapshot(fixture("one"), clock);
  const view = render(<PacePage />);
  view.rerender(<PacePage data={data} />);
  expect(screen.getByRole("img", { name: /room left/ })).toBeTruthy();
  press("G");
  press("1");
  expect(screen.getByRole("img", { name: /burn rate/ })).toBeTruthy();
  expect(screen.getByText(/^Paid usage would cost/)).toBeTruthy();
  view.rerender(<PacePage data={snapshot(fixture("one"), clock)} />);
  expect(screen.getByRole("img", { name: /burn rate/ })).toBeTruthy();
  fireEvent.click(screen.getByRole("button", { name: "1 Rates" }));
  fireEvent.click(screen.getByRole("button", { name: "G Room left" }));
  expect(screen.getByText("Last hour")).toBeTruthy();
  press("G");
  press("G");
  const defaults = snapshot(standard, clock);
  view.rerender(<PacePage data={defaults} />);
  charts(/burn rate/);
  press("c");
  charts(/room left/);
  // No report, or one written while config.json couldn't be read, says nothing of the settings.
  for (const silent of [undefined, snapshot({ ...standard, page: undefined }, clock)]) {
    view.rerender(<PacePage data={silent} />);
    view.rerender(<PacePage data={defaults} />);
    charts(/room left/);
  }
});

it("leaves typing, modified keys, repeats, guide and account dialogs alone", () => {
  const onTheme = vi.fn();
  render(<PacePage data={snapshot(fixture("quiet"), clock)} guide onTheme={onTheme} />);
  press("c");
  press("d");
  press("l");
  fireEvent.click(screen.getByText("Skip guide"));
  for (const key of ["c", "d", "l"]) {
    for (const options of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }, { repeat: true }]) {
      press(key, options);
      charts(/burn rate/);
      expect(screen.getByText("Details")).toBeTruthy();
    }
    for (const field of ["input", "textarea", "select", "div"]) {
      const el = document.body.appendChild(document.createElement(field));
      if (field === "div") el.setAttribute("contenteditable", "true");
      fireEvent.keyDown(el, { key });
      el.remove();
      charts(/burn rate/);
      expect(screen.getByText("Details")).toBeTruthy();
    }
  }
  press("d");
  fireEvent.click(screen.getByRole("button", { name: /Claude accounts/ }));
  press("c");
  press("d");
  press("l");
  expect(onTheme.mock.calls).toEqual([["mac"]]);
  charts(/burn rate/);
  expect(screen.getByRole("dialog")).toBeTruthy();
  press("Escape");
  press("c");
  charts(/room left/);
});

it("opens in the set theme, and swaps light and dark from what is on screen until the setting changes", () => {
  const mac = Object.assign(new EventTarget(), { matches: false });
  vi.stubGlobal("matchMedia", (query: string) => query.includes("color-scheme") ? mac : new EventTarget());
  const onTheme = vi.fn();
  const view = render(<PacePage data={snapshot(standard, clock)} onTheme={onTheme} />);
  expect(onTheme.mock.calls).toEqual([["mac"]]);
  expect(screen.getByRole("button", { name: "L Dark" })).toBeTruthy();
  mac.matches = true;
  act(() => { mac.dispatchEvent(new Event("change")); });
  press("l");
  expect(onTheme).toHaveBeenLastCalledWith("light");
  fireEvent.click(screen.getByRole("button", { name: "L Dark" }));
  expect(onTheme).toHaveBeenLastCalledWith("dark");
  expect(screen.getByRole("button", { name: "L Light" })).toBeTruthy();
  view.rerender(<PacePage data={snapshot(fixture("one"), clock)} onTheme={onTheme} />);
  expect(onTheme).toHaveBeenLastCalledWith("light");
  press("t");
  expect(onTheme).toHaveBeenLastCalledWith("dark");
});

it("tells macOS its keys are handled, so none of them beeps", () => {
  render(<PacePage data={snapshot(fixture("quiet"), clock)} />);
  const beeps = (key: string, options = {}) => press(key, options);
  for (const key of ["c", "d", "l"]) {
    expect(beeps(key)).toBe(false);
    expect(beeps(key, { repeat: true })).toBe(false);
    expect(beeps(key, { metaKey: true })).toBe(true);
  }
  expect(beeps("x")).toBe(true);
  fireEvent.click(screen.getByRole("button", { name: /Claude accounts/ }));
  expect(beeps("c")).toBe(false);
});

it("ends at the forecast's own last moment, which on a Mac is a little before the report's", () => {
  const report = fixture("one")!, forecast = report.tools[0]!.forecast!;
  const earlier = <T extends { at: number }>(line: T[]) => line.map(p => ({ ...p, at: p.at - 145 }));
  report.tools[0]!.forecast = { ...forecast, room: earlier(forecast.room!), idealRoom: earlier(forecast.idealRoom!) };
  render(<PacePage data={snapshot(report, clock)} />);
  const chart = screen.getByRole("img");
  expect(chart.querySelectorAll(".end-label")).toHaveLength(2);
  fireEvent.keyDown(chart, { key: "ArrowRight" });
  for (let days = 0; days < 14; days++) fireEvent.keyDown(chart, { key: "ArrowRight", shiftKey: true });
  expect(chart.querySelector(".guide")?.textContent).toMatch(/% left/);
});

it("says how far a forecast really goes, in plain or green words", () => {
  const report = fixture("one")!, forecast = report.tools[0]!.forecast!, end = clock + 7 * 86_400_000;
  report.tools[0]!.forecast = { ...forecast, room: [{ at: clock, left: 60 }, { at: end, left: 20 }], idealRoom: [{ at: clock, left: 60 }, { at: end, left: 1 }] };
  render(<PacePage data={snapshot(report, clock)} />);
  const chart = screen.getByRole("img"), names = [...chart.querySelectorAll(".end-label text:not(.now)")];
  expect([...chart.querySelectorAll(".end-label .now")].map(t => t.textContent)).toEqual(["20% in 1 week", "1% in 1 week"]);
  expect(names.map(t => (t as SVGElement).style.fill).sort()).toEqual(["var(--green)", "var(--t)"]);
  // One date at the right edge.
  expect([...chart.querySelectorAll("text[text-anchor=end]")].filter(t => /^[A-Z]/.test(t.textContent!))).toHaveLength(1);
  expect(chart.textContent).not.toContain("in 2 weeks");
});

it("separates the two forecast labels even when both land at the same extreme", () => {
  const report = fixture("one")!;
  const tool = report.tools[0]!;
  const view = render(<PacePage data={snapshot(report, clock)} />);
  for (const [current, ideal] of [[0, 0], [100, 100], [50, 50], [1, 0], [99, 100], [100, 0]] as const) {
    const line = (left: number) => [{ at: clock, left: tool.left }, { at: clock + 336 * 3600000, left }];
    tool.forecast = { ...tool.forecast!, room: line(current), idealRoom: line(ideal) };
    view.rerender(<PacePage data={snapshot(report, clock)} />);
    const chart = screen.getByRole("img");
    const labels = [...chart.querySelectorAll(".end-label text")];
    expect(labels.map(label => label.textContent)).toEqual(expect.arrayContaining([
      expect.stringMatching(/^24 hours /), expect.stringMatching(/^Just right /), current + "% in 2 weeks", ideal + "% in 2 weeks",
    ]));
    const ys = labels.map(t => Number(t.getAttribute("y"))).sort((a, b) => a - b);
    const [, , width, height] = chart.getAttribute("viewBox")!.split(" ").map(Number);
    expect(ys[0]).toBeGreaterThanOrEqual(14);
    expect(ys[3]).toBeLessThanOrEqual(height! - 5);
    expect(ys[2]! - ys[1]!).toBeGreaterThanOrEqual(24);
    for (const label of labels) {
      const x = Number(label.getAttribute("x"));
      expect(x).toBeGreaterThan(Number(chart.querySelector(".end-dot")!.getAttribute("cx")) + 8);
      expect(x).toBeLessThanOrEqual(width! - 130);
    }
  }
  delete tool.forecast!.idealRoom;
  view.rerender(<PacePage data={snapshot(report, clock)} />);
  expect(screen.queryByText(/^Just right .*%\/h/)).toBeNull();
  expect(screen.getByText(/^24 hours .*%\/h/)).toBeTruthy();
});

it("keeps arrow inspection on the same tool after changing charts by key", () => {
  render(<PacePage data={snapshot(fixture("quiet"), clock)} />);
  const chart = screen.getByRole("img", { name: /^Codex burn rate/ });
  chart.focus();
  press("c");
  const room = screen.getByRole("img", { name: /^Codex room left/ });
  expect(document.activeElement).toBe(room);
  fireEvent.keyDown(room, { key: "ArrowRight" });
  expect(room.querySelector(".guide")?.textContent).toContain("Just right");
});

it("shows paid spending even if room is still waiting to return", () => {
  const report = fixture("quiet")!, claude = report.tools[0]!;
  claude.roomReturns = clock + 3600000;
  claude.forecast!.paid = [{ from: clock, to: claude.roomReturns }];
  render(<PacePage data={snapshot(report, clock)} />);
  expect(screen.getByText("1h paid")).toBeTruthy();
  press("c");
  expect(document.querySelector(".callouts .length")?.textContent).toBe("1h paid");
  expect(screen.getByText("Paid credits · Extra cost")).toBeTruthy();
});

it("keeps the projected refill when there is no just-right rate yet", () => {
  render(<PacePage data={snapshot(fixture("out"), clock)} />);
  press("c");
  const chart = screen.getByRole("img", { name: /^Claude room left/ });
  expect(chart.querySelectorAll(".ahead")).toHaveLength(2);
  expect(chart.textContent).toContain("Just right");
  expect(chart.textContent).not.toContain("Just right 0.00%/h");
});
