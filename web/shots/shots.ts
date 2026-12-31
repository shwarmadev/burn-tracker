// npm run build && npm run shots. Render only the bundled page, with fixture pushes and no network, in the engine the
// app draws it with. Playwright 1.59 holds the WebKit of macOS 26.4: newer ones, and Chrome, hide layout faults that
// Macs in use still show. Once: npx playwright-core install webkit.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { webkit } from "playwright-core";
import { clock, fixture, states } from "../samples/fixture.ts";

const out = process.env.SHOTS_OUT ?? fileURLToPath(new URL("./out", import.meta.url));
mkdirSync(out, { recursive: true });
const browser = await webkit.launch();
const html = new URL("../dist/index.html", import.meta.url);
const cards: string[] = [];
const errors: string[] = [];
try {
  for (const [width, height] of [[360, 900], [1100, 700], [1280, 800], [1440, 860], [1728, 1050]] as const) {
    const compact = width === 360;
    // Empty reports use the device zone. Keep it deterministic in the gallery too.
    const page = await browser.newPage({ timezoneId: "Australia/Melbourne", viewport: { width, height }, deviceScaleFactor: 1 });
    page.on("pageerror", error => errors.push(error.message));
    await page.route(/^https?:/, route => route.abort());
    await page.clock.setFixedTime(clock);
    // The app's part of a theme: the window takes the look the page asks for, or the Mac's own.
    let mac: "light" | "dark" = "light";
    await page.exposeFunction("look", (theme: "mac" | "light" | "dark") => page.emulateMedia({ colorScheme: theme === "mac" ? mac : theme }));
    await page.addInitScript(() => {
      const postMessage = (m: { theme?: string }) => { if (m.theme) (window as unknown as { look: (theme: string) => void }).look(m.theme); };
      Object.defineProperty(window, "webkit", { value: { messageHandlers: { burn: { postMessage } } } });
    });
    async function wears(name: string, theme: "light" | "dark") {
      await page.waitForFunction(([dark, label]) => matchMedia("(prefers-color-scheme: dark)").matches === dark &&
        document.querySelector(".tools button:last-child")!.textContent!.endsWith(label), [theme === "dark", theme === "dark" ? "Light" : "Dark"] as const,
      { timeout: 5000 }).catch(() => errors.push(`${name} is not ${theme}, or its button is wrong`));
    }
    async function capture(name: string) {
      const path = join(out, name + ".png");
      if (compact) await page.locator("body").screenshot({ path });
      else await page.screenshot({ path });
      cards.push(`<figure id="${name}"><figcaption>${name}</figcaption>` +
        `<img src="${name}.png" width="${width}" alt="${name}"></figure>`);
    }
    function positions() {
      // A room chart with callouts is taller, so of a chart only the column must hold.
      return page.locator("article, .identity, article > section").evaluateAll(nodes => JSON.stringify(nodes.map(n => {
        const { left, width, top, bottom } = n.getBoundingClientRect();
        return n.matches("section") ? [left, width] : [left, width, top, bottom];
      })));
    }
    async function check(name: string) {
      await page.evaluate(() => new Promise<void>(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve()))));
      // The placeholder's drawing stretches. Only a real chart is drawn at its size.
      await page.waitForFunction(() => [...document.querySelectorAll<SVGSVGElement>(".graph[role=img]")].every(chart =>
        Math.abs(chart.viewBox.baseVal.width - chart.getBoundingClientRect().width) < 1 &&
        Math.abs(chart.viewBox.baseVal.height - chart.getBoundingClientRect().height) < 1), undefined, { timeout: 5000 });
      const overflow = await page.evaluate(() => {
        if (document.documentElement.scrollWidth > innerWidth || document.documentElement.scrollHeight > innerHeight) return "page";
        for (const node of document.querySelectorAll(".top, .toolbar, .identity, .stat, .amount, .credits, .accounts button, .list")) {
          if (node.scrollWidth > node.clientWidth + 1) return node.className;
        }
        for (const node of document.querySelectorAll(".identity, .rates")) {
          if (node.scrollHeight > node.clientHeight + 1) return node.className + " (cut off)";
        }
        for (const fast of document.querySelectorAll(".stat :is(.over,.wayOver)")) {
          if (getComputedStyle(fast).color === getComputedStyle(document.querySelector("main")!).color) return "a fast rate without its colour";
        }
        for (const row of document.querySelectorAll(".unit")) {
          const cells = [...row.children].map(cell => {
            const range = document.createRange();
            range.selectNodeContents(cell);
            return range.getBoundingClientRect();
          });
          if (cells.some((cell, i) => i > 0 && cell.left < cells[i - 1]!.right)) return "into the next drop-down column";
        }
        for (const detail of document.querySelectorAll(".details")) {
          const frame = detail.closest("article")!.getBoundingClientRect(), box = detail.getBoundingClientRect();
          if (box.top < frame.top || box.bottom > frame.bottom) return "details outside row";
          for (const child of detail.querySelectorAll(".money > *")) {
            const rect = child.getBoundingClientRect();
            if (rect.top < box.top - 1 || rect.bottom > box.bottom + 1) return "details cut off";
          }
        }
        for (const graph of document.querySelectorAll(".graph")) {
          const frame = graph.getBoundingClientRect();
          const section = graph.closest("section")!;
          if (frame.bottom > section.getBoundingClientRect().bottom + 1) return "chart out of its row";
          const texts = [...graph.querySelectorAll("text")].filter(t => getComputedStyle(t).visibility !== "hidden"), labels = texts.map(t => t.getBoundingClientRect());
          // Callouts stand over the chart, inside its row.
          const over = section.getBoundingClientRect();
          const outside = labels.some((a, i) => texts[i]!.closest(".callouts") && (a.top < over.top || a.left < over.left || a.right > over.right));
          if (outside) return "a callout out of its row";
          const cut = labels.findIndex((a, i) => a.left < frame.left || a.right > frame.right || !texts[i]!.closest(".callouts") && a.top < frame.top || a.bottom > frame.bottom);
          if (cut >= 0) return "chart label " + texts[cut]!.textContent;
          const ends = [...graph.querySelectorAll("circle")].map(el => el.getBoundingClientRect());
          for (const [i, a] of labels.entries()) {
            const overlaps = (b: DOMRect) => a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom;
            if (labels.slice(i + 1).some(overlaps) || ends.some(overlaps)) return "overlap at " + texts[i]!.textContent;
          }
        }
      });
      if (overflow) errors.push(name + " overflows " + overflow);
      await capture(name);
    }
    for (const colorScheme of ["light", "dark"] as const) {
      mac = colorScheme;
      if (width === 1280 || width === 1440) {
        await page.emulateMedia({ colorScheme, reducedMotion: "no-preference" });
        await page.goto(html.href + "?view=full&guide");
        await page.getByRole("button", { name: "Next" }).waitFor();
        await page.evaluate(report => window.burn.push(report), fixture("quiet"));
        for (const [view, action] of [
          ["step-1", ""], ["step-2", "Next"], ["faq", "FAQ"], ["with-help", "Back to Burn Tracker"],
        ]) {
          if (action) await page.getByRole("button", { name: action }).click();
          await page.mouse.move(0, 0);
          await page.evaluate(async () => {
            await new Promise(resolve => requestAnimationFrame(resolve));
            await Promise.allSettled(document.getAnimations().map(a => a.finished));
          });
          const name = `${width}-${colorScheme}-${view}`;
          if (await page.locator("main, header").evaluateAll(elements =>
            elements.some(el => el.scrollHeight > el.clientHeight || el.scrollWidth > el.clientWidth))) {
            errors.push(name + " overflows");
          }
          await capture(name);
        }
      }
      // Settled frames: each state on a fresh page with motion off, so no state shows through the next.
      const views = compact ? states : [...states, "popover", "equal"] as const;
      for (const state of views) {
        await page.emulateMedia({ colorScheme, reducedMotion: "reduce" });
        await page.goto(html.href + (compact ? "?view=compact" : ""));
        await page.locator("main").waitFor({ timeout: 5000 });
        if (state === "loading") await page.locator(".skeleton").waitFor();
        else {
          const report = fixture(state === "popover" ? "attention" : state === "equal" ? "quiet" : state);
          if (report && state === "equal") {
            report.tools = report.tools.slice(0, 2);
            for (const [i, tool] of report.tools.entries()) {
              const line = [{ at: clock, left: tool.left }, { at: clock + 14 * 86400000, left: i * 100 }];
              tool.forecast = { dry: [], paid: [], credits: [], refills: [], room: line, idealRoom: line };
            }
          }
          await page.evaluate(report => window.burn.push(report), report);
        }
        if (state === "popover") {
          await page.keyboard.press("d");
          const row = page.getByRole("button", { name: /Claude accounts/ });
          const place = () => row.locator("b").first().evaluate(b => { const r = b.getBoundingClientRect(); return [r.left, r.top, r.width].join(); });
          await row.hover();
          const before = await place();
          await page.mouse.down();
          await row.evaluate(el => el.getAnimations().forEach(a => a.finish()));
          if (await place() !== before) errors.push(`${width}-${colorScheme} accounts row moves when pressed`);
          await page.mouse.up();
        }
        const name = `${width}-${colorScheme}-${state}`;
        await check(name);
        if (compact || state === "loading" || state === "waiting" || state === "empty") continue;
        if (state === "popover") {
          await page.keyboard.press("Escape");
          await page.keyboard.press("c");
          await page.getByRole("button", { name: /Claude accounts/ }).click();
          await check(name + "-room");
          continue;
        }
        const before = await positions();
        const keys = page.locator(".tools button"), count = await page.locator("article").count();
        let room = await page.locator("article .room").count() > 0, details = false;
        for (const control of [1, 0, 1]) {
          const key = await keys.nth(control).getAttribute("aria-keyshortcuts");
          await page.keyboard.press(key!);
          if (control) room = !room;
          else details = !details;
          const view = name + (room ? "-room" : "-rate") + (details ? "-details" : "");
          await check(view);
          if (await page.locator(room ? "article .room" : "article .burn").count() !== count ||
              await page.locator(details ? ".money" : ".rates").count() !== count) errors.push(view + " did not switch");
          if (await positions() !== before) errors.push(view + " moved on " + key);
          if (await page.evaluate(() => document.getAnimations().length)) errors.push(view + " moved with reduced motion");
          const over = page.locator(".callouts").first();
          if (await over.count()) {
            // The outline of a chart the keyboard is on must not cut off what stands over the chart.
            const box = (await over.boundingBox())!, clip = { ...box, height: Math.min(box.height, 30) };
            const plain = await page.screenshot({ clip });
            await over.evaluate(el => el.closest<SVGSVGElement>(".graph")!.focus());
            if (!plain.equals(await page.screenshot({ clip }))) errors.push(view + " loses its callouts to the keyboard's outline");
            await page.evaluate(() => (document.activeElement as SVGElement).blur());
          }
        }
        // `one` is set to light, whatever the Mac is.
        const from = state === "one" ? "light" : colorScheme, to = from === "dark" ? "light" : "dark";
        const paper = () => page.evaluate(() => getComputedStyle(document.querySelector(".window")!).backgroundColor);
        const first = await paper(), swap = keys.nth(2);
        await wears(name, from);
        await page.keyboard.press((await swap.getAttribute("aria-keyshortcuts"))!);
        await wears(name + " after its key", to);
        if (await paper() === first) errors.push(name + " kept its colours");
        await swap.click();
        await wears(name + " after its button", from);
        if (await paper() !== first) errors.push(name + " did not get its colours back");
      }
    }
    await page.close();
  }
} finally {
  await browser.close();
}
if (errors.length) throw new Error(errors.join("\n"));
writeFileSync(join(out, "index.html"), `<!doctype html><html lang="en"><meta charset="utf-8"><title>Burn Tracker screens</title>
<style>body{background:#e8e5df;color:#242321;font:14px system-ui;margin:24px}main{display:flex;flex-wrap:wrap;gap:24px}img{display:block;max-width:100%;border-radius:12px}figure{margin:0}figcaption{margin-bottom:8px}</style>
<h1>Burn Tracker</h1><main>${cards.join("")}</main></html>`);
console.log(`${cards.length} screenshots in ${out}`);
