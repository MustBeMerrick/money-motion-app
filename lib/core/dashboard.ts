// Turns stored rows into the numbers the app shows: live balances, each bill's
// charges for a month, the month plan, and what's left in Checking before
// payday. Pure, so the website (lib/data.ts, rows from Prisma) and the iPhone
// app (native-entry.ts, rows from its own SQLite) can't compute them differently.

import { checkingHorizonPayDate, monthOf, nextPayDate, type IsoDate, type IsoMonth } from "./dates";
import {
  billDueDatesInMonth,
  chargesDueBefore,
  monthSnapshot,
  type AccountKind,
  type BillRecurrence,
  type ExtraIncomeInput,
  type MonthSnapshot,
  type OccurrenceStatus,
  type PlanInput,
} from "./month";
import type { BucketLike } from "./piggy";

export interface AccountRow {
  id: string;
  type: AccountKind;
  color: string | null;
  active: boolean;
  startingBalanceCents: number;
}

export interface LedgerRow {
  type: "EXPENSE" | "INCOME" | "TRANSFER";
  amountCents: number;
  reimbursement: boolean;
  accountId: string;
  toAccountId: string | null;
}

// `occurrences` are the stored rows, which exist only for charges that have
// been ticked. They may span any number of months.
export interface BillRow extends BillRecurrence {
  id: string;
  name: string;
  amountCents: number;
  shared: boolean;
  reimburseCents: number;
  dueDay: number;
  color: string | null;
  occurrences: OccurrenceStatus[];
}

export type WithBalance<A> = A & { balanceCents: number };

export type WithStatus<B> = Omit<B, "occurrences"> & {
  // one entry per charge this month, in date order
  occurrences: OccurrenceStatus[];
  // rolled up across occurrences: hit only when every charge has landed
  hit: boolean;
  paid: boolean;
};

// The live balance for every account: startingBalanceCents (the value the
// Accounts page's "Starting Balance" field edits) plus the net of every
// Transaction touching it since. A Transaction never mutates Account rows
// directly, so a drifted balance is fixed by correcting startingBalanceCents,
// not by patching a stored running total.
export function withBalances<A extends Pick<AccountRow, "id" | "startingBalanceCents">>(
  accounts: A[],
  transactions: LedgerRow[],
): WithBalance<A>[] {
  const deltas = new Map<string, number>();
  const add = (id: string, delta: number) => deltas.set(id, (deltas.get(id) ?? 0) + delta);
  for (const t of transactions) {
    const delta =
      t.type === "EXPENSE" ? (t.reimbursement ? t.amountCents : -t.amountCents)
      : t.type === "INCOME" ? t.amountCents
      : -t.amountCents; // TRANSFER: out of accountId, into toAccountId
    add(t.accountId, delta);
    if (t.type === "TRANSFER" && t.toAccountId) add(t.toAccountId, t.amountCents);
  }
  return accounts.map((a) => ({ ...a, balanceCents: a.startingBalanceCents + (deltas.get(a.id) ?? 0) }));
}

// Occurrence rows only exist once ticked, so start from the dates each bill is
// due and fold any stored status onto them.
export function billsInMonth<B extends BillRecurrence & { dueDay: number; occurrences: OccurrenceStatus[] }>(
  bills: B[],
  month: IsoMonth,
): WithStatus<B>[] {
  return bills.map(({ occurrences: stored, ...bill }) => {
    const byDate = new Map(stored.map((o) => [o.date, o]));
    const occurrences: OccurrenceStatus[] = billDueDatesInMonth(bill, month).map((date) => ({
      date,
      hit: byDate.get(date)?.hit ?? false,
      paid: byDate.get(date)?.paid ?? false,
    }));
    return {
      ...bill,
      occurrences,
      // a weekly bill counts as hit only once every charge has landed
      hit: occurrences.length > 0 && occurrences.every((o) => o.hit),
      paid: occurrences.length > 0 && occurrences.every((o) => o.paid),
    };
  });
}

