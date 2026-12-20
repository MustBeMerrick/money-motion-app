"use server";

import { z } from "zod";
import { prisma } from "@/lib/prisma";
import { parseDollarsToCents } from "@/lib/core/money";
import { daysBetween, monthOf, todayIso } from "@/lib/core/dates";
import { billDueDatesInMonth } from "@/lib/core/month";
import { matchingBillIds } from "@/lib/core/bill-match";
import { bucketValueOn } from "@/lib/core/piggy";
import { CATEGORY_KEYS } from "@/lib/core/categories";
import { recordDeletions } from "@/lib/sync";
import type { CategoryKey } from "@prisma/client";

const cents = z
  .string()
  .transform((s) => parseDollarsToCents(s))
  .refine((v): v is number => v !== null, "Enter a dollar amount");
const optionalCents = z
  .string()
  .optional()
  .transform((s) => (s && s.trim() !== "" ? parseDollarsToCents(s) : null));
const isoMonth = z.string().regex(/^\d{4}-\d{2}$/);
const isoDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);
const checkbox = z
  .string()
  .optional()
  .transform((v) => v === "on" || v === "true");

// Every hard delete below also records a tombstone (recordDeletions) in the
// same transaction, so the phone's next sync pull removes its copy. A delete
// that skips it leaves a ghost row on the phone.

// No revalidation happens here on purpose. Nothing is cached -- every route is
// force-dynamic and reads SQLite on each render -- so there is nothing for
// revalidatePath to invalidate, and refresh() (which piggybacks the new tree
// onto this response) lands the update on whatever React lane dispatched the
// action, where it can sit uncommitted. The client asks for the new data
// itself once the write resolves; see lib/refresh-context.tsx.

// Deployed, every action is a round trip over the tunnel; locally it is ~1ms,
// which hides any ordering bug between a write and the refresh that follows.
// Set SLOW_ACTIONS_MS to make `npm run dev` behave like the server.
const SLOW_ACTIONS_MS = Number(process.env.SLOW_ACTIONS_MS ?? 0);
async function actionLatency() {
  if (SLOW_ACTIONS_MS > 0) await new Promise((r) => setTimeout(r, SLOW_ACTIONS_MS));
}

function fields(formData: FormData): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [key, value] of formData.entries()) {
    if (typeof value === "string") out[key] = value;
  }
  return out;
}

// --- bill month status ---

/** Toggle hit/paid for one specific charge, identified by its due date. */
export async function setBillStatus(
  billId: string,
  date: string,
  field: "hit" | "paid",
  value: boolean,
) {
  await actionLatency();
  isoDate.parse(date);
  await prisma.billOccurrence.upsert({
    where: { billId_date: { billId, date } },
    create: { billId, date, [field]: value },
    update: { [field]: value },
  });
}

/** Tick or clear every charge of a bill in one month — the header checkbox. */
export async function setBillStatusForMonth(
  billId: string,
  dates: string[],
  field: "hit" | "paid",
  value: boolean,
) {
  await actionLatency();
  dates.forEach((d) => isoDate.parse(d));
  await prisma.$transaction(
    dates.map((date) =>
      prisma.billOccurrence.upsert({
        where: { billId_date: { billId, date } },
        create: { billId, date, [field]: value },
        update: { [field]: value },
      }),
    ),
  );
}

// --- accounts ---

const accountSchema = z.object({
  id: z.string().optional(),
  name: z.string().trim().min(1),
  type: z.enum(["CASH", "CHECKING", "SAVINGS", "CREDIT"]),
  balance: cents,
  color: z.string().optional(),
  color2: z.string().optional(),
  sortOrder: z.coerce.number().int().default(0),
});

export async function saveAccount(formData: FormData) {
  await actionLatency();
  const f = accountSchema.parse(fields(formData));
  const data = {
    name: f.name,
    type: f.type,
    startingBalanceCents: f.balance,
    color: f.color || null,
    color2: f.color2 || null,
    sortOrder: f.sortOrder,
  };
  if (f.id) {
    // a bill stores its account's color, not the account id, so recoloring an
    // account has to carry its bills along or they point at a color no account
    // owns any more — and silently lose their account label everywhere
    const prev = await prisma.account.findUnique({ where: { id: f.id }, select: { color: true } });
    await prisma.account.update({ where: { id: f.id }, data });
    if (prev?.color && data.color && prev.color !== data.color) {
      await prisma.bill.updateMany({ where: { color: prev.color }, data: { color: data.color } });
    }
  } else {
    await prisma.account.create({ data });
  }
}

