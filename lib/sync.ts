// Server side of the phone sync: pull (rows changed since a cursor, plus
// tombstones) and push (apply the phone's row changes, last write wins). The
// rules themselves live in lib/core/sync.ts; this file applies them to Prisma.
//
// Every function takes the Prisma client as an argument so tests can run them
// against a throwaway database (lib/sync.test.ts).
import { z } from "zod";
import type { Prisma, PrismaClient } from "@prisma/client";
import { CATEGORY_KEYS } from "@/lib/core/categories";
import {
  clampToServerTime,
  FOREIGN_KEYS,
  naturalKeyOf,
  orderChanges,
  remapForeignKeys,
  shouldApply,
  SYNC_TABLES,
  type Change,
  type Remaps,
  type SyncTable,
} from "@/lib/core/sync";

type Db = PrismaClient | Prisma.TransactionClient;
type Row = Record<string, unknown> & { id: string; updatedAt: Date };

// Each table goes through the same handful of calls, so they are reached by
// name rather than written out nine times.
interface Delegate {
  findUnique(args: { where: Record<string, unknown> }): Promise<Row | null>;
  findFirst(args: { where: Record<string, unknown> }): Promise<Row | null>;
  findMany(args: { where: Record<string, unknown> }): Promise<Row[]>;
  create(args: { data: Record<string, unknown> }): Promise<Row>;
  update(args: { where: { id: string }; data: Record<string, unknown> }): Promise<Row>;
  delete(args: { where: { id: string } }): Promise<Row>;
}

const DELEGATE_NAME: Record<SyncTable, string> = {
  Account: "account",
  Payee: "payee",
  Bill: "bill",
  BillMatchRule: "billMatchRule",
  BillOccurrence: "billOccurrence",
  Transaction: "transaction",
  ExtraIncome: "extraIncome",
  PiggyBucket: "piggyBucket",
  MonthPlan: "monthPlan",
};

function delegate(db: Db, table: SyncTable): Delegate {
  return (db as unknown as Record<string, Delegate>)[DELEGATE_NAME[table]];
}

// --- row validation ---
//
// A pushed upsert carries the whole row. Field names are Prisma's (e.g.
// startingBalanceCents, totalCents), not the underlying column names. id and
// updatedAt come from the change itself, so they are not part of the row.
// Optional columns may be null or left out (Swift's Codable omits nil).

const int = z.number().int();
const isoDate = z.string().regex(/^\d{4}-\d{2}-\d{2}$/);
const isoMonth = z.string().regex(/^\d{4}-\d{2}$/);
const category = z.enum(CATEGORY_KEYS);
const createdAt = z.coerce.date().optional();
const opt = <T extends z.ZodType>(schema: T) => schema.nullish().transform((v) => v ?? null);

const ROW_SCHEMAS: Record<SyncTable, z.ZodType<Record<string, unknown>>> = {
  Account: z.object({
    name: z.string().trim().min(1),
    type: z.enum(["CASH", "CHECKING", "SAVINGS", "CREDIT"]),
    startingBalanceCents: int,
    color: opt(z.string()),
    color2: opt(z.string()),
    sortOrder: int,
    active: z.boolean(),
    createdAt,
  }),
  Payee: z.object({
    name: z.string().trim().min(1),
    category: opt(category),
    defaultAccountId: opt(z.string()),
    createdAt,
  }),
  Bill: z.object({
    name: z.string().trim().min(1),
    amountCents: int,
    shared: z.boolean(),
    reimburseCents: int,
    frequency: z.enum(["WEEKLY", "MONTHLY", "YEARLY"]),
    dueDay: int.min(1).max(31),
    dueMonth: opt(int.min(1).max(12)),
    dueWeekday: opt(int.min(0).max(6)),
    color: opt(z.string()),
    active: z.boolean(),
    createdAt,
  }),
  BillMatchRule: z.object({
    billId: z.string().min(1),
    payee: opt(z.string()),
    category: opt(category),
    amountCents: opt(int),
    matchAll: z.boolean(),
    sortOrder: int,
  }),
  BillOccurrence: z.object({
    billId: z.string().min(1),
    date: isoDate,
    hit: z.boolean(),
    paid: z.boolean(),
  }),
  // same normalization as saveTransaction in app/actions.ts
  Transaction: z
    .object({
      type: z.enum(["EXPENSE", "INCOME", "TRANSFER"]),
      date: isoDate,
      amountCents: int.positive(),
      reimbursement: z.boolean(),
      accountId: z.string().min(1),
      toAccountId: opt(z.string()),
      payeeId: opt(z.string()),
      category: opt(category),
      memo: opt(z.string()),
      createdAt,
    })
    .refine((t) => t.type !== "TRANSFER" || (t.toAccountId && t.toAccountId !== t.accountId), {
      message: "Transfer needs a different destination account",
    })
    .transform((t) => ({
      ...t,
      reimbursement: t.type === "EXPENSE" && t.reimbursement,
      toAccountId: t.type === "TRANSFER" ? t.toAccountId : null,
      payeeId: t.type === "TRANSFER" ? null : t.payeeId,
      category: t.type === "TRANSFER" ? null : t.category,
      memo: t.memo?.trim() || null,
    })),
  ExtraIncome: z.object({
    source: z.string().trim().min(1),
    expectedCents: int,
    receivedCents: int,
    sortOrder: int,
    createdAt,
  }),
  PiggyBucket: z.object({
    name: z.string().trim().min(1),
    kind: z.enum(["SPREAD", "SAVE"]),
    startedOn: opt(isoDate),
    startDate: isoDate,
    principalCents: int,
    ratePerDayCents: int,
    targetCents: opt(int),
    totalCents: opt(int),
    archived: z.boolean(),
    createdAt,
  }),
  MonthPlan: z.object({
    month: isoMonth,
    salaryMidCents: int,
    salaryMidReceived: z.boolean(),
    salaryEndCents: int,
    salaryEndReceived: z.boolean(),
    savingsCents: int,
  }),
};

