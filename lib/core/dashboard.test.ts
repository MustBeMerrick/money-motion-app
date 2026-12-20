import { describe, expect, it } from "vitest";
import { billsInMonth, checkingBeforePayday, startingPlan, withBalances, type AccountRow, type BillRow, type LedgerRow } from "./dashboard";

const checking: AccountRow = { id: "chk", type: "CHECKING", color: "#111", active: true, startingBalanceCents: 100_000 };
const card: AccountRow = { id: "cc", type: "CREDIT", color: "#222", active: true, startingBalanceCents: -50_000 };

const entry = (over: Partial<LedgerRow>): LedgerRow => ({
  type: "EXPENSE", amountCents: 1_000, reimbursement: false, accountId: "chk", toAccountId: null, ...over,
});
const bill = (over: Partial<BillRow>): BillRow => ({
  id: "b", name: "Bill", amountCents: 10_000, shared: false, reimburseCents: 0, frequency: "MONTHLY",
  dueDay: 5, dueMonth: null, dueWeekday: null, color: "#111", occurrences: [], ...over,
});

describe("withBalances", () => {
  it("nets every kind of transaction onto the starting balance", () => {
    const [chk, cc] = withBalances([checking, card], [
      entry({}),
      entry({ reimbursement: true, amountCents: 400 }),
      entry({ type: "INCOME", amountCents: 5_000 }),
      entry({ type: "TRANSFER", amountCents: 20_000, toAccountId: "cc" }), // pay the card
    ]);
    expect(chk.balanceCents).toBe(100_000 - 1_000 + 400 + 5_000 - 20_000);
    expect(cc.balanceCents).toBe(-30_000);
  });
});

describe("billsInMonth", () => {
  it("folds stored ticks onto due dates and ignores other months' rows", () => {
    const [b] = billsInMonth([bill({ occurrences: [
      { date: "2026-11-05", hit: true, paid: true },
      { date: "2026-12-05", hit: true, paid: false },
    ] })], "2026-12");
    expect(b.occurrences).toEqual([{ date: "2026-12-05", hit: true, paid: false }]);
    expect(b).toMatchObject({ hit: true, paid: false });
  });

  it("a weekly bill is hit only once every charge is", () => {
    const weekly = bill({ frequency: "WEEKLY", dueWeekday: 0, occurrences: [{ date: "2026-12-06", hit: true, paid: false }] });
    const [b] = billsInMonth([weekly], "2026-12");
    expect(b.occurrences.map((o) => o.hit)).toEqual([true, false, false, false]);
    expect(b.hit).toBe(false);
  });
});

describe("startingPlan", () => {
  it("carries amounts into a new month but not the received flags", () => {
    expect(startingPlan("2027-01", { salaryMidCents: 1, salaryEndCents: 2, savingsCents: 3 })).toEqual({
      month: "2027-01", salaryMidCents: 1, salaryMidReceived: false, salaryEndCents: 2, salaryEndReceived: false, savingsCents: 3,
    });
    expect(startingPlan("2027-01", null).salaryMidCents).toBe(0);
  });
});

describe("checkingBeforePayday", () => {
  const rent = bill({ id: "rent", name: "Rent", dueDay: 31, amountCents: 80_000 });
  const car = bill({ id: "car", name: "Car", dueDay: 10, amountCents: 30_000 });
  const other = bill({ id: "other", color: "#222", dueDay: 10 });
  const base = { accounts: [card, checking], transactions: [], bills: [rent, car, other] };

  it("counts unhit bills in Checking's color, due before payday", () => {
    const r = checkingBeforePayday({ ...base, today: "2026-12-20", plan: null })!;
    expect(r).toMatchObject({ payday: "2026-12-31", balanceCents: 100_000, billsCents: 30_000, remainingCents: 70_000 });
  });

  it("reaches into next month once the month-end paycheck has landed", () => {
    const r = checkingBeforePayday({ ...base, today: "2026-12-30", plan: { salaryMidReceived: true, salaryEndReceived: true } })!;
    expect(r.payday).toBe("2027-01-15");
    expect(r.charges.map((c) => `${c.name} ${c.date}`)).toEqual(["Car 2026-12-10", "Rent 2026-12-31", "Car 2027-01-10"]);
  });

  it("is null without a colored, active Checking account", () => {
    expect(checkingBeforePayday({ ...base, accounts: [card, { ...checking, active: false }], today: "2026-12-20", plan: null })).toBeNull();
  });
});