// An account with transaction history is archived (active=false), never
// hard-deleted: its transactions are real money that already moved, and
// dropping them would rewrite past calendar totals and every other account's
// transfer history. (The Transaction FK has no cascade, so a hard delete
// would be refused by SQLite anyway.) Archived accounts vanish from every
// active-filtered list; their transactions stay where they were. An unused
// account is simply deleted.
export async function deleteAccount(id: string) {
  await actionLatency();
  const used = await prisma.transaction.count({
    where: { OR: [{ accountId: id }, { toAccountId: id }] },
  });
  if (used > 0) {
    await prisma.account.update({ where: { id }, data: { active: false } });
  } else {
    await prisma.$transaction(async (tx) => {
      await tx.account.delete({ where: { id } });
      await recordDeletions(tx, "Account", [id]);
    });
  }
}

// --- bills ---

const billSchema = z.object({
  id: z.string().optional(),
  name: z.string().trim().min(1),
  amount: cents,
  shared: checkbox,
  reimburse: optionalCents,
  frequency: z.enum(["WEEKLY", "MONTHLY", "YEARLY"]),
  // weekly bills submit a weekday instead of a day of month
  dueDay: z.coerce.number().int().min(1).max(31).optional(),
  dueMonth: z.coerce.number().int().min(1).max(12).optional(),
  dueWeekday: z.coerce.number().int().min(0).max(6).optional(),
  color: z.string().optional(),
  // JSON array from the form's Auto-checkboxing tab
  rules: z.string().optional(),
});

const matchRuleSchema = z.object({
  payee: z.string().trim().optional(),
  category: z.enum(CATEGORY_KEYS).nullable().optional(),
  amountCents: z.number().int().positive().nullable().optional(),
  matchAll: z.boolean(),
});

export async function saveBill(formData: FormData) {
  await actionLatency();
  const f = billSchema.parse(fields(formData));
  const weekly = f.frequency === "WEEKLY";
  const data = {
    name: f.name,
    amountCents: f.amount,
    shared: f.shared,
    // shared bills default to a full payback when no split is given
    reimburseCents: f.shared ? (f.reimburse ?? f.amount) : 0,
    frequency: f.frequency,
    // dueDay is unused for weekly bills; keep it in range rather than nullable
    dueDay: weekly ? 1 : (f.dueDay ?? 1),
    dueMonth: f.frequency === "YEARLY" ? (f.dueMonth ?? 1) : null,
    dueWeekday: weekly ? (f.dueWeekday ?? 1) : null,
    color: f.color || null,
  };
  // rows with nothing filled in would never match, so don't keep them
  const rules = z
    .array(matchRuleSchema)
    .parse(JSON.parse(f.rules || "[]"))
    .filter((r) => r.payee || r.category || r.amountCents != null)
    .map((r, sortOrder) => ({
      payee: r.payee || null,
      category: r.category ?? null,
      amountCents: r.amountCents ?? null,
      matchAll: r.matchAll,
      sortOrder,
    }));
  await prisma.$transaction(async (tx) => {
    const id = f.id ?? (await tx.bill.create({ data })).id;
    if (f.id) {
      await tx.bill.update({ where: { id }, data });
      // rules are replaced wholesale on every save, so the old ones need
      // tombstones just like a delete
      const old = await tx.billMatchRule.findMany({ where: { billId: id }, select: { id: true } });
      await tx.billMatchRule.deleteMany({ where: { billId: id } });
      await recordDeletions(tx, "BillMatchRule", old.map((r) => r.id));
    }
    if (rules.length > 0) await tx.billMatchRule.createMany({ data: rules.map((r) => ({ ...r, billId: id })) });
  });
}

// Its occurrences and match rules cascade away in the database and get no
// tombstones of their own; the phone cascades the same way (LOCAL_CASCADES).
export async function deleteBill(id: string) {
  await actionLatency();
  await prisma.$transaction(async (tx) => {
    await tx.bill.delete({ where: { id } });
    await recordDeletions(tx, "Bill", [id]);
  });
}

// --- extra income ---

