import { useEffect, useRef, useState } from "react";
import { Icon, Mark } from "../page/Marks";
import { Email } from "../page/Page";
import { names, type Provider } from "../page/types";
import "./signin.css";

type Account = { provider: Provider; email?: string };
const failures = {
  failed: "Burn couldn’t finish signing in.",
  offline: "Burn’s service is not answering. Check that it’s running and you’re online.",
  busy: "Another sign-in or account change is in progress.",
  expired: "This sign-in link expired. Open a new link to continue.",
  wrongAccount: "That’s a different account. Sign in with the account shown above.",
  wrongCode: "That code didn’t work. Open a new link to try again.",
};
export type SignInView = {
  current: Account; next?: Account; number: number; total: number;
  phase: "starting" | "browser" | "link" | "partial" | "checking" | "done" | keyof typeof failures;
  qr?: string; userCode?: string; message?: string;
};
type Props = { state: SignInView; send: (message: Record<string, true | string>) => void };

function Who({ account }: { account: Account }) {
  return <div>
    {account.email && <Email name={account.email} />}
    <div className="meta row">
      <Mark tool={account.provider} size={14} /><b>{names[account.provider]}</b>·
      <Icon name="mac" size={14} />this Mac
    </div>
  </div>;
}

function Steps({ state, send }: Props) {
  const [waiting, setWaiting] = useState(false);
  const [copied, setCopied] = useState("");
  const input = useRef<HTMLInputElement>(null);
  const partial = state.phase === "partial";
  const claude = state.current.provider === "claude";
  const paste = waiting || partial;
  function opened() {
    if (claude) {
      setWaiting(true);
      input.current?.focus();
    }
  }
  function submit(code: string) {
    if (input.current) input.current.value = "";
    send({ code });
  }
  return <>
    <div className="step"><span className="num">1</span>
      <div className="grow">
        <h3>Open the sign-in page</h3>
        <p>Open on any device or scan with your phone.</p>
        <div className="row">
          <button className={paste ? "" : "primary"} onClick={() => { send({ launch: true }); opened(); }}>
            <Icon name="external" size={14} />Open here
          </button>
          <button onClick={() => { send({ copyLink: true }); setCopied("link"); opened(); }}>
            <Icon name="copy" size={14} /><span key={copied}>{copied === "link" ? "Copied" : "Copy link"}</span>
          </button>
        </div>
      </div>
      {state.qr && <img className="qr" src={state.qr} alt="Scan to open the sign-in page" width="80" height="80" />}
    </div>
    <div className="step"><span className="num">2</span><div className="grow">
      {claude ? <>
        <h3><label htmlFor="code">Paste the code from Claude</label></h3>
        <div className="field"><input ref={input} id="code" type="password" autoComplete="off" spellCheck={false}
          aria-describedby="help" aria-invalid={partial} maxLength={512}
          placeholder={paste ? "Paste the full code here" : "aB3x…#Kq9…"}
          onFocus={() => setWaiting(true)}
          onPaste={event => { event.preventDefault(); submit(event.clipboardData.getData("text/plain")); }}
          onKeyDown={event => { if (event.key === "Enter") submit(event.currentTarget.value); }} />
          {partial && <Icon name="warning" />}
        </div>
        <p id="help" role={partial ? "alert" : undefined}>
          {partial ? "Missing # and the second half. Copy the full code and paste again." : "Copy both parts, including the # between them."}
        </p>
      </> : <>
        <h3>Enter this code on the Codex page</h3>
        <div className="transfer row"><code>{state.userCode}</code>
          <button className="push" aria-label="Copy Codex code" onClick={() => { send({ copyDevice: true }); setCopied("device"); }}>
            <Icon name="copy" size={14} /><span key={copied}>{copied === "device" ? "Copied" : "Copy"}</span>
          </button>
        </div>
        <p>Burn will finish signing in once you approve.</p>
      </>}
    </div></div>
  </>;
}

export function SignIn({ state, send }: Props) {
  const { phase, current, next, number, total } = state;
  const done = phase === "done";
  const link = phase === "link" || phase === "partial";
  const name = names[current.provider];
  const progress = number + " of " + total;
  const primary = useRef<HTMLButtonElement>(null);
  useEffect(() => primary.current?.focus(), [phase]);
  return <main className={"login " + phase} aria-labelledby="title">
    <header className="row"><h1 id="title">{done ? "Signed in" : "Sign in to " + name}</h1>
      <small>{progress}</small>
      <button className="push" onClick={() => send({ close: true })}>{phase === "browser" ? "Cancel" : "Close"} <kbd>Esc</kbd></button>
    </header>
    <div className="content" key={number}>
      {!done && <Who account={current} />}
      {link ? <Steps state={state} send={send} /> : <>
        <div key={phase} className="success" role="status">
          {(phase === "starting" || phase === "browser" || phase === "checking") &&
            <div aria-hidden="true" className={"progress " + phase}><i /><i /><i /></div>}
          {done ? <>
            <Icon name="success" size={37} />
            <h3>Signed in to {name} on this Mac</h3>
            {current.email && <Email name={current.email} />}
          </> : phase === "starting" ? "Getting the sign-in page…"
            : phase === "browser" ? <h3>Finish signing in to Codex in your browser.</h3>
            : phase === "checking" ? "Checking the code…"
            : <><p role="alert">{state.message?.trim() || failures[phase]}</p>
              <button ref={primary} className="primary" onClick={() => send({ retry: true })}>Try again</button></>}
        </div>
        {done && next && <div className="next row">
          <div><small>Next sign-in</small><Who account={next} /></div>
          <button ref={primary} className="primary push" onClick={() => send({ next: true })}>Next<Icon name="arrow" size={14} /></button>
        </div>}
      </>}
    </div>
    <footer className="row"><small>Your active account stays the same.</small>
      {link && (current.provider === "claude"
        ? <button className="paste" onClick={() => send({ paste: true })}><Icon name="clipboard" size={14} />Paste from Clipboard</button>
        : <small className="approval">Waiting for approval</small>)}
      {done && <small>{number} of {total} done</small>}
    </footer>
  </main>;
}
