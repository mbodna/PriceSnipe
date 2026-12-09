# Changelog

Versions are `MAJOR.MINOR.BUILD`. The build number goes up by one for every change made to the addon and resets to 1 with each new minor or major release (1.0 and 1.1 started at build 46 because 45 development iterations came before the first public release).

## 2.2.28

- Auto-confirm now waits 0.1s by default (was 0.05s). In testing, 0.1s did as well as or better than 0.05s; 0.2s was clearly worse. Change it in **Settings > Confirm wait** or with `/snipe autoconfirm <seconds>`.

## 2.2.27

- The auto-confirm wait (0.05s) is now configurable: **Settings > Confirm wait** or `/snipe autoconfirm <seconds>` (0–1s; blank in Settings resets to 0.05s).
- Debug log tracks the wait: `[SET]` lines on load, when the Auction House opens and when auto-confirm or its wait changes; `[CONFIRM]` lines end with `mode auto|manual wait Xs`; `[AUTO]` lines include the wait setting.

## 2.2.26

- Removed the Min count setting and `/snipe mincount` (added in 2.2.23).
- Removed the 2.2.1 buying logic toggle (Settings checkbox and `/snipe logic`, added in 2.2.20) and the `{cur}`/`{2.2.1}` debug log tags (2.2.21). The current buying logic is always used.

## 2.2.25

- Auto-confirm now waits 0.05s after a quote within max (was 0.1s).

## 2.2.24

- Auto-confirm now waits 0.1s after a quote within max (was 0.2s).

## 2.2.23

- Added a **Min count** setting (Settings box or `/snipe mincount <n>|off`). Listings with fewer than that many for sale are skipped. For commodities it counts everything at the cheapest price, because the auction house always sells the cheapest first.

## 2.2.22

- Auto-confirm now waits 0.2s after a quote within max before confirming (confirming the instant the quote arrived failed more often in the logs). Pressing the hotkey during the wait confirms straight away. The debug log's `[AUTO]` line shows the actual wait.

## 2.2.21

- Debug log lines are tagged with the buying logic in use: `{cur}` for current or `{2.2.1}`. Switching logic also logs a `[LOGIC]` line.

## 2.2.20

- Added a buying logic toggle (Settings checkbox "2.2.1 buying logic" or `/snipe logic current|2.2.1`). 2.2.1 mode uses the 2.2.1 timings (search retry 0.5s, quote re-send 0.6s, quote prompt 1s, confirm timeout 2s), no auto-confirm, a plain Auto-refresh timer, no re-send of dropped searches, always cancels over-max quotes, and searches right after a failed purchase. The search limit guard stays on in both modes.

## 2.2.19
- Removed quick refresh (`RefreshCommoditySearchResults`): it stopped new listings from showing up. Re-searches are full searches again. The search limit guard and 1.5s confirm timeout stay.

## 2.2.18
- Search limit guard: the server allows 100 searches a minute, so PriceSnipe now holds searches at 95 a minute and resumes when it can (logged as `[LIMIT]`).
- Quick refresh (experimental): re-searches of the commodity on screen use `RefreshCommoditySearchResults` instead of a full search. If 3 refreshes in a row go unanswered it switches back to full searches until `/reload`. Toggle with `/snipe quickrefresh on|off`; logged as `[REFRESH]`.
- Confirm timeout raised from 1.2s to 1.5s, since some purchase results took up to 1.22s.

## 2.2.17
- Removed auto-quote: the game ignores quote requests not sent from a key press, so it saved no time.

## 2.2.16
- Auto-quote (experimental): a hotkey press made while searching or waiting on the auction house now requests the price quote as soon as matching results arrive (within 1s), saving a press. If the game ignores it, the next press re-sends it after 0.3s. Toggle with `/snipe autoquote on|off`; the debug log marks it with an `[AUTO] quote after results` line.

## 2.2.15
- Restores the 2.2.14 changes (auto-confirm, richer debug log, fewer Internal Auction Errors) that the 2.2.10 build accidentally reverted, keeping its Activity-only messages.

