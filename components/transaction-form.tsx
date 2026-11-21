"use client";

import { useCallback, useEffect, useImperativeHandle, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { Check, ChevronDown, Delete, Plus, X } from "lucide-react";
import type { Account, Payee, TransactionType } from "@prisma/client";
import { getTransactionFormOptions, saveTransaction } from "@/app/actions";
import { evaluateArithmetic } from "@/lib/core/arithmetic";
import {
  CATEGORY_TREE,
  INCOME_CATEGORY_TREE,
  categoryColor,
  categoryEmoji,
  categoryLabel,
  flattenCategoryKeys,
  type CategoryKey,
} from "@/lib/core/categories";
import { todayIso } from "@/lib/core/dates";
import { useScheduleRefresh } from "@/lib/refresh-context";

type Options = { accounts: Account[]; payees: Payee[] };

export type EditingTransaction = {
  id: string;
  type: TransactionType;
  reimbursement: boolean;
  date: string;
  amountCents: number;
  accountId: string;
  toAccountId?: string | null;
  payeeName?: string | null;
  category?: CategoryKey | null;
  memo?: string | null;
};

// Reimburse is its own button in the UI, but under the hood it's still just
// an EXPENSE with the reimbursement flag set (see saveTransaction) — the
// distinction only exists so a future day/month rollup can net it against
// that day's expense total instead of adding it to income.
type UiType = "EXPENSE" | "INCOME" | "TRANSFER" | "REIMBURSE";

const TYPES: { value: UiType; label: string }[] = [
  { value: "EXPENSE", label: "Expense" },
  { value: "INCOME", label: "Income" },
  { value: "TRANSFER", label: "Transfer" },
  { value: "REIMBURSE", label: "Reimburse" },
];

// Each type reads as a distinct accent rather than a full-bleed color block,
// so the modal still fits the app's dark-theme-only surface.
const TYPE_ACCENT: Record<UiType, string> = {
  EXPENSE: "text-neg",
  INCOME: "text-pos",
  TRANSFER: "text-info",
  REIMBURSE: "text-warn",
};

// Blends the category's hue(s) into the surface color rather than using them
// flat — a subtle tint, not a colored block, so the modal still reads as
// this app's dark theme.
function categoryBackground(colors: string[] | null): string | undefined {
  if (!colors || colors.length === 0) return undefined;
  if (colors.length === 1) {
    return `linear-gradient(160deg, color-mix(in srgb, ${colors[0]} 65%, var(--surface)), var(--surface) 90%)`;
  }
  const stops = colors
    .map((c, i) => `color-mix(in srgb, ${c} 60%, var(--surface)) ${Math.round((i / (colors.length - 1)) * 90)}%`)
    .join(", ");
  return `linear-gradient(160deg, ${stops}, var(--surface) 100%)`;
}

function accountSwatch(a: Account): string {
  const color = a.color ?? "var(--ink-3)";
  return a.color2 && a.color2 !== color ? `linear-gradient(120deg, ${color}, ${a.color2})` : color;
}

// Native <select> can't style individual <option>s (no per-row swatch, cross
// browser), so the account pickers use a custom sheet instead -- the same
// bottom sheet as CategorySelect, with one big tappable row per account.
function AccountSelect({
  accounts,
  value,
  onChange,
  className = "",
}: {
  accounts: Account[];
  value: string;
  onChange: (id: string) => void;
  className?: string;
}) {
  const [open, setOpen] = useState(false);
  const [closing, setClosing] = useState(false);
  const listRef = useRef<HTMLDivElement>(null);
  const selected = accounts.find((a) => a.id === value);

  // Mobile slides the sheet back down before unmounting it; desktop has no
  // slide, so it closes at once.
  const close = useCallback(() => {
    if (closing) return;
    if (window.matchMedia("(min-width: 1024px)").matches) {
      setOpen(false);
      return;
    }
    setClosing(true);
    setTimeout(() => {
      setOpen(false);
      setClosing(false);
    }, 200);
  }, [closing]);

  useEffect(() => {
    if (!open) return;
    function onKey(e: KeyboardEvent) {
      if (e.key === "Escape") {
        e.stopPropagation();
        close();
      }
    }
    document.addEventListener("keydown", onKey);
    return () => document.removeEventListener("keydown", onKey);
  }, [open, close]);

  // Reopening shows the current selection even in a long list.
  useLayoutEffect(() => {
    if (open) listRef.current?.querySelector<HTMLElement>("[data-selected]")?.scrollIntoView({ block: "nearest" });
  }, [open]);

  return (
    <div className={`relative ${className}`}>
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        className="input flex cursor-pointer items-center gap-2 text-left"
      >
        <span
          className="h-4 w-4 shrink-0 rounded-full border border-line-2"
          style={{ background: selected ? accountSwatch(selected) : "var(--ink-3)" }}
        />
        <span className="min-w-0 flex-1 truncate">{selected?.name ?? "Select account"}</span>
        <ChevronDown size={14} className="shrink-0 text-ink-3" />
      </button>
      {open &&
        createPortal(
          <div
            className="fixed inset-0 z-[60] flex items-end justify-center bg-black/50 lg:items-center lg:p-4"
            onMouseDown={(e) => {
              if (e.target === e.currentTarget) close();
            }}
          >
            <div
              style={{ animation: `${closing ? "sheet-down" : "sheet-up"} ${closing ? 200 : 220}ms ease-out forwards` }}
              className="w-full max-w-lg rounded-t-2xl border border-line-2 bg-surface pb-[calc(1rem+env(safe-area-inset-bottom))] shadow-lg shadow-black/40 lg:animate-none! lg:rounded-2xl lg:pb-4"
            >
              <div className="flex items-center justify-between px-4 py-3">
                <span className="w-10" />
                <span className="text-sm font-semibold text-ink">Select Account</span>
                <button type="button" onClick={close} className="w-10 cursor-pointer text-right text-sm text-lime">
                  Done
                </button>
              </div>
              <div ref={listRef} className="max-h-[60dvh] overflow-y-auto overscroll-contain px-2">
                {accounts.map((a) => (
                  <button
                    key={a.id}
                    type="button"
                    data-selected={a.id === value ? "" : undefined}
                    onClick={() => {
                      onChange(a.id);
                      close();
                    }}
                    className={`flex w-full cursor-pointer items-center gap-3 rounded-lg px-3 py-3.5 text-left text-base ${
                      a.id === value ? "bg-surface-2 text-lime" : "text-ink"
                    }`}
                  >
                    <span
                      className="h-7 w-7 shrink-0 rounded-full border border-line-2"
                      style={{ background: accountSwatch(a) }}
                    />
                    <span className="min-w-0 flex-1 truncate">{a.name}</span>
                    {a.id === value && <Check size={18} className="shrink-0" />}
                  </button>
                ))}
              </div>
            </div>
          </div>,
          document.body,
        )}
    </div>
  );
}

// Category sheet pages: 4 columns x this many rows per swipe-snapped page.
const CATEGORY_PAGE_ROWS = 3;
const CATEGORY_PAGE_SIZE = CATEGORY_PAGE_ROWS * 4;

// Native <select> shows the selected <option>'s own text in its closed
// state — there's no way to show the emoji only in the open list and not
// once picked, since both read from the same text. A custom listbox sidesteps
// that (same pattern as AccountSelect above), and as a side effect a <button>
// naturally sizes to its own content instead of a <select>'s widest option,
// so the old hidden-measuring-select trick to keep the closed control from
// ballooning to fit "Credit Card Payment" is no longer needed either.
function CategorySelect({
  tree,
  value,
  onChange,
  onPicked,
  openRef,
  className = "",
}: {
  tree: typeof CATEGORY_TREE;
  value: CategoryKey | "";
  onChange: (key: CategoryKey | "") => void;
  // Fired after a tile is tapped (not for "No category").
  onPicked?: () => void;
  // Lets the parent open the sheet (payee -> category hand-off).
  openRef?: React.Ref<() => void>;
  className?: string;
}) {
  const [open, setOpen] = useState(false);
  const [closing, setClosing] = useState(false);
  const ref = useRef<HTMLDivElement>(null);
  const gridRef = useRef<HTMLDivElement>(null);
  const keys = flattenCategoryKeys(tree);

  useImperativeHandle(openRef, () => () => setOpen(true), []);

  // Reopening starts on the page holding the current selection, not page one.
  // Mobile jumps to that snap page; desktop (one plain grid) just brings the
  // selected tile into view.
  useLayoutEffect(() => {
    const grid = gridRef.current;
    if (!open || !grid || !value) return;
    if (window.matchMedia("(min-width: 1024px)").matches) {
      grid.querySelector<HTMLElement>("[data-selected]")?.scrollIntoView({ block: "nearest" });
    } else {
      grid.scrollTop = Math.floor(keys.indexOf(value) / CATEGORY_PAGE_SIZE) * grid.clientHeight;
    }
    // Only on open; later value changes close the sheet anyway.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  // Mobile slides the sheet back down before unmounting it; desktop has no
  // slide, so it closes at once.
  const close = useCallback(() => {
    if (closing) return;
    if (window.matchMedia("(min-width: 1024px)").matches) {
      setOpen(false);
      return;
    }
    setClosing(true);
    setTimeout(() => {
      setOpen(false);
      setClosing(false);
    }, 200);
  }, [closing]);

  useEffect(() => {
    if (!open) return;
    function onKey(e: KeyboardEvent) {
      if (e.key === "Escape") {
        e.stopPropagation();
        close();
      }
    }
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("keydown", onKey);
    };
  }, [open, close]);

  return (
    <div ref={ref} className={`relative inline-block max-w-full ${className}`}>
      <button
        type="button"
        onClick={() => setOpen((v) => !v)}
        className="mt-1 max-w-full cursor-pointer truncate rounded-md border border-line-2 bg-surface-2 px-2 py-1 text-left text-xs text-ink-2 outline-none"
      >
        {value ? categoryLabel(value) : "No category"}
      </button>
      {open &&
        createPortal(
          <div
            className="fixed inset-0 z-[60] flex items-end justify-center bg-black/50 lg:items-center lg:p-4"
            onMouseDown={(e) => {
              if (e.target === e.currentTarget) close();
            }}
          >
            <div
              style={{ animation: `${closing ? "sheet-down" : "sheet-up"} ${closing ? 200 : 220}ms ease-out forwards` }}
              className="w-full max-w-lg rounded-t-2xl border border-line-2 bg-surface pb-4 shadow-lg shadow-black/40 lg:animate-none! lg:rounded-2xl"
            >
              <div className="flex items-center justify-between px-4 py-3">
                <button
                  type="button"
                  onClick={() => {
                    onChange("");
                    close();
                  }}
                  className="cursor-pointer text-sm text-ink-3 hover:text-ink"
                >
                  Clear
                </button>
                <span className="text-sm font-semibold text-ink">Select Category</span>
                <button type="button" onClick={close} className="cursor-pointer text-sm text-lime">
                  Done
                </button>
              </div>
              {/* Mobile: swipes snap to whole pages of CATEGORY_PAGE_ROWS rows
                  instead of free-scrolling. Desktop (lg) unwraps the pages
                  (`contents`) back into one plain scrolling grid. */}
              <div ref={gridRef} className="h-72 snap-y snap-mandatory overflow-y-auto overscroll-contain px-2 lg:grid lg:h-auto lg:max-h-80 lg:snap-none lg:grid-cols-4 lg:pb-2">
                {Array.from({ length: Math.ceil(keys.length / CATEGORY_PAGE_SIZE) }, (_, page) => (
                  <div key={page} className="grid h-72 snap-start snap-always grid-cols-4 grid-rows-3 lg:contents">
                    {keys.slice(page * CATEGORY_PAGE_SIZE, (page + 1) * CATEGORY_PAGE_SIZE).map((key) => (
                      <button
                        key={key}
                        type="button"
                        data-selected={key === value ? "" : undefined}
                        onClick={() => {
                          onChange(key);
                          close();
                          onPicked?.();
                        }}
                        className="flex cursor-pointer flex-col items-center gap-1 px-1 py-2 text-center"
                      >
                        <span
                          className={`flex h-11 w-11 items-center justify-center rounded-full text-xl ${
                            key === value ? "ring-2 ring-lime" : ""
                          }`}
                          style={{
                            background: categoryBackground(categoryColor(key)) ?? "var(--surface-2)",
                          }}
                        >
                          {categoryEmoji(key)}
                        </span>
                        <span className={`text-[11px] leading-tight ${key === value ? "text-lime" : "text-ink-2"}`}>
                          {categoryLabel(key)}
                        </span>
                      </button>
                    ))}
                  </div>
                ))}
              </div>
            </div>
          </div>,
          document.body,
        )}
    </div>
  );
}

const OPERATORS = "+-*/";

type PadKey = { label: React.ReactNode; press: string; span?: boolean; muted?: boolean; accent?: boolean };

// Layout: C and the operators on top, digits in the middle with a tall "+"
// beside them, and a tall confirm key beside the bottom two digit rows.
// Source order matters -- the grid auto-places around the two row-span cells.
const PAD_KEYS: PadKey[] = [
  { label: "C", press: "clear", muted: true },
  { label: "÷", press: "/", muted: true },
  { label: "×", press: "*", muted: true },
  { label: "−", press: "-", muted: true },
  { label: "1", press: "1" },
  { label: "2", press: "2" },
  { label: "3", press: "3" },
  { label: "+", press: "+", span: true, muted: true },
  { label: "4", press: "4" },
  { label: "5", press: "5" },
  { label: "6", press: "6" },
  { label: "7", press: "7" },
  { label: "8", press: "8" },
  { label: "9", press: "9" },
  { label: <Check size={26} strokeWidth={2.5} />, press: "confirm", span: true, accent: true },
  { label: "·", press: "." },
  { label: "0", press: "0" },
  { label: <Delete size={22} />, press: "back" },
];

// Clearance under the bottom row so it doesn't sit in the home-indicator area.
const PAD_LIFT = "2rem";
// 5 rows of h-14 plus seams, then the lift and the device's own inset.
const PAD_HEIGHT = `calc(17.5rem + 5px + ${PAD_LIFT} + env(safe-area-inset-bottom))`;

// Pad keys act on pointerdown, but a prevented pointerdown doesn't cancel the
// tap's click. When ✓ closes the pad, that click fires after the finger lifts
// and lands on whatever was underneath -- the bottom nav's Piggy tab -- so
// eat it at the window before anything else sees it.
function swallowGhostClick() {
  const swallow = (e: Event) => {
    e.preventDefault();
    e.stopPropagation();
    cleanup();
  };
  const timer = setTimeout(() => cleanup(), 800);
  function cleanup() {
    clearTimeout(timer);
    window.removeEventListener("click", swallow, true);
  }
  window.addEventListener("click", swallow, true);
}

// In-app calculator pad for the amount field on phones. Taps are handled on
// pointerdown with default prevented so the amount input keeps focus (and the
// pad stays up) the whole time.
function NumPad({ onPress, onTouch }: { onPress: (key: string) => void; onTouch: () => void }) {
  return createPortal(
    <div
      className="fixed inset-x-0 bottom-0 z-[70] grid touch-none grid-cols-4 gap-px border-t border-line-2 bg-line-2 select-none"
      style={{ paddingBottom: `calc(${PAD_LIFT} + env(safe-area-inset-bottom))` }}
      onPointerDown={(e) => {
        e.preventDefault();
        onTouch();
      }}
    >
      {PAD_KEYS.map((k) => (
        <button
          key={k.press}
          type="button"
          onPointerDown={(e) => {
            e.preventDefault();
            onPress(k.press);
          }}
          aria-label={k.press === "confirm" ? "Confirm" : k.press === "back" ? "Backspace" : undefined}
          className={`flex h-14 items-center justify-center text-2xl font-semibold ${
            k.span ? "row-span-2 h-auto" : ""
          } ${
            k.accent
              ? "bg-gradient-to-b from-forest to-lime text-[#08130a] active:opacity-90"
              : `bg-surface active:bg-surface-2 ${k.muted ? "text-ink-2" : "text-ink"}`
          }`}
        >
          {k.label}
        </button>
      ))}
    </div>,
    document.body,
  );
}

export function TransactionModal({
  onClose,
  options,
  editing,
  initialDate,
}: {
  onClose: () => void;
  options: Options;
  editing?: EditingTransaction;
  initialDate?: string;
}) {
  const scheduleRefresh = useScheduleRefresh();
  const [uiType, setUiType] = useState<UiType>(
    editing ? (editing.type === "EXPENSE" && editing.reimbursement ? "REIMBURSE" : editing.type) : "EXPENSE",
  );
  const [payeeName, setPayeeName] = useState(editing?.payeeName ?? "");
  const [category, setCategory] = useState<CategoryKey | "">(editing?.category ?? "");
  const [amountRaw, setAmountRaw] = useState(editing ? (editing.amountCents / 100).toFixed(2) : "");
  const [date, setDate] = useState(editing?.date ?? initialDate ?? todayIso());
  const defaultAccountId = options.accounts.find((a) => a.name === "Reserve")?.id ?? options.accounts[0]?.id ?? "";
  const [accountId, setAccountId] = useState(editing?.accountId ?? defaultAccountId);
  const [toAccountId, setToAccountId] = useState(
    editing?.toAccountId ?? options.accounts.find((a) => a.id !== defaultAccountId)?.id ?? "",
  );
  const [memo, setMemo] = useState(editing?.memo ?? "");
  const [error, setError] = useState<string | null>(null);
  const [saving, setSaving] = useState(false);
  const formRef = useRef<HTMLFormElement>(null);
  const [padOpen, setPadOpen] = useState(false);
  const [isDesktop, setIsDesktop] = useState(false);
  const payeeInputRef = useRef<HTMLInputElement>(null);
  const amountInputRef = useRef<HTMLInputElement>(null);

  // Amount field: (1) a click/tap always lands the cursor at the very
  // beginning -- there's no reason to edit mid-amount -- and (2) the first
  // character typed after that wipes the old amount instead of inserting
  // into it, since re-focusing this field is almost always to replace a
  // wrong guess, not tweak it. `amountFresh` tracks whether the next edit
  // should still wipe; it arms on every focus/click and disarms itself
  // after the first edit.
  const amountFresh = useRef(false);
  function armAmountFresh() {
    amountFresh.current = true;
  }
  function snapAmountCursor(e: React.MouseEvent<HTMLInputElement>) {
    const el = e.currentTarget;
    setTimeout(() => el.setSelectionRange(0, 0), 0);
  }
  // Phones get the in-app pad instead of the system keyboard. The first key
  // replaces the old amount like a calculator (an operator instead extends
  // it); after that keys append.
  function pressPad(key: string) {
    touchPad();
    if (key === "confirm") {
      // with an operation pending, ✓ resolves it first; otherwise it saves
      if (/(?!^)[+\-*/]/.test(amountRaw)) {
        const result = evaluateArithmetic(amountRaw);
        if (result !== null) setAmountRaw(result.toFixed(2).replace(/\.00$/, ""));
        amountFresh.current = true;
      } else {
        swallowGhostClick();
        setPadOpen(false);
        formRef.current?.requestSubmit();
      }
      return;
    }
    const wasFresh = amountFresh.current;
    amountFresh.current = false;
    if (key === "clear") return setAmountRaw("");
    if (key === "back") return setAmountRaw((v) => v.slice(0, -1));
    setAmountRaw((current) => {
      const isOp = OPERATORS.includes(key);
      const base = wasFresh && !isOp ? "" : current;
      if (isOp) {
        if (base === "") return key === "-" ? "-" : base;
        // a second operator replaces the first instead of stacking
        if (OPERATORS.includes(base.slice(-1))) return base.length > 1 ? base.slice(0, -1) + key : base;
        return base + key;
      }
      // one decimal point per number
      if (key === "." && base.split(/[+\-*/]/).pop()!.includes(".")) return base;
      return base + key;
    });
  }

  // Rapid taps can still cost the input its focus on iOS (a quick repeat tap
  // is read as a double-tap and the browser moves focus despite the prevented
  // pointerdown), and the blur used to close the pad. So a blur right after
  // touching the pad is treated as that glitch: take focus back instead of
  // closing. Only a blur with no recent pad touch (tapping the memo, Save,
  // payee...) dismisses it.
  const lastPadTouch = useRef(0);
  function touchPad() {
    lastPadTouch.current = Date.now();
    const input = amountInputRef.current;
    if (input && document.activeElement !== input) input.focus({ preventScroll: true });
  }

  const amountProps = {
    inputMode: isDesktop ? ("decimal" as const) : ("none" as const),
    onFocus: () => {
      // a refocus mid-typing must not re-arm "next key replaces the amount"
      if (Date.now() - lastPadTouch.current >= 500) armAmountFresh();
      if (!isDesktop) setPadOpen(true);
    },
    onBlur: () => {
      if (Date.now() - lastPadTouch.current < 500) {
        amountInputRef.current?.focus({ preventScroll: true });
        return;
      }
      setPadOpen(false);
    },
  };

  function handleAmountChange(e: React.ChangeEvent<HTMLInputElement>) {
    const next = e.target.value;
    if (amountFresh.current) {
      amountFresh.current = false;
      // typed at the front, so the new character(s) are whatever's left
      // after stripping the old value back off the end
      if (next.length > amountRaw.length && next.endsWith(amountRaw)) {
        setAmountRaw(next.slice(0, next.length - amountRaw.length));
        return;
      }
    }
    setAmountRaw(next);
  }

  // New transactions open straight into Payee, ready to type, and switching
  // tabs (Expense/Income/Reimburse all have a Payee field; Transfer doesn't)
  // refocuses it too, so the keyboard doesn't need a manual tap after every
  // tab switch. Editing an existing transaction leaves focus alone since the
  // field being changed varies. `preventScroll` stops the browser's own
  // scroll-the-input-into-view behavior, which is what was dragging the
  // whole page (and this fixed modal along with it) upward the moment the
  // keyboard opened.
  useEffect(() => {
    if (!editing && uiType !== "TRANSFER") payeeInputRef.current?.focus({ preventScroll: true });
  }, [editing, uiType]);

  const type: TransactionType = uiType === "REIMBURSE" ? "EXPENSE" : uiType;
  const reimbursement = uiType === "REIMBURSE";

  // Sliding pill behind the active tab label, tracking its actual pixel
  // position/width (labels aren't equal width) instead of a fixed fraction.
  const tabRefs = useRef<Partial<Record<UiType, HTMLButtonElement>>>({});
  const [pillRect, setPillRect] = useState<{ left: number; width: number } | null>(null);
  useLayoutEffect(() => {
    const el = tabRefs.current[uiType];
    if (el) setPillRect({ left: el.offsetLeft, width: el.offsetWidth });
  }, [uiType]);

  const categoryTree = type === "INCOME" ? INCOME_CATEGORY_TREE : CATEGORY_TREE;
  const modalBackground = type !== "TRANSFER" ? categoryBackground(categoryColor(category)) : undefined;

  // Prefix match against what's typed so far, capped to three -- shown as
  // tappable chips near Save instead of a native datalist popover, so each
  // one can carry its usual category's emoji and color, not just its name.
  // Stratified by the active tab: a payee whose usual category belongs to
  // the other tree (e.g. an income-only payee like "Reserve Credit") only
  // ever surfaces on Income, never on Expense/Reimburse, and vice versa.
  // Reimburse shares Expense's tree already (it's an EXPENSE under the
  // hood), so a payee suggested under one is suggested under the other.
  const categoryTreeKeys = flattenCategoryKeys(categoryTree);
  const payeeSuggestions =
    type !== "TRANSFER" && payeeName.trim()
      ? options.payees
          .filter((p) => p.name.toLowerCase().startsWith(payeeName.trim().toLowerCase()))
          .filter((p) => !p.category || categoryTreeKeys.includes(p.category as CategoryKey))
          .slice(0, 3)
      : [];
  useEffect(() => {
    const mq = window.matchMedia("(min-width: 1024px)");
    const update = () => setIsDesktop(mq.matches);
    update();
    mq.addEventListener("change", update);
    return () => mq.removeEventListener("change", update);
  }, []);

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);

  // Picking a known payee (by explicitly tapping its chip) learns its usual
  // category and account — the fix for the spreadsheet habit of always
  // defaulting to the same card. Typing the same text out by hand must NOT
  // trigger this, or the fields silently repopulate mid-edit.
  // Mobile entry flow: once payee or category is settled the amount is
  // next. Focus runs synchronously inside the tap handler so iOS still
  // treats it as a user gesture and raises the keyboard. Desktop skips it --
  // there, jumping focus after a mouse click is more surprising than handy.
  const openCategoryRef = useRef<() => void>(null);
  const isMobile = () => !window.matchMedia("(min-width: 1024px)").matches;
  function focusAmountOnMobile() {
    if (isMobile()) {
      amountInputRef.current?.focus({ preventScroll: true });
    }
  }

  function selectPayee(name: string) {
    setPayeeName(name);
    const match = options.payees.find((p) => p.name.toLowerCase() === name.trim().toLowerCase());
    if (!match) return;
    setCategory((match.category as CategoryKey) ?? "");
    if (match.defaultAccountId && options.accounts.some((a) => a.id === match.defaultAccountId)) {
      setAccountId(match.defaultAccountId);
    }
  }

  // Sign comes from the Expense/Income/Transfer toggle, not from what's typed
  // — a leading "-" is a habit carried over from the balance fields elsewhere
  // in the app, so it's just the magnitude here.
  const previewCents = (() => {
    const evaluated = evaluateArithmetic(amountRaw);
    return evaluated === null ? null : Math.round(Math.abs(evaluated) * 100);
  })();

  async function submit(e: React.FormEvent) {
    e.preventDefault();
    if (previewCents === null || previewCents <= 0) {
      setError("Enter a valid amount");
      return;
    }
    if (type === "TRANSFER" && (!toAccountId || toAccountId === accountId)) {
      setError("Pick a different destination account");
      return;
    }
    setSaving(true);
    setError(null);
    const fd = new FormData();
    if (editing) fd.set("id", editing.id);
    fd.set("type", type);
    fd.set("date", date);
    fd.set("amount", (previewCents / 100).toFixed(2));
    fd.set("accountId", accountId);
    if (type === "TRANSFER") fd.set("toAccountId", toAccountId);
    if (type !== "TRANSFER") {
      fd.set("payeeName", payeeName.trim());
      if (category) fd.set("category", category);
    }
    fd.set("memo", memo.trim());
    if (reimbursement) fd.set("reimbursement", "on");
    try {
      await saveTransaction(fd);
      onClose();
      scheduleRefresh();
    } catch {
      setError("Couldn't save — check the fields.");
      setSaving(false);
    }
  }

  const emoji = categoryEmoji(category) ?? "🏷️";

  // Portalled to <body>: this component can be triggered from inside the
  // sidebar's fixed <aside>/<header>, and `position: fixed` ancestors always
  // open their own stacking context, which traps a nested z-50 overlay below
  // ordinary page content that happens to come later in the DOM (piggy/extra
  // income rows, in this app). Rendering at the body root sidesteps that.
  return createPortal(
    <div
      className="fixed inset-0 z-50 flex items-end justify-center bg-black/60 lg:items-center lg:p-4"
      onMouseDown={(e) => e.target === e.currentTarget && onClose()}
    >
      {/* mobile: full-screen sheet sliding up from the bottom, capped short
          of the top so the dimmed app behind it stays visible as a cue this
          is a sub-screen, not a new page — desktop keeps the small centered
          popup */}
      <div
        className="card h-[calc(100dvh-3rem)] w-full overflow-y-auto rounded-b-none border-line-2 pb-[calc(1.25rem+env(safe-area-inset-bottom))] shadow-2xl transition-[background-image] duration-500 lg:h-auto lg:max-w-md lg:overflow-visible lg:rounded-2xl lg:pb-5"
        style={{
          ...(!isDesktop ? { animation: "sheet-up 220ms ease-out" } : {}),
          // backgroundImage only, never the `background` shorthand -- that
          // shorthand also resets background-color to transparent on the
          // inline declaration, so toggling it off (back to "No category")
          // let the dimmed backdrop show through for a frame before the
          // .card class's bg-surface caught back up. Leaving background-color
          // alone (always from .card) and only swapping the image keeps the
          // surface opaque throughout the transition.
          backgroundImage: modalBackground ?? "none",
          // room to scroll the memo / Save clear of the pad
          ...(padOpen ? { paddingBottom: PAD_HEIGHT } : {}),
        }}
      >
        <div className="-mx-5 -mt-5 mb-3 flex justify-center pt-2 lg:hidden">
          <span className="h-1 w-10 rounded-full bg-line-2" />
        </div>
        <div className="mb-4 flex items-center justify-between gap-2">
          <div className="relative flex gap-1 rounded-full bg-surface-2 p-1">
            {pillRect && (
              <span
                aria-hidden
                className="absolute top-1 bottom-1 rounded-full bg-surface transition-[left,width] duration-200 ease-out"
                style={{ left: pillRect.left, width: pillRect.width }}
              />
            )}
            {TYPES.map((t) => (
              <button
                key={t.value}
                ref={(el) => {
                  if (el) tabRefs.current[t.value] = el;
                }}
                type="button"
                onClick={() => {
                  setUiType(t.value);
                  // a new transfer is almost always Checking -> Reserve
                  if (t.value === "TRANSFER" && !editing) {
                    const checking = options.accounts.find((a) => a.type === "CHECKING");
                    const reserve = options.accounts.find((a) => a.name === "Reserve");
                    if (checking) setAccountId(checking.id);
                    if (reserve) setToAccountId(reserve.id);
                  }
                  // Income and Expense/Reimburse draw from different category
                  // lists, so a selection from one wouldn't be valid in the other
                  setCategory("");
                }}
                className={`relative z-10 cursor-pointer rounded-full px-3 py-1 text-xs font-semibold transition-colors ${
                  uiType === t.value ? TYPE_ACCENT[t.value] : "text-ink-3 hover:text-ink"
                }`}
              >
                {t.label}
              </button>
            ))}
          </div>
          <button
            type="button"
            aria-label="Close"
            onClick={onClose}
            className="cursor-pointer rounded-md p-1 text-ink-3 hover:bg-surface-2 hover:text-ink"
          >
            <X size={16} />
          </button>
        </div>

        <form ref={formRef} onSubmit={submit} className="flex flex-col gap-3.5">
          {type !== "TRANSFER" && (
            // items-start, not items-center: the category select adds a
            // second row under Payee, and centering against that whole
            // two-row block pushed the amount field down instead of level
            // with Payee itself
            <div className="flex items-start gap-3">
              <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-surface-2 text-lg">
                {emoji}
              </span>
              {/* min-w-0 overrides the flex default of min-width:auto (sized
                  to content) -- without it this column silently grows to fit
                  the category select's natural width instead of being capped
                  at its fair share of the row */}
              <div className="relative min-w-0 flex-1">
                <input
                  ref={payeeInputRef}
                  value={payeeName}
                  onChange={(e) => setPayeeName(e.target.value)}
                  onKeyDown={(e) => {
                    if (e.key !== "Enter") return;
                    // Otherwise Enter's default behavior in a single-input
                    // form is to submit -- before an amount's even entered.
                    e.preventDefault();
                    if (isMobile()) {
                      // Payee -> category -> amount on mobile.
                      payeeInputRef.current?.blur();
                      openCategoryRef.current?.();
                    } else {
                      amountInputRef.current?.focus({ preventScroll: true });
                    }
                  }}
                  placeholder="Payee"
                  enterKeyHint="next"
                  autoCapitalize="words"
                  className="input w-full"
                  required
                />
                <CategorySelect
                  tree={categoryTree}
                  value={category}
                  onChange={setCategory}
                  onPicked={focusAmountOnMobile}
                  openRef={openCategoryRef}
                />
              </div>
              <input
                ref={amountInputRef}
                value={amountRaw}
                onChange={handleAmountChange}
                {...amountProps}
                onClick={(e) => {
                  armAmountFresh();
                  snapAmountCursor(e);
                }}
                placeholder="0.00"
                className="input w-28 text-right text-lg font-semibold"
              />
            </div>
          )}

          {type === "TRANSFER" && (
            <div className="flex items-center gap-3">
              <span className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-surface-2 text-lg">
                🔁
              </span>
              <input
                ref={amountInputRef}
                value={amountRaw}
                onChange={handleAmountChange}
                {...amountProps}
                onClick={(e) => {
                  armAmountFresh();
                  snapAmountCursor(e);
                }}
                placeholder="0.00"
                className="input ml-auto w-28 text-right text-lg font-semibold"
              />
            </div>
          )}

          {type === "TRANSFER" ? (
            <>
              {/* same fixed w-36 as the non-transfer date field below -- a
                  full-width native date input hits the same overflow past
                  its own box on mobile that a 50/50 grid split did */}
              <input
                type="date"
                value={date}
                onChange={(e) => setDate(e.target.value)}
                className="input w-36"
                required
              />
              <div className="grid grid-cols-2 gap-3">
                <AccountSelect accounts={options.accounts} value={accountId} onChange={setAccountId} />
                <AccountSelect accounts={options.accounts} value={toAccountId} onChange={setToAccountId} />
              </div>
            </>
          ) : (
            // a fixed, equal width on both -- letting either one flex/grow
            // (even within a minmax floor) is what let the date input's
            // native rendering spill past its box again; pinning both to the
            // exact same width that was already proven safe avoids that
            // entirely, at the cost of some empty space to the right
            <div className="flex gap-3">
              <input
                type="date"
                value={date}
                onChange={(e) => setDate(e.target.value)}
                className="input w-36 shrink-0"
                required
              />
              <AccountSelect
                accounts={options.accounts}
                value={accountId}
                onChange={setAccountId}
                className="w-36 shrink-0"
              />
            </div>
          )}

          <textarea
            value={memo}
            onChange={(e) => setMemo(e.target.value)}
            placeholder="Memo (optional)"
            rows={2}
            className="input resize-none"
          />

          {error && <p className="text-xs text-neg">{error}</p>}

          <div className="mt-1 flex justify-end gap-2">
            <button type="button" className="btn" onClick={onClose}>
              Cancel
            </button>
            <button type="submit" disabled={saving} className="btn btn-primary">
              {saving ? "Saving…" : "Save"}
            </button>
          </div>

          {payeeSuggestions.length > 0 && (
            <div className="flex flex-wrap gap-2">
              {payeeSuggestions.map((p) => (
                <button
                  key={p.id}
                  type="button"
                  onClick={() => {
                    selectPayee(p.name);
                    amountInputRef.current?.focus({ preventScroll: true });
                  }}
                  style={{ background: categoryBackground(categoryColor(p.category)) ?? "var(--surface-2)" }}
                  className="flex max-w-full cursor-pointer items-center gap-1.5 rounded-full border border-line-2 px-2.5 py-1 text-xs text-ink-2 hover:border-lime/50"
                >
                  <span className="shrink-0">{categoryEmoji(p.category) ?? "🏷️"}</span>
                  <span className="min-w-0 truncate">{p.name}</span>
                </button>
              ))}
            </div>
          )}
        </form>
      </div>
      {padOpen && <NumPad onPress={pressPad} onTouch={touchPad} />}
    </div>,
    document.body,
  );
}

/** Global "+" button: opens the add-transaction modal from anywhere in the app. */
export function AddTransactionFab({
  className = "",
  label,
  initialDate,
}: {
  className?: string;
  label?: string;
  // Defaults the new transaction's date -- e.g. the day selected in a
  // calendar view -- instead of always defaulting to today.
  initialDate?: string;
}) {
  const [options, setOptions] = useState<Options | null>(null);
  const [open, setOpen] = useState(false);

  // Fetched on mount (and again on close, to pick up a payee just added)
  // rather than awaited on click: opening the modal must be a synchronous
  // state update with no `await` in between, or the click's mobile
  // user-activation expires before the Payee input's autofocus effect runs,
  // and the browser silently refuses to raise the keyboard for a focus()
  // outside a gesture.
  useEffect(() => {
    getTransactionFormOptions().then(setOptions);
  }, []);

  // The FAB lives in the persistent sidebar, so the mount-time fetch can be
  // arbitrarily stale (e.g. an account created since) -- refresh in the
  // background after the modal is already open.
  function openModal() {
    setOpen(true);
    getTransactionFormOptions().then(setOptions);
  }

  function close() {
    setOpen(false);
    getTransactionFormOptions().then(setOptions);
  }

  return (
    <>
      <button
        type="button"
        onClick={openModal}
        disabled={!options}
        aria-label="Add transaction"
        className={className}
      >
        <Plus size={label ? 15 : 20} strokeWidth={2.5} />
        {label}
      </button>
      {open && options && <TransactionModal options={options} onClose={close} initialDate={initialDate} />}
    </>
  );
}
