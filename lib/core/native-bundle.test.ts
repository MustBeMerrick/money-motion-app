// Tests the iPhone app's core.js as built, against the same spreadsheet
// numbers as core.test.ts: first in a bare JS context (no Node globals), then
// in Apple's own JavaScriptCore when this is a Mac.
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import vm from "node:vm";
import { beforeAll, describe, expect, it } from "vitest";
import { BUNDLE_PATH, buildCoreBundle } from "../../scripts/build-core-bundle";

const JSC = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc";

let code: string;
let raw: (name: string, json: string) => { ok: boolean; value?: unknown; error?: string };
const call = (name: string, input: unknown = {}) => {
  const r = raw(name, JSON.stringify(input));
  if (!r.ok) throw new Error(r.error);
  return r.value;
};

beforeAll(async () => {
  code = await buildCoreBundle();
  const context = vm.createContext({});
  vm.runInContext(code, context);
  raw = (name, json) =>
    JSON.parse(vm.runInContext(`MoneyMotionCore.call(${JSON.stringify(name)}, ${JSON.stringify(json)})`, context));
});

// The sheet on 2026-08-16, as the phone's own rows. Nullable columns are left
// out, the way Swift's Codable encodes nil.
const TODAY = "2026-08-16";
const ring = { id: "ring", kind: "SPREAD", archived: false, startDate: "2026-06-23", principalCents: 189_000, ratePerDayCents: -1_400, targetCents: 0, totalCents: 319_000 };
const clothes = { id: "clothes", kind: "SAVE", archived: false, startDate: "2026-03-21", principalCents: -14_000, ratePerDayCents: -100 };
const bill = (id: string, dueDay: number, amountCents: number, reimburseCents = 0, over = {}) => ({
  id, name: id, active: true, shared: reimburseCents > 0, amountCents, reimburseCents, frequency: "MONTHLY", dueDay, ...over,
});
const dashboard = {
  today: TODAY,
  accounts: [
    { id: "cash", type: "CASH", active: true, startingBalanceCents: 20_000 },
    { id: "checking", type: "CHECKING", active: true, color: "#111", startingBalanceCents: 350_000 },
    { id: "card", type: "CREDIT", active: true, startingBalanceCents: -100_000 },
  ],
  // bring the balances to the sheet's 3,520.18 and -1,134.00
  transactions: [
    { type: "INCOME", amountCents: 2_018, reimbursement: false, accountId: "checking" },
    { type: "EXPENSE", amountCents: 13_400, reimbursement: false, accountId: "card" },
  ],
  plans: [{ month: "2026-07", salaryMidCents: 260_000, salaryMidReceived: true, salaryEndCents: 260_000, salaryEndReceived: true, savingsCents: 100_000 }],
  bills: [
    bill("streaming", 6, 9_900, 9_900),
    bill("utilities", 16, 26_700, 13_350),
    bill("gym", 20, 4_500, 0, { color: "#111" }),
    bill("yearly", 1, 99_900, 0, { frequency: "YEARLY", dueMonth: 2 }),
    bill("cancelled", 3, 50_000, 0, { active: false }),
  ],
  occurrences: [{ billId: "streaming", date: "2026-08-06", hit: true, paid: false }],
  extras: [{ expectedCents: 12_000, receivedCents: 0 }, { expectedCents: 8_500, receivedCents: 3_500 }],
  buckets: [ring, clothes, { ...ring, id: "old", archived: true }],
};

const ticks = {
  transaction: { type: "EXPENSE", reimbursement: false, payeeName: "Netflix", amountCents: 999, date: "2026-08-08" },
  bills: [bill("netflix", 5, 999)],
  rules: [{ billId: "netflix", payee: "netflix", matchAll: true }],
};

