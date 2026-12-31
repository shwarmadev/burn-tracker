import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, expect, it, vi } from "vitest";
import { SignIn, type SignInView } from "./SignIn";

const link: SignInView = {
  current: { provider: "claude", email: "studio@example.com" }, number: 1, total: 3,
  phase: "link", qr: "data:image/png;base64,AA==",
};
afterEach(cleanup);

it("hands a paste straight to native without retaining it in the input", () => {
  const send = vi.fn();
  render(<SignIn state={link} send={send} />);
  expect(screen.getByText(/this Mac/)).toBeTruthy();
  const input = screen.getByLabelText("Paste the code from Claude");
  fireEvent.paste(input, { clipboardData: { getData: () => "first#second" } });
  expect(send).toHaveBeenCalledWith({ code: "first#second" });
  expect((input as HTMLInputElement).value).toBe("");
  expect(document.body.textContent).not.toContain("first#second");
  fireEvent.click(screen.getByRole("button", { name: "Paste from Clipboard" }));
  expect(send).toHaveBeenLastCalledWith({ paste: true });
});

it("shows recovery and completion without leaving a stale input", () => {
  const send = vi.fn();
  const show = (changes: Partial<SignInView>) => <SignIn state={{ ...link, ...changes }} send={send} />;
  const page = render(show({ phase: "partial" }));
  expect(screen.getByRole("alert").textContent).toBe("Missing # and the second half. Copy the full code and paste again.");
  for (const phase of ["failed", "expired", "wrongAccount", "wrongCode", "offline"] as const) {
    page.rerender(show({ phase }));
    expect(screen.queryByLabelText("Paste the code from Claude")).toBeNull();
    fireEvent.click(screen.getByRole("button", { name: "Try again" }));
    expect(send).toHaveBeenLastCalledWith({ retry: true });
  }
  page.rerender(show({ phase: "done", next: { provider: "codex" } }));
  fireEvent.click(screen.getByRole("button", { name: "Next" }));
  expect(send).toHaveBeenLastCalledWith({ next: true });
  page.rerender(show({ phase: "done", number: 3 }));
  expect(screen.queryByText("Next")).toBeNull();
  expect(screen.getByText("Signed in to Claude on this Mac")).toBeTruthy();
});

it("Codex waits without requesting a pasted code", () => {
  render(<SignIn state={{ ...link, current: { provider: "codex" }, userCode: "ABCD-1234" }} send={vi.fn()} />);
  expect(screen.getByText("ABCD-1234")).toBeTruthy();
  expect(screen.getByText("Burn will finish signing in once you approve.")).toBeTruthy();
  expect(document.querySelector("input")).toBeNull();
});

it("waits for Codex in the right browser and lets the user cancel", () => {
  const send = vi.fn();
  render(<SignIn state={{ ...link, phase: "browser", current: { provider: "codex" } }} send={send} />);
  expect(screen.getByText("Finish signing in to Codex in your browser.")).toBeTruthy();
  expect(screen.queryByText("Open here")).toBeNull();
  expect(screen.queryByText("Copy link")).toBeNull();
  expect(document.querySelector("img, input, code")).toBeNull();
  fireEvent.click(screen.getByRole("button", { name: /Cancel/ }));
  expect(send).toHaveBeenCalledWith({ close: true });
});

it("shows the command failure as plain text, and a general one when it gives none", () => {
  const show = (message?: string) => <SignIn state={{ ...link, phase: "failed", message }} send={vi.fn()} />;
  const page = render(show("Could not save <account>."));
  expect(screen.getByRole("alert").textContent).toBe("Could not save <account>.");
  for (const nothing of [undefined, "  "]) {
    page.rerender(show(nothing));
    expect(screen.getByRole("alert").textContent).toBe("Burn couldn’t finish signing in.");
  }
});
