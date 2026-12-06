# ForeverDash

**Run a delivery service in WoW Forever.** Other players order an item and tell you where they are. ForeverDash routes you to the vendor, bank or auction house that has it, then to them, using flight paths when that is quicker. Trade them the items, collect your fee, and the order is marked delivered.

## For dashers (the one delivering)

1. Type `/dash on` (or right-click the minimap button) to start taking orders.
2. Click **Advertise** in the Dash window to tell people. The button next to it picks where the ad goes: a channel you're in (Services, Trade, General, LookingForGroup...), Say, Yell or Guild. The ad says what you charge and how to order.
3. When an order comes in, you hear a ready-check sound, see an alert, and the order appears in the window with a price quote. **Accept** sends the customer your price: the item cost plus your delivery fee.
4. ForeverDash plans one route for every order you've accepted and always sends you to the quickest next stop:
   - **a vendor that sells the item.** ForeverDash remembers every merchant you open, and reads Blackthornes Tradeskills' vendor list if you have it.
   - **your bank,** when the item is there and not in your bags.
   - **otherwise the nearest auction house.** If you have Auctionator, **Search AH** looks everything up.
5. If flying is quicker, the next stop is the flight master, and the window tells you where to fly.
6. At a vendor, **Buy for orders** buys exactly what your orders still need.
7. Once the items are in your bags, the stop changes to the customer. When you get close, they're told you're there.
8. Open a trade and click **Load trade** to put the right items in. The window shows whether they've paid. When the trade finishes, the order is marked delivered.

On the world map and minimap, **purple** pins are pickups, **orange** pins are customers and a **white** pin is the flight master to fly from. Your next stop gets a dotted line. If Waypoint UI is installed, its arrow points to the next stop. Otherwise the game's own map pin does.

For an item you typed by name that ForeverDash can't identify, click **Got it** once you have it, then deliver it.

### The GPS

When you accept an order, the **GPS** window pops up. It's a small map that follows you, with your whole route drawn on it like a car's GPS:

- **The route:** a thick blue line to the next stop, thinner lines to the stops after it, and dashed white lines for flight paths. Each stop is a numbered pin: purple for pickups, orange for customers. A customer you haven't picked the item up for yet shows faded.
- **Directions:** the big arrow at the top turns with you and says "Straight ahead", "Turn left", "Turn around" and so on, with the distance to the next stop. Below that are the next stop and the one after it. When flying is quicker, it first sends you to the flight master.
- **Zoom:** auto zoom keeps the next stop in view. Use the mouse wheel or the **-** and **+** buttons to zoom yourself, and turn auto zoom back on with its button.
- **The window:** drag it anywhere, and resize it from the bottom-right corner. It closes on its own a few seconds after your last delivery if it opened on its own.

Open it any time with the **GPS** button in the Dash window or `/dash gps`. `/dash gps auto off` stops it popping up. Customers get it too: once their item is picked up, it shows their dasher coming.

### When the price is different

A quote made away from the auction house uses the last price your addons know, so it can be out of date. At the vendor or the auction house, ForeverDash checks what the items really cost. It reads the listings you look at, for example in Auctionator's Shopping tab, and buys the cheapest first in its count.

- If the items cost more than you quoted, you get an alert, and the order's **Price** button turns red. Click it, check the amount and click **Send**. The customer gets the new total and chooses to keep or cancel the order. Wait for their OK before you buy. **Buy for orders** holds those items back until then.
- If the items cost less, sending the new price just tells the customer the good news.
- You can change a price yourself at any time with **Price**, or with `/dash price Name 2g 89s`.

If an auction purchase goes to your mailbox instead of your bags, the next stop tells you to collect it there.

### The delivery fee

The fee is time based: **1 silver per minute** of travel by default, counting the trip to the pickup, a little shopping time and the trip to the customer. Flight paths are counted when they're quicker. Change it with `/dash fee`:

