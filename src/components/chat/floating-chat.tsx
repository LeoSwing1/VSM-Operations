"use client";
import { useCallback, useEffect, useRef, useState, type KeyboardEvent } from "react";
import Link from "next/link";
import { usePathname } from "next/navigation";
import clsx from "clsx";
import { openChannel } from "@/lib/supabase/browser";
import { postChatMessage } from "@/app/(app)/chat/actions";
import { chatTime, initials, previewLine, sortInbox, type InboxItem } from "@/lib/engines/chat-inbox";

type Msg = {
  id: string;
  body: string;
  author_id: string;
  author_name: string;
  created_at: string;
  deleted_at: string | null;
  parent_message_id: string | null;
  attachments: { id: string; file_name: string; mime_type: string; url: string | null }[];
  pending?: boolean;
  failed?: boolean;
};

/**
 * Floating chat (bottom-right on every page except the chat screens):
 * unread badge, red fading rings when a message arrives, and a mini chat window —
 * pick a conversation (newest on top), read and reply without leaving the page.
 */
export function FloatingChat({ employeeId, timezone }: { employeeId: string; timezone: string }) {
  const path = usePathname();
  const [items, setItems] = useState<InboxItem[]>([]);
  const [total, setTotal] = useState(0);
  const [open, setOpen] = useState(false);
  const [active, setActive] = useState<InboxItem | null>(null);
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
          setPop((n) => n + 1);
          setRinging(true);
          if (ringTimer.current) window.clearTimeout(ringTimer.current);
          ringTimer.current = window.setTimeout(() => setRinging(false), 7000);
        }
      } catch {
        /* offline: keep what we have */
      }
    }, 300);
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
    const beat = window.setInterval(refresh, 15000);
    return () => {
      stop();
      window.clearInterval(beat);
      window.removeEventListener("focus", onFocus);
      if (ringTimer.current) window.clearTimeout(ringTimer.current);
    };
  }, [employeeId, refresh]);

  useEffect(() => {
    if (!open) return;
    const onDown = (e: MouseEvent) => box.current && !box.current.contains(e.target as Node) && setOpen(false);
    const onKey = (e: globalThis.KeyboardEvent) => {
      if (e.key !== "Escape") return;
      if (active) setActive(null);
      else setOpen(false);
    };
    document.addEventListener("mousedown", onDown);
    document.addEventListener("keydown", onKey);
    return () => {
      document.removeEventListener("mousedown", onDown);
      document.removeEventListener("keydown", onKey);
    };
  }, [open, active]);
  useEffect(() => setOpen(false), [path]);

  if (hidden) return null;
  const now = new Date();

  return (
    <div ref={box} className="fixed bottom-5 right-5 z-[70] print:hidden sm:bottom-6 sm:right-6">
      {open && (
        <div
          role="dialog"
          aria-label="Chat"
          className="chat-panel-in absolute bottom-[4.5rem] right-0 flex h-[min(34rem,calc(100vh-7rem))] w-[min(23rem,calc(100vw-2.5rem))] flex-col overflow-hidden rounded-2xl border border-line bg-panel shadow-2xl"
        >
          {active ? (
            <MiniChat
              key={active.channel_id}
              chat={active}
              me={employeeId}
              timezone={timezone}
              onBack={() => {
                setActive(null);
                refresh();
              }}
              onRead={refresh}
            />
          ) : (
            <>
              <div className="flex items-center justify-between border-b border-line px-4 py-3">
                <div>
                  <p className="font-semibold">Chats</p>
                  <p className="text-[11px] text-muted">{total ? `${total} unread` : "All caught up"} · newest first</p>
                </div>
                <Link href="/chat" className="btn-ghost px-3 py-1 text-xs">
                  Full chat
                </Link>
              </div>
              {items.length === 0 ? (
                <div className="p-5 text-sm text-muted">
                  No conversations yet.{" "}
                  <Link href="/chat" className="underline">
                    Start one
                  </Link>
                  .
                </div>
              ) : (
                <ul className="flex-1 divide-y divide-line overflow-y-auto overscroll-contain">
                  {items.map((c) => (
                    <li key={c.channel_id}>
                      <button
                        type="button"
                        onClick={() => setActive(c)}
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
                            <span className={clsx("shrink-0 text-[10px]", c.unread ? "font-semibold text-danger" : "text-muted")}>
                              {chatTime(c.last_message_at, now, timezone)}
                            </span>
                          </span>
                          <span className="mt-0.5 flex items-center justify-between gap-2">
                            <span className={clsx("truncate text-xs", c.unread ? "text-ink" : "text-muted")}>{previewLine(c)}</span>
                            {c.unread > 0 && (
                              <span className="shrink-0 rounded-full bg-danger px-1.5 text-[10px] font-bold text-white">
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
            </>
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
        aria-label={total ? `Chat — ${total} unread` : "Chat"}
        className="relative grid h-14 w-14 place-items-center rounded-full bg-volt text-black shadow-[0_10px_30px_-8px_rgba(0,0,0,.45)] transition hover:scale-105 focus:outline-none focus-visible:ring-2 focus-visible:ring-ink"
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

/** One conversation inside the floating window: last messages + reply box. */
function MiniChat({
  chat,
  me,
  timezone,
  onBack,
  onRead,
}: {
  chat: InboxItem;
  me: string;
  timezone: string;
  onBack: () => void;
  onRead: () => void;
}) {
  const [msgs, setMsgs] = useState<Msg[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const list = useRef<HTMLDivElement>(null);
  const input = useRef<HTMLTextAreaElement>(null);
  const stick = useRef(true);
  const id = chat.channel_id;

  const load = useCallback(async () => {
    try {
      const r = await fetch(`/api/chat/${id}/messages`, { cache: "no-store" });
      if (!r.ok) {
        setError(r.status === 403 ? "You can't open this chat here." : "Couldn't load messages.");
        return;
      }
      const j = (await r.json()) as { messages: Msg[] };
      setMsgs((prev) => {
        const pending = prev.filter((m) => m.pending || m.failed);
        return [...(j.messages ?? []).filter((m) => !m.deleted_at).slice(-80), ...pending];
      });
      setError("");
    } catch {
      setError("You're offline.");
    } finally {
      setLoading(false);
    }
  }, [id]);

  const markRead = useCallback(async () => {
    await fetch(`/api/chat/${id}/read`, { method: "POST" }).catch(() => null);
    onRead();
  }, [id, onRead]);

  useEffect(() => {
    void load().then(markRead);
    input.current?.focus();
    const stop = openChannel(`mini-chat:${id}`, (channel) =>
      channel.on("postgres_changes", { event: "*", schema: "public", table: "chat_messages", filter: `channel_id=eq.${id}` }, () => {
        void load().then(markRead);
      }),
    );
    const beat = window.setInterval(() => void load(), 5000);
    return () => {
      stop();
      window.clearInterval(beat);
    };
  }, [id, load, markRead]);

  // Keep the newest message in view unless the person scrolled up to read.
  useEffect(() => {
    const el = list.current;
    if (el && stick.current) el.scrollTop = el.scrollHeight;
  }, [msgs]);

  const send = async () => {
    const body = text.trim();
    if (!body || sending) return;
    const temp: Msg = {
      id: `tmp-${Date.now()}`,
      body,
      author_id: me,
      author_name: "You",
      created_at: new Date().toISOString(),
      deleted_at: null,
      parent_message_id: null,
      attachments: [],
      pending: true,
    };
    stick.current = true;
    setMsgs((m) => [...m, temp]);
    setText("");
    setSending(true);
    const fd = new FormData();
    fd.set("channel_id", id);
    fd.set("body", body);
    try {
      const r = await postChatMessage(fd);
      if (!r.ok) {
        setMsgs((m) => m.map((x) => (x.id === temp.id ? { ...x, pending: false, failed: true } : x)));
        setError(r.error ?? "Not sent.");
      } else {
        setMsgs((m) => m.filter((x) => x.id !== temp.id));
        await load();
      }
    } catch {
      setMsgs((m) => m.map((x) => (x.id === temp.id ? { ...x, pending: false, failed: true } : x)));
      setError("Not sent — check your connection.");
    } finally {
      setSending(false);
      input.current?.focus();
    }
  };
  const onKey = (e: KeyboardEvent<HTMLTextAreaElement>) => {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault();
      void send();
    }
  };

  const group = chat.channel_type !== "DIRECT";
  return (
    <>
      <div className="flex items-center gap-2 border-b border-line px-2 py-2">
        <button type="button" onClick={onBack} className="grid h-8 w-8 place-items-center rounded-full hover:bg-ink/[0.06]" aria-label="Back to chats">
          <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2.2" strokeLinecap="round">
            <path d="M15 18l-6-6 6-6" />
          </svg>
        </button>
        <span className="grid h-8 w-8 shrink-0 place-items-center rounded-full bg-ink/[0.07] text-[11px] font-semibold" aria-hidden>
          {group ? "#" : initials(chat.name)}
        </span>
        <p className="min-w-0 flex-1 truncate text-sm font-semibold">{chat.name}</p>
        <Link href={`/chat/${id}`} className="rounded-full px-2 py-1 text-[11px] text-muted hover:bg-ink/[0.06] hover:text-ink" title="Open the full chat">
          Expand ↗
        </Link>
      </div>

      <div
        ref={list}
        onScroll={(e) => {
          const el = e.currentTarget;
          stick.current = el.scrollHeight - el.scrollTop - el.clientHeight < 60;
        }}
        className="flex-1 space-y-1.5 overflow-y-auto overscroll-contain px-3 py-3"
      >
        {loading ? (
          <p className="py-8 text-center text-xs text-muted">Loading…</p>
        ) : msgs.length === 0 ? (
          <p className="py-8 text-center text-xs text-muted">No messages yet — say hi 👋</p>
        ) : (
          msgs.map((m, i) => {
            const mine = m.author_id === me;
            const prev = msgs[i - 1];
            const showName = group && !mine && prev?.author_id !== m.author_id;
            return (
              <div key={m.id} className={clsx("flex flex-col", mine ? "items-end" : "items-start")}>
                {showName && <span className="mb-0.5 ml-2 text-[10px] font-semibold text-signal">{m.author_name}</span>}
                <div
                  className={clsx(
                    "max-w-[85%] whitespace-pre-wrap break-words rounded-2xl px-3 py-1.5 text-[13px] leading-snug",
                    mine ? "rounded-br-md bg-volt text-black" : "rounded-bl-md bg-ink/[0.07]",
                    m.pending && "opacity-60",
                    m.failed && "ring-1 ring-danger",
                  )}
                >
                  {m.attachments?.map((a) =>
                    a.url && a.mime_type.startsWith("image/") ? (
                      <a key={a.id} href={a.url} target="_blank" rel="noreferrer" className="mb-1 block">
                        {/* eslint-disable-next-line @next/next/no-img-element */}
                        <img src={a.url} alt={a.file_name} className="max-h-40 rounded-lg object-cover" />
                      </a>
                    ) : (
                      <a key={a.id} href={a.url ?? `/chat/${id}`} target="_blank" rel="noreferrer" className="mb-1 block underline">
                        📎 {a.file_name}
                      </a>
                    ),
                  )}
                  {!(m.attachments?.length && /^Shared /.test(m.body)) && m.body}
                  <span className={clsx("ml-2 inline-block align-bottom text-[9px]", mine ? "text-black/60" : "text-muted")}>
                    {m.failed ? "not sent" : m.pending ? "sending…" : chatTime(m.created_at, new Date(), timezone)}
                  </span>
                </div>
              </div>
            );
          })
        )}
      </div>

      {error && <p className="border-t border-line bg-danger/10 px-3 py-1.5 text-[11px] text-danger">{error}</p>}
      <div className="flex items-end gap-2 border-t border-line p-2">
        <Link
          href={`/chat/${id}`}
          className="grid h-9 w-9 shrink-0 place-items-center rounded-full text-muted hover:bg-ink/[0.06] hover:text-ink"
          title="Send files from the full chat"
          aria-label="Attach a file (opens the full chat)"
        >
          <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" strokeWidth="2" strokeLinecap="round" strokeLinejoin="round">
            <path d="M21 11.5l-8.6 8.6a5 5 0 0 1-7.1-7.1l8.6-8.6a3.3 3.3 0 0 1 4.7 4.7L10 17.7a1.7 1.7 0 0 1-2.4-2.4l7.9-7.9" />
          </svg>
        </Link>
        <textarea
          ref={input}
          value={text}
          onChange={(e) => setText(e.target.value)}
          onKeyDown={onKey}
          rows={1}
          maxLength={10000}
          placeholder="Type a message…"
          aria-label={`Message ${chat.name}`}
          className="input max-h-28 min-h-9 flex-1 resize-none py-2 text-sm"
        />
        <button
          type="button"
          onClick={() => void send()}
          disabled={!text.trim() || sending}
          className="grid h-9 w-9 shrink-0 place-items-center rounded-full bg-volt text-black disabled:opacity-40"
          aria-label="Send"
        >
          <svg width="16" height="16" viewBox="0 0 24 24" fill="currentColor">
            <path d="M3.4 20.4l17.4-7.5a1 1 0 0 0 0-1.8L3.4 3.6a1 1 0 0 0-1.4 1.1L4 11l9 1-9 1-2 6.3a1 1 0 0 0 1.4 1.1z" />
          </svg>
        </button>
      </div>
    </>
  );
}
