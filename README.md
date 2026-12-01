# PriceSnipe

A World of Warcraft auction house addon that buys items at or below a max price you set (for example Linen Cloth at 25c each) with a hotkey, the Buy button, or `/snipe buy`.

## Features

- Track items with a max price, plus optional **Max Qty** (static) and **Max %** (of the cheapest listing) limits.
- Searching runs automatically; then one press requests the price quote and one press confirms (Blizzard only answers these from a key press or click).
- Buys only the cheapest price point per purchase; proceeds if the price changes but stays within your max, cancels if it goes above.
- PriceSnipe tab in the Auction House window with Start/Stop (automatic searching only runs while started), a matching-auctions list and a live activity feed.
- Order history grouped into trade sessions (one per auction house visit).
- Settings window (drag an item onto the item field to add it), help window, configurable hotkey, and a minimap button.

## Install

Download `PriceSnipe-<version>.zip` from [Releases](https://github.com/mbodna/PriceSnipe/releases) and extract it into `World of Warcraft\<version>\Interface\AddOns\` (or copy this repo into `World of Warcraft\<version>\Interface\AddOns\PriceSnipe`), then `/reload`.

## Commands

| Command | Description |
| --- | --- |
| `/snipe add <item> <price> [maxQty] [max%]` | Track an item (link, ID or "Exact Name"; price as 25, 25c, 1s50c, 2g), e.g. `/snipe add "Linen Cloth" 25c 200 50%` |
| `/snipe remove <item>` | Stop tracking an item |
| `/snipe list` | List tracked items |
| `/snipe buy` | Same as the hotkey (usable in a macro) |
| `/snipe reset` | Cancel the current step |
| `/snipe start` / `/snipe stop` | Start/stop automatic searching (same as the Start/Stop button) |
| `/snipe history` | Open the order history (`/snipe history clear` erases it) |
| `/snipe settings` | Open the settings window |
| `/snipe minimap` | Show/hide the minimap button |
| `/snipe debug [on | off | clear]` | Debug log of the activity feed, state changes, key presses and AH events. `/reload` saves it, then run `Export-DebugLog.ps1` in the PriceSnipe folder to write it to a text file |

Open the settings window and click **Help** for the full command list and buying logic.

## Libraries

Includes LibStub, CallbackHandler-1.0, LibDataBroker-1.1, LibDBIcon-1.0 and LibAHTab (MIT, from Auctionator) under their respective licenses.
