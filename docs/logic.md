# How Burn thinks

**Goal.** Get the most work out of everything you've paid for, and never run out. Pay extra only when every plan is
empty. Aim for your paid target, and never stop work for it.

**Room** is anything you can still burn: what's left in each account's week, the weeks to come, reset credits, and your
paid target. All of it has an end. A **point** is 1% of one account's week, scaled by its plan's worth (rule 6) if your
plans differ.

**Always live.** Every check works it all out again from what is true now. A new credit, a gift reset or a changed
target counts from the next check.

## 1. Which account
**Use the account whose week ends soonest, out of those with room. At 98% used it counts as empty: move to the next.**
*Why.* Room dies when its week ends. Work given to a later week could have gone to the sooner one, and the later room
would still be there. So with weekly limits alone, no other order can do more, whatever comes next.
- You can set this from 95 to 99%. Closer to 100%, more switches hit the limit first. The last points aren't wasted: with
  nowhere else to go, work carries on into them.
- If Burn plans to use an account's reset credit, that account counts as ending when the credit expires, if that comes
  first.
- With a five-hour limit too, an account needs room in both.
- If Burn can't read an account, it doesn't move you there. If you're already on it, you stay until it refuses work.
- An account that refuses work is skipped until it reads again or that limit resets. So is one that needs a new sign-in,
  until it has one.

## 2. Pace now
**Points used in the last 60 minutes, plus paid use counted as points.** The last day and week count both too.
*Why.* It answers "how fast am I burning right now". Only a rise above the last high counts until a refill is confirmed,
so a dip in the meter can't look like work. A confirmed refill counts what was used since its first reading, and a new
week all it shows. One reading of the week just left says nothing: another computer's clock is behind. Two in a row mean
that week never ended, so it carries on from its high. A week begins with its first use, so until the last one is over, one
at 0 with all its time left is not yet another. After a gap in readings, such as sleep, it counts from the first reading back and says so. The
last day and week do count what rose in the gap, such as work on another Mac, spread evenly over it.
- Google's servers disagree by up to a point about one Antigravity week, each for minutes at a time. So there a fall of two
  points or less is no refill unless nothing is left used, and work read from a server that is behind counts once another
  shows it.
- With other computers set up, the readings of all of them count, each once, so all work out the same numbers.
- Paid use made before Burn has learned what a point is worth (rule 6) can't be counted, so the pace says it is unknown
  instead of leaving that work out.
- Until there is a day to go by, the page looks ahead at the average of the hours so far, from the first one on.
- The page draws the two weeks ahead twice: at the last day's pace, and at the ideal pace, worked out again at every moment
  that changes it, as Burn does.

## 3. Ideal pace
**The steadiest pace that uses everything your plans give you and never runs out.**
*How.* Draw two lines over time: the most you could have burned by then, and the least you must burn so no plan room is
lost. Pull a string tight between them. Its slope now is the ideal pace.
*Where it aims.* By the time the last thing you hold ends, you should be running as lean as you can and still last: the
smallest reserve that lets you keep burning everything that refills, forever, with no dry hour.
*Why.* Above the top line you run dry. Below the bottom line room is lost. Aim leaner and you'd run dry later; aim
fuller and you leave work undone. The tight string gets there with the smallest changes of pace (Yao, Demers and
Shenker, 1995).
- It never asks for more than your own fastest hour. Until Burn has seen one, it shows what your accounts refill per
  hour.
- If emptying an account at the pace of your fastest full day would lead rule 5 to use a Codex credit, the ideal rises
  to that pace, or as near to it as never runs dry before a blocked account opens. Otherwise it stays put.

## 4. Paid target
**The target adds room that ends with the month and comes back the next. It is burned last, when every account is
empty.**
*Why.* Paying while an account has room can only cost more. The target raises the ideal pace so accounts empty sooner
and paid use can start. Burn never asks for a sprint just to spend it, so a full month typically ends about a tenth
under target. Past the target, Burn says so once and work goes on.
- While paid use is off or its limit is reached at the provider, the target can't be spent and doesn't count.
- Only the provider's own monthly limit ends paid use. The target never does.

## 5. Reset credits
**A credit is extra room, and the ideal pace makes space for it: empty the account before the credit expires, reset,
burn again.**
- *Claude* refills the same week, so an emptied account gains up to a whole extra week of room. Speed adds nothing, as
  long as it empties in time.
