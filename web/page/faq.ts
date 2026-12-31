/** Where Burn switches, in words. Until a report says, only the default is known. */
export function switching(point?: number) {
  return { at: point === undefined ? "98%, unless you change it," : `${point}%`, left: Number((100 - (point ?? 98)).toFixed(2)) };
}

export function questions(point?: number) {
  const { at, left } = switching(point);
  return [
    ["What do %/h and its colours mean?",
      "%/h is how much of one account’s week you used in the last hour, added up over your accounts. Green is " +
      "close to just right, the rate that uses your plans without running out. Red is too fast. Grey is slow."],
    ["Why does the just-right rate change?",
      "Burn checks what’s left and when it resets. A refill, a new credit or a change to your paid target can " +
      "change how fast you can go without running out."],
    ["Why switch before an account is empty?",
      `Once you allow switching, Burn moves on at ${at} so you don’t hit the limit mid-task. It picks the account with ` +
      `room that resets soonest. If there’s nowhere else to go, Burn can still use the last ${left}%.`],
    ["When is it worth using a reset credit?",
      "Once you allow reset credits, Burn checks if a reset now beats waiting when an account is empty or a credit is " +
      "about to expire. It goes by your last day’s pace and usually waits on a tie. Claude refills the same week. " +
      "Codex starts a new one, so an early reset saves more time."],
    ["Will my monthly budget stop a session?",
      "No. It’s a target that raises your just-right rate. Paid use starts only if you’ve turned it on and all plans " +
      "are empty. Go over the target and Burn tells you once. Your sessions keep running."],
    ["What would paid usage cost me?",
      "About what your work costs at list price, once your plans run out. Burn prices each hour you worked in the last " +
      "24 and leaves out the cheapest and dearest quarters. It shows nothing with under four such hours, or when over a " +
      "tenth of your use isn’t in its logs, like use on the web."],
    ["Do I have to sign in on every Mac?",
      "Only on the Macs where you want Burn. One sign-in to an account counts its use from every device. Each Mac needs " +
      "its own sign-in to every account it shows. A login changes whenever it renews, so two Macs sharing one would " +
      "sign each other out."],
    ["What can Burn see and change?",
      "Burn reads your usage, limits, reset times and credits, and only watches until you say yes. Tell your agent, or " +
      "run burn allow switching. Then you can also run burn allow reset-credits or burn allow paid-usage."],
    ["Why does Burn say it’s learning my rate?",
      "Burn needs readings to measure use. After a gap, like when your Mac sleeps, it counts from the first " +
      "reading back. Until Burn knows your fastest hour, it uses the rate at which your plans refill."],
    ["How do I change the switch point or the shortcut?",
      "Run burn config set threshold with 95 to 99 for Claude and Codex. Use burn config set hotkey with cmd+shift+b, " +
      "on for ⌘8 or off for none. It also sets the window’s page_keys " +
      "(chart, details, light or dark: c,d,l), chart (room or rate) and theme (light, dark or mac), and menu_bar " +
      "(numbers or dials)."],
  ] as const;
}