- `/dash fee 2s` charges 2 silver per minute.
- `/dash fee 1s 5s` also adds a 5 silver start fee to every order.
- `/dash fee 1s 0 2g` caps the fee at 2 gold (the default cap is 1 gold; `0` means no cap).

ForeverDash learns your mount speed as you ride, and which flight paths each character knows when you open a flight master. Until then it assumes every flight path of your faction. Turn flight paths off with `/dash flights off`.

### Advertising

The ad only goes out when you click **Advertise** or type `/dash ad`, never on its own, and at most once a minute. Change the text with `/dash adtext`. `{fee}`, `{keyword}` and `{name}` are filled in with your fee, your order keyword and your name. `/dash adtext reset` brings back the default.

Follow the rules of the channel you post in. Many servers want services in the Services or Trade channel and not in General.

## For customers

- **With ForeverDash:** `/dash order DasherName [item link] x5 tip 50s`. Your position goes along with the order and keeps updating. You see your dasher on your map as a **cyan** pin with an ETA. `/dash find` asks your guild and group who's taking orders right now.
- **Without ForeverDash:** whisper the dasher `!dash [item link] x5`, and either share a map pin (Ctrl-click the map, then Shift-click the pin into the whisper) or join their group. The dasher's ForeverDash replies by whisper and whispers you again when your order is accepted, picked up and at your door. Whisper `!dash cancel` to cancel.
- **If the price goes up:** you're asked before your dasher buys anything. With ForeverDash, a window asks you to keep or cancel the order (or type `/dash ok`). Without it, whisper the dasher `ok` or `cancel`.

## Commands

| Command | What it does |
|---|---|
| `/dash` | Open or close the window |
| `/dash on`, `/dash off` | Start or stop taking orders |
| `/dash gps` | Open or close the GPS route map |
| `/dash gps auto on`, `/dash gps auto off` | Let the GPS pop up on its own when you accept an order, or not |
| `/dash gps reset` | Put the GPS window back in its first place and size |
| `/dash ad` | Post your ad in the channel picked in the window |
| `/dash adtext <text>`, `/dash adtext reset` | Change the ad text, or go back to the default |
| `/dash fee 1s [start fee] [max]` | Delivery fee per minute of travel, start fee and maximum |
| `/dash price Name 2g 89s` | Send a customer the real cost of their items |
| `/dash order Name [item] x5 tip 50s` | Order something |
| `/dash ok` | Keep your order at the new price your dasher sent |
| `/dash cancel` | Cancel your order |
| `/dash find` | Ask your guild and group who's taking orders |
| `/dash pickup` | Use your map pin as the place to get the next item (for items no known vendor sells) |
| `/dash history` | Recent deliveries and what you collected |
| `/dash test [item] x3` | A practice order, delivered to your map pin |
| `/dash nav`, `/dash flights`, `/dash lines`, `/dash replies` | Turn the map arrow, flight paths, dotted lines or whisper replies on or off |
| `/dash keyword !dash` | The word that starts a whispered order |

## Good to know

- **Positions:** an order sends your position only to the dasher you order from, and only until the order ends. `/dash find` shows guild and group members only which zone a dasher is in.
- **Whispers:** ForeverDash only whispers players who whispered you an order, and only while you're taking orders. Turn this off with `/dash replies off`.
- **Purchases:** ForeverDash only buys at a vendor when you click **Buy for orders**.
- **Estimates:** travel times are estimates from straight-line distance, your mount speed and flight paths. A trip to another continent counts as 10 minutes.
- **Limits:** WoW Forever hides positions inside instances, and you can only whisper and trade players of your own faction.
- **Works with (all optional):** Waypoint UI (arrow), Blackthornes Tradeskills (vendor locations and prices), Auctionator (auction prices and search), Naowh Forever (bank locations).

## Credits

ForeverDash is made by Jeffie. Includes LibStub, CallbackHandler-1.0, LibDataBroker-1.1, LibDBIcon-1.0 and HereBeDragons-2.0. These libraries keep their own licenses.
