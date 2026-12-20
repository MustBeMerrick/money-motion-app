import { NextRequest, NextResponse } from "next/server";
import { z } from "zod";
import { prisma } from "@/lib/prisma";
import { pullChanges } from "@/lib/sync";

export const dynamic = "force-dynamic";

// GET /api/sync/pull?since=<cursor>
// No `since` = first sync: every row, and the phone replaces its whole store.
// With `since` = rows changed at or after it, plus deletions. Either way the
// response carries the `cursor` to send next time.
export async function GET(request: NextRequest) {
  const raw = request.nextUrl.searchParams.get("since");
  const since = raw === null ? null : z.iso.datetime({ offset: true }).safeParse(raw);
  if (since && !since.success) {
    return NextResponse.json({ error: "since must be an ISO date-time" }, { status: 400 });
  }
  return NextResponse.json(await pullChanges(prisma, since ? new Date(since.data) : null));
}
