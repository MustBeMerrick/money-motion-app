// Runs the sync against a throwaway SQLite file built from schema.prisma, so
// the real Prisma behaviour (unique keys, cascades, @updatedAt) is what's
// tested -- never the dev database.
import { execSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { PrismaClient } from "@prisma/client";
import type { Change } from "./core/sync";
import { applyChanges, normalizeSyncTimestamps, pullChanges, PushRejected, recordDeletions } from "./sync";

let db: PrismaClient;
let dir: string;

beforeAll(() => {
  dir = mkdtempSync(path.join(os.tmpdir(), "mm-sync-test-"));
  const url = `file:${path.join(dir, "test.sqlite")}`;
  execSync("npx prisma db push --skip-generate --schema prisma/schema.prisma", {
    env: { ...process.env, DATABASE_URL: url },
    stdio: "ignore",
  });
  db = new PrismaClient({ datasources: { db: { url } } });
}, 60_000);

afterAll(async () => {
  await db?.$disconnect();
  rmSync(dir, { recursive: true, force: true });
});

beforeEach(async () => {
  // children first, so no foreign key blocks a delete
  await db.transaction.deleteMany();
  await db.billOccurrence.deleteMany();
  await db.billMatchRule.deleteMany();
  await db.bill.deleteMany();
  await db.payee.deleteMany();
  await db.account.deleteMany();
  await db.extraIncome.deleteMany();
  await db.piggyBucket.deleteMany();
  await db.monthPlan.deleteMany();
  await db.deletion.deleteMany();
});

const T0 = new Date("2026-12-19T10:00:00.000Z");
const at = (minutes: number) => new Date(T0.getTime() + minutes * 60_000).toISOString();
const NOW = new Date("2026-12-19T12:00:00.000Z");

async function seedAccount(id = "acc-1", updatedAt = T0) {
  return db.account.create({
    data: { id, name: "Checking", type: "CHECKING", startingBalanceCents: 100_000, updatedAt },
  });
}

async function seedBill(id = "bill-1", updatedAt = T0) {
  return db.bill.create({
    data: { id, name: "Internet", amountCents: 4_348, dueDay: 5, updatedAt },
  });
}

const txn = (id: string, updatedAt: string, data: Record<string, unknown> = {}): Change => ({
  table: "Transaction",
  id,
  op: "upsert",
  updatedAt,
  data: {
    type: "EXPENSE",
    date: "2026-12-19",
    amountCents: 1_250,
    reimbursement: false,
    accountId: "acc-1",
    ...data,
  },
});

describe("push", () => {
  it("creates a transaction made offline, stamped with the phone's edit time", async () => {
    await seedAccount();
    const result = await applyChanges(db, [txn("t-1", at(30))], NOW);
    expect(result).toEqual({ applied: 1, overrides: [], remaps: [], dropped: [] });
    const row = await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } });
    expect(row.amountCents).toBe(1_250);
    expect(row.updatedAt.toISOString()).toBe(at(30));
  });

  it("applies a newer edit and keeps the server's row over an older one", async () => {
    await seedAccount();
    await applyChanges(db, [txn("t-1", at(30))], NOW);

    await applyChanges(db, [txn("t-1", at(40), { amountCents: 2_000 })], NOW);
    expect((await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } })).amountCents).toBe(2_000);

    const stale = await applyChanges(db, [txn("t-1", at(35), { amountCents: 9_999 })], NOW);
    expect(stale.applied).toBe(0);
    expect(stale.overrides).toHaveLength(1);
    expect(stale.overrides[0].row.amountCents).toBe(2_000);
    expect((await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } })).amountCents).toBe(2_000);
  });

  it("is idempotent when the same push is retried", async () => {
    await seedAccount();
    await applyChanges(db, [txn("t-1", at(30))], NOW);
    const retry = await applyChanges(db, [txn("t-1", at(30))], NOW);
    expect(retry.applied).toBe(0);
    expect(await db.transaction.count()).toBe(1);
  });

  it("clamps a phone clock running ahead of the server", async () => {
    await seedAccount();
    await applyChanges(db, [txn("t-1", "2027-01-01T00:00:00.000Z")], NOW);
    const row = await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } });
    expect(row.updatedAt.toISOString()).toBe(NOW.toISOString());
  });

  it("merges an offline payee into the existing one and repoints its transactions", async () => {
    await seedAccount();
    await db.payee.create({ data: { id: "server-costco", name: "Costco", updatedAt: T0 } });

    const result = await applyChanges(
      db,
      [
        // the transaction comes first in the phone's queue; ordering fixes it
        txn("t-1", at(31), { payeeId: "phone-costco" }),
        { table: "Payee", id: "phone-costco", op: "upsert", updatedAt: at(30), data: { name: "Costco", category: "GROCERIES" } },
      ],
      NOW,
    );

    expect(result.remaps).toEqual([{ table: "Payee", clientId: "phone-costco", serverId: "server-costco" }]);
    expect(await db.payee.count()).toBe(1);
    expect((await db.payee.findUniqueOrThrow({ where: { id: "server-costco" } })).category).toBe("GROCERIES");
    expect((await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } })).payeeId).toBe("server-costco");
  });

  it("merges a bill tick made on both sides into the server's occurrence row", async () => {
    await seedBill();
    await db.billOccurrence.create({ data: { id: "web-occ", billId: "bill-1", date: "2026-12-05", hit: true, updatedAt: at(10) } });

    const result = await applyChanges(
      db,
      [{ table: "BillOccurrence", id: "phone-occ", op: "upsert", updatedAt: at(20), data: { billId: "bill-1", date: "2026-12-05", hit: true, paid: true } }],
      NOW,
    );

    expect(result.remaps).toEqual([{ table: "BillOccurrence", clientId: "phone-occ", serverId: "web-occ" }]);
    const occ = await db.billOccurrence.findUniqueOrThrow({ where: { id: "web-occ" } });
    expect(occ).toMatchObject({ hit: true, paid: true });
    expect(await db.billOccurrence.count()).toBe(1);
  });

  it("drops a tick on a bill that was deleted on the web", async () => {
    const result = await applyChanges(
      db,
      [{ table: "BillOccurrence", id: "occ", op: "upsert", updatedAt: at(5), data: { billId: "gone", date: "2026-12-05", hit: true, paid: false } }],
      NOW,
    );
    expect(result.dropped).toEqual([{ table: "BillOccurrence", id: "occ", reason: "Bill gone no longer exists" }]);
    expect(await db.billOccurrence.count()).toBe(0);
  });

  it("clears a payee that no longer exists instead of dropping the transaction", async () => {
    await seedAccount();
    const result = await applyChanges(db, [txn("t-1", at(30), { payeeId: "deleted-payee" })], NOW);
    expect(result.applied).toBe(1);
    expect((await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } })).payeeId).toBeNull();
  });

  it("normalizes a transaction the same way the web form does", async () => {
    await seedAccount();
    await seedAccount("acc-2");
    await applyChanges(db, [txn("t-1", at(30), { type: "TRANSFER", toAccountId: "acc-2", reimbursement: true, category: "GROCERIES", memo: "  " })], NOW);
    const row = await db.transaction.findUniqueOrThrow({ where: { id: "t-1" } });
    expect(row).toMatchObject({ type: "TRANSFER", toAccountId: "acc-2", reimbursement: false, category: null, memo: null });
  });

  it("rejects a malformed row, naming it, and applies nothing from that push", async () => {
    await seedAccount();
    const push = applyChanges(db, [txn("t-ok", at(30)), txn("t-bad", at(31), { category: "NOPE" })], NOW);
    await expect(push).rejects.toBeInstanceOf(PushRejected);
    await expect(push).rejects.toMatchObject({ table: "Transaction", id: "t-bad", reason: expect.stringContaining("category") });
    expect(await db.transaction.count()).toBe(0);
  });

  it("deletes newer than the server row, writes a tombstone, and keeps a newer server row", async () => {
    await seedAccount();
    await applyChanges(db, [txn("t-1", at(30)), txn("t-2", at(30))], NOW);

    const result = await applyChanges(
      db,
      [
        { table: "Transaction", id: "t-1", op: "delete", updatedAt: at(40) },
        { table: "Transaction", id: "t-2", op: "delete", updatedAt: at(20) },
        { table: "Transaction", id: "never-existed", op: "delete", updatedAt: at(40) },
      ],
      NOW,
    );

    expect(result.applied).toBe(1);
    expect(result.overrides.map((o) => o.row.id)).toEqual(["t-2"]);
    expect(await db.transaction.findUnique({ where: { id: "t-1" } })).toBeNull();
    expect(await db.deletion.findMany({ select: { tableName: true, rowId: true } })).toEqual([
      { tableName: "Transaction", rowId: "t-1" },
    ]);
  });

  it("archives an account with history instead of deleting it", async () => {
    await seedAccount();
    await seedAccount("acc-unused");
    await applyChanges(db, [txn("t-1", at(30))], NOW);

    const result = await applyChanges(
      db,
      [
        { table: "Account", id: "acc-1", op: "delete", updatedAt: at(40) },
        { table: "Account", id: "acc-unused", op: "delete", updatedAt: at(40) },
      ],
      NOW,
    );

    expect((await db.account.findUniqueOrThrow({ where: { id: "acc-1" } })).active).toBe(false);
    expect(result.overrides.map((o) => o.row.id)).toEqual(["acc-1"]);
    expect(await db.account.findUnique({ where: { id: "acc-unused" } })).toBeNull();
  });
});