## 2.2.10
- Messages (purchases, failures, Chumming, settings changes, command replies) now go only to the Activity feed instead of the chat window. The `/snipe` command help and `/snipe list` still print to chat since you ask for them directly.

## 2.2.14
- Auto-confirm (2.2.10): a purchase is confirmed automatically once the price quote arrives within your max, so one hotkey press buys instead of two. Toggle with `/snipe autoconfirm on|off` (on by default).
- Debug log (2.2.11-2.2.12): holds 60,000 lines instead of 20,000, and adds QUOTE, CONFIRM and RESULT lines (quoted vs searched price, timing, latency, FPS) plus the auction house error events.
- Internal Auction Error (2.2.13-2.2.14): searches wait 0.3s after a cancelled quote or failed purchase, and a quote over your max is no longer cancelled while the auction house is busy. This cut the errors by more than half.

## 2.2.9
- Chumming: if a search shows another seller's listing at or below your List Price within the last 5 seconds when a listing comes due, the listing is delayed 10 seconds (rechecked after the delay). Requires the Chumming item to be tracked so it gets searched.

## 2.2.8
- Dropped searches are re-sent the moment the auction house reports ready instead of waiting for the retry timer; fallback retry lowered from 0.5s to 0.3s.
- Confirm timeout lowered from 2s to 1.2s and the quote-wait prompt from 1s to 0.8s.
- Quote re-send window raised from 0.6s to 0.8s so presses no longer send duplicate quote requests while a quote is still on its way.

## 2.2.7

- The PriceSnipe window is now split 65/35 instead of 50/50: Matching auctions and Activity take the left 65%, the price graph and Trade session the right 35%.

## 2.2.6

- Fixed the Chumming settings (Item, List Price, Amount, Session Max, Every) showing blank until clicked when the settings window opens.

## 2.2.5

- Activity now fills the left half of the bottom of the window, like Matching auctions.
- New Trade session panel in the bottom right: start time and duration, purchases (orders and items), gold spent and average price, missed trades (quotes above your max and failed confirms), win rate, Chumming listings, and average price paid per item. Updates live.
- Debug logging is off by default. Updating turns it off once if it was on; use `/snipe debug on` to enable it again.

## 2.2.4

- After a failed purchase, the refresh search now waits for the auction house to be ready (~0.1s) instead of being dropped and retried 0.5s later, finding the next listing ~0.4s sooner.
- Automatic re-searches now fire the moment the auction house is ready once the Auto-refresh delay (measured from the last search) has passed, removing ~0.15s from every search cycle.
- Debug log keeps 20,000 lines (about 40 minutes of busy trading) instead of 5,000.

## 2.2.3
- Chumming listings made are now purple in Activity, so they stand apart from purchases (green).

## 2.2.2
- Activity feed is color coded: green for purchases and Chumming listings made, red for failed or cancelled trades and listings, orange for retries and price changes, blue for buying in progress, gold for Chumming notices, grey for searching.

## 2.2.1
- New feature: **Chumming**. Lists an item at a price you choose every so often to drive the average listing price down.
  - Settings > Chumming: Item, List Price (per item), Amount per listing (default 1), Session Max (items per auction house visit, default 10), Every (seconds between listings, default 30) and an Enabled checkbox.
  - The game only allows posting from a key press, so a due listing is posted by the next hotkey press that has nothing to buy. Purchases always come first.
  - Listings are 12 hours. Missing items, too little gold for the deposit and failed listings are reported in Activity.
  - Chumming status is shown in the PriceSnipe tab header and the Settings window.
  - New command: `/snipe chum [on | off]`.

## 2.1.2 - Fewer duplicate quote requests

- A press while waiting for a price quote now re-sends the request only after 0.6s (was 0.3s). Quotes usually take about 0.45s, so the old delay sent duplicates that the server dropped and that slowed the confirm by about 0.1s. If the server reports the request was dropped, the next press re-sends it straight away.

## 2.1.1 - Faster confirm

- **Confirm no longer waits for the auction house:** the log showed the confirm press was refused as "busy" for about 0.5s after every price quote (60 extra presses in one session), while other buyers took the listings. Confirm is now sent on the first press and the client sends it as soon as the auction house is ready.
- If the server drops the confirm or doesn't answer within 2 seconds, PriceSnipe goes back to the confirm step so the next press sends it again (instead of hanging until the 10-second timeout).