// A month nobody has opened yet starts from the last one's amounts, with
// neither paycheck received.
export function startingPlan(
  month: IsoMonth,
  previous: Pick<PlanInput, "salaryMidCents" | "salaryEndCents" | "savingsCents"> | null | undefined,
): PlanInput & { month: IsoMonth } {
  return {
    month,
    salaryMidCents: previous?.salaryMidCents ?? 0,
    salaryMidReceived: false,
    salaryEndCents: previous?.salaryEndCents ?? 0,
    salaryEndReceived: false,
    savingsCents: previous?.savingsCents ?? 0,
  };
}

export function buildDashboard<
  A extends AccountRow,
  P extends PlanInput,
  B extends BillRow,
  E extends ExtraIncomeInput,
  K extends BucketLike,
>(input: {
  today: IsoDate;
  accounts: A[];
  transactions: LedgerRow[];
  plan: P;
  // active bills, unarchived buckets
  bills: B[];
  extras: E[];
  buckets: K[];
}): {
  today: IsoDate;
  month: IsoMonth;
  accounts: WithBalance<A>[];
  plan: P;
  bills: WithStatus<B>[];
  extras: E[];
  buckets: K[];
  snapshot: MonthSnapshot;
} {
  const { today, plan, extras, buckets } = input;
  const month = monthOf(today);
  const accounts = withBalances(input.accounts, input.transactions).filter((a) => a.active);
  // a bill with no occurrences this month (a yearly one in an off month) is
  // simply not part of this month's picture
  const bills = billsInMonth(input.bills, month).filter((b) => b.occurrences.length > 0);
  const snapshot = monthSnapshot({ today, accounts, plan, bills, extras, buckets });
  return { today, month, accounts, plan, bills, extras, buckets, snapshot };
}

export interface CheckingBeforePayday {
  payday: IsoDate;
  balanceCents: number;
  billsCents: number;
  remainingCents: number;
  // the charges summed into billsCents, in date order
  charges: { billId: string; name: string; date: IsoDate; amountCents: number }[];
}

// Which bills draw from Checking isn't a stored relation — like the
// calendar's bill chips, a bill's color is picked to match the account it's
// actually paid from, so "Rent" etc. share Checking's exact hex. Matching on
// that is how we know which bills to subtract here.
export function checkingBeforePayday(input: {
  today: IsoDate;
  // the plan for nextPayDate(today)'s month, if there is one
  plan: Pick<PlanInput, "salaryMidReceived" | "salaryEndReceived"> | null | undefined;
  accounts: AccountRow[];
  transactions: LedgerRow[];
  bills: BillRow[];
}): CheckingBeforePayday | null {
  const { today, plan } = input;
  const checking = withBalances(input.accounts, input.transactions).find(
    (a) => a.active && a.type === "CHECKING" && a.color,
  );
  if (!checking) return null;

  const payday = checkingHorizonPayDate(today, {
    mid: plan?.salaryMidReceived ?? false,
    end: plan?.salaryEndReceived ?? false,
  });
  // the horizon can reach into next month, and its charges count too
  const months = [...new Set([monthOf(today), monthOf(payday)])];
  const bills = input.bills.filter((b) => b.color === checking.color);
  const charges = chargesDueBefore(
    months.flatMap((m) => billsInMonth(bills, m)),
    payday,
  ).map(({ bill, date }) => ({ billId: bill.id, name: bill.name, date, amountCents: bill.amountCents }));
  const billsCents = charges.reduce((sum, c) => sum + c.amountCents, 0);

  return {
    payday,
    balanceCents: checking.balanceCents,
    billsCents,
    remainingCents: checking.balanceCents - billsCents,
    charges,
  };
}

/** The month whose plan decides whether the next paycheck already landed. */
export function paydayPlanMonth(today: IsoDate): IsoMonth {
  return monthOf(nextPayDate(today));
}
