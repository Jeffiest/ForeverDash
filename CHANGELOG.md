# ForeverDash changelog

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