export const changeSchema = z.object({
  table: z.enum(SYNC_TABLES),
  id: z.string().min(1),
  op: z.enum(["upsert", "delete"]),
  updatedAt: z.iso.datetime({ offset: true }),
  data: z.record(z.string(), z.unknown()).optional(),
});

export const pushSchema = z.object({
  changes: z.array(changeSchema).max(10_000),
});

// --- timestamp repair ---

/**
 * `prisma db push` fills a newly added DateTime column on existing rows with
 * SQLite's CURRENT_TIMESTAMP, which is stored as TEXT -- while Prisma itself
 * stores integer milliseconds. SQLite sorts every TEXT value above every
 * number, so those rows would match `updatedAt >= since` on every pull,
 * forever. This rewrites them as Prisma-style integers. Idempotent; runs after
 * every db push (scripts/normalize-sync-timestamps.ts).
 */
export async function normalizeSyncTimestamps(db: PrismaClient): Promise<number> {
  const columns = [...SYNC_TABLES.map((t) => [t, "updatedAt"]), ["Deletion", "deletedAt"]];
  let fixed = 0;
  for (const [table, column] of columns) {
    // names come from the constant list above, never from input
    fixed += await db.$executeRawUnsafe(
      `UPDATE "${table}" SET "${column}" = CAST(strftime('%s', "${column}") AS INTEGER) * 1000 WHERE typeof("${column}") = 'text'`,
    );
  }
  return fixed;
}

// --- tombstones ---

/** Record hard deletes so the phone's next pull removes its copies. */
export async function recordDeletions(db: Db, table: SyncTable, ids: string[]) {
  if (ids.length === 0) return;
  await db.deletion.createMany({ data: ids.map((rowId) => ({ tableName: table, rowId })) });
}

// --- pull ---

// The next cursor starts a little before this pull did, so a write that was
// committing while the pull ran is picked up next time. Sending a row twice is
// harmless: the phone applies pulled rows idempotently.
const CURSOR_OVERLAP_MS = 5_000;

export interface PullResult {
  cursor: string;
  /** true when `since` was absent: the phone should replace everything */
  full: boolean;
  tables: Record<SyncTable, Row[]>;
  deletions: { tableName: string; rowId: string; deletedAt: Date }[];
}

export async function pullChanges(db: PrismaClient, since: Date | null, now = new Date()): Promise<PullResult> {
  const cursor = new Date(now.getTime() - CURSOR_OVERLAP_MS).toISOString();
  const where = since ? { updatedAt: { gte: since } } : {};
  // one read transaction, so every table is read from the same snapshot
  return db.$transaction(async (tx) => {
    const tables = {} as Record<SyncTable, Row[]>;
    for (const table of SYNC_TABLES) {
      tables[table] = await delegate(tx, table).findMany({ where });
    }
    const deletions = since
      ? await tx.deletion.findMany({
          where: { deletedAt: { gte: since } },
          select: { tableName: true, rowId: true, deletedAt: true },
          orderBy: { deletedAt: "asc" },
        })
      : [];
    return { cursor, full: since === null, tables, deletions };
  });
}

// --- push ---

