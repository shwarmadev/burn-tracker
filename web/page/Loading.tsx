import { useEffect, useState } from "react";

function Placeholder({ compact }: { compact: boolean }) {
  if (compact) return <div className="unit"><i /><i /><i /><i /></div>;
  return <article>
    <div className="details">
      <div className="identity"><i /><i /></div>
      <div className="rates">
        {[0, 1, 2, 3].map(i => <div className="stat" key={i}><i /><i /></div>)}
      </div>
    </div>
    <section>
      <div className="slot"><svg className="graph" viewBox="0 0 440 190" preserveAspectRatio="none">
        {[9, 165].map(y => <path key={y} d={`M38 ${y}H428`} stroke="var(--rule)" />)}
        <path d="M38 118L80 96L122 89L164 105L206 126L248 132L290 117L332 94L374 86L400 97L428 109" stroke="var(--bar)" strokeWidth="3" fill="none" />
      </svg></div>
    </section>
  </article>;
}

export function Loading({ compact = false }: { compact?: boolean }) {
  const [visible, show] = useState(false);
  useEffect(() => {
    const timer = setTimeout(() => show(true), 150);
    return () => clearTimeout(timer);
  }, []);
  return <>
    <span className="sr" role="status">Loading…</span>
    {visible && <div className={compact ? "skeleton" : "stack skeleton"} aria-hidden="true">
      {compact && <div className="unit labels"><i /><i /><i /><i /></div>}
      {[0, 1, 2].map(index => <Placeholder key={index} compact={compact} />)}
    </div>}
  </>;
}
