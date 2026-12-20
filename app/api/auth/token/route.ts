import { NextResponse } from "next/server";
import { verifyPassword } from "@/lib/auth/password";
import { createSessionToken, DEVICE_TOKEN_DURATION_MS } from "@/lib/auth/session-token";
import { clientIp, isLockedOut, recordFailedAttempt, clearAttempts } from "@/lib/auth/rate-limit";

// The phone app's sign-in: the same password as the web login, but the token
// comes back in the body (for the Keychain) instead of as a cookie. The app
// then sends it as `Authorization: Bearer <token>`, which proxy.ts accepts.
export async function POST(request: Request) {
  const ip = clientIp(request);

  if (isLockedOut(ip)) {
    return NextResponse.json({ error: "Too many attempts. Try again in 15 minutes." }, { status: 429 });
  }

  const storedHash = process.env.AUTH_PASSWORD_HASH;
  if (!storedHash) {
    return NextResponse.json({ error: "Password login is not configured" }, { status: 500 });
  }

  const { password } = (await request.json().catch(() => ({}))) as { password?: string };
  if (!password || !verifyPassword(password, storedHash)) {
    recordFailedAttempt(ip);
    return NextResponse.json({ error: "Incorrect password" }, { status: 401 });
  }

  clearAttempts(ip);
  const { token, expiresAt } = createSessionToken(DEVICE_TOKEN_DURATION_MS);
  return NextResponse.json({ token, expiresAt: expiresAt.toISOString() });
}