export interface PushResult {
  applied: number;
  /** Rows where the server's copy won. The phone replaces its row with these
   *  (after applying remaps). An archived-instead-of-deleted account lands
   *  here too. */
  overrides: { table: SyncTable; row: Row }[];
  /** Rows the server already had under another id (same natural key). The
   *  phone renames its row, and every reference to it, to serverId. */
  remaps: { table: SyncTable; clientId: string; serverId: string }[];
  /** Changes that could not be applied because a row they need is gone
   *  (e.g. ticking a bill deleted on the web). The phone deletes them. */
  dropped: { table: SyncTable; id: string; reason: string }[];
}

/**
 * Applies the phone's changes in one transaction: all of them land, or none.
 * Throws PushRejected, naming the change, if a row is malformed.
 */
/**
 * One pushed row the server won't take. The whole push is refused, and the
 * phone sets this change aside (showing the reason) so the rest can go through.
 */
export class PushRejected extends Error {
  readonly table: SyncTable;
  readonly id: string;
  readonly reason: string;

  constructor(change: Change, error: z.ZodError) {
    const reason = error.issues.map((i) => (i.path.length ? `${i.path.join(".")}: ${i.message}` : i.message)).join("; ");
    super(`${change.table} ${change.id}: ${reason}`);
    this.table = change.table;
    this.id = change.id;
    this.reason = reason;
  }
}

export async function applyChanges(db: PrismaClient, changes: Change[], now = new Date()): Promise<PushResult> {
  const result: PushResult = { applied: 0, overrides: [], remaps: [], dropped: [] };
  const remaps: Remaps = {};
  await db.$transaction(
    async (tx) => {
      for (const change of orderChanges(changes)) {
        const ts = new Date(clampToServerTime(Date.parse(change.updatedAt), now.getTime()));
        if (change.op === "upsert") await applyUpsert(tx, change, ts, remaps, result);
        else await applyDelete(tx, change, ts, remaps, result);
      }
    },
    // a first push after a long offline stretch can be a few thousand rows
    { timeout: 30_000 },
  );
  return result;
}

async function applyUpsert(tx: Db, change: Change, ts: Date, remaps: Remaps, result: PushResult) {
  const { table } = change;
  const parsed = ROW_SCHEMAS[table].safeParse(change.data ?? {});
  if (!parsed.success) throw new PushRejected(change, parsed.error);
  let data = remapForeignKeys(table, parsed.data, remaps);

  for (const fk of FOREIGN_KEYS[table]) {
    const ref = data[fk.field];
    if (typeof ref !== "string") continue;
    if (await delegate(tx, fk.table).findUnique({ where: { id: ref } })) continue;
    if (fk.required) {
      result.dropped.push({ table, id: change.id, reason: `${fk.table} ${ref} no longer exists` });
      return;
    }
    data = { ...data, [fk.field]: null };
  }

  const rows = delegate(tx, table);
  let existing = await rows.findUnique({ where: { id: change.id } });
  let id = change.id;
  if (!existing) {
    const key = naturalKeyOf(table, data);
    existing = key ? await rows.findFirst({ where: key }) : null;
    if (existing) {
      id = existing.id;
      (remaps[table] ??= {})[change.id] = id;
      result.remaps.push({ table, clientId: change.id, serverId: id });
    }
  }

  if (!existing) {
    await rows.create({ data: { ...data, id, updatedAt: ts } });
    result.applied++;
  } else if (shouldApply(existing.updatedAt.getTime(), ts.getTime())) {
    await rows.update({ where: { id }, data: { ...data, updatedAt: ts } });
    result.applied++;
  } else {
    result.overrides.push({ table, row: existing });
  }
}

async function applyDelete(tx: Db, change: Change, ts: Date, remaps: Remaps, result: PushResult) {
  const { table } = change;
  const id = remaps[table]?.[change.id] ?? change.id;
  const rows = delegate(tx, table);
  const existing = await rows.findUnique({ where: { id } });
  // already gone (deleted on the web too, or a retried push): nothing to do
  if (!existing) return;

  if (!shouldApply(existing.updatedAt.getTime(), ts.getTime())) {
    result.overrides.push({ table, row: existing });
    return;
  }

  // same rule as deleteAccount in app/actions.ts: an account with history is
  // archived, never deleted
  if (table === "Account") {
    const used = await (tx as Prisma.TransactionClient).transaction.count({
      where: { OR: [{ accountId: id }, { toAccountId: id }] },
    });
    if (used > 0) {
      const row = await rows.update({ where: { id }, data: { active: false, updatedAt: ts } });
      result.overrides.push({ table, row });
      return;
    }
  }

  await rows.delete({ where: { id } });
  await recordDeletions(tx, table, [id]);
  result.applied++;
}
