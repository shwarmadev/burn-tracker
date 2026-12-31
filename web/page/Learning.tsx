import type { ReactNode } from "react";

/** Something Burn is still measuring: four small bars that move for a moment with each new `reading`, then rest. */
export function Learning({ reading, children }: { reading?: number; children: ReactNode }) {
  return <span className="learn row"><i key={reading} aria-hidden="true"><u /><u /><u /><u /></i>{children}</span>;
}
