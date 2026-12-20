// The iPhone app's way into lib/core. `npm run core:bundle` turns this file and
// everything it imports into ios/MoneyMotion/Resources/core.js, which the app
// runs in JavaScriptCore, so the phone and the website share one set of budget
// formulas. No Node or browser APIs may be imported here.
//
// Swift calls one function, MoneyMotionCore.call(name, json), with a JSON
// object and gets JSON back: {"ok":true,"value":...} or
// {"ok":false,"error":"..."}. It never throws across the bridge.
//
// Inputs are the phone's own table rows, under the same field names the sync
// API uses (extra fields are ignored). Two things are up to the caller:
//  - `today` is always passed in, as the phone's local calendar date.
//  - Rows come in the website's order (see the queries in lib/data.ts), since
//    output keeps it: accounts by sortOrder, name; bills by dueMonth (nulls
//    first), dueDay, name; extras by sortOrder, createdAt; buckets by createdAt.

import { evaluateArithmetic } from "./arithmetic";
import { billTicks, type HitCandidate, type MatchRule } from "./bill-match";
import { categoryColor, CATEGORY_INFO, CATEGORY_KEYS, CATEGORY_TREE, INCOME_CATEGORY_TREE } from "./categories";
import {
  billsInMonth,
  buildDashboard,
  checkingBeforePayday,
  paydayPlanMonth,
  startingPlan,
  withBalances,
  type AccountRow,
  type BillRow,
  type LedgerRow,
} from "./dashboard";
import { monthOf, semiMonthlyPayDates, type IsoDate, type IsoMonth } from "./dates";
import { dayExpenseCents, type DayExpenseRow } from "./day-totals";
import {
  billMonthlyCostCents,
  billMonthlyOutOfPocketCents,
  type ExtraIncomeInput,
  type OccurrenceStatus,
  type PlanInput,
} from "./month";
import {
  bucketCompletionDate,
  bucketDaysLeft,
  bucketIsComplete,
  bucketProgress,
  bucketRemaining,
  bucketValueOn,
  type BucketLike,
} from "./piggy";
import { FOREIGN_KEYS, LOCAL_CASCADES, NATURAL_KEYS, SYNC_TABLES } from "./sync";

type Stored<T> = T & { id: string };
type BillTableRow = Omit<BillRow, "occurrences"> & { active: boolean };
type OccurrenceTableRow = OccurrenceStatus & { billId: string };
type RuleTableRow = MatchRule & { billId: string };
type BucketTableRow = Stored<BucketLike> & { archived: boolean };
type PlanTableRow = PlanInput & { month: IsoMonth };

function groupByBill<T extends { billId: string }>(rows: T[]): Map<string, T[]> {
  const out = new Map<string, T[]>();
  for (const r of rows) {
    const list = out.get(r.billId);
    if (list) list.push(r);
    else out.set(r.billId, [r]);
  }
  return out;
}

function activeBills(bills: BillTableRow[], occurrences: OccurrenceTableRow[]) {
  const byBill = groupByBill(occurrences);
  return bills.filter((b) => b.active).map((b) => ({ ...b, occurrences: byBill.get(b.id) ?? [] }));
}

function planFor(plans: PlanTableRow[], month: IsoMonth) {
  const existing = plans.find((p) => p.month === month);
  if (existing) return { plan: existing, exists: true };
  const previous = plans
    .filter((p) => p.month < month)
    .reduce<PlanTableRow | null>((latest, p) => (latest && latest.month > p.month ? latest : p), null);
  return { plan: startingPlan(month, previous), exists: false };
}

