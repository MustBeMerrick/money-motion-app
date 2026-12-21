import { NextResponse } from "next/server";
import { ZodError } from "zod";
import { prisma } from "@/lib/prisma";
import { applyChanges, PushRejected, pushSchema } from "@/lib/sync";

export const dynamic = "force-dynamic";

// POST /api/sync/push  { changes: Change[] }
// All of a push lands or none of it does. The response says which rows the
// server kept over the phone's (overrides), which ids to adopt (remaps), and
// which changes were dropped -- see PushResult in lib/sync.ts. A row the server
// won't take refuses the push with 400 and `rejected` naming it.
export async function POST(request: Request) {
  try {
    const { changes } = pushSchema.parse(await request.json());
    return NextResponse.json(await applyChanges(prisma, changes));
  } catch (error) {
    if (error instanceof PushRejected) {
      return NextResponse.json(
        { error: "Invalid push", rejected: { table: error.table, id: error.id, reason: error.reason } },
        { status: 400 },
      );
    }
    if (error instanceof ZodError || error instanceof SyntaxError) {
      return NextResponse.json(
        { error: "Invalid push", issues: error instanceof ZodError ? error.issues : undefined },
        { status: 400 },
      );
    }
    throw error;
  }
}
