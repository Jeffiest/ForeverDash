# ForeverDash changelog

## Unreleased

- **New map pin, new spot:** a customer without ForeverDash who moves can whisper a new map pin, and their order goes to the new spot. This works while the order waits for Accept and after you've accepted it, even if you've stopped taking new orders. You're told where they went, and they're told you got it. `!dash` with only a pin counts as a pin, not a new order. Before, a pin was only used while the order was still waiting for one.

## 1.1.0

- **Settings window:** a **Settings** button in the Dash window (or `/dash settings`) sets your delivery fee, fee offers, paying ahead, the whisper keyword and replies, the map arrow, dotted lines, flight paths, the GPS and your ad text.
- **Flat fee:** charge the same fee for every order, near or far, instead of per minute of travel (`/dash fee flat 1g`, or in Settings).
- **Fee offers:** customers can offer a different delivery fee when they order (`offer 50s`) or later (the **Offer fee** button, `/dash offer 50s`, or a whispered `offer 50s`). The dasher takes it, refuses it, or counters with another amount. An offer of the full fee or more is taken on its own, and you can take every offer above an amount without being asked, or turn offers off.
- **Paying ahead:** items that cost your limit or more (5 gold by default; `0` turns it off) are paid for before you buy them. The customer mails the money (**Fill in mail** fills in the form for them) or trades it to you. ForeverDash sees the payment in your mailbox or the trade, holds those items back until then, and takes it off what they owe at delivery. `/dash paid Name 5g` marks a payment by hand, and a cancelled order reminds you to mail the money back.
- `/dash find` shows each dasher's fee type and whether they take offers.
- The ad's `{fee}` now reads "1s per minute of travel" or "a flat 1g". An ad text from 1.0.0 that says "{fee} per minute of travel" still reads right.
- Works with 1.0.0: orders still go both ways, and older customers see payment requests as normal messages. Fee offers need 1.1.0 on both sides.

## 1.0.0

First release.

- Orders come in from players who have ForeverDash (`/dash order`) and from whispers (`!dash`, with a map pin or by being in your group).
- One route covers every accepted order: it picks the nearest vendor, bank or auction house that has each item, then each customer.
- Travel is estimated in time and counts flight paths. When flying is quicker, the route sends you to the flight master first and tells you where to fly.
- The delivery fee is time based: 1 silver per minute of travel by default, with an optional start fee and a maximum (`/dash fee`).
- An **Advertise** button posts a short ad for your service in the channel you pick (Services, Trade, General, Say, Guild...). It only posts when you click it or type `/dash ad`, at most once a minute.
- Live prices: at the vendor or auction house, ForeverDash checks what the items really cost. If it's more than quoted, the **Price** button sends the customer the new total, and they keep or cancel the order before you buy. Lower prices are passed on with a note.
- A **GPS** window pops up when you accept an order. It's a map that follows you and draws the whole route: numbered stops, flight paths, a turn arrow with the distance, and the time left. Customers see their dasher coming.
- Purple pickup pins, orange customer pins and a white flight-master pin, with a dotted line to the next stop. The Waypoint UI arrow follows the route.
- Buy for orders at vendors, Search AH through Auctionator, and Load trade at delivery. A finished trade marks the order delivered.
- Customers see their dasher's position and ETA.
- Delivery history, a practice order (`/dash test`) and a minimap button.