const extraIncomeSchema = z.object({
  id: z.string().optional(),
  source: z.string().trim().min(1),
  expected: cents,
  received: optionalCents,
});

export async function saveExtraIncome(formData: FormData) {
  await actionLatency();
  const f = extraIncomeSchema.parse(fields(formData));
  const data = {
    source: f.source,
    expectedCents: f.expected,
    receivedCents: f.received ?? 0,
  };
  if (f.id) {
    await prisma.extraIncome.update({ where: { id: f.id }, data });
  } else {
    // new rows go to the end of the current order
    const last = await prisma.extraIncome.aggregate({ _max: { sortOrder: true } });
    await prisma.extraIncome.create({ data: { ...data, sortOrder: (last._max.sortOrder ?? 0) + 1 } });
  }
}

export async function deleteExtraIncome(id: string) {
  await actionLatency();
  await prisma.$transaction(async (tx) => {
    await tx.extraIncome.delete({ where: { id } });
    await recordDeletions(tx, "ExtraIncome", [id]);
  });
}

export async function reorderExtraIncome(orderedIds: string[]) {
  await actionLatency();
  await prisma.$transaction(
    orderedIds.map((id, sortOrder) =>
      prisma.extraIncome.update({ where: { id }, data: { sortOrder } }),
    ),
  );
}

// --- piggy buckets ---

const bucketSchema = z.object({
  id: z.string().optional(),
  name: z.string().trim().min(1),
  kind: z.enum(["SPREAD", "SAVE"]),
  startedOn: isoDate,
  // SPREAD: purchase price and what is still held; SAVE: goal and saved so far
  total: optionalCents,
  balance: optionalCents,
  perDay: optionalCents,
});

// The form speaks in positive amounts for whichever kind is selected; the
// signs (and the always-0 end of a spread) are stored here. The anchor is
// reset to today with today's balance, so it never drifts from what was typed.
export async function saveBucket(formData: FormData) {
  await actionLatency();
  const f = bucketSchema.parse(fields(formData));
  const perDay = Math.abs(f.perDay ?? 0);
  const balance = Math.abs(f.balance ?? 0);
  const total = f.total === null ? null : Math.abs(f.total);

  let data;
  if (f.kind === "SPREAD") {
    if (total === null) throw new Error("Purchase total is required");
    data = {
      principalCents: f.balance === null ? total : balance,
      targetCents: 0,
      totalCents: total,
    };
  } else {
    data = {
      principalCents: -balance,
      targetCents: total === null || total === 0 ? null : -total,
      totalCents: null,
    };
  }
  const row = {
    name: f.name,
    kind: f.kind,
    startedOn: f.startedOn,
    startDate: todayIso(),
    ratePerDayCents: -perDay,
    ...data,
  };
  if (f.id) {
    await prisma.piggyBucket.update({ where: { id: f.id }, data: row });
  } else {
    await prisma.piggyBucket.create({ data: row });
  }
}

// Nudges the bucket's whole trajectory up/down by deltaCents — since
// current = principal + ratePerDay * daysSinceStart, adjusting principal by
// a flat amount shifts today's (and every future) value by exactly that
// amount without touching the rate or start date.
export async function adjustBucketPrincipal(id: string, deltaCents: number) {
  await actionLatency();
  await prisma.piggyBucket.update({
    where: { id },
    data: { principalCents: { increment: deltaCents } },
  });
}

// Same re-anchoring as saveBucket: today's value holds steady, only the
// future slope moves.
export async function adjustBucketRate(id: string, deltaCents: number) {
  await actionLatency();
  const existing = await prisma.piggyBucket.findUniqueOrThrow({ where: { id } });
  const today = todayIso();
  const days = Math.max(0, daysBetween(existing.startDate, today));
  const ratePerDayCents = Math.min(0, existing.ratePerDayCents + deltaCents);
  await prisma.piggyBucket.update({
    where: { id },
    data: {
      ratePerDayCents,
      principalCents: bucketValueOn(existing, today) - ratePerDayCents * days,
    },
  });
}

export async function setBucketArchived(id: string, archived: boolean) {
  await actionLatency();
  await prisma.piggyBucket.update({ where: { id }, data: { archived } });
}