const api = {
  /** Everything on the dashboard, from whole tables. */
  dashboard(input: {
    today: IsoDate;
    accounts: AccountRow[];
    transactions: LedgerRow[];
    plans: PlanTableRow[];
    bills: BillTableRow[];
    occurrences: OccurrenceTableRow[];
    extras: ExtraIncomeInput[];
    buckets: BucketTableRow[];
  }) {
    const { today, accounts, transactions, plans, extras } = input;
    const bills = activeBills(input.bills, input.occurrences);
    const { plan, exists } = planFor(plans, monthOf(today));
    const buckets = input.buckets.filter((b) => !b.archived);
    const d = buildDashboard({ today, accounts, transactions, plan, bills, extras, buckets });
    return {
      today,
      month: d.month,
      snapshot: d.snapshot,
      // every account, archived ones included, so any screen can show a balance
      balances: withBalances(accounts, transactions).map(({ id, balanceCents }) => ({ id, balanceCents })),
      // planExists false: amounts carried over from the last month with a plan.
      // Insert the row only when the user edits it, or just looking at a new
      // month would leave an unsynced change behind.
      planExists: exists,
      plan: {
        month: plan.month,
        salaryMidCents: plan.salaryMidCents,
        salaryMidReceived: plan.salaryMidReceived,
        salaryEndCents: plan.salaryEndCents,
        salaryEndReceived: plan.salaryEndReceived,
        savingsCents: plan.savingsCents,
      },
      bills: d.bills.map(({ id, occurrences, hit, paid }) => ({ id, occurrences, hit, paid })),
      checking: checkingBeforePayday({
        today,
        plan: plans.find((p) => p.month === paydayPlanMonth(today)),
        accounts,
        transactions,
        bills,
      }),
    };
  },

  /** Each active bill's charges and cost in any month (bills and calendar). */
  billsInMonth(input: { month: IsoMonth; bills: BillTableRow[]; occurrences: OccurrenceTableRow[] }) {
    return billsInMonth(activeBills(input.bills, input.occurrences), input.month).map((b) => ({
      id: b.id,
      occurrences: b.occurrences,
      hit: b.hit,
      paid: b.paid,
      costCents: billMonthlyCostCents(b, input.month),
      outOfPocketCents: billMonthlyOutOfPocketCents(b, input.month),
    }));
  },

  /** Checkboxes to tick after saving a transaction. Upsert each by (billId, date). */
  billTicks(input: {
    transaction: HitCandidate & { date: IsoDate };
    bills: BillTableRow[];
    rules: RuleTableRow[];
  }) {
    const byBill = groupByBill(input.rules);
    return billTicks(
      input.transaction,
      input.bills.filter((b) => b.active).map((b) => ({ ...b, matchRules: byBill.get(b.id) ?? [] })),
    );
  },

  /** Where each piggy bucket stands on a date. */
  buckets(input: { date: IsoDate; buckets: Stored<BucketLike>[] }) {
    return input.buckets.map((b) => ({
      id: b.id,
      valueCents: bucketValueOn(b, input.date),
      complete: bucketIsComplete(b, input.date),
      daysLeft: bucketDaysLeft(b, input.date),
      completionDate: bucketCompletionDate(b, input.date),
      progress: bucketProgress(b, input.date),
      remainingCents: bucketRemaining(b, input.date),
    }));
  },

  /** One day's expense tally, from that day's EXPENSE rows. */
  dayExpense(input: { rows: DayExpenseRow[] }) {
    return dayExpenseCents(input.rows);
  },

  payDates(input: { month: IsoMonth }) {
    return semiMonthlyPayDates(input.month);
  },

  /** "12.50+3.25" -> 1575, the amount field's calculator. Null if invalid. */
  amountCents(input: { text: string }) {
    const value = evaluateArithmetic(input.text);
    return value === null ? null : Math.round(Math.abs(value) * 100);
  },

  /** The fixed category list: picker order, labels, emoji, colors. */
  categories() {
    return {
      expense: CATEGORY_TREE.map((c) => ({ key: c.key, children: c.children?.map((s) => s.key) ?? [] })),
      income: INCOME_CATEGORY_TREE.map((c) => ({ key: c.key, children: c.children?.map((s) => s.key) ?? [] })),
      info: CATEGORY_KEYS.map((key) => ({
        key,
        label: CATEGORY_INFO[key].label,
        fullLabel: CATEGORY_INFO[key].fullLabel,
        emoji: CATEGORY_INFO[key].emoji,
        colors: categoryColor(key) ?? [],
      })),
    };
  },

  /** Table order, keys and cascades the phone needs to apply a sync pull. */
  syncRules() {
    return { tables: SYNC_TABLES, foreignKeys: FOREIGN_KEYS, naturalKeys: NATURAL_KEYS, cascades: LOCAL_CASCADES };
  },
};

export type NativeApi = typeof api;

// Swift's Codable leaves nil fields out of its JSON, while lib/core tells "no
// target" apart by `=== null`: a missing bucket target would turn the whole
// budget into NaN. So fill in the nullable columns it compares that way.
const NULLABLE = ["targetCents", "totalCents", "toAccountId", "payeeId", "color", "dueMonth", "dueWeekday"];

function fillNulls(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(fillNulls);
  if (value === null || typeof value !== "object") return value;
  const out: Record<string, unknown> = {};
  for (const key of NULLABLE) out[key] = null;
  for (const [k, v] of Object.entries(value)) out[k] = fillNulls(v);
  return out;
}

// JSON.stringify writes NaN as null, which would reach the screen as a blank
// rather than an error.
function rejectNaN(key: string, value: unknown): unknown {
  if (typeof value === "number" && !Number.isFinite(value)) throw new Error(`${key || "result"} is not a number`);
  return value;
}

export function call(name: string, json: string): string {
  try {
    if (!Object.prototype.hasOwnProperty.call(api, name)) throw new Error(`unknown function "${name}"`);
    const fn = api[name as keyof NativeApi] as (input: unknown) => unknown;
    return JSON.stringify({ ok: true, value: fn(fillNulls(JSON.parse(json))) ?? null }, rejectNaN);
  } catch (error) {
    return JSON.stringify({ ok: false, error: error instanceof Error ? error.message : String(error) });
  }
}
