// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import { act, cleanup, fireEvent, render, screen } from "@testing-library/react";

const push = vi.fn();
vi.mock("next/navigation", () => ({ useRouter: () => ({ push }) }));
afterEach(() => cleanup());

const base = { completed: "", in_progress: "", blockers: "", tomorrow: "", hours: "" };

async function form(extra: Record<string, unknown> = {}) {
  const { DailyUpdateForm } = await import("@/app/(app)/daily-updates/update-form");
  render(
    <DailyUpdateForm
      action={() => {}}
      date="2026-11-30"
      minDate="2026-11-23"
      maxDate="2026-11-30"
      initial={base}
      hoursFromAttendance={null}
      exists={false}
      {...extra}
    />,
  );
}
const box = (name: string) => document.querySelector(`[name="${name}"]`) as HTMLTextAreaElement | HTMLInputElement;

describe("daily update form", () => {
  it("pasting a whole update fills the empty boxes", async () => {
    await form();
    const text =
      "*Today's Work Update*\n1. Aurelia setup\n\n*Pending:* booking module\n*Blockers:* DNS\n*Tomorrow:* client call\n*Hours:* 7:30";
    await act(async () => {
      fireEvent.paste(box("completed"), { clipboardData: { getData: () => text } });
    });
    expect(box("completed").value).toBe("1. Aurelia setup");
    expect(box("in_progress").value).toBe("booking module");
    expect(box("blockers").value).toBe("DNS");
    expect(box("tomorrow").value).toBe("client call");
    expect(box("hours").value).toBe("7.5");
    expect(screen.getByText(/Filled from your paste/)).toBeTruthy();
    await act(async () => fireEvent.click(screen.getByText("Undo")));
    expect(box("in_progress").value).toBe("");
  });
  it("suggests hours from attendance and lets you pick another day", async () => {
    await form({ hoursFromAttendance: "8.25" });
    expect(box("hours").value).toBe("8.25");
    expect(screen.getByText(/Filled from your attendance/)).toBeTruthy();
    const date = document.querySelector('input[type="date"]') as HTMLInputElement;
    expect(date.min).toBe("2026-11-23");
    expect(date.max).toBe("2026-11-30");
    await act(async () => fireEvent.change(date, { target: { value: "2026-11-27" } }));
    expect(push).toHaveBeenCalledWith("/daily-updates?date=2026-11-27");
  });
});

describe("daily update — task statuses", () => {
  const task = (id: string, title: string) => ({
    id,
    title,
    status: "TODO",
    deadline: null,
    dueLabel: "Sat 05 Dec, 6:00 PM",
    team: "Developers Team",
    week: true,
    acknowledged: false,
    assignedBy: "Priya",
    carried: false,
  });
  it("lists every open task and requires a status", async () => {
    await form({ tasks: [task("t1", "ANS landing page"), task("t2", "Fix SEO meta")] });
    expect(screen.getByText("ANS landing page")).toBeTruthy();
    expect(screen.getByText("2 left")).toBeTruthy();
    const radios = document.querySelectorAll('input[name="task:t1:outcome"]');
    expect(radios).toHaveLength(4);
    expect((radios[0] as HTMLInputElement).required).toBe(true);
  });
  it("finishing a task lists it in Completed; switching to “worked on it” moves it", async () => {
    await form({ tasks: [task("t1", "ANS landing page")] });
    await act(async () => fireEvent.click(screen.getByText("Finished ✓")));
    expect((box("completed") as HTMLTextAreaElement).value).toBe("• ANS landing page");
    expect(screen.getByText(/Goes to your manager for approval/)).toBeTruthy();
    await act(async () => fireEvent.click(screen.getByText("Worked on it")));
    expect((box("completed") as HTMLTextAreaElement).value).toBe("");
    expect((box("in_progress") as HTMLTextAreaElement).value).toBe("• ANS landing page");
  });
  it("a blocked task asks what's blocking it", async () => {
    await form({ tasks: [task("t1", "ANS landing page")] });
    await act(async () => fireEvent.click(screen.getByText("Blocked")));
    expect((box("task:t1:note") as HTMLInputElement).required).toBe(true);
  });
});