export async function deleteBucket(id: string) {
  await actionLatency();
  await prisma.$transaction(async (tx) => {
    await tx.piggyBucket.delete({ where: { id } });
    await recordDeletions(tx, "PiggyBucket", [id]);
  });
}

// Past transactions keep existing but lose their payee name (onDelete: SetNull).
export async function deletePayee(id: string) {
  await actionLatency();
  await prisma.$transaction(async (tx) => {
    await tx.payee.delete({ where: { id } });
    await recordDeletions(tx, "Payee", [id]);
  });
}

// --- month plan ---

// Salary and savings are edited in place on the dashboard, one field at a
// time, so the whole month plan never round-trips through a form.
const planField = z.enum(["salaryMid", "salaryEnd", "savings"]);
const PLAN_COLUMN = {
  salaryMid: "salaryMidCents",
  salaryEnd: "salaryEndCents",
  savings: "savingsCents",
} as const;

export async function updateMonthPlanAmount(
  month: string,
  field: z.infer<typeof planField>,
  amountCents: number,
) {
  await actionLatency();
  isoMonth.parse(month);
  planField.parse(field);
  z.number().int().parse(amountCents);
  const column = PLAN_COLUMN[field];
  await prisma.monthPlan.upsert({
    where: { month },
    create: { month, [column]: amountCents },
    update: { [column]: amountCents },
  });
}

// --- transactions ---

export async function getTransactionFormOptions() {
  await actionLatency();
  const [accounts, payees] = await Promise.all([
    prisma.account.findMany({
      where: { active: true },
      orderBy: [{ sortOrder: "asc" }, { name: "asc" }],
    }),
    prisma.payee.findMany({ orderBy: { name: "asc" } }),
  ]);
  return { accounts, payees };
}

const transactionSchema = z.object({
  id: z.string().optional(),
  type: z.enum(["EXPENSE", "INCOME", "TRANSFER"]),
  date: isoDate,
  amount: cents,
  accountId: z.string().min(1),
  toAccountId: z.string().optional(),
  payeeName: z.string().optional(),
  category: z.enum(CATEGORY_KEYS).optional(),
  memo: z.string().optional(),
  reimbursement: checkbox,
});

// Finds or creates the payee by name. A category picked this time updates the
// payee's learned default for next time, same as the account it's charged to.
async function resolvePayee(name: string | undefined, category: CategoryKey | undefined) {
  const trimmedName = name?.trim();
  if (!trimmedName) return null;

  const existing = await prisma.payee.findUnique({ where: { name: trimmedName } });
  if (existing) {
    if (category && category !== existing.category) {
      await prisma.payee.update({ where: { id: existing.id }, data: { category } });
    }
    return existing.id;
  }
  const created = await prisma.payee.create({ data: { name: trimmedName, category } });
  return created.id;
}

export async function saveTransaction(formData: FormData) {
  await actionLatency();
  const f = transactionSchema.parse(fields(formData));

  if (f.type === "TRANSFER" && (!f.toAccountId || f.toAccountId === f.accountId)) {
    throw new Error("Transfer needs a different destination account");
  }

  const payeeId = f.type === "TRANSFER" ? null : await resolvePayee(f.payeeName, f.category);
  // only meaningful for an expense -- someone paying you back for income or a
  // transfer doesn't make sense
  const reimbursement = f.type === "EXPENSE" && f.reimbursement;
  const data = {
    type: f.type,
    date: f.date,
    amountCents: f.amount,
    reimbursement,
    accountId: f.accountId,
    toAccountId: f.type === "TRANSFER" ? f.toAccountId : null,
    payeeId,
    category: f.type === "TRANSFER" ? null : f.category,
    memo: f.memo?.trim() || null,
  };

  // Account balances are never stored/mutated -- getAccountsWithBalances
  // (lib/data.ts) computes them from startingBalanceCents plus every
  // Transaction row, so saving one here is just a plain write.
  if (f.id) {
    await prisma.transaction.update({ where: { id: f.id }, data });
  } else {
    await prisma.transaction.create({ data });
  }

  await autoTickBills({
    type: f.type,
    date: f.date,
    reimbursement,
    payeeName: f.payeeName,
    category: f.category,
    amountCents: f.amount,
  });

  // learn which account this payee is usually charged to
  if (payeeId && f.type !== "TRANSFER") {
    await prisma.payee.update({ where: { id: payeeId }, data: { defaultAccountId: f.accountId } });
  }
}

