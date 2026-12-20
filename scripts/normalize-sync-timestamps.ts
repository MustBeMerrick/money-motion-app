// Runs after every `prisma db push` (npm run db:push locally, the migrate
// service on the server): repairs DateTime values db push backfilled as TEXT,
// which would otherwise make the phone sync re-send those rows on every pull.
// See normalizeSyncTimestamps in lib/sync.ts. Safe to re-run.
import { PrismaClient } from "@prisma/client";
import { normalizeSyncTimestamps } from "../lib/sync";

const prisma = new PrismaClient();

normalizeSyncTimestamps(prisma)
  .then((fixed) => console.log(`sync timestamps: ${fixed} row(s) normalized`))
  .finally(() => prisma.$disconnect());