- *Codex* starts a new week, so you gain the time left in the old one. The faster you empty a fresh week, the more you
  gain: with one account, about half a week at twice the refill pace, three quarters at four times. That is why the
  ideal pace rises in the week Burn plans to use one.

**When to use it.** While a credit's account is empty, and just before the credit expires, every check finds the best
mix of "use" and "hold" for all your credits, played forward at your last-day pace (after an idle day, at just
right, or the rate your plans refill). It uses one now only if the best mix starts that way. On a tie it holds, unless every account is empty, or it's the last chance and the reset would add room.
It never uses one on an account it can't read right now. While Burn may not use credits, or only watches, it plans
without them.
*Why.* Too early replaces room you still had. Too late loses the credit, or a Claude week with no time left to burn it.

## 6. What 1% is worth
**Learned, never fixed: the list price of the work done ÷ the points it used, for a typical stretch of that plan's
last 100 points.** A stretch is whole hours joined until they hold five points or more. Burn takes the middle one's
price, so a few with work it couldn't fully see bend it little. The same price sizes the plans and the paid target.
The page never shows it. Burn also takes how far the other stretches reach from that price, leaving out the few dearest
and cheapest. With under five stretches in those points, or a reach as big as the price, the plan isn't learned yet. A
lasting change counts once most of those stretches came after it, however many points each holds.
*Why.* Labs can give people different amounts and change them any time. This only turns money into points and compares
different plans. Accounts on the same plan are always the same size, and until a plan is learned it counts as the
smallest. A wrong guess can bend the pace, never pick the wrong account.
- Burn keeps the tokens of each model by hour and prices them at today's list, so a new list applies to all of them at
  once. An hour with a model it has no price for teaches nothing, rather than too little.
- An hour counts only once it is over and every log was read past its end. An hour a log Burn couldn't read may hold work
  from counts neither as work nor as work done elsewhere.
- With other computers set up, an hour's work is what they all logged in it, and it counts once each has read its logs for it.
- Another device, or the website, moves the meter with work no log here holds. When more than a tenth of a plan's
  points came with nothing logged that hour or the one before, Burn learns no price, and with no other plan to go by
  it leaves the paid target out of the ideal pace, instead of making a point look cheap.
- Work belongs to the plan the account was on at the time. When an account changes plan, its meter starts afresh, and the
  hours before keep the size of the old plan. Only the page's line of past room is a share of the plans you have now.

**What you see instead is what an hour of paid use would cost: the points each hour used, times that price, for the middle
half of the hours you worked in the last 24.** A quarter of them cost less than "US$60 to US$90 an hour" and a quarter cost
more. An hour that used nothing isn't one you worked, and what rose while the Mac slept says nothing about any one hour.
It needs four hours, and says nothing until a point has a price. Points count work done anywhere, so what no log here
holds costs as much as the rest, as in a paid block's estimate.
*Why.* Paid use is charged at about list price, so the same work costs this once the plans are out. Hours differ a lot, so
one number would mislead.

## 7. Every account is empty
**Use a credit if rule 5 says so. If not, use up the last points. Then pay, if you turned that on. If not, wait on the
account that refills first.** The last points include what is left of a week whose five-hour limit is past the switch
point but not yet spent.

**So a block with every account empty is paid, out, or paid and then out.** The page shows each part with its length and
its start. Paid use carries on at your last day's pace until the provider's own monthly limit is reached. From there you are out
until an account refills or the next billing month begins. With no limit known, the whole block is paid.
*Out of prepaid credit.* Paid use needs credit at the provider, and a limit isn't credit. When the provider says it is
used up, the page says so and by when to top it up. Blocks still ahead show as paid, because a top-up can come first. One
under way is out.
*What it costs.* The points in the paid part, times the price of a point (rule 6), in the currency the provider bills in.
It is an estimate, and it isn't shown until a point has a price.

**The dial is pace now against the ideal pace, in six levels.** Ideal is a band around the ideal pace, not a promise:
the page says whether you last at your last day's pace. The page shades the same band as the Goldilocks zone. It is safe
to its edges because the ideal pace moves with what is left: burn a little slow and it rises, a little fast and it falls.
With nothing left to burn, the dial shows when room returns instead.

| Level | Pace now, as a share of the ideal pace |
| --- | --- |
| Idle | none |
| Low | under 50% |
| Medium | 50% to 85% |
| Ideal | 85% to 115% |
| Over | 115% to 150% |
| Way over | 150% and up |
