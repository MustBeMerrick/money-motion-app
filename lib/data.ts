import { cache } from "react";
import type { Account, Bill, BillMatchRule, ExtraIncome, MonthPlan, PiggyBucket } from "@prisma/client";
import { prisma } from "./prisma";
import { checkingHorizonPayDate, monthOf, nextPayDate, todayIso, type IsoDate, type IsoMonth } from "./core/dates";
import {
  billDueDatesInMonth,
  chargesDueBefore,
  monthSnapshot,
  type MonthSnapshot,
  type OccurrenceStatus,
} from "./core/month";

export type BillWithStatus = Bill & {
  matchRules: BillMatchRule[];
  // one entry per charge this month, in date order
  occurrences: OccurrenceStatus[];
  // rolled up across occurrences: hit only when every charge has landed
  hit: boolean;
  paid: boolean;
};

export type AccountWithBalance = Account & { balanceCents: number };

export interface DashboardData {
  today: IsoDate;
  month: IsoMonth;
  accounts: AccountWithBalance[];
  plan: MonthPlan;
  bills: BillWithStatus[];
  extras: ExtraIncome[];
  buckets: PiggyBucket[];
  snapshot: MonthSnapshot;
}

// The live balance for every account: startingBalanceCents (the value the
// Accounts page's "Starting Balance" field edits) plus the net of every
// Transaction touching it since. A Transaction never mutates Account rows
// directly, so a drifted balance is fixed by correcting startingBalanceCents,
// not by patching a stored running total.
export async function getAccountsWithBalances(): Promise<AccountWithBalance[]> {
  const [accounts, transactions] = await Promise.all([
    prisma.account.findMany({ orderBy: [{ sortOrder: "asc" }, { name: "asc" }] }),
    prisma.transaction.findMany({
      select: { type: true, amountCents: true, reimbursement: true, accountId: true, toAccountId: true },
    }),
  ]);

  const deltas = new Map<string, number>();
  const add = (id: string, delta: number) => deltas.set(id, (deltas.get(id) ?? 0) + delta);
  for (const t of transactions) {
    // mirrors saveTransaction/deleteTransaction's balance math in app/actions.ts
    const delta =
      t.type === "EXPENSE" ? (t.reimbursement ? t.amountCents : -t.amountCents)
      : t.type === "INCOME" ? t.amountCents
      : -t.amountCents; // TRANSFER: out of accountId, into toAccountId
    add(t.accountId, delta);
    if (t.type === "TRANSFER" && t.toAccountId) add(t.toAccountId, t.amountCents);
  }

  return accounts.map((a) => ({ ...a, balanceCents: a.startingBalanceCents + (deltas.get(a.id) ?? 0) }));
}

export async function getOrCreateMonthPlan(month: IsoMonth): Promise<MonthPlan> {
  const existing = await prisma.monthPlan.findUnique({ where: { month } });
  if (existing) return existing;
  const previous = await prisma.monthPlan.findFirst({
    where: { month: { lt: month } },
    orderBy: { month: "desc" },
  });
  return prisma.monthPlan.upsert({
    where: { month },
    update: {},
    create: {
      month,
      salaryMidCents: previous?.salaryMidCents ?? 0,
      salaryEndCents: previous?.salaryEndCents ?? 0,
      savingsCents: previous?.savingsCents ?? 0,
    },
  });
}

export async function getBillsWithStatus(month: IsoMonth): Promise<BillWithStatus[]> {
  const bills = await prisma.bill.findMany({
    where: { active: true },
    orderBy: [{ dueMonth: "asc" }, { dueDay: "asc" }, { name: "asc" }],
    // rows only exist once ticked, so start from the dates the bill is due
    // and fold any stored status onto them
    include: {
      occurrences: { where: { date: { startsWith: month } } },
      matchRules: { orderBy: { sortOrder: "asc" } },
    },
  });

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
export async function getCheckingBeforePayday(today: IsoDate = todayIso()): Promise<CheckingBeforePayday | null> {
  const month = monthOf(today);
  const plan = await prisma.monthPlan.findUnique({ where: { month: monthOf(nextPayDate(today)) } });
  const payday = checkingHorizonPayDate(today, {
    mid: plan?.salaryMidReceived ?? false,
    end: plan?.salaryEndReceived ?? false,
  });
  const [accounts, currentBills] = await Promise.all([getAccountsWithBalances(), getBillsWithStatus(month)]);
  const checking = accounts.find((a) => a.active && a.type === "CHECKING" && a.color);
  if (!checking) return null;

  const paydayMonth = monthOf(payday);
  const extraBills = paydayMonth !== month ? await getBillsWithStatus(paydayMonth) : [];

  const checkingBills = [...currentBills, ...extraBills].filter((b) => b.color === checking.color);
  const charges = chargesDueBefore(checkingBills, payday).map(({ bill, date }) => ({
    billId: bill.id,
    name: bill.name,
    date,
    amountCents: bill.amountCents,
  }));
  const billsCents = charges.reduce((sum, c) => sum + c.amountCents, 0);

  return {
    payday,
    balanceCents: checking.balanceCents,
    billsCents,
    remainingCents: checking.balanceCents - billsCents,
    charges,
  };
}

// the layout (floating budget card) and the page both want this on every
// render; cache() collapses them into one set of queries per request
export const getDashboardData = cache(async function getDashboardData(
  today: IsoDate = todayIso(),
): Promise<DashboardData> {
  const month = monthOf(today);
  const [allAccounts, plan, allBills, extras, buckets] = await Promise.all([
    getAccountsWithBalances(),
    getOrCreateMonthPlan(month),
    getBillsWithStatus(month),
    prisma.extraIncome.findMany({ orderBy: [{ sortOrder: "asc" }, { createdAt: "asc" }] }),
    prisma.piggyBucket.findMany({ where: { archived: false }, orderBy: { createdAt: "asc" } }),
  ]);

  const accounts = allAccounts.filter((a) => a.active);
  // a bill with no occurrences this month (a yearly one in an off month) is
  // simply not part of this month's picture
  const bills = allBills.filter((b) => b.occurrences.length > 0);

  const snapshot = monthSnapshot({
    today,
    accounts,
    plan,
    bills,
    extras,
    buckets,
  });

  return { today, month, accounts, plan, bills, extras, buckets, snapshot };
});