const CALLS: [string, unknown][] = [
  ["dashboard", dashboard],
  ["dashboard", { ...dashboard, today: "2026-08-31" }],
  ["dashboard", { ...dashboard, today: "2027-02-28" }],
  ["billsInMonth", { month: "2027-02", bills: dashboard.bills, occurrences: [] }],
  ["billTicks", ticks],
  ["buckets", { date: TODAY, buckets: [ring, clothes] }],
  ["dayExpense", { rows: [{ amountCents: 1_100, reimbursement: false, payeeId: "a" }, { amountCents: 5_000, reimbursement: true }] }],
  ["payDates", { month: "2026-08" }],
  ["amountCents", { text: "12.50+3.25*2" }],
  ["amountCents", { text: "1/0" }],
  ["categories", {}],
  ["syncRules", {}],
  ["nope", {}],
];

describe("core.js for the iPhone app", () => {
  it("is up to date (run `npm run core:bundle` and commit the result)", () => {
    expect(existsSync(BUNDLE_PATH) && readFileSync(BUNDLE_PATH, "utf8") === code).toBe(true);
  });

  it("reproduces the spreadsheet's month from stored rows", () => {
    const d = call("dashboard", dashboard) as Record<string, never> & { snapshot: Record<string, number> };
    expect(d.balances).toEqual([
      { id: "cash", balanceCents: 20_000 },
      { id: "checking", balanceCents: 352_018 },
      { id: "card", balanceCents: -113_400 },
    ]);
    const income = 372_018 + 520_000 + 20_500 + 9_900;
    const expenses = -113_400 - 17_850 - 100_000;
    expect(d.snapshot).toMatchObject({
      daysLeft: 16,
      piggyNetCents: 113_400 - 28_800,
      recurringTotalCents: 41_100,
      plannedIncomeCents: income,
      plannedExpensesCents: expenses,
      plannedNetCents: income + expenses + 84_600,
      dailyBudgetCents: Math.floor((income + expenses + 84_600) / 16),
    });
    // August has no plan yet: July's amounts carry over, paychecks unreceived
    expect(d.planExists).toBe(false);
    expect(d.plan).toMatchObject({ month: "2026-08", salaryMidCents: 260_000, salaryMidReceived: false });
    expect(d.checking).toMatchObject({ payday: "2026-08-31", billsCents: 4_500, remainingCents: 347_518 });
  });

  it("reproduces the sheet's piggy columns, with nil fields left out", () => {
    expect(call("buckets", { date: TODAY, buckets: [ring, clothes] })).toMatchObject([
      { id: "ring", valueCents: 113_400, daysLeft: 81, completionDate: "2026-11-05", remainingCents: -113_400, complete: false },
      { id: "clothes", valueCents: -28_800, daysLeft: null, completionDate: null, progress: null, remainingCents: null },
    ]);
  });

  it("finds the bill a transaction ticks", () => {
    expect(call("billTicks", ticks)).toEqual([{ billId: "netflix", date: "2026-08-05", field: "hit" }]);
  });

  it("does the amount field's arithmetic", () => {
    expect(call("amountCents", { text: "12.50+3.25*2" })).toBe(1_900);
    expect(call("amountCents", { text: "12.50+" })).toBeNull();
  });

  it("reports errors instead of throwing or passing NaN along", () => {
    expect(raw("nope", "{}")).toEqual({ ok: false, error: 'unknown function "nope"' });
    expect(raw("toString", "{}").ok).toBe(false);
    expect(raw("dashboard", "not json").ok).toBe(false);
    const broken = { ...ring, ratePerDayCents: undefined };
    expect(raw("buckets", JSON.stringify({ date: TODAY, buckets: [broken] })).error).toMatch(/not a number/);
  });

  it.skipIf(!existsSync(JSC))("gives the same answers in Apple's JavaScriptCore", () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "mm-core-"));
    try {
      const args = CALLS.map(([name, input]) => [name, JSON.stringify(input)]);
      writeFileSync(path.join(dir, "core.js"), code);
      writeFileSync(
        path.join(dir, "run.js"),
        `for (const [n, j] of ${JSON.stringify(args)}) print(MoneyMotionCore.call(n, j));`,
      );
      const lines = execFileSync(JSC, [path.join(dir, "core.js"), path.join(dir, "run.js")], { encoding: "utf8" }).trim().split("\n");
      expect(lines.map((l) => JSON.parse(l))).toEqual(args.map(([n, j]) => raw(n, j)));
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
