import { describe, expect, it } from "vitest";
import { chatTime, initials, previewLine, sortInbox, type InboxItem } from "@/lib/engines/chat-inbox";

const item = (o: Partial<InboxItem>): InboxItem => ({
  channel_id: "c",
  name: "Developers Team",
  channel_type: "GROUP",
  description: "team group",
  last_message_at: "2026-11-30T10:00:00Z",
  last_body: "Staging link is up",
  last_author: "Kevin Leo",
  last_mine: false,
  unread: 0,
  ...o,
});

describe("chat inbox", () => {
  const now = new Date("2026-11-30T12:00:00Z"); // 5:30 pm IST
  it("shows time today, Yesterday, weekday, then date (India time)", () => {
    expect(chatTime("2026-11-30T10:35:00Z", now)).toBe("4:05 pm");
    expect(chatTime("2026-11-29T10:00:00Z", now)).toBe("Yesterday");
    expect(chatTime("2026-11-27T10:00:00Z", now)).toBe("Fri");
    expect(chatTime("2026-11-10T10:00:00Z", now)).toBe("10 Nov");
    expect(chatTime(null, now)).toBe("");
  });
  it("previews who said what", () => {
    expect(previewLine(item({}))).toBe("Kevin: Staging link is up");
    expect(previewLine(item({ last_mine: true }))).toBe("You: Staging link is up");
    expect(previewLine(item({ channel_type: "DIRECT" }))).toBe("Staging link is up");
    expect(previewLine(item({ last_body: null }))).toBe("team group");
  });
  it("puts the newest conversation on top", () => {
    const s = sortInbox([item({ channel_id: "a", last_message_at: "2026-11-29T10:00:00Z" }), item({ channel_id: "b", last_message_at: null }), item({ channel_id: "c" })]);
    expect(s.map((x) => x.channel_id)).toEqual(["c", "a", "b"]);
  });
  it("makes initials", () => {
    expect(initials("Kevin Leo")).toBe("KL");
    expect(initials("SEO Team")).toBe("ST");
    expect(initials("# general")).toBe("GE");
  });
});