describe("pull", () => {
  it("returns everything on a first pull, and only later changes after that", async () => {
    await seedAccount("acc-old", T0);
    const first = await pullChanges(db, null, NOW);
    expect(first.full).toBe(true);
    expect(first.tables.Account.map((a) => a.id)).toEqual(["acc-old"]);
    expect(first.cursor).toBe(new Date(NOW.getTime() - 5_000).toISOString());

    const since = new Date(first.cursor);
    await seedAccount("acc-new", new Date(NOW.getTime() + 60_000));
    await recordDeletions(db, "Transaction", ["t-gone"]);

    const next = await pullChanges(db, since, new Date(NOW.getTime() + 120_000));
    expect(next.full).toBe(false);
    expect(next.tables.Account.map((a) => a.id)).toEqual(["acc-new"]);
    expect(next.deletions.map((d) => [d.tableName, d.rowId])).toEqual([["Transaction", "t-gone"]]);
  });

  it("picks up web edits through Prisma's @updatedAt", async () => {
    await seedBill("bill-1", T0);
    const since = new Date();
    await db.bill.update({ where: { id: "bill-1" }, data: { amountCents: 5_000 } });
    const next = await pullChanges(db, since);
    expect(next.tables.Bill.map((b) => b.amountCents)).toEqual([5_000]);
  });
});

describe("normalizeSyncTimestamps", () => {
  it("stops rows backfilled by db push from matching every pull", async () => {
    await seedBill("bill-1", T0);
    // what `prisma db push` leaves behind when it adds the column to old rows
    await db.$executeRawUnsafe(`UPDATE "Bill" SET "updatedAt" = '2026-12-19 10:00:00'`);
    const since = new Date("2026-12-19T11:00:00.000Z");
    expect((await pullChanges(db, since)).tables.Bill).toHaveLength(1); // the bug

    expect(await normalizeSyncTimestamps(db)).toBe(1);
    expect((await pullChanges(db, since)).tables.Bill).toHaveLength(0);
    const bill = await db.bill.findUniqueOrThrow({ where: { id: "bill-1" } });
    expect(bill.updatedAt.toISOString()).toBe("2026-12-19T10:00:00.000Z");
    expect(await normalizeSyncTimestamps(db)).toBe(0); // idempotent
  });
});
