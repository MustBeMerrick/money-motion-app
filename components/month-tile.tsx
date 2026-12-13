import { monthLabel, type IsoMonth } from "@/lib/core/dates";

// January first
const MONTH_EMOJI = ["⛄", "💘", "☘️", "🌧️", "🌸", "☀️", "🎆", "🏖️", "🍎", "🎃", "🦃", "🎄"];

// Tear-off calendar tile: year on the binding strip, month below.
export function MonthTile({ month, className = "" }: { month: IsoMonth; className?: string }) {
  return (
    <div
      className={`min-w-20 shrink-0 overflow-hidden rounded-xl border border-lime/40 text-center shadow-lg shadow-lime/10 ${className}`}
      role="img"
      aria-label={monthLabel(month)}
    >
      <div className="bg-gradient-to-r from-forest to-lime py-0.5 text-sm font-bold tracking-[0.2em] text-bg">
        <span aria-hidden="true">{MONTH_EMOJI[Number(month.slice(5, 7)) - 1]}</span> {month.slice(0, 4)}
      </div>
      <div className="bg-surface px-3 py-1 text-2xl font-extrabold tracking-wide text-accent uppercase lg:text-3xl">
        {monthLabel(month).split(" ")[0]}
      </div>
    </div>
  );
}
