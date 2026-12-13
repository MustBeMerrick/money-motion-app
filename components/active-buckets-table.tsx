"use client";

import { useEffect, useMemo, useState } from "react";
import { ArrowUpDown } from "lucide-react";
import type { PiggyBucket } from "@prisma/client";
import {
  bucketCompletionDate,
  bucketDaysLeft,
  bucketProgress,
  bucketRemaining,
  bucketValueOn,
} from "@/lib/core/piggy";
import { shortDateLabel, type IsoDate } from "@/lib/core/dates";
import { Money, Pill, ProgressBar } from "@/components/ui";
import { BucketRateStepper } from "@/components/bucket-rate-stepper";
import { BucketCurrentStepper } from "@/components/bucket-current-stepper";
import { BucketForm } from "@/components/forms";
import { ArchiveButton } from "@/components/archive-button";

// Inf (never completes) first, then Done, then soonest-to-complete to
// furthest-out last.
function daysLeftRank(daysLeft: number | null): number {
  if (daysLeft === null) return 0;
  if (daysLeft === 0) return 1;
  return 2;
}

// order is a persisted, frozen list of bucket ids — clicking Sort recomputes
// it from today's days-left and saves it; it does not silently re-sort as
// buckets change underneath it, so editing a bucket won't reshuffle the rows
// until Sort is pressed again
const SORT_STORAGE_KEY = "mm.piggy.sortOrder";

