import { useLayoutEffect, useRef, useState } from "react";
import { questions, switching } from "./faq";
import { Mark } from "./Marks";
import type { Snapshot } from "./types";

/** The menu bar's three looks (MenuNumbers.swift), with what each one means. */
const examples = [
  ["claude", "green", "0.6%/h", "ideal", "About right", "Should last until the reset"],
  ["codex", "red", "0.8%/h!", "out", "Too fast", "May run out early"],
  ["antigravity", "grey", "0.2%/h", undefined, "Slow", "Some may go unused"],
] as const;

function Paces() {
  return <div className="examples">
    {examples.map(([tool, colour, rate, tone, title, meaning]) => <div key={tool}>
      <span className="row"><Mark tool={tool} size={30} /><span className={"look " + colour}>{rate}</span></span>
      <b className={tone}>{title}</b>{meaning}
    </div>)}
  </div>;
}

function Switching({ left }: { left: number }) {
  return <div className="switching">
    <div className="row"><strong>Codex accounts</strong><span className="push">Plan left</span></div>
    <div className="example">
      oak@example.com<span><i className="fast" style={{ width: left + "%" }} /></span>
      <b>{left}% left</b><b>Nearly out</b>
    </div>
    <div className="example">
      elm@example.com<span><i className="ideal" style={{ width: "86%" }} /></span>
      <b>86% left</b><b className="ideal">Now in use</b>
    </div>
  </div>;
}

export function Guide({ start, data, close }: { start: "guide" | "faq"; data?: Snapshot; close: () => void }) {
  const [view, show] = useState(start);
  const [step, setStep] = useState(1);
  const heading = useRef<HTMLHeadingElement>(null);
  const opener = useRef<HTMLButtonElement>(null);
  const returning = useRef(false);
  const { at, left } = switching(data?.switchPoint);

  useLayoutEffect(() => {
    (returning.current ? opener : heading).current?.focus();
    returning.current = false;
  }, [view, step]);

  useLayoutEffect(() => {
    function escape(event: KeyboardEvent) {
      if (event.key !== "Escape") return;
      event.stopPropagation();
      if (view === start) return close();
      returning.current = true;
      show(start);
    }
    window.addEventListener("keydown", escape, true);
    return () => window.removeEventListener("keydown", escape, true);
  }, [view, start, close]);

  return <main className="window help">
    <header className="row">
      <strong>Burn Tracker</strong>
      {view === "faq" ? <div className="row push">
        <button ref={opener} onClick={() => show("guide")}>Quick guide</button>
        <button onClick={close}>Back to Burn Tracker</button>
      </div> : <span className="push">Quick guide</span>}
    </header>
    {view === "faq" ? <section className="faq">
      <h1 ref={heading} tabIndex={-1}>Frequently asked questions</h1>
      <div className="questions">
        {questions(data?.switchPoint).map(([question, answer]) => <article key={question}>
          <h2>{question}</h2><p>{answer}</p>
        </article>)}
      </div>
    </section> : <section className="sheet">
      <div className="book" key={step}>
        <div className="row">
          {step} of 2
          {step === 1 ? <button className="push" onClick={close}>Skip guide</button> :
            <span className="push">{data?.shortcut ? <>Open or hide Burn with <kbd>{data.shortcut.label}</kbd></>
              : <>Ask your agent for a shortcut, like <kbd>⇧⌘B</kbd></>}</span>}
        </div>
        <h1 ref={heading} tabIndex={-1}>
          {step === 1 ? "Are you using your plan too fast?" : "Have more than one account?"}
        </h1>
        {step === 1 ? <>
          <p>Your AI plan gives you a set amount to use each week, then resets. Burn Tracker shows how fast you’re using it,
            so you don’t run out early or let some go to waste.</p>
          <p>The number in your menu bar is how much of the week’s plan you used in the last hour:</p>
          <div className="illustration"><Paces /></div>
          <p className="note">This window shows what happens if you keep going like the last 24 hours. <b className="out">Out
            for 23h</b> means you’d spend 23 hours with nothing left to use.</p>
        </> : <>
          <p>When one account is nearly used up, Burn Tracker can move you to the next one, so your work doesn’t stop.
            It only does this if you allow it.</p>
          <div className="illustration"><Switching left={left} /></div>
          <p className="note">It switches at {at} so you don’t hit the limit mid-task. The last {left}% isn’t wasted: Burn
            Tracker uses it once every account is that low.</p>
          <p className="note">To turn this on, tell your agent: <b>“Let Burn Tracker switch my accounts.”</b> Reset credits
            and paid usage are separate, and stay off until you allow them too.</p>
        </>}
        <nav className="row">
          <button ref={opener} onClick={() => show("faq")}>FAQ</button>
          {step === 2 && <button onClick={() => setStep(1)}>Back</button>}
          <button className="primary" onClick={step === 1 ? () => setStep(2) : close}>
            {step === 1 ? "Next" : "Done"}
          </button>
        </nav>
      </div>
    </section>}
  </main>;
}
