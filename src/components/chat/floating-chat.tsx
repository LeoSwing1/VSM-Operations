"use client";
import { useCallback, useEffect, useRef, useState } from "react";
import Link from "next/link";
import { usePathname, useRouter } from "next/navigation";
import clsx from "clsx";
import { openChannel } from "@/lib/supabase/browser";
import { chatTime, initials, previewLine, sortInbox, type InboxItem } from "@/lib/engines/chat-inbox";

/**
 * Floating chat button (bottom-right on every page except the chat screens).
 * Shows unread messages; when a new one arrives the button pops and sends out fading rings.
 * Tap it for your conversations, newest message on top.
 */
export function FloatingChat({ employeeId, timezone }: { employeeId: string; timezone: string }) {
  const path = usePathname();
  const router = useRouter();
  const [items, setItems] = useState<InboxItem[]>([]);
  const [total, setTotal] = useState(0);
  const [open, setOpen] = useState(false);
  const [ringing, setRinging] = useState(false);
  const [pop, setPop] = useState(0);
  const last = useRef<number | null>(null);
  const timer = useRef<number | null>(null);
  const ringTimer = useRef<number | null>(null);
  const box = useRef<HTMLDivElement>(null);
  const hidden = path === "/chat" || path.startsWith("/chat/");

  const refresh = useCallback(() => {
    if (timer.current) window.clearTimeout(timer.current);
    timer.current = window.setTimeout(async () => {
      try {
        const r = await fetch("/api/chat/inbox", { cache: "no-store" });
        if (!r.ok) return;
        const j = (await r.json()) as { total: number; items: InboxItem[] };
        const prev = last.current;
        last.current = j.total;
        setItems(sortInbox(j.items ?? []));
        setTotal(j.total ?? 0);
        if (prev !== null && j.total > prev) {
          // A new message: pop + rings for a few seconds (the sound comes from the sidebar badge).
          setPop((n) => n + 1);
          setRinging(true);
          if (ringTimer.current) window.clearTimeout(ringTimer.current);
          ringTimer.current = window.setTimeout(() => setRinging(false), 7000);
        }
      } catch {
        /* offline: keep what we have */
      }
    }, 350);
  }, []);

  useEffect(() => refresh(), [path, refresh]);
  useEffect(() => {
    const stop = openChannel(`floating-chat:${employeeId}`, (channel) =>
      channel
        .on("postgres_changes", { event: "INSERT", schema: "public", table: "chat_messages" }, (p) => {
          if ((p.new as { author_id?: string })?.author_id !== employeeId) refresh();
        })
        .on(
          "postgres_changes",
          { event: "*", schema: "public", table: "notifications", filter: `recipient_id=eq.${employeeId}` },
          (p) => {
            const row = (p.new ?? p.old) as { category?: string };
            if (!row?.category || row.category.startsWith("CHAT")) refresh();
          },
        ),
    );
    const onFocus = () => refresh();
    window.addEventListener("focus", onFocus);
    const beat = window.setInterval(refresh, 20000);
    return () => {
      stop();
      window.clearInterval(beat);
      window.removeEventListener("focus", onFocus);
      if (ringTimer.current) window.clearTimeout(ringTimer.current);
    };
  }, [employeeId, refresh]);

  // Close on outside click / Escape.
  useEffect(() => {
    if (!open) return;
    const onDown = (e: MouseEvent) => box.current && !box.current.contains(e.target as Node) && setOpen(false);
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && setOpen(false);
    document.addEventListener("mousedown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [open]);
  useEffect(() => setOpen(false), [path]);

  if (hidden) return null;
  const now = new Date();

  return (
    <div ref={box} className="fixed bottom-5 right-5 z-[70] print:hidden sm:bottom-6 sm:right-6">
      {open && (
        <div
          role="dialog"
          aria-label="Chats"
          className="chat-panel-in absolute bottom-[4.5rem] right-0 flex max-h-[min(70vh,560px)] w-[min(23rem,calc(100vw-2.5rem))] flex-col overflow-hidden rounded-2xl border border-line bg-panel shadow-2xl"
        >
          <div className="flex items-center justify-between border-b border-line px-4 py-3">
            <div>
              <p className="font-semibold">Chats</p>
              <p className="text-[11px] text-muted">{total ? `${total} unread` : "All caught up"} · newest first</p>
            </div>
            <Link href="/chat" className="btn-ghost px-3 py-1 text-xs">
              Open chat
            </Link>
          </div>
          {items.length === 0 ? (
            <p className="p-5 text-sm text-muted">No conversations yet.</p>
          ) : (
            <ul className="divide-y divide-line overflow-y-auto overscroll-contain">
              {items.map((c) => (
                <li key={c.channel_id}>
                  <button
                    type="button"
                    onClick={() => router.push(`/chat/${c.channel_id}`)}
                    className="flex w-full items-center gap-3 px-4 py-3 text-left transition hover:bg-ink/[0.04]"
                  >
                    <span
                      className={clsx(
                        "grid h-10 w-10 shrink-0 place-items-center rounded-full text-xs font-semibold",
                        c.unread ? "bg-volt text-black" : "bg-ink/[0.07]",
                      )}
                      aria-hidden
                    >
                      {c.channel_type === "DIRECT" ? initials(c.name) : "#"}
                    </span>
                    <span className="min-w-0 flex-1">
                      <span className="flex items-baseline justify-between gap-2">
                        <span className={clsx("truncate text-sm", c.unread ? "font-semibold" : "font-medium")}>{c.name}</span>
                        <span className={clsx("shrink-0 text-[10px]", c.unread ? "text-volt" : "text-muted")}>
                          {chatTime(c.last_message_at, now, timezone)}
                        </span>
                      </span>
                      <span className="mt-0.5 flex items-center justify-between gap-2">
                        <span className={clsx("truncate text-xs", c.unread ? "text-ink" : "text-muted")}>{previewLine(c)}</span>
                        {c.unread > 0 && (
                          <span className="shrink-0 rounded-full bg-volt px-1.5 text-[10px] font-bold text-black">
                            {c.unread > 99 ? "99+" : c.unread}
                          </span>
                        )}
                      </span>
                    </span>
                  </button>
                </li>
              ))}
            </ul>
          )}
        </div>
      )}

      <button
        type="button"
        onClick={() => {
          setOpen((o) => !o);
          setRinging(false);
          refresh();
        }}
        aria-expanded={open}
        aria-label={total ? `Chats — ${total} unread` : "Chats"}
        className="relative grid h-14 w-14 place-items-center rounded-full bg-volt text-black shadow-[0_10px_30px_-8px_rgba(215,255,58,.6)] transition hover:scale-105 focus:outline-none focus-visible:ring-2 focus-visible:ring-ink"
      >
        {ringing && !open && (
          <span aria-hidden className="absolute inset-0">
            <span className="chat-ring" />
            <span className="chat-ring" />
            <span className="chat-ring" />
          </span>
        )}
        {!ringing && total > 0 && !open && (
          <span aria-hidden className="absolute inset-0">
            <span className="chat-ring chat-ring-soft" />
          </span>
        )}
        <span key={pop} className={clsx("relative", pop > 0 && "chat-pop")} aria-hidden>
          {open ? (
            <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.4" strokeLinecap="round">
              <path d="M6 6l12 12M18 6L6 18" />
            </svg>
          ) : (
            <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinejoin="round">
              <path d="M4 5.5A2.5 2.5 0 0 1 6.5 3h11A2.5 2.5 0 0 1 20 5.5v8a2.5 2.5 0 0 1-2.5 2.5H10l-4.5 4v-4h0A1.5 1.5 0 0 1 4 14.5z" />
              <path d="M8.5 8.5h7M8.5 11.5h4.5" strokeLinecap="round" />
            </svg>
          )}
        </span>
        {total > 0 && !open && (
          <span className="absolute -right-1 -top-1 min-w-[1.35rem] rounded-full border-2 border-paper bg-danger px-1 text-center text-[11px] font-bold leading-[1.1rem] text-white">
            {total > 99 ? "99+" : total}
          </span>
        )}
      </button>
    </div>
  );
}
