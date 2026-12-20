// Pure rules for syncing the phone's local database with the server's. No
// Prisma here: lib/sync.ts applies these against the real database, and the
// phone gets the same rules through the lib/core JS bundle.
//
// The model: the server is the source of truth. The phone pulls every row
// changed since its cursor, then pushes its own pending row changes. A pushed
// change wins only if it is newer than the server's row (last write wins, whole
// row). Single user, so that is enough -- there is no field-level merge.

/** Every synced table, in an order where each one's parents come first. */
export const SYNC_TABLES = [
  "Account",
  "Payee",
  "Bill",
  "BillMatchRule",
  "BillOccurrence",
  "Transaction",
  "ExtraIncome",
  "PiggyBucket",
  "MonthPlan",
] as const;

export type SyncTable = (typeof SYNC_TABLES)[number];

export type ChangeOp = "upsert" | "delete";

/** One row change, as the phone sends it. `updatedAt` is the edit time. */
export interface Change {
  table: SyncTable;
  id: string;
  op: ChangeOp;
  updatedAt: string;
  data?: Record<string, unknown>;
}

export interface ForeignKey {
  field: string;
  table: SyncTable;
  /** A required parent that is gone means the change can't be applied. An
   *  optional one is cleared instead, which is what the server's own delete
   *  would have done to it. */
  required: boolean;
}

export const FOREIGN_KEYS: Record<SyncTable, ForeignKey[]> = {
  Account: [],
  Payee: [{ field: "defaultAccountId", table: "Account", required: false }],
  Bill: [],
  BillMatchRule: [{ field: "billId", table: "Bill", required: true }],
  BillOccurrence: [{ field: "billId", table: "Bill", required: true }],
  Transaction: [
    { field: "accountId", table: "Account", required: true },
    // only set on transfers, where it is just as essential as accountId
    { field: "toAccountId", table: "Account", required: true },
    { field: "payeeId", table: "Payee", required: false },
  ],
  ExtraIncome: [],
  PiggyBucket: [],
  MonthPlan: [],
};

/**
 * Unique keys other than id. Two devices can each create the "same" row (the
 * same bill charge, month, or payee name) with different ids; the server then
 * keeps its own row and tells the phone to adopt that id.
 */
export const NATURAL_KEYS: Partial<Record<SyncTable, string[]>> = {
  BillOccurrence: ["billId", "date"],
  MonthPlan: ["month"],
  Payee: ["name"],
};

/**
 * What the database does on its own when a parent row is deleted. The server
 * writes no tombstones for these rows, so a client applying a pulled deletion
 * must do the same thing locally.
 */
export const LOCAL_CASCADES: Partial<
  Record<SyncTable, { table: SyncTable; field: string; action: "delete" | "setNull" }[]>
> = {
  Bill: [
    { table: "BillOccurrence", field: "billId", action: "delete" },
    { table: "BillMatchRule", field: "billId", action: "delete" },
  ],
  Payee: [{ table: "Transaction", field: "payeeId", action: "setNull" }],
  Account: [{ table: "Payee", field: "defaultAccountId", action: "setNull" }],
};

/**
 * A phone clock running fast would otherwise stamp its edits in the future and
 * win every conflict until real time caught up. Never later than the server.
 */
export function clampToServerTime(changeMs: number, serverNowMs: number): number {
  return Math.min(changeMs, serverNowMs);
}

/**
 * Last write wins. A row the server doesn't have is always applied. A tie is
 * not applied: the only way to tie is the same change arriving twice (a retried
 * push), and the row already holds it.
 */
export function shouldApply(serverUpdatedAtMs: number | null, changeUpdatedAtMs: number): boolean {
  return serverUpdatedAtMs === null || changeUpdatedAtMs > serverUpdatedAtMs;
}

/**
 * Upserts first, parents before children, so a new transaction's account and
 * payee already exist when it lands. Then deletes, children before parents, so
 * a transaction goes before the account it was charged to. Within a table the
 * phone's own order (its edit order) is kept.
 */
export function orderChanges(changes: Change[]): Change[] {
  const rank = (t: SyncTable) => SYNC_TABLES.indexOf(t);
  const upserts = changes.filter((c) => c.op === "upsert");
  const deletes = changes.filter((c) => c.op === "delete");
  // Array.prototype.sort is stable, which is what keeps the edit order
  upserts.sort((a, b) => rank(a.table) - rank(b.table));
  deletes.sort((a, b) => rank(b.table) - rank(a.table));
  return [...upserts, ...deletes];
}

/** clientId -> serverId, per table, for rows merged by natural key. */
export type Remaps = Partial<Record<SyncTable, Record<string, string>>>;

/**
 * Points a row's foreign keys at the server's ids. A payee the phone created
 * offline may have been merged into an existing one earlier in the same push,
 * and the transactions that name it have to follow.
 */
export function remapForeignKeys(
  table: SyncTable,
  data: Record<string, unknown>,
  remaps: Remaps,
): Record<string, unknown> {
  let out = data;
  for (const fk of FOREIGN_KEYS[table]) {
    const value = data[fk.field];
    const mapped = typeof value === "string" ? remaps[fk.table]?.[value] : undefined;
    if (mapped) {
      if (out === data) out = { ...data };
      out[fk.field] = mapped;
    }
  }
  return out;
}

/** Pick a row's natural-key fields, or null if the table has none. */
export function naturalKeyOf(
  table: SyncTable,
  data: Record<string, unknown>,
): Record<string, unknown> | null {
  const fields = NATURAL_KEYS[table];
  if (!fields) return null;
  const key: Record<string, unknown> = {};
  for (const f of fields) {
    if (data[f] === undefined || data[f] === null) return null;
    key[f] = data[f];
  }
  return key;
}