export function ActiveBucketsTable({ buckets, today }: { buckets: PiggyBucket[]; today: IsoDate }) {
  const [order, setOrder] = useState<string[] | null>(null);

  // localStorage isn't available during server rendering, so restore the
  // last-saved order after hydration
  useEffect(() => {
    const raw = localStorage.getItem(SORT_STORAGE_KEY);
    if (!raw) return;
    try {
      setOrder(JSON.parse(raw));
    } catch {
      // ignore corrupt/old data
    }
  }, []);

  function applySort() {
    const ids = buckets
      .map((b) => ({ id: b.id, daysLeft: bucketDaysLeft(b, today) }))
      .sort((a, b) => {
        const ra = daysLeftRank(a.daysLeft);
        const rb = daysLeftRank(b.daysLeft);
        if (ra !== rb) return ra - rb;
        if (ra === 2) return (a.daysLeft as number) - (b.daysLeft as number);
        return 0;
      })
      .map((x) => x.id);
    localStorage.setItem(SORT_STORAGE_KEY, JSON.stringify(ids));
    setOrder(ids);
  }

  const rows = useMemo(() => {
    let ordered = buckets;
    if (order) {
      const byId = new Map(buckets.map((b) => [b.id, b]));
      const known = order.map((id) => byId.get(id)).filter((b): b is PiggyBucket => b !== undefined);
      const seen = new Set(order);
      // buckets not part of the last saved sort (newly added) tack onto the end
      ordered = [...known, ...buckets.filter((b) => !seen.has(b.id))];
    }
    return ordered.map((b) => ({ bucket: b, daysLeft: bucketDaysLeft(b, today) }));
  }, [buckets, today, order]);

  const totals = useMemo(
    () => ({
      current: buckets.reduce((sum, b) => sum + bucketValueOn(b, today), 0),
      remaining: buckets.reduce((sum, b) => sum + (bucketRemaining(b, today) ?? 0), 0),
      rate: buckets.reduce((sum, b) => sum + b.ratePerDayCents, 0),
    }),
    [buckets, today],
  );

  return (
    <section className="card">
      <h2 className="card-title">
        Active Buckets
        <button
          type="button"
          onClick={applySort}
          className="ml-auto flex items-center gap-1 rounded-md px-2 py-1 text-[11px] font-medium normal-case tracking-normal text-ink-3 transition-colors hover:bg-surface-2 hover:text-ink"
        >
          <ArrowUpDown size={12} />
          Sort by days left
        </button>
      </h2>
      {/* phone: nine columns can't fit, so each bucket becomes a card with
          the same numbers stacked — name/status, value, rate, progress */}
      <div className="flex flex-col gap-3 folded-wide:grid folded-wide:grid-cols-2 duo-tall:grid duo-tall:grid-cols-2 duo-wide:grid duo-wide:grid-cols-3 lg:hidden">
        {rows.map(({ bucket: b, daysLeft }) => {
          const completes = bucketCompletionDate(b, today);
          const progress = bucketProgress(b, today);
          const remaining = bucketRemaining(b, today);
          return (
            <div key={b.id} className="rounded-xl border border-line bg-bg/40 p-3">
              <div className="flex items-start justify-between gap-2">
                <span className="font-medium">{b.name}</span>
                <span className="shrink-0 text-sm text-ink-2">
                  {daysLeft === 0 ? (
                    <Pill tone="pos">Done</Pill>
                  ) : daysLeft === null ? (
                    <Pill tone="muted">perpetual</Pill>
                  ) : (
                    `${daysLeft}d left`
                  )}
                </span>
              </div>

              <div className="mt-2 flex flex-wrap items-center justify-between gap-3">
                <BucketCurrentStepper bucketId={b.id} cents={bucketValueOn(b, today)} />
                <span className="text-xs text-ink-3">
                  <BucketRateStepper bucketId={b.id} cents={b.ratePerDayCents} /> /day
                </span>
              </div>

              {progress !== null && (
                <div className="mt-3 flex items-center gap-2">
                  <ProgressBar fraction={progress} className="flex-1" />
                  <span className="w-9 text-right text-xs text-ink-2 tabular-nums">
                    {Math.round(progress * 100)}%
                  </span>
                </div>
              )}

              <div className="mt-3 flex items-center justify-between gap-2 border-t border-line pt-2 text-[11px] text-ink-3">
                <span>
                  {completes && daysLeft !== 0 && `Ends ${shortDateLabel(completes, today)}`}
                  {remaining !== null && (
                    <>
                      {completes && daysLeft !== 0 && " · "}
                      <Money cents={Math.abs(remaining)} tone="plain" className="text-[11px]" /> to go
                    </>
                  )}
                </span>
                <span className="flex shrink-0 items-center gap-1">
                  <BucketForm initial={b} />
                  <ArchiveButton id={b.id} archived={false} />
                </span>
              </div>
            </div>
          );
        })}
        {rows.length === 0 ? (
          <p className="text-center text-xs text-ink-3 folded-wide:col-span-2 duo-tall:col-span-2 duo-wide:col-span-3">No buckets yet — add one to start dripping</p>
        ) : (
          <div className="flex items-center justify-between gap-3 rounded-xl border border-line px-3 py-2 text-sm font-semibold folded-wide:col-span-2 duo-tall:col-span-2 duo-wide:col-span-3">
            <span>Total</span>
            <span className="flex items-center gap-3">
              <Money cents={totals.current} className="text-sm" />
              <span className="text-xs font-normal text-ink-3">
                <Money cents={totals.rate} signed className="text-xs" /> /day
              </span>
            </span>
          </div>
        )}
      </div>

      <table className="table-base hidden lg:table [&_td]:py-1">
        <thead>
          <tr>
            <th>Bucket</th>
            <th className="text-right pr-[39px]">Value</th>
            <th className="text-right">Remain</th>
            <th className="text-right pr-[39px]">Rate/Day</th>
            <th className="text-right">Days Left</th>
            <th className="text-right">Completes</th>
            <th className="w-36 pl-5">Progress</th>
            <th className="w-28 text-right">Actions</th>
          </tr>
        </thead>
        <tbody>
          {rows.map(({ bucket: b, daysLeft }) => {
            const completes = bucketCompletionDate(b, today);
            const progress = bucketProgress(b, today);
            const remaining = bucketRemaining(b, today);
            return (
              <tr key={b.id}>
                <td className="font-medium">{b.name}</td>
                <td className="text-right">
                  <BucketCurrentStepper bucketId={b.id} cents={bucketValueOn(b, today)} />
                </td>
                <td className="text-right">
                  {remaining === null ? (
                    <span className="text-ink-3">—</span>
                  ) : (
                    <Money cents={remaining} tone="plain" className="text-xs" />
                  )}
                </td>
                <td className="text-right">
                  <BucketRateStepper bucketId={b.id} cents={b.ratePerDayCents} />
                </td>
                <td className="text-right text-ink-2">
                  {daysLeft === 0 ? <Pill tone="pos">Done</Pill> : (daysLeft ?? "∞")}
                </td>
                <td className="text-right text-xs text-ink-3">
                  {completes && daysLeft !== 0 ? shortDateLabel(completes, today) : "—"}
                </td>
                <td className="pl-5">
                  {progress === null ? (
                    <Pill tone="muted">perpetual</Pill>
                  ) : (
                    <div className="flex items-center gap-2">
                      <ProgressBar fraction={progress} className="flex-1" />
                      <span className="w-9 text-right text-xs text-ink-2 tabular-nums">
                        {Math.round(progress * 100)}%
                      </span>
                    </div>
                  )}
                </td>
                <td>
                  <span className="flex items-center justify-end gap-1">
                    <BucketForm initial={b} />
                    <ArchiveButton id={b.id} archived={false} />
                  </span>
                </td>
              </tr>
            );
          })}
          {rows.length === 0 && (
            <tr>
              <td colSpan={8} className="text-center text-xs text-ink-3">
                No buckets yet — add one to start dripping
              </td>
            </tr>
          )}
        </tbody>
        {rows.length > 0 && (
          <tfoot>
            <tr className="border-t border-line font-semibold">
              <td>Total</td>
              <td className="text-right pr-[39px]">
                <Money cents={totals.current} className="text-sm" />
              </td>
              <td className="text-right">
                <Money cents={totals.remaining} tone="plain" className="text-xs" />
              </td>
              <td className="text-right pr-[39px]">
                <Money cents={totals.rate} signed className="text-xs" />
              </td>
              <td colSpan={4} />
            </tr>
          </tfoot>
        )}
      </table>
    </section>
  );
}
