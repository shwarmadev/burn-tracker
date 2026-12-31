import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Chip } from "../page/Chip";
import { PacePage } from "../page/Page";
import { clock, fixture, states, type State } from "../samples/fixture";
import { reopenLine, snapshot } from "../page/parse";
import type { Report } from "../page/types";

// Countdowns read the real clock when they draw, so the clock stands at the report's moment.
beforeEach(() => { vi.useFakeTimers({ now: clock, toFake: ["Date"] }); });
afterEach(() => { cleanup(); vi.useRealTimers(); vi.unstubAllGlobals(); });
function data(state: State) {
  const report = fixture(state);
  return report === undefined ? undefined : snapshot(report, clock);
}

const points = (line: Element | null) => line!.getAttribute("points")!.split(" ").map(p => p.split(",").map(Number) as [number, number]);
const chartOf = (name: string, column: "burn" | "room" = "burn") =>
  screen.getByRole("article", { name }).querySelector(`.${column} .graph`)!;

const swap = () => fireEvent.click(screen.getByText("Room left"));
const details = () => fireEvent.click(screen.getByText("Details"));

describe("the two views of one report", () => {
  it.each(states)("shows %s in both views", state => {
    const current = data(state);
    const menu = render(<Chip data={current} open={vi.fn()} signIn={vi.fn()} />);
    const window = render(<PacePage data={current} />);
    const expected = {
      loading: "Loading…", waiting: "Waiting for Burn", empty: "No accounts yet. Ask your agent to add one.", quiet: "Claude",
      paid: "Claude", limit: "Claude", "top-up": "Claude", "top-up-now": "3h", attention: "Claude", one: "Claude", "signed-out": "Claude", stale: "Service not answering.",
      out: "3h", nobudget: "Codex", staggered: "Claude", learning: "Learning",
    };
    for (const view of [menu, window]) expect(view.container.textContent?.toLowerCase()).toContain(expected[state].toLowerCase());
    expect(window.container.querySelectorAll("article").length).toBe(menu.container.querySelectorAll("button.unit").length);
    if (state === "quiet") expect(menu.container.querySelector(".alerts")).toBeNull();
    if (state === "signed-out") {
      expect(menu.container.textContent).toContain("1 sign-in");
      expect(screen.getByRole("article", { name: "Claude" }).textContent).toContain("Sign in needed");
      expect(screen.queryByText(/^Paid usage would cost/)).toBeNull();
    }
    if (state === "stale") expect(menu.container.textContent).not.toMatch(/\d%\/h/);
    if (state === "one") expect(screen.getAllByRole("img")).toHaveLength(1);
  });

  it("aligns Now down each column, where the past ends and the weeks ahead begin", () => {
    render(<PacePage data={data("quiet")} />);
    expect(screen.getAllByRole("img")).toHaveLength(3);
    for (const column of ["burn", "room"] as const) {
      if (column === "room") swap();
      const positions = ["Claude", "Codex", "Antigravity"].map(name => {
        const chart = chartOf(name, column), dot = chart.querySelector(".now-dot")!;
        const now = [Number(dot.getAttribute("cx")), Number(dot.getAttribute("cy"))];
        const ends = [points(chart.querySelector(".traces g:last-of-type polyline")).at(-1)!];
        if (column === "room") ends.push(points(chart.querySelector(".ahead"))[0]!);
        for (const end of ends) end.forEach((at, i) => expect(at).toBeCloseTo(now[i]!));
        return now[0];
      });
      expect(new Set(positions).size).toBe(1);
    }
  });

  it("names the day's burn rate where its line ends, as beside the chart", () => {
    render(<PacePage data={data("quiet")} />);
    for (const [name, rate] of [["Claude", "1.21"], ["Codex", "0.60"], ["Antigravity", "0.40"]]) {
      const chart = chartOf(name!), label = chart.querySelector(".end-label")!, dot = chart.querySelector(".now-dot")!;
      const [title, value] = label.querySelectorAll("text");
      expect([title!.textContent, value!.textContent]).toEqual(["24 hours", rate + "%/h"]);
      expect(Number(title!.getAttribute("x"))).toBeGreaterThan(Number(dot.getAttribute("cx")));
      expect(Math.abs(Number(value!.getAttribute("y")) - Number(dot.getAttribute("cy")))).toBeLessThan(20);
    }
    cleanup();
    render(<PacePage data={data("stale")} />);
    expect(document.querySelector(".burn .end-label")).toBeNull();
  });

  it("draws the Goldilocks zone around just right, as the report has it", () => {
    render(<PacePage data={data("quiet")} />);
    const { zone, ideal } = data("quiet")!.weeks[1]!, chart = chartOf("Codex"), band = chart.querySelector(".zone")!;
    const top = Number(band.getAttribute("y")), bottom = top + Number(band.getAttribute("height"));
    const best = Number(chart.querySelector(".best")!.getAttribute("d")!.split(/[ H]/)[1]);
    expect((bottom - best) / (bottom - top)).toBeCloseTo((ideal! - zone!.low) / (zone!.high - zone!.low));
    expect(chart.getAttribute("aria-label")).toContain("Goldilocks zone 0.50 to 0.68%/h");
    cleanup();
    render(<PacePage data={data("stale")} />);
    expect(document.querySelector(".graph .zone, .graph .best")).toBeNull();
  });

  it("says whose plan lasts, and what is left at the end of it", () => {
    render(<PacePage data={data("quiet")} />);
    const claude = screen.getByRole("article", { name: "Claude" });
    expect(claude.querySelector(".identity")?.textContent).toBe("ClaudePlan lasts for the next 2 weeks");
    expect(screen.getByRole("img", { name: "Codex burn rate. 0.60%/h over 24 hours. Goldilocks zone 0.50 to 0.68%/h" })
      .getAttribute("tabindex")).toBe("0");
    swap();
    expect(claude.querySelector(".room .now")?.textContent).toBe("Now");
    expect(claude.querySelector(".room .end-label")?.textContent).toMatch(/% in 2 weeks/);
    expect(chartOf("Claude", "room").getAttribute("aria-label")).toMatch(/\d resets ahead.*% unused at this week's resets/);
    const chart = chartOf("Claude", "room"), end = chart.querySelector(".end-dot")!;
    const [x, y] = points(chart.querySelector(".ahead")).at(-1)!;
    expect(x).toBeCloseTo(Number(end.getAttribute("cx")));
    expect(y).toBeCloseTo(Number(end.getAttribute("cy")));
    details();
    expect(screen.getByText("1 reset credit available")).toBeTruthy();
    expect(screen.getByText("Use by Sun 27 Dec, 5am")).toBeTruthy();
    expect(screen.getByRole("img", { name: /^Codex room left\. 43% now\. Out from .* for 36m\. \d+% in 2 weeks\. Reset credit .*\. Reset / })).toBeTruthy();
  });

  it("never draws what is ahead left of Now", () => {
    for (const state of ["quiet", "paid", "signed-out", "staggered"] as const) {
      render(<PacePage data={data(state)} />);
      swap();
      for (const chart of document.querySelectorAll(".room .graph")) {
        const now = Number(chart.querySelector(".now-dot")!.getAttribute("cx"));
        for (const line of chart.querySelectorAll(".ahead")) {
          expect(Math.min(...points(line).map(([x]) => x))).toBeCloseTo(now);
        }
      }
      cleanup();
    }
  });

  it("marks each stretch out in red with its length and start, and the total beside it", () => {
    render(<PacePage data={data("signed-out")} />);
    swap();
    const claude = screen.getByRole("article", { name: "Claude" }), chart = chartOf("Claude", "room");
    expect(claude.querySelector(".identity strong")?.textContent).toBe("Out for 143h 22m over the next 2 weeks");
    const gaps = [...chart.querySelectorAll(".gap")];
    expect(gaps.map(gap => gap.getAttribute("fill"))).toEqual(Array(3).fill("var(--stop)"));
    expect([...chart.querySelectorAll(".callouts text")].map(t => t.textContent)).toEqual([
      "Fri 25 Dec, 7:52pm", "13h 8m out", "Tue 29 Dec, 7:53pm", "85h 7m out", "Tue 5 Jan, 7:53pm", "45h 7m+ out",
    ]);
    expect(points(chart.querySelector(".ahead")).at(-1)![0]).toBeGreaterThan(Number(gaps[0]!.getAttribute("x")));
    expect(screen.getByText("Out · No work possible")).toBeTruthy();
    expect(screen.queryByText("Paid credits · Extra cost")).toBeNull();
  });

  it("says when paid credits take over, in stripes", () => {
    render(<PacePage data={data("paid")} />);
    swap();
    const chart = chartOf("Claude", "room"), { forecast: { paid }, now } = data("paid")!.weeks[0]!, gap = chart.querySelector(".gap")!;
    const middle = Number(chart.querySelector(".now-dot")!.getAttribute("cx"));
    const right = Number(chart.querySelector("path")!.getAttribute("d")!.split("H")[1]);
    const x = (at: number) => middle + (at - now) / (14 * 24 * 3_600_000) * (right - middle);
    expect(Number(gap.getAttribute("x"))).toBeCloseTo(x(paid[0]!.from));
    expect(Number(gap.getAttribute("x")) + Number(gap.getAttribute("width"))).toBeCloseTo(x(paid[0]!.to!));
    expect(gap.getAttribute("fill")).toBe("url(#claude-room-paid)");
    // Each stretch shaded is one said.
    expect(paid.length).toBeGreaterThan(1);
    expect(chart.querySelectorAll(".gap")).toHaveLength(paid.length);
    expect(chart.getAttribute("aria-label")!.match(/On paid credits from/g)).toHaveLength(paid.length);
    expect(document.querySelector(".identity strong")?.textContent).toBe("86h 3m paid, about A$670 over the next 2 weeks");
  });

  it("splits a block where the provider's limit ends paid use, each part with its own label", () => {
    render(<PacePage data={data("limit")} />);
    swap();
    const chart = chartOf("Claude", "room");
    expect([...chart.querySelectorAll(".callouts .length")].map(t => t.textContent)).toEqual([
      "7h 17m paid", "7h 30m paid", "22h 57m out", "17h 52m paid", "20h 41m paid", "9h 46m out",
    ]);
    expect([...chart.querySelectorAll(".callouts .cost")]).toHaveLength(4);
    expect([...chart.querySelectorAll(".gap")].map(gap => gap.getAttribute("fill") === "var(--stop)"))
      .toEqual([false, false, true, false, false, true]);
    expect(document.querySelector(".identity strong")?.textContent).toBe("53h 20m paid, about A$410 · 32h 43m out");
    expect(screen.getByText("Out · No work possible")).toBeTruthy();
    expect(screen.getByText("Paid credits · Extra cost")).toBeTruthy();
  });

  it.each([["top-up", /^Paid credit is empty\. Top up by \w{3} \d+ \w{3}, [\d:]+[ap]m$/, 0], ["top-up-now", /^Paid credit is empty\. Top up to carry on$/, 1]] as const)(
    "says to top up while the paid credit is empty: %s", (state, says, out) => {
      render(<PacePage data={data(state)} />);
      swap();
      expect(document.querySelector(".identity strong")?.textContent).toMatch(says);
      // Only a block under way is out: a top-up can still come before the ones ahead.
      const fills = [...chartOf("Claude", "room").querySelectorAll(".gap")].map(gap => gap.getAttribute("fill"));
      expect(fills.length).toBeGreaterThan(out);
      expect(fills.map(fill => fill === "var(--stop)")).toEqual(fills.map((_, i) => i < out));
    });

  it("never says paid credits are in use while there are none", () => {
    const report = fixture("top-up")!, claude = report.tools[0]!;
    // Another tool's report, just after this one's plans were to run out.
    report.writtenAt = claude.forecast!.paid[0]!.from + 60_000;
    claude.readAt = report.writtenAt - 120_000;
    claude.nextReset = report.writtenAt + 3_600_000;
    const data = snapshot(report, report.writtenAt), menu = render(<Chip data={data} open={vi.fn()} signIn={vi.fn()} />);
    expect(menu.container.textContent).toContain("Top up now");
    menu.unmount();
    render(<PacePage data={data} />);
    swap();
    expect(chartOf("Claude", "room").getAttribute("aria-label")).toMatch(/\. Out now for [\dhm ]+\. On paid/);
    expect(document.querySelector(".identity strong")?.textContent).toBe("Paid credit is empty. Top up to carry on");
  });

  it("gives no time to top up by for a block that a top-up can't pay for", () => {
    const report = fixture("top-up")!, claude = report.tools[0]!, hour = 3_600_000;
    claude.forecast = { ...claude.forecast!, dry: [{ from: clock + hour, to: clock + 3 * hour }], paid: [] };
    render(<PacePage data={snapshot(report, clock)} />);
    swap();
    expect(document.querySelector(".identity strong")?.textContent).toBe("Out for 2h over the next 2 weeks");
  });

  it("keeps drawing past a short limit that stops work with room still left", () => {
    const report = fixture("quiet")!, claude = report.tools[0]!, hour = 3_600_000;
    claude.forecast = { ...claude.forecast!, dry: [{ from: clock + hour, to: clock + 3 * hour }] };
    render(<PacePage data={snapshot(report, clock)} />);
    swap();
    const chart = chartOf("Claude", "room");
    expect(document.querySelector(".identity strong")?.textContent).toBe("Out for 2h over the next 2 weeks");
    expect(chart.querySelector(".end-dot")).toBeTruthy();
    expect(chart.querySelectorAll(".gap")).toHaveLength(1);
  });

  it("says paid credits are in use before it knows a rate, and when only a short limit is out", () => {
    const report = fixture("quiet")!, claude = report.tools[0]!;
    claude.forecast = { dry: [], paid: [{ from: clock, to: clock + 3 * 3_600_000 }], refills: [], credits: [] };
    const title = () => {
      const { container, unmount } = render(<PacePage data={snapshot(report, clock)} />);
      const text = container.querySelector(".identity strong")?.textContent;
      unmount();
      return text;
    };
    // Only the stretch under way is known: nothing is promised about the two weeks.
    expect(title()).toBe("3h paid from now");
    delete claude.day;
    delete claude.dayLevel;
    expect(title()).toBe("3h paid from now");
    claude.forecast = { ...claude.forecast, dry: claude.forecast.paid, paid: [] };
    expect(title()).toBe("Out for 3h from now");
    // With no room back in the two weeks, all of them are known.
    claude.forecast = { ...claude.forecast, dry: [{ from: clock }] };
    expect(title()).toBe("Out for 336h over the next 2 weeks");
    // Out with nothing drawn ahead.
    claude.forecast = { ...claude.forecast, dry: [] };
    claude.roomReturns = clock + 3 * 3_600_000;
    expect(title()).toBe("Out until Thu 8pm");
  });

  it("breaks the line where Burn read nothing, and puts a credit on it between two hours", () => {
    const report = fixture("quiet")!, claude = report.tools[0]!, hour = 3_600_000;
    claude.burn = [1, 1, undefined, undefined, 2, 4].map((pace, i) => ({ at: clock - (6 - i) * hour, pace }));
    report.activity = [{ tool: "claude", action: "credit", account: "work", at: clock - 1.5 * hour }];
    render(<PacePage data={snapshot(report, clock)} />);
    const chart = chartOf("Claude"), runs = [...chart.querySelectorAll(".traces g polyline")].map(points);
    expect(runs.map(run => run.length)).toEqual([2, 3]);
    cleanup();
    claude.room = [60, 50, undefined, undefined, 40, 20].map((left, i) => ({ at: clock - (6 - i) * hour, left }));
    render(<PacePage data={snapshot(report, clock)} />);
    swap();
    const room = chartOf("Claude", "room"), left = [...room.querySelectorAll(".traces g polyline")].map(points);
    expect(left.map(run => run.length)).toEqual([2, 3]);
    const [, y] = room.querySelector("path[transform]")!.getAttribute("transform")!.match(/[\d.]+/g)!.map(Number);
    expect(y).toBeCloseTo((left[1]![0]![1] + left[1]![1]![1]) / 2);
  });

  it("keeps what was read on the hour when Now is that hour", () => {
    const report = fixture("quiet")!, claude = report.tools[0]!, hour = 3_600_000;
    const runs = (...paces: (number | undefined)[]) => {
      claude.burn = paces.map((pace, i) => ({ at: clock - (paces.length - 1 - i) * hour, pace }));
      const { unmount } = render(<PacePage data={snapshot(report, clock)} />);
      const lengths = [...chartOf("Claude").querySelectorAll(".traces g polyline")].map(line => new Set(points(line).map(String)).size);
      unmount();
      return lengths;
    };
    expect(runs(4, undefined)).toEqual([1, 1]);
    expect(runs(4, 2)).toEqual([2]);
    expect(runs(2)).toEqual([1]);
  });

  it("draws no line ahead before it knows a rate, and says what it is waiting for", () => {
    render(<PacePage data={data("learning")} />);
    const claude = screen.getByRole("article", { name: "Claude" });
    expect(claude.querySelector(".graph, .ahead")).toBeNull();
    expect(claude.querySelector(".identity")?.textContent).toBe("ClaudeLearning your burn rate");
    expect(claude.querySelector(".blank")?.textContent).toBe("Waiting for an hour of readings");
    swap();
    details();
    expect(claude.querySelector(".blank")?.textContent).toBe("Waiting for a burn rate");
    expect(claude.querySelectorAll(".learn")).toHaveLength(1);
  });

  it("names the next reset with staggered accounts", () => {
    render(<PacePage data={data("staggered")} />);
    details();
    fireEvent.click(screen.getByRole("button", { name: /Claude accounts/ }));
    expect(screen.getByText(/Next reset Fri 25 Dec 5pm/)).toBeTruthy();
  });

  it("shows the paid target without saying Burn stops at it", () => {
    const { container } = render(<PacePage data={data("paid")} />);
    details();
    expect(screen.getByText("December paid target")).toBeTruthy();
    expect(screen.getByText(/until 31 Dec/)).toBeTruthy();
    expect(container.querySelector(".target")?.textContent).toContain("A$15 left");
    expect(screen.getAllByText("No paid target set")).toHaveLength(2);
    expect(screen.getByText(/paid, about/).textContent).toBe("86h 3m paid, about A$670 over the next 2 weeks");
    expect(container.textContent).not.toMatch(/stop/i);
    cleanup();
    const over = fixture("paid")!;
    over.tools[0]!.target!.balance = -120;
    render(<PacePage data={snapshot(over, clock)} />);
    details();
    expect(document.querySelector(".target")?.textContent).toContain("A$120 over");
  });

  it("shows the paid target before this month's spend is read", () => {
    const { container } = render(<PacePage data={data("staggered")} />);
    details();
    expect(container.querySelector(".target")?.textContent).toBe(
      "December paid targetuntil 31 Dec– of A$300Waiting for this month’s spend");
  });

  it("keeps the target's alert until Claude, whose plan it belongs to, has reported", () => {
    const report = fixture("quiet")!;
    for (const tool of report.tools) tool.target = { ...fixture("quiet")!.tools[0]!.target!, behind: true };
    const alerts = () => document.querySelector(".alerts")?.textContent ?? "";
    render(<Chip data={snapshot(report, clock)} open={vi.fn()} signIn={vi.fn()} />);
    expect(alerts()).toContain("Behind the monthly target");
    cleanup();
    report.tools = report.tools.filter(t => t.tool !== "claude");
    render(<Chip data={snapshot(report, clock)} open={vi.fn()} signIn={vi.fn()} />);
    expect(alerts()).toBe("");
  });

  it("says a target is behind only when it is", () => {
    const { container } = render(<PacePage data={data("attention")} />);
    details();
    expect(container.querySelector(".target")?.textContent).toContain("Behind · until 31 Dec");
    cleanup();
    const quiet = render(<PacePage data={data("quiet")} />);
    details();
    expect(quiet.container.querySelector(".target")?.textContent).not.toContain("Behind");
  });

  it("says what an hour of paid use would cost, or why it can't", () => {
    const report = fixture("quiet")!, claude = report.tools.find(t => t.tool === "claude")!;
    const costs = () => {
      render(<PacePage data={snapshot(report, clock)} />);
      details();
      const rows = screen.getAllByText(/^Paid usage would cost/).map(row => row.textContent!.replace("Paid usage would cost", ""));
      cleanup();
      return rows;
    };
    claude.paidCost = { low: 59.6, high: 90.2 };
    expect(costs()).toEqual(["US$60 to US$90 an hour", "needs more recent work", "not reported"]);
    claude.paidCost = { low: 0.4, high: 3.25 };
    expect(costs()[0]).toBe("US$0.40 to US$3.25 an hour");
    claude.paidCost = { low: 0.4, high: 12.4 };
    expect(costs()[0]).toBe("US$0.40 to US$12 an hour");
    claude.paidCost = { low: 11.6, high: 12.4 };
    expect(costs()[0]).toBe("about US$12 an hour");
    claude.paidCost = { low: 0.002, high: 0.12 };
    expect(costs()[0]).toBe("US$0.01 to US$0.12 an hour");
    Object.assign(claude, { paidCost: undefined, usedElsewhere: true });
    expect(costs()[0]).toBe("unknown, some use isn’t in this Mac’s logs");
  });

  it("puts when room returns in place of the number when nothing is left", () => {
    const current = data("out");
    for (const view of [<Chip data={current} open={vi.fn()} signIn={vi.fn()} />, <PacePage data={current} />]) {
      const { container, unmount } = render(view);
      expect(container.querySelector(".pace")?.textContent).toBe("3h");
      expect(container.querySelector("button.unit")?.getAttribute("aria-label") ?? container.textContent).toMatch(/room returns in 3h|Room back in3h/);
      unmount();
    }
    render(<PacePage data={current} />);
    expect(screen.getByText("Out for 3h")).toBeTruthy();
    swap();
    expect(chartOf("Claude", "room").getAttribute("aria-label")).toContain(". Out now for 3h. ");
    expect(chartOf("Claude", "room").querySelector(".callouts")?.textContent).toBe("Now3h out");
  });

  it("shows the report's rates and levels in both views", () => {
    const report = fixture("quiet")!;
    report.tools.forEach((tool, i) => {
      tool.pace = [1.234, 9.996, 14.25][i]!;
      tool.level = (["idle", "over", "wayOver"] as const)[i];
    });
    const current = snapshot(report, clock);
    const { container, unmount } = render(<Chip data={current} open={vi.fn()} signIn={vi.fn()} />);
    expect([...container.querySelectorAll(".pace")].map(el => el.textContent)).toEqual(["1.23%/h", "10.0%/h", "14.3%/h"]);
    expect([...container.querySelectorAll(".dial")].map(el => el.getAttribute("class"))).toEqual(["dial idle", "dial over", "dial wayOver"]);
    expect([...container.querySelectorAll(".dial")].map(el => el.querySelector("circle") !== null)).toEqual([false, true, true]);
    expect(screen.getByRole("button", { name: /^Antigravity, way over, 14\.3%\/h, just right is 0\.69%\/h, / })).toBeTruthy();
    unmount();
    const page = render(<PacePage data={current} />).container;
    expect([...page.querySelectorAll(".pace")].map(el => el.textContent)).toEqual(["1.23%/h", "10.0%/h", "14.3%/h"]);
    expect([...page.querySelectorAll(".pace")].map(el => el.className.trim())).toEqual(["pace", "pace over", "pace wayOver"]);
  });

  it("reads the report Swift made from invented polls", () => {
    const current = data("quiet")!;
    expect(current.weeks.map(w => w.tool)).toEqual(["claude", "codex", "antigravity"]);
    for (const w of current.weeks) {
      expect(w.left! > 0 && w.left! < 100).toBe(true);
      expect(w.burn.length).toBeGreaterThan(100);
      expect(Math.abs(w.burn.at(-1)!.pace! - w.day!)).toBeLessThan(0.1);
    }
    expect(current.weeks[0]!.credits).toHaveLength(1);
    expect(current.notice).toBeUndefined();
  });

  it("names each tool with an old reading and when it was read, and gives it no number and no forecast", () => {
    const report = fixture("quiet")!;
    report.tools[1]!.readAt = clock - 11 * 60_000;
    const current = snapshot(report, clock);
    expect(current.weeks.map(w => w.left === undefined)).toEqual([false, true, false]);
    expect(current.weeks[1]!.forecast.dry).toEqual([]);
    expect(current.notice).toBe("Codex last read Thu 24 Dec, 4:49pm.");
    report.tools[0]!.readAt = report.tools[1]!.readAt;
    expect(snapshot(report, clock).notice).toBe("Claude and Codex last read Thu 24 Dec, 4:49pm.");
    report.tools[2]!.readAt = report.tools[1]!.readAt;
    expect(snapshot(report, clock).notice).toBe("Last read Thu 24 Dec, 4:49pm.");
  });

  /** A report, and the clock, a minute after `at`. */
  function late(report: Report, at: number) {
    vi.setSystemTime(at + 60_000);
    for (const tool of report.tools) tool.readAt = at;
    return snapshot(report, at + 60_000);
  }

  it("says room returns any minute and a reset is due, not what is left, once their time has passed", () => {
    const report = fixture("out")!;
    const current = late(report, report.tools[0]!.roomReturns!);
    const { container } = render(<PacePage data={current} />);
    expect(container.querySelector(".identity")?.textContent).toBe("ClaudeResets any minute");
    expect(screen.getByText("any minute")).toBeTruthy();
    swap();
    expect(chartOf("Claude", "room").querySelector(".now-dot, .ahead, .gap")).toBeNull();
    details();
    expect(screen.getByRole("article", { name: "Claude" }).textContent).not.toMatch(/Out until|Next reset/);
    fireEvent.click(screen.getByRole("button", { name: /Claude accounts/ }));
    expect(screen.getByRole("dialog").textContent).toContain("UnknownResets any minute");
    cleanup();
    const menu = render(<Chip data={current} open={vi.fn()} signIn={vi.fn()} />);
    expect(menu.container.querySelector("button.unit")?.getAttribute("aria-label"))
      .toEqual(expect.stringMatching(/^Claude, room returns any minute(, just right is .*)?, Resets any minute\. Open Burn$/));
  });

  it("keeps the return of a later limit when the week has reset", () => {
    const report = fixture("out")!, tool = report.tools[0]!;
    tool.nextReset = clock;
    tool.roomReturns = clock + 3 * 3_600_000;
    const { container } = render(<Chip data={late(report, clock)} open={vi.fn()} signIn={vi.fn()} />);
    expect(container.querySelector("button.unit")?.getAttribute("aria-label"))
      .toEqual(expect.stringMatching(/^Claude, room returns in 3h(, just right is .*)?, Out until Thu 8pm\. Open Burn$/));
  });

  it("counts down without rolling", () => {
    vi.stubGlobal("matchMedia", () => Object.assign(new EventTarget(), { matches: false }));
    const animate = vi.fn(() => ({ cancel() {}, finished: Promise.resolve() }));
    Element.prototype.animate = animate as never;
    try {
      const report = fixture("out")!;
      report.tools[0]!.roomReturns = clock + 6 * 60_000;
      for (const View of [Chip, PacePage]) {
        const view = () => <View data={snapshot(report, Date.now())} open={vi.fn()} signIn={vi.fn()} />;
        vi.setSystemTime(clock);
        const { container, rerender, unmount } = render(view());
        expect(container.querySelector(".pace")?.textContent).toBe("6m");
        vi.setSystemTime(clock + 60_000);
        rerender(view());
        expect(container.querySelector(".pace")?.textContent).toBe("5m");
        unmount();
      }
      expect(animate).not.toHaveBeenCalled();
    } finally {
      delete (Element.prototype as { animate?: unknown }).animate;
    }
  });

  it("draws the same chart from the same old report a minute later", () => {
    const lines = (at: number) => {
      const { container, unmount } = render(<PacePage data={snapshot(fixture("stale"), at)} />);
      const points = [...container.querySelectorAll("polyline, polygon, .graph path")]
        .map(el => el.getAttribute("points") ?? el.getAttribute("d"));
      unmount();
      return points;
    };
    expect(lines(clock).length).toBeGreaterThan(0);
    expect(lines(clock + 60_000)).toEqual(lines(clock));
  });

  it("shows no last hour, and no coverage, before a second reading or from an old one", () => {
    const report = fixture("quiet")!;
    report.tools[0]!.covers = 0;
    delete report.tools[0]!.level;
    report.tools[1]!.covers = 0.4;
    report.tools[1]!.readAt = clock - 11 * 60_000;
    const { container } = render(<PacePage data={snapshot(report, clock)} />);
    const first = [...container.querySelectorAll(".stat:first-child")].map(s => s.textContent);
    expect(first.slice(0, 2)).toEqual(["Last hour–", "Last hour–"]);
  });

  it("tells credits not reported from none held, and a target within a unit as on target", () => {
    const report = fixture("quiet")!;
    delete report.tools[0]!.credits;
    report.tools[0]!.target!.balance = -0.6;
    const { container } = render(<PacePage data={snapshot(report, clock)} />);
    details();
    expect(screen.getByText("Reset credits not reported")).toBeTruthy();
    expect(screen.getAllByText("No reset credits")).toHaveLength(2);
    expect(container.querySelector(".target")?.textContent).toContain("on target");
  });

  it("shows every rate beside the just-right one", () => {
    render(<PacePage data={data("quiet")} />);
    const row = screen.getByRole("article", { name: "Antigravity" });
    expect([...row.querySelectorAll(".stat")].map(s => s.textContent))
      .toEqual(["Last hour0.15%/h", "Just right0.69%/h", "24 hours0.40%/h", "7 days0.41%/h"]);
  });

  it("withholds numbers from an old report and from a signed-out tool", () => {
    const old = fixture("stale")!;
    for (const tool of old.tools) tool.paidCost = { low: 60, high: 90 };
    expect(snapshot(old, clock).weeks.map(w => [w.pace, w.level, w.left, w.paidCost])).toEqual(Array(3).fill(Array(4).fill(undefined)));
    // Read before the clock was put back: how old it is can't be told.
    const ahead = fixture("quiet")!;
    ahead.tools[1]!.readAt = clock + 60_000;
    expect(snapshot(ahead, clock).weeks.map(w => w.stale)).toEqual([false, true, false]);
    const report = fixture("quiet")!;
    for (const account of report.tools[1]!.accounts) account.signIn = "signIn";
    const current = snapshot(report, clock);
    expect(current.weeks[1]?.level).toBeUndefined();
    render(<PacePage data={current} />);
    const codex = () => screen.getByRole("article", { name: "Codex" }).querySelector(".identity strong")?.textContent;
    expect(codex()).toBe("Signed out");
    cleanup();
    // A login turned down before its first reading: signing in is what helps, as the menu bar says.
    delete report.tools[1]!.readAt;
    render(<PacePage data={snapshot(report, clock)} />);
    expect(codex()).toBe("Signed out");
  });

  it("shows the report's notices, after its own when the report is old", () => {
    expect(data("attention")!.notice).toBe("Burn can't switch right now.");
    expect(data("quiet")!.notice).toBeUndefined();
    const old = fixture("attention")!;
    old.writtenAt = clock - 11 * 60_000;
    expect(snapshot(old, clock).notice).toBe("Service not answering. Burn can't switch right now.");
  });

  it("opens only one list, restores focus on Escape, and dismisses on outside click", () => {
    render(<PacePage data={data("attention")} />);
    details();
    const claude = screen.getByRole("button", { name: /Claude accounts/ });
    const codex = screen.getByRole("button", { name: /Codex accounts/ });
    expect(claude.getAttribute("aria-label")).toContain("Sign in needed");
    expect(claude.getAttribute("aria-expanded")).toBe("false");
    fireEvent.click(claude);
    expect(screen.getByRole("dialog").textContent).toContain("Switched Claude to personal@example.com");
    fireEvent.click(codex);
    expect(screen.getByRole("dialog").textContent).toContain("acct-c@example.com");
    fireEvent.keyDown(document, { key: "Escape" });
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(document.activeElement).toBe(codex);
    fireEvent.click(claude);
    fireEvent.click(document.body);
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("says which apps still run Codex on the old login, in one quiet line", () => {
    expect(reopenLine(["T3 Code"], [])).toBe("Reopen T3 Code to use the new Codex login");
    expect(reopenLine(["Codex", "T3 Code"], [])).toBe("Reopen Codex and T3 Code to use the new Codex login");
    expect(reopenLine([], ["iTerm"])).toBe("Start Codex again in iTerm to use the new Codex login");
    expect(reopenLine(["Visual Studio Code"], ["Visual Studio Code"]))
      .toBe("Reopen Visual Studio Code and start Codex again in Visual Studio Code to use the new Codex login");
    expect(reopenLine(["A", "B", "C"], [])).toBe("Reopen 3 apps to use the new Codex login");
    expect(reopenLine([], [])).toBeUndefined();
    const report = fixture("quiet")!;
    report.tools[1]!.reopen = ["T3 Code"];
    const current = snapshot(report, clock);
    for (const view of [<Chip data={current} open={vi.fn()} signIn={vi.fn()} />, <PacePage data={current} />]) {
      const { container, unmount } = render(view);
      const lines = container.querySelectorAll(".reopen");
      expect(lines).toHaveLength(1);
      expect(lines[0]?.textContent).toBe("Reopen T3 Code to use the new Codex login");
      unmount();
    }
  });
});

async function mount(search: string, state: State = "attention") {
  vi.resetModules();
  history.replaceState(null, "", "/" + search);
  document.body.innerHTML = '<div id="root"></div>';
  const postMessage = vi.fn();
  window.webkit = { messageHandlers: { burn: { postMessage } } };
  vi.stubGlobal("ResizeObserver", class { observe() {} disconnect() {} });
  await act(async () => { await import("./main"); });
  expect(postMessage).toHaveBeenCalledWith({ ready: true });
  if (state !== "loading") act(() => window.burn.push(fixture(state)));
  return postMessage;
}

// Before any other full window: each mount leaves its listeners behind, and theirs would answer for this one.
it("closes the sign-in window on Escape", async () => {
  const post = await mount("?view=signin");
  fireEvent.keyDown(document, { key: "Escape" });
  expect(post).toHaveBeenLastCalledWith({ close: true });
});

it("opens tools and the target, and routes sign-ins", async () => {
  const post = await mount("?view=compact");
  fireEvent.click(screen.getByRole("button", { name: /^Antigravity, / }));
  expect(post).toHaveBeenLastCalledWith({ open: true });
  expect(screen.getByRole("button", { name: "3 sign-ins Sign in" })).toBeTruthy();
  fireEvent.click(screen.getByText("3 sign-ins"));
  expect(post).toHaveBeenLastCalledWith({ signIn: true });
  fireEvent.click(screen.getByText("Behind the monthly target"));
  expect(post).toHaveBeenLastCalledWith({ open: true });
});

it("moves or zooms the window from its header, but not from a button on it", async () => {
  const post = await mount("");
  fireEvent.mouseDown(screen.getByText("Burn Tracker"), { detail: 1 });
  expect(post).toHaveBeenLastCalledWith({ titleBar: 1 });
  fireEvent.mouseDown(screen.getByText("Burn Tracker"), { detail: 2 });
  expect(post).toHaveBeenLastCalledWith({ titleBar: 2 });
  post.mockClear();
  fireEvent.mouseDown(screen.getByText("Help"), { detail: 1 });
  fireEvent.mouseDown(screen.getByRole("article", { name: "Claude" }), { detail: 1 });
  fireEvent.mouseDown(screen.getByText("Burn Tracker"), { detail: 1, button: 2 });
  expect(post).not.toHaveBeenCalled();
});

it("closes the full window on Escape", async () => {
  const post = await mount("");
  fireEvent.keyDown(document, { key: "Escape" });
  expect(post).toHaveBeenLastCalledWith({ close: true });
});

const button = (name: string) => screen.getByRole("button", { name });
const escape = () => fireEvent.keyDown(document, { key: "Escape" });

it("opens directly on the guide and remembers Escape without closing the window", async () => {
  const post = await mount("?view=full&guide");
  expect(screen.queryByRole("button", { name: "Help" })).toBeNull();
  expect(document.activeElement).toBe(screen.getByText("Are you using your plan too fast?"));
  escape();
  expect(post).toHaveBeenLastCalledWith({ guideSeen: true });
  expect(post).not.toHaveBeenCalledWith({ close: true });
  expect(button("Help")).toBeTruthy();
});

it("keeps the step and focus when the switch point and shortcut change", async () => {
  const post = await mount("?view=full&guide");
  fireEvent.click(button("Next"));
  const title = screen.getByText("Have more than one account?");
  expect(document.activeElement).toBe(title);
  expect(screen.getByText("⌘8")).toBeTruthy();
  button("Back").focus();
  act(() => window.burn.push({ ...fixture("one")!, switchPoint: 97.1, shortcut: undefined }));
  expect(document.activeElement).toBe(button("Back"));
  expect(screen.getByText(/switches at 97.1% so .* The last 2.9%/)).toBeTruthy();
  expect(screen.queryByText("⌘8")).toBeNull();
  fireEvent.click(button("FAQ"));
  expect(screen.getByText(/moves on at 97.1% so .* use the last 2.9%/)).toBeTruthy();
  escape();
  expect(document.activeElement).toBe(button("FAQ"));
  expect(post).not.toHaveBeenCalledWith({ guideSeen: true });
  fireEvent.click(button("Done"));
  expect(post).toHaveBeenLastCalledWith({ guideSeen: true });
  expect(screen.getAllByRole("img")).toHaveLength(1);
});

it("leaves the shortcut and the switch point open until a report confirms them", async () => {
  await mount("?view=full&guide", "loading");
  expect(screen.queryByText("Loading…")).toBeNull();
  fireEvent.click(button("Next"));
  expect(screen.getByText(/switches at 98%, unless you change it, so .* The last 2%/)).toBeTruthy();
  expect(screen.queryByText("⌘8")).toBeNull();
  act(() => window.burn.push(fixture("quiet")));
  expect(screen.getByText("⌘8")).toBeTruthy();
  fireEvent.click(button("Back"));
  expect(document.activeElement).toBe(screen.getByText("Are you using your plan too fast?"));
  fireEvent.click(button("Skip guide"));
});

it("remembers Skip and leaves the guide closed on the next report", async () => {
  const post = await mount("?view=full&guide");
  fireEvent.click(button("Skip guide"));
  expect(post).toHaveBeenLastCalledWith({ guideSeen: true });
  act(() => window.burn.push(fixture("quiet")));
  expect(button("Help")).toBeTruthy();
});

it("returns focus to the opener on the way back through Help", async () => {
  const post = await mount("?view=full");
  fireEvent.click(button("Help"));
  expect(document.activeElement).toBe(screen.getByText("Frequently asked questions"));
  expect(screen.getAllByRole("article")).toHaveLength(10);
  fireEvent.click(button("Quick guide"));
  expect(document.activeElement).toBe(screen.getByText("Are you using your plan too fast?"));
  escape();
  expect(document.activeElement).toBe(button("Quick guide"));
  escape();
  expect(document.activeElement).toBe(button("Help"));
  expect(post).not.toHaveBeenCalledWith({ close: true });
});

it("starts with the account selected in a sign-in alert", async () => {
  const post = await mount("");
  details();
  const trigger = screen.getByRole("button", { name: /Codex accounts/ });
  fireEvent.click(trigger);
  fireEvent.keyDown(document, { key: "Escape" });
  expect(post).not.toHaveBeenCalledWith({ close: true });
  fireEvent.click(trigger);
  fireEvent.click(screen.getByRole("button", { name: "Sign in to Codex for acct-c@example.com" }));
  expect(post).toHaveBeenLastCalledWith({ signIn: true, tool: "codex", id: "acct-c" });
  // Each mount leaves its root behind, so close the list before the next test listens for Escape.
  fireEvent.click(document.body);
});

it("pauses sign-in motion while the native panel is covered and keeps waiting on return", async () => {
  await mount("?view=signin");
  act(() => window.burn.signIn({ current: { provider: "codex" }, phase: "browser", number: 1, total: 1 }));
  const wait = screen.getByText("Finish signing in to Codex in your browser.");
  act(() => window.burn.visible(false));
  expect(wait.closest("[data-hidden]")).toBe(document.documentElement);
  act(() => window.burn.visible(true));
  expect(wait.closest("[data-hidden]")).toBeNull();
  expect(wait.isConnected).toBe(true);
});
