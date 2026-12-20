import { describe, expect, it } from "vitest";
import {
  clampToServerTime,
  FOREIGN_KEYS,
  LOCAL_CASCADES,
  naturalKeyOf,
  orderChanges,
  remapForeignKeys,
  shouldApply,
  SYNC_TABLES,
  type Change,
} from "./sync";

const change = (table: Change["table"], id: string, op: Change["op"] = "upsert"): Change => ({
  table,
  id,
  op,
  updatedAt: "2026-12-19T12:00:00.000Z",
});

describe("shouldApply (last write wins)", () => {
  it("applies a row the server has never seen", () => {
    expect(shouldApply(null, 1_000)).toBe(true);
  });
  it("applies a newer edit and refuses an older one", () => {
    expect(shouldApply(1_000, 2_000)).toBe(true);
    expect(shouldApply(2_000, 1_000)).toBe(false);
  });
  it("treats a tie as the same change pushed twice", () => {
    expect(shouldApply(1_000, 1_000)).toBe(false);
  });
});

describe("clampToServerTime", () => {
  it("keeps a past edit time", () => {
    expect(clampToServerTime(1_000, 5_000)).toBe(1_000);
  });
  it("pulls a fast phone clock back to the server's now", () => {
    expect(clampToServerTime(9_000, 5_000)).toBe(5_000);
  });
});

describe("orderChanges", () => {
  it("puts parents before children for upserts, and children first for deletes", () => {
    const ordered = orderChanges([
      change("Account", "a1", "delete"),
      change("Transaction", "t1"),
      change("Transaction", "t2", "delete"),
      change("Payee", "p1"),
      change("Account", "a2"),
    ]);
    expect(ordered.map((c) => `${c.op}:${c.id}`)).toEqual([
      "upsert:a2",
      "upsert:p1",
      "upsert:t1",
      "delete:t2",
      "delete:a1",
    ]);
  });

  it("keeps the phone's edit order within a table", () => {
    const ordered = orderChanges([change("Transaction", "t3"), change("Transaction", "t1"), change("Transaction", "t2")]);
    expect(ordered.map((c) => c.id)).toEqual(["t3", "t1", "t2"]);
  });

  it("does not reorder the caller's array", () => {
    const input = [change("Transaction", "t1"), change("Account", "a1")];
    orderChanges(input);
    expect(input.map((c) => c.id)).toEqual(["t1", "a1"]);
  });
});

describe("remapForeignKeys", () => {
  it("points a transaction at the payee the server merged it into", () => {
    const data = { accountId: "acc", payeeId: "phone-payee", amountCents: 500 };
    const out = remapForeignKeys("Transaction", data, { Payee: { "phone-payee": "server-payee" } });
    expect(out).toEqual({ accountId: "acc", payeeId: "server-payee", amountCents: 500 });
    expect(data.payeeId).toBe("phone-payee"); // input untouched
  });

  it("leaves rows alone when nothing they reference was remapped", () => {
    const data = { accountId: "acc", payeeId: null };
    expect(remapForeignKeys("Transaction", data, { Payee: { other: "x" } })).toBe(data);
  });
});

describe("naturalKeyOf", () => {
  it("picks the unique key of tables that have one", () => {
    expect(naturalKeyOf("BillOccurrence", { billId: "b", date: "2026-12-01", hit: true })).toEqual({
      billId: "b",
      date: "2026-12-01",
    });
    expect(naturalKeyOf("Payee", { name: "Costco" })).toEqual({ name: "Costco" });
    expect(naturalKeyOf("MonthPlan", { month: "2026-12" })).toEqual({ month: "2026-12" });
  });

  it("returns null for tables without one, or an incomplete key", () => {
    expect(naturalKeyOf("Transaction", { date: "2026-12-01" })).toBeNull();
    expect(naturalKeyOf("BillOccurrence", { billId: "b" })).toBeNull();
  });
});

describe("table metadata", () => {
  it("lists every parent before the tables that reference it", () => {
    for (const table of SYNC_TABLES) {
      for (const fk of FOREIGN_KEYS[table]) {
        expect(SYNC_TABLES.indexOf(fk.table)).toBeLessThan(SYNC_TABLES.indexOf(table));
      }
    }
  });

  it("covers every optional foreign key with a local set-null cascade", () => {
    for (const table of SYNC_TABLES) {
      for (const fk of FOREIGN_KEYS[table].filter((f) => !f.required)) {
        const cascades = LOCAL_CASCADES[fk.table] ?? [];
        expect(cascades).toContainEqual({ table, field: fk.field, action: "setNull" });
      }
    }
  });
});