## 2.1.0 - Price graph and track checkboxes

Minor release with the changes since 2.0.1:

- **Price graph:** a line graph in the upper right of the PriceSnipe tab plots the cheapest listing of a tracked item over the last 10 minutes, with your max price as an orange line. Click it to switch items.
- **Cheapest listing above max:** Matching auctions also shows the cheapest listing above your max price for each tracked item, in grey. It is for reference only, is never bought and isn't counted in the totals.
- **New layout:** Matching auctions and Activity are left-aligned, and Matching auctions takes the left half of the tab.
- **Track checkboxes:** each item in Settings has a checkbox. Unchecked items stay in the list but aren't searched, shown or graphed.
- **Max % removed:** the Max % purchase limit is gone from Settings, the Add item box and `/snipe add`. Max Qty is the only quantity limit, and saved percentages are dropped.
- **No more 10-second stalls:** if the server ignores a search (seen after a failed purchase), it is re-sent after 0.5s instead of waiting for the 10-second timeout.

## 2.0.7

- Unanswered searches are now re-sent after 0.5s instead of 1.5s, shortening the pause after a failed purchase.

## 2.0.6

- Fixed a 10-second stall when the server silently ignores a search (seen after a failed purchase): unanswered searches are now re-sent every 1.5s.

## 2.0.5

- Removed the Max % purchase limit (Settings column, Add item box and `/snipe add` option). Max Qty is the only quantity limit; saved percentages are dropped.

## 2.0.4

- Settings: each tracked item has a checkbox. Checked items are searched for; unchecked items stay in the list but are ignored (not searched, shown or graphed).

## 2.0.3

- Matching auctions and Activity are left-aligned in the PriceSnipe tab; Matching auctions now takes the left half.
- New lowest-price line graph in the upper right: the cheapest listing of a tracked item over the last 10 minutes, with your max price as an orange line. Click it to switch items.

## 2.0.2