// Ticks Hit (expense) or Paid (reimbursement, shared bills only) on the
// bill(s) whose Auto-checkboxing rules this transaction matches (see
// lib/core/bill-match). Only ever sets it -- editing or deleting a transaction
// never un-ticks, since the box may have been ticked by hand. The occurrence
// is the bill's due date in the transaction's month, so a charge that posts a
// few days off its due date still lands on the right row.
async function autoTickBills(t: Parameters<typeof matchingBillIds>[0] & { date: string }) {
  const field = t.reimbursement ? "paid" : "hit";
  const bills = await prisma.bill.findMany({ where: { active: true }, include: { matchRules: true } });
  const ids = new Set(matchingBillIds(t, bills));
  const month = monthOf(t.date);
  for (const bill of bills) {
    if (!ids.has(bill.id)) continue;
    if (field === "paid" && !bill.shared) continue;
    for (const date of billDueDatesInMonth(bill, month)) {
      await prisma.billOccurrence.upsert({
        where: { billId_date: { billId: bill.id, date } },
        create: { billId: bill.id, date, [field]: true },
        update: { [field]: true },
      });
    }
  }
}

export async function deleteTransaction(id: string) {
  await actionLatency();
  await prisma.$transaction(async (tx) => {
    const { count } = await tx.transaction.deleteMany({ where: { id } });
    if (count > 0) await recordDeletions(tx, "Transaction", [id]);
  });
}

// --- bulk import ---

const importRowSchema = z.object({
  date: isoDate,
  type: z.enum(["EXPENSE", "INCOME", "TRANSFER"]),
  reimbursement: z.boolean().default(false),
  accountId: z.string().min(1),
  toAccountId: z.string().optional(),
  payeeName: z.string().nullable().optional(),
  category: z.enum(CATEGORY_KEYS).nullable().optional(),
  amountCents: z.number().int().positive(),
  memo: z.string().optional(),
});

// One $transaction for the whole file: a partial import on failure would
// leave the ledger in a half-imported state with no easy way to tell which
// rows actually landed. Rows are expected pre-sorted by date (oldest first)
// so payee learning (defaultAccountId) converges on the most recent account
// by the end, same as saveTransaction does one row at a time. Account
// balances need no adjustment here -- they're computed from every
// Transaction row (see getAccountsWithBalances in lib/data.ts), not stored.
export async function commitImport(rows: z.infer<typeof importRowSchema>[]) {
  await actionLatency();
  const parsed = z.array(importRowSchema).min(1).parse(rows);

  await prisma.$transaction(async (tx) => {
    for (const r of parsed) {
      if (r.type === "TRANSFER" && (!r.toAccountId || r.toAccountId === r.accountId)) {
        throw new Error("Transfer needs a different destination account");
      }

      let payeeId: string | null = null;
      if (r.type !== "TRANSFER") {
        const trimmedName = r.payeeName?.trim();
        if (trimmedName) {
          const existing = await tx.payee.findUnique({ where: { name: trimmedName } });
          if (existing) {
            payeeId = existing.id;
            if (r.category && r.category !== existing.category) {
              await tx.payee.update({ where: { id: existing.id }, data: { category: r.category } });
            }
          } else {
            payeeId = (await tx.payee.create({ data: { name: trimmedName, category: r.category ?? null } })).id;
          }
        }
      }

      await tx.transaction.create({
        data: {
          type: r.type,
          date: r.date,
          amountCents: r.amountCents,
          reimbursement: r.type === "EXPENSE" && r.reimbursement,
          accountId: r.accountId,
          toAccountId: r.type === "TRANSFER" ? r.toAccountId : null,
          payeeId,
          category: r.type === "TRANSFER" ? null : r.category,
          memo: r.memo?.trim() || null,
        },
      });

      if (payeeId && r.type !== "TRANSFER") {
        await tx.payee.update({ where: { id: payeeId }, data: { defaultAccountId: r.accountId } });
      }
    }
  });
}

export async function setSalaryReceived(month: string, which: "mid" | "end", received: boolean) {
  await actionLatency();
  isoMonth.parse(month);
  await prisma.monthPlan.update({
    where: { month },
    data: which === "mid" ? { salaryMidReceived: received } : { salaryEndReceived: received },
  });
}
