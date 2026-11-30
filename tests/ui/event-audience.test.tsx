// @vitest-environment jsdom
import { afterEach, describe, expect, it } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { EventAudience } from "@/app/(app)/calendar/event-audience";
afterEach(() => cleanup());

const people = [
  { id: "a", full_name: "Aman", designation: "SEO", department_id: "d1", department_name: "SEO" },
  { id: "k", full_name: "Kevin Leo", designation: "Developer", department_id: "d2", department_name: "Development" },
  { id: "r", full_name: "Riya Sharma", designation: "Designer", department_id: "d2", department_name: "Development" },
];
const setup = () =>
  render(
    <form>
      <EventAudience
        people={people}
        teams={[{ id: "t1", name: "Developers Team" }]}
        departments={[{ id: "d1", name: "SEO" }, { id: "d2", name: "Development" }]}
        teamMembers={[{ team_id: "t1", employee_id: "k" }, { team_id: "t1", employee_id: "r" }]}
      />
    </form>,
  );
const invited = () => [...document.querySelectorAll('input[name="attendee_ids"]')].map((i) => (i as HTMLInputElement).value).sort();

describe("calendar attendees", () => {
  it("lets you tick several people", () => {
    setup();
    fireEvent.click(screen.getByLabelText(/Aman/));
    fireEvent.click(screen.getByLabelText(/Riya Sharma/));
    expect(invited()).toEqual(["a", "r"]);
    expect(screen.getByText("2 selected")).toBeTruthy();
  });
  it("adds a whole team or department in one go, and search filters", () => {
    setup();
    fireEvent.change(screen.getByLabelText("Add everyone in a team"), { target: { value: "t1" } });
    expect(invited()).toEqual(["k", "r"]);
    fireEvent.change(screen.getByLabelText("Add everyone in a department"), { target: { value: "d1" } });
    expect(invited()).toEqual(["a", "k", "r"]);
    fireEvent.change(screen.getByLabelText("Search people"), { target: { value: "riya" } });
    expect(screen.queryByLabelText(/Aman/)).toBeNull();
  });
  it("shows the team box only for team events, and no invitees for private ones", () => {
    setup();
    expect(document.querySelector('select[name="team_id"]')).toBeNull();
    fireEvent.change(document.querySelector('select[name="visibility"]')!, { target: { value: "TEAM" } });
    expect(document.querySelector('select[name="team_id"]')).toBeTruthy();
    expect(document.querySelector('select[name="department_id"]')).toBeNull();
    fireEvent.change(document.querySelector('select[name="visibility"]')!, { target: { value: "PRIVATE" } });
    expect(screen.queryByLabelText("Search people")).toBeNull();
  });
});
