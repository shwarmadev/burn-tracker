import { Loading } from "./Loading";
import { Roll, leaving, useRows } from "./motion";
import { outlook, plural } from "./charts";
import { Dial, levelWords } from "./Dial";
import { rate, wait } from "./format";
import { Icon, Mark } from "./Marks";
import { names, type Snapshot } from "./types";

type Props = { data?: Snapshot; open: () => void; signIn: () => void };

export function Chip({ data, open, signIn }: Props) {
  const ref = useRows();
  if (!data) return <main ref={ref} className="popover"><Loading compact /></main>;
  const notice = data.notice;
  const signIns = data.weeks.flatMap(w => w.accounts).filter(a => a.signIn === "signIn").length;
  const behind = data.weeks.find(w => w.tool === "claude")?.target?.behind;
  return <main ref={ref} className="popover">
    {notice && <button ref={leaving} key={notice} className="notice" onClick={open}>{notice}</button>}
    {!!data.weeks.length && <>
      <div className="unit labels" aria-hidden="true"><span>Tool</span><span>Last hour</span><span>Just right</span><span>This week</span></div>
      {data.weeks.map(w => {
        const returns = wait(w.roomReturns, Date.now());
        const burn = w.pace === undefined ? "…" : rate(w.pace) + "%/h";
        const ideal = w.ideal ? rate(w.ideal) : "–";
        const { text, short, tone } = outlook(w);
        const spoken = [names[w.tool], returns === null ? "room returns any minute" : returns ? "room returns in " + returns
          : w.pace === undefined ? "burn rate unknown" : [w.level && levelWords[w.level], burn].filter(Boolean).join(", "),
          w.ideal && `just right is ${ideal}%/h`, text].filter(Boolean).join(", ");
        return <button ref={leaving} className="unit" key={w.tool} onClick={open}
          aria-label={spoken + ". Open Burn"}>
          <span className="row"><Mark tool={w.tool} size={16} />{names[w.tool]}</span>
          {returns === undefined ? <span className="row"><Dial level={w.level} /><b className="pace"><Roll value={burn} /></b></span>
            : <b className="pace">{returns ?? "soon"}</b>}
          <span><Roll value={ideal} /></span>
          <span key={text} className={tone}>{short ?? text}</span>
        </button>;
      })}
    </>}
    {data.reopen && <p ref={leaving} key={data.reopen} className="reopen">{data.reopen}</p>}
    {(signIns > 0 || behind) && <div ref={leaving} className="alerts">
      {signIns > 0 && <button className="issue row" onClick={signIn}
        aria-label={plural(signIns, "sign-in") + " Sign in"}>
        <span className="diamond" aria-hidden="true">◆</span>{plural(signIns, "sign-in")}
        <small className="push">Sign in</small><Icon name="next" size={13} />
      </button>}
      {behind && <button className="issue row" onClick={open}>
        <Icon name="target" />Behind the monthly target<small className="push">View</small><Icon name="next" size={13} />
      </button>}
    </div>}
  </main>;
}
