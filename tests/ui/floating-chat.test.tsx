// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";

vi.mock("next/navigation", () => ({ usePathname: () => "/dashboard" }));
vi.mock("@/lib/supabase/browser", () => ({ openChannel: () => () => {} }));
const post = vi.fn(async (_fd: FormData) => ({ ok: true }));
vi.mock("@/app/(app)/chat/actions", () => ({ postChatMessage: (fd: FormData) => post(fd) }));
afterEach(() => cleanup());

const inbox = {
  total: 2,
  items: [
    { channel_id: "c1", name: "Developers Team", channel_type: "GROUP", description: null, last_message_at: new Date().toISOString(), last_body: "staging is up", last_author: "Kevin Leo", last_mine: false, unread: 2 },
    { channel_id: "c2", name: "Riya Sharma", channel_type: "DIRECT", description: null, last_message_at: "2026-11-01T10:00:00Z", last_body: "ok", last_author: "Riya Sharma", last_mine: false, unread: 0 },
  ],
};
const messages = {
  messages: [
    { id: "m1", body: "staging is up", author_id: "k", author_name: "Kevin Leo", created_at: new Date().toISOString(), deleted_at: null, parent_message_id: null, attachments: [] },
  ],
};

describe("floating chat", () => {
  it("shows unread, opens a conversation inside the window and sends a reply", async () => {
    const fetchMock = vi.fn(async (url: string) => ({
      ok: true,
      status: 200,
      json: async () => (url.includes("/inbox") ? inbox : url.includes("/messages") ? messages : { ok: true }),
    }));
    vi.stubGlobal("fetch", fetchMock);
    const { FloatingChat } = await import("@/components/chat/floating-chat");
    render(<FloatingChat employeeId="me" timezone="Asia/Kolkata" />);
    await waitFor(() => expect(screen.getByText("2")).toBeTruthy(), { timeout: 2000 }); // red badge
    await act(async () => fireEvent.click(screen.getByRole("button", { name: /Chat — 2 unread/ })));
    const names = screen.getAllByText(/Developers Team|Riya Sharma/).map((e) => e.textContent);
    expect(names[0]).toBe("Developers Team"); // newest on top
    await act(async () => fireEvent.click(screen.getByText("Developers Team")));
    await waitFor(() => expect(screen.getAllByText("staging is up").length).toBeGreaterThan(0));
    expect(fetchMock.mock.calls.some(([u]) => String(u) === "/api/chat/c1/read")).toBe(true); // marked read
    const box = screen.getByLabelText("Message Developers Team");
    fireEvent.change(box, { target: { value: "On it 👍" } });
    await act(async () => fireEvent.keyDown(box, { key: "Enter" }));
    expect(post).toHaveBeenCalledTimes(1);
    const fd = post.mock.calls[0]![0];
    expect([fd.get("channel_id"), fd.get("body")]).toEqual(["c1", "On it 👍"]);
    vi.unstubAllGlobals();
  });
});