- Matching auctions also shows the cheapest listing above your max price for each tracked item, in grey (for reference only; it is never bought and isn't counted in the listing totals).

## 2.0.1 - Auction House tab

Major release with the changes since 1.2.1:

- **PriceSnipe Auction House tab:** the main window is now a PriceSnipe tab on the Auction House (next to Buy/Sell/Auctions) instead of a separate window. Falls back to the separate window if the tab can't be added.
- **Start/Stop button:** automatic searching only runs after you press Start, and is stopped each time the auction house opens or you switch to another Auction House tab. Stop cancels an unconfirmed purchase. Also `/snipe start` and `/snipe stop` (Start needs the PriceSnipe tab to be shown).
- **Static header:** the top of the PriceSnipe tab lists each item being searched for and its max price, and only changes when you add, remove or reprice an item. Search progress and prompts are shown in the Activity feed.
- **Faster default auto-refresh:** the default Refresh delay is now 0.55 seconds (was 0.6). A custom Refresh setting is kept.
- **Full Activity messages:** long Activity lines wrap onto more lines instead of being cut off.
- **Less Activity noise:** the "nothing at or below ... Nothing to buy" line is no longer added after every auto-refresh (it is still recorded in the debug log).

## 1.2.3

- **Static header:** the text at the top of the PriceSnipe tab no longer changes with every search; the item, price and prompts are shown in the Activity feed instead.

## 1.2.2

- **PriceSnipe Auction House tab:** the main window is now a PriceSnipe tab on the Auction House (next to Buy/Sell/Auctions) instead of a separate window. Falls back to the separate window if the tab can't be added.
- **Start/Stop button:** automatic searching only runs after you press Start, and is stopped each time the auction house opens. Stop cancels an unconfirmed purchase. Also `/snipe start` and `/snipe stop`.

## 1.2.1 - Faster auto-refresh

Minor release with the changes since 1.1.46:

- **Faster auto-refresh:** the auction house is searched automatically every 0.6 seconds (was 5), and keeps refreshing while a match waits for your Buy press so the offer and match list stay current.
- **Auto-refresh setting:** new Refresh (sec) box in the settings window (0.1-60 seconds, default 0.6; blank resets to the default).
- **Hotkey only buys:** pressing the hotkey no longer refreshes the auction house; searching is fully automatic, including after a timeout or reset.
- **Faster price quotes:** quotes are requested by your press (about 0.2s) instead of automatic requests that were never answered. Pressing while waiting re-sends the quote, and Buy works even while the auction house is busy.
- **Debug log:** `/snipe debug [on | off | clear]` records the activity feed plus state changes, key presses and auction house events (off by default). `Export-DebugLog.ps1` in the addon folder writes it to a text file.

## 1.1.53
- New Refresh (sec) setting in the settings window for the auto-refresh delay (0.1-60 seconds, default 0.6; blank resets to the default).

## 1.1.52
- Auto-refresh delay is now 0.6 seconds.
- The hotkey no longer refreshes the auction house; it only buys. Searching is fully automatic, including after a timeout or reset.

## 1.1.51
- Auto-refresh keeps running every 0.5 seconds while a match is waiting for your Buy press, so the offer and match list stay current. It stops once you press Buy and resumes after the purchase.

## 1.1.50
- Auto-refresh while nothing qualifies is now every 0.5 seconds (was 5). If the auction house is busy, the search runs as soon as it is ready.

## 1.1.49
- Price quotes are now requested by your press instead of automatically. Debug logs showed automatic quote requests were never answered (about 4-5s wasted each time), while quotes from a press arrived in about 0.2s.
- Pressing while waiting for a quote re-sends it immediately instead of being ignored.
- Pressing Buy while the auction house is busy sends the quote request anyway instead of asking for another press.
- Pressing while a search is already queued or in flight no longer restarts it (which delayed results).

## 1.1.48

- Debug logging is now off by default; turn it on with `/snipe debug on`.

## 1.1.47 - Debug log

- Debug log: the activity feed plus state changes, key presses and auction house events with timestamps, saved to SavedVariables on /reload or logout (last 5000 lines).
- `/snipe debug [on | off | clear]`.
- `Export-DebugLog.ps1` (in the addon folder) writes the saved log to a text file in the WoW folder.

## 1.1.46 - Optimized purchasing

Minor release for the optimized purchasing behavior (builds 33-45):

- One press = one purchase: searching, re-searching and price quotes happen automatically.
- Faster price quotes: dropped or slow quote requests are re-sent automatically and late quotes are used instead of starting over.
- Continues when the price changes but stays within your max; cancels if it rises above it.
- Refreshes the listings when the hotkey is pressed while waiting on the server.

## 1.0.46 - First release

First public release. Adds a version number, shown in the Settings and Help window titles and in `/snipe help`.

### Development history (builds 1-45)

- **1-4: Core addon.** Hotkey-driven buying state machine on the modern `C_AuctionHouse` API, order history, cancelling when the price goes up, and WoW Forever support.
- **5-13: Order history.** Each and total prices in the log, trade sessions (one per auction house visit) with per-item averages, column-aligned lists, and a session list that opens a per-session window.
- **14-24: Settings and UI.** Settings window with tracked items, editable max price and quantity, a minimap button (LibDBIcon), and a hotkey setter.
- **25-32: Buying and help.** Buys only the cheapest price point, Buy button on the main window, Help window, dragging an item onto the Add Item field, and a fix so the hotkey setter only captures after you click it.
- **33-38: Faster buying.** Automatic searching, refreshing when the hotkey is pressed while waiting on the server, and continuing when the price changes but stays within your max.
- **39-43: Limits and main window.** Max Qty as a static amount and/or a percentage of the cheapest listing, plus a matching-auctions list and a live activity feed on the main window.
- **44: Fewer key presses.** Searching repeats automatically every 5 seconds while nothing qualifies, and the price quote is requested automatically, so normally one press = one purchase.
- **45: Faster price quotes.** Re-sends quote requests that were dropped or are slow, uses late quotes instead of starting over, and logs quote timing to the activity feed.
