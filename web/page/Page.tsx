import { useEffect, useId, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { Inspection } from "./Inspection";
import { Guide } from "./Guide";
import { Loading } from "./Loading";
import { Roll, canMove, leaving, useDark, usePanel, useRows } from "./motion";
import { ahead, BurnChart, outlook, plural } from "./charts";
import { RoomChart } from "./RoomChart";
import { activityTime, targetMonth, dayTime, hourly, lasting, money, passed, percent, rate, roughly, startTime, wait, zoneName } from "./format";
import { Icon, Mark } from "./Marks";
import { accountName } from "./parse";
import { averageName, empty, total } from "./reading";
import { names, type Account, type Level, type Snapshot, type Target, type Theme, type Tool, type Week } from "./types";

type SignIn = (tool: Tool, account: Account) => void;

export function Email({ name }: { name: string }) {
  const at = name.indexOf("@");
  return <span className="email" title={name}>{at < 0 ? name : <>{name.slice(0, at)}<span>{name.slice(at)}</span></>}</span>;
}

function changeView(update: () => void) {
  const change = () => {
    const row = document.activeElement?.closest(".graph")?.closest("article");
    flushSync(update);
    row?.querySelector<SVGSVGElement>(".graph")?.focus({ preventScroll: true });
  };
  if (canMove() && document.startViewTransition) document.startViewTransition(change);
  else change();
}

function Controls({ weeks, room, details, dark, keys, swap, more, flip }: {
  weeks: Week[]; room: boolean; details: boolean; dark: boolean; keys: NonNullable<Snapshot["page"]>["keys"];
  swap: () => void; more: () => void; flip: () => void;
}) {
  useEffect(() => {
    function press(e: KeyboardEvent) {
      if (e.metaKey || e.ctrlKey || e.altKey || e.isComposing || e.defaultPrevented) return;
      if (e.target instanceof Element && e.target.closest('input, textarea, select, [contenteditable]:not([contenteditable="false"])')) return;
      const key = e.key.toLowerCase();
      if (!Object.values(keys).includes(key)) return;
      // macOS beeps at a key the page leaves unhandled.
      e.preventDefault();
      if (e.repeat || document.querySelector(".accounts [aria-expanded=true]")) return;
      if (key === keys.chart) swap();
      else if (key === keys.details) more();
      else flip();
    }
    window.addEventListener("keydown", press);
    return () => window.removeEventListener("keydown", press);
  }, [keys, swap, more, flip]);
  const shown = weeks.flatMap(empty);
  return <div className="toolbar row">
    {room ? <>Room left<span>% of all accounts</span>
      {shown.some(s => !s.paid) && <span className="row out"><i className="swatch" />Out · No work possible</span>}
      {shown.some(s => s.paid) && <span className="row paid"><i className="swatch" />Paid credits · Extra cost</span>}</>
      : <>Burn rate<span>24-hour average · %/h</span><span className="row"><i className="band" />Goldilocks zone</span></>}
    <div className="tools push row">
      <button className="row" aria-keyshortcuts={keys.details} onClick={more}><kbd>{keys.details.toUpperCase()}</kbd> {details ? "Rates" : "Details"}</button>
      <button className="row" aria-keyshortcuts={keys.chart} onClick={swap}><kbd>{keys.chart.toUpperCase()}</kbd> {room ? "Burn rate" : "Room left"}</button>
      <button className="row" aria-keyshortcuts={keys.theme} onClick={flip}><kbd>{keys.theme.toUpperCase()}</kbd> {dark ? "Light" : "Dark"}</button>
    </div>
  </div>;
}

function Rates({ w }: { w: Week }) {
  const returns = wait(w.roomReturns, Date.now());
  const hour = { title: "Last hour", pace: w.pace, level: w.level,
    small: w.covers && w.covers < 1 ? `read over ${Math.max(1, Math.round(w.covers * 60))}m` : undefined };
  const items: { title: string; pace?: number; level?: Level; small?: string; text?: string }[] = [
    returns === undefined ? hour : { title: returns ? "Room back in" : "Room back", text: returns ?? "any minute" },
    { title: "Just right", pace: w.ideal || undefined },
    { title: averageName(w), pace: w.day, level: w.dayLevel },
    { title: "7 days", pace: w.week },
  ];
  return <div className="rates">
    {items.map(({ title, small, pace, level, text }, i) => <div className="stat" key={title}>
      <span>{title}{small && <small>{small}</small>}</span>
      <b className={[i === 0 && "pace", text && "words", pace === undefined && !text ? "missing" : (level === "over" || level === "wayOver") && level]
        .filter(Boolean).join(" ")}>
        {text ?? <Roll value={pace === undefined ? "–" : rate(pace)} />}{pace !== undefined && <span>%/h</span>}
      </b>
    </div>)}
  </div>;
}

/** How long work goes on as paid use and how long it stops over the weeks ahead, or that the plans last; else why that isn't known. */
function Outlook({ w }: { w: Week }) {
  const stretches = empty(w), paid = total(stretches, true), out = total(stretches, false), { text, tone } = outlook(w);
  // Before there is a rate, only a stretch under way is known, and when it ends.
  const over = w.forecast.room || stretches.at(-1)?.open ? `over the next ${ahead(w)}` : "from now";
  const next = stretches[0];
  // A block ahead that reaches the monthly limit is out whatever is topped up.
  if (w.needsTopUp && next && (next.paid || next.from <= w.now)) return <strong key="top-up">
    <span className="out">Paid credit is empty.</span><small> {next.from <= w.now ? "Top up to carry on" : `Top up by ${startTime(next.from)}`}</small>
  </strong>;
  // By kind: the totals move a little with every report, which must not fade the line in again.
  if (stretches.length) return <strong key={(paid ? "paid" : "") + (out ? "out" : "")}>
    {paid && `${lasting(paid.minutes)} paid`}{paid?.cost && `, ${roughly(paid.cost, stretches.some(s => s.paid && s.open))}`}
    {paid && out && " · "}{out && <span className="out">{paid ? `${lasting(out.minutes)} out` : `Out for ${lasting(out.minutes)}`}</span>}
    {!(paid && out) && <small> {over}</small>}
  </strong>;
  if (tone === "afloat") return <strong key="lasts"><span className="afloat">Plan lasts</span><small> for the next {ahead(w)}</small></strong>;
  return <strong key={text}><span className={tone}>{text}</span></strong>;
}

function PaidTarget({ target }: { target?: Target }) {
  if (!target) return <span className="missing">No paid target set</span>;
  const { month, end } = targetMonth(target.ends), { currency, spent, balance } = target;
  return <div className="target">
    <div className="row"><b>{month} paid target</b><small className="push">{target.behind && "Behind · "}until {end}</small></div>
    <div className="row amount"><b>{spent === undefined ? "–" : <Roll value={money(spent, currency)} />}</b> of <Roll value={money(target.amount, currency)} />
      {balance === undefined ? <small className="push">Waiting for this month’s spend</small>
        : <span className="push">{Math.abs(balance) < 1 ? <b>on target</b> : <><b><Roll value={money(Math.abs(balance), currency)} /></b>
          {balance < 0 ? " over" : " left"}</>}</span>}
    </div>
  </div>;
}

function Credits({ expiries }: { expiries?: number[] }) {
  const count = expiries?.length, useBy = count ? dayTime(Math.min(...expiries)) : undefined;
  return <div key={`${count}:${useBy}`} className={count ? "row credits available" : "row credits"}>
    {count ? <><b>{plural(count, "reset credit")} available</b><small className="push">Use by {useBy}</small></>
      : expiries ? "No reset credits" : "Reset credits not reported"}
  </div>;
}

function PaidCost({ w: { tool, paidCost, usedElsewhere } }: { w: Week }) {
  return <div className="row credits">Paid usage would cost
    <span className="push">{paidCost ? <b>{hourly(paidCost)}</b>
      : usedElsewhere ? "unknown, some use isn’t in this Mac’s logs"
      : tool === "antigravity" ? "not reported" : "needs more recent work"}</span>
  </div>;
}

function Accounts({ w, signIn }: { w: Week; signIn?: SignIn }) {
  const [open, setOpen] = useState(false);
  const trigger = useRef<HTMLButtonElement>(null);
  const panel = useRef<HTMLDivElement>(null);
  const present = usePanel(open, panel);
  const id = useId();
  const { accounts, lastActivity: event } = w;
  const name = names[w.tool];
  const count = accounts.length;
  const needs = accounts.some(a => a.signIn !== "ok");
  const next = w.due ? "Resets any minute" : w.nextReset ? "Next reset " + dayTime(w.nextReset).replace(",", "") : null;
  useEffect(() => {
    if (!open) return;
    panel.current?.focus({ preventScroll: true });
    const outside = (e: Event) => {
      if (e.target instanceof Node && !panel.current?.contains(e.target) && !trigger.current?.contains(e.target)) setOpen(false);
    };
    // Consume Escape before the document handler closes the native window.
    const escape = (e: KeyboardEvent) => {
      if (e.key !== "Escape") return;
      e.stopPropagation();
      setOpen(false);
      trigger.current?.focus();
    };
    window.addEventListener("keydown", escape, true);
    document.addEventListener("click", outside, true);
    document.addEventListener("focusin", outside);
    return () => {
      window.removeEventListener("keydown", escape, true);
      document.removeEventListener("click", outside, true);
      document.removeEventListener("focusin", outside);
    };
  }, [open]);
  return <div className="accounts">
    <button ref={trigger} className="row" aria-expanded={open} aria-controls={open ? id : undefined} aria-haspopup="dialog"
      aria-label={`${name} accounts, ${count}${next ? ", " + next : ""}${needs ? ", Sign in needed" : ""}`} onClick={() => setOpen(!open)}>
      <b>{accounts.map(accountName).join(" · ")}</b>
      <Icon name="next" />
    </button>
    {present && <div inert={!open} aria-hidden={!open} className="list" role="dialog" id={id} ref={panel} tabIndex={-1} aria-label={name + " accounts"}>
      <h2 className="row"><Mark tool={w.tool} size={17} />{name} accounts{next && <small className="push">{next}</small>}</h2>
      {accounts.map(a => <div key={a.id} className="acct">
        <div><Email name={accountName(a)} />{a.note && <small>{a.note}</small>}</div>
        <span><Roll value={a.left === undefined || passed(a.resets) ? "Unknown" : percent(a.left) + " left"} /></span>
        <span>{passed(a.resets) ? "Resets any minute" : a.resets ? "Resets " + dayTime(a.resets) : "Reset unknown"}</span>
        {a.signIn === "ownApp" && <small>Sign in inside {name}</small>}
        {a.signIn === "signIn" && <button aria-label={`Sign in to ${name} for ${accountName(a)}`} disabled={!signIn} onClick={() => signIn?.(w.tool, a)}>Sign in</button>}
      </div>)}
      {event && <div key={event.at} className="entry row">
        <Icon name={event.action} />
        <span>{event.action === "switch" ? `Switched ${name} to ` : `Used a ${name} reset credit for `}<Email name={event.account} /></span>
        <small className="push">{activityTime(event.at, Date.now())}</small>
      </div>}
    </div>}
  </div>;
}

/** The keys while config.json can't be read. */
const standardKeys = { chart: "c", details: "d", theme: "l" };

/** A setting the window's keys can change until the setting itself does. */
function useSetting<T>(setting: T | undefined) {
  const [state, set] = useState({ setting, value: setting });
  const current = setting === undefined || state.setting === setting ? state : { setting, value: setting };
  if (current !== state) set(current);
  return [current.value, (value: T) => set({ setting: current.setting, value })] as const;
}

export function PacePage({ data, signIn, guide, onSeen, onTheme }: {
  data?: Snapshot; signIn?: SignIn; guide?: boolean; onSeen?: () => void;
  onTheme?: (theme: Theme) => void;
}) {
  const ref = useRows();
  const [chart, setChart] = useSetting(data?.page?.chart);
  const [details, setDetails] = useState(false);
  const [help, setHelp] = useState<"guide" | "faq" | "closed" | undefined>(guide ? "guide" : undefined);
  const [theme = data?.weeks.length ? "mac" : undefined, setTheme] = useSetting(data?.page?.theme);
  const macDark = useDark(), dark = theme === "mac" ? macDark : theme === "dark";
  useEffect(() => { if (theme) onTheme?.(theme); }, [theme, onTheme]);
  const room = chart === "room";
  if (help === "guide" || help === "faq") {
    return <Guide start={help} data={data} close={() => {
      if (help === "guide") onSeen?.();
      setHelp("closed");
    }} />;
  }
  const notice = data?.notice;
  const readAt = data?.weeks.reduce((last, w) => Math.max(last, w.readAt ?? 0), 0);
  return <main ref={ref} className="window">
    <header className="top row">
      <h1>Burn Tracker</h1>
      <div className="row push">
        {!!readAt && <time key={dayTime(readAt)}>Last synced {dayTime(readAt)} · {zoneName()}</time>}
        <button autoFocus={help === "closed"} onClick={() => setHelp("faq")}>Help</button>
      </div>
    </header>
    {(notice || data?.reopen) && <div ref={leaving} className="status row" role="status">
      {notice && <span key={notice}>{notice}</span>}
      {data?.reopen && <span key={data.reopen} className="reopen">{data.reopen}</span>}
    </div>}
    <Inspection>
      {data && data.weeks.length > 0 && <Controls weeks={data.weeks} room={room} details={details} dark={dark} keys={data.page?.keys ?? standardKeys}
        swap={() => changeView(() => setChart(room ? "rate" : "room"))}
        more={() => changeView(() => setDetails(d => !d))}
        flip={() => setTheme(dark ? "light" : "dark")} />}
      {!data ? <Loading /> : <div className="stack">
        {data.weeks.map(w => <article ref={leaving} key={w.tool} className={w.tool} aria-label={names[w.tool]}>
          <div className="details">
            <div className="identity">
              <div className="row">
                <Mark tool={w.tool} size={23} /><h2>{names[w.tool]}</h2>
                {w.accounts.some(a => a.signIn !== "ok") && <b className="fast push">Sign in needed</b>}
              </div>
              <Outlook w={w} />
            </div>
            {details ? <div className="money">
              <Accounts w={w} signIn={signIn} />
              <PaidTarget target={w.target} />
              <Credits expiries={w.credits?.map(c => c.expires)} />
              <PaidCost w={w} />
            </div> : <Rates w={w} />}
          </div>
          {room ? <RoomChart w={w} /> : <BurnChart w={w} />}
        </article>)}
      </div>}
    </Inspection>
  </main>;
}
