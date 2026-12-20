import { cache } from "react";
import type { Account, Bill, BillMatchRule, ExtraIncome, MonthPlan, PiggyBucket } from "@prisma/client";
import { prisma } from "./prisma";
import { firstDayOfMonth, monthOf, todayIso, type IsoDate, type IsoMonth } from "./core/dates";
import {
  billsInMonth,
  buildDashboard,
  checkingBeforePayday,
  paydayPlanMonth,
  startingPlan,
  withBalances,
  type CheckingBeforePayday,
  type WithBalance,
  type WithStatus,
} from "./core/dashboard";
import type { MonthSnapshot } from "./core/month";

// Queries only. What the rows add up to is decided in lib/core/dashboard.ts,
// which the iPhone app runs too -- keep arithmetic out of this file.

export type BillWithStatus = WithStatus<Bill & { matchRules: BillMatchRule[] }>;

export type AccountWithBalance = WithBalance<Account>;

export type { CheckingBeforePayday };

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

function accountRows() {
  return prisma.account.findMany({ orderBy: [{ sortOrder: "asc" }, { name: "asc" }] });
}

function ledgerRows() {
  return prisma.transaction.findMany({
    select: { type: true, amountCents: true, reimbursement: true, accountId: true, toAccountId: true },
  });
}

// Active bills with their ticked charges from `month` on.
function billRows(month: IsoMonth) {
  return prisma.bill.findMany({
    where: { active: true },
    orderBy: [{ dueMonth: "asc" }, { dueDay: "asc" }, { name: "asc" }],
    include: {
      occurrences: { where: { date: { gte: firstDayOfMonth(month) } } },
      matchRules: { orderBy: { sortOrder: "asc" } },
    },
  });
}

export async function getAccountsWithBalances(): Promise<AccountWithBalance[]> {
  const [accounts, transactions] = await Promise.all([accountRows(), ledgerRows()]);
  return withBalances(accounts, transactions);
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
    create: startingPlan(month, previous),
  });
}

export async function getBillsWithStatus(month: IsoMonth): Promise<BillWithStatus[]> {
  return billsInMonth(await billRows(month), month);
}

export async function getCheckingBeforePayday(today: IsoDate = todayIso()): Promise<CheckingBeforePayday | null> {
  const [plan, accounts, transactions, bills] = await Promise.all([
    prisma.monthPlan.findUnique({ where: { month: paydayPlanMonth(today) } }),
    accountRows(),
    ledgerRows(),
    billRows(monthOf(today)),
  ]);
  return checkingBeforePayday({ today, plan, accounts, transactions, bills });
}

// the layout (floating budget card) and the page both want this on every
// render; cache() collapses them into one set of queries per request
export const getDashboardData = cache(async function getDashboardData(
  today: IsoDate = todayIso(),
): Promise<DashboardData> {
  const month = monthOf(today);
  const [accounts, transactions, plan, bills, extras, buckets] = await Promise.all([
    accountRows(),
    ledgerRows(),
    getOrCreateMonthPlan(month),
    billRows(month),
    prisma.extraIncome.findMany({ orderBy: [{ sortOrder: "asc" }, { createdAt: "asc" }] }),
    prisma.piggyBucket.findMany({ where: { archived: false }, orderBy: { createdAt: "asc" } }),
  ]);
  return buildDashboard({ today, accounts, transactions, plan, bills, extras, buckets });
});
