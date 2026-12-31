# OneCart 

## Summary

OneCart is a backend for a marketplace where a user can order from multiple independent shops. A customer generally orders across one or more shops, pays once, with each shop either accepting or rejecting its respective order and one driver collects it. Here the focus is on transactions between the users of this app and not on vehicle routing, hence the single driver assumption. The working principle that must always stay true is: `A shop is owed exactly what it handed over, and a customer never pays more than the value of what they received.` The whole design keeps both halves true, using an append-only ledger where money entries are added, never edited. 

A working example that is used throughout the document is as follows:
```
One order, three shops: A: $5, B: $3, C: $2 ($10 total).
```

Terms used throughout this doc:

a.) **Authorization** : the bank holds the order total on the customer's card at checkout; no money moves, and the hold expires

b.) **Handover**: The shop gives the goods to the driver, confirmed by both sides; this is the event that makes a shop owed money.

c.) **Capture**: the single moment the held money is actually taken, after every slice is decided, for the handed-over value only; anything not captured is released, never charged. 

## Decisions taken 

### 1: Authorize at checkout, capture once at resolution, partially, for handed-over-not-failed value 

We authorize at checkout. Once authorization and checkout is done we start on *deciding* the per slice order by store. Deciding means that the state of the order for that slice becomes known i.e. each one handed over, rejected, timed out, canceled, driver-dropped with no replacement or any further state that we encounter. Once the state of all slices has been *decided* we capture the sum of the prices of the slices that were handed over and have not failed. 

I tested partial capture on the test account. Authorized 1000($10, stripe has amount by the smallest currency i.e. cents in our case), captured amount_to_capture=800 → status: succeeded, amount_received: 800, amount_capturable: 0, and the remaining hold was released automatically: refund_count: 0, no refund created.

A second capture is refused ("the remainder of the authorized amount has been released"). So one partial capture charges exactly the handed-over value and leaves nothing to refund for rejected or non-handed-over slices. Rejections and timeouts cost the customer nothing: they are released, not refunded.

Some cards need the customer to approve the payment with their bank first (3DS). The hold is only placed after that approval:

- Confirming such a card gives us `requires_action`. We record nothing on the order. The pay endpoint returns `{status: "requires_action", client_secret}` and the customer's app uses the secret to show the bank's challenge.
- Customer completes the challenge: Stripe places the hold and sends `payment_intent.amount_capturable_updated`. That webhook opens the order, exactly as for a card without 3DS. It does not care which path placed the hold.
- Customer abandons the challenge: nothing happens until the 30 minute payment deadline, then the order and its PaymentIntent are cancelled. The customer is told that payment was not completed and can start a new checkout.
- Customer leaves the challenge and submits another card before the deadline: the unfinished attempt is closed as abandoned and the same PaymentIntent is confirmed with the new card. If the old challenge completed in the meantime, the hold already exists, so the new card is not used.
- Challenge fails: Stripe sends `payment_intent.payment_failed`. We record the decline and the order stays awaiting payment, so the customer can retry with the same card or another one.

Costs and Compromise: 

The customer and the shops have to wait for the slowest one to get a release and receive payment respectively. This is a customer experience problem. 

Because we take the money with a single capture for the whole order, a failed capture leaves the entire handed-over amount uncollected, not just one shop's part. The platform retries until the card authorization expires; after that the hold is gone and the loss is final. The platform bears it, not the shops or the customer. The shops handed over their goods and have no say in payment timing. The customer never agreed to be billed after the fact. The platform chose deferred capture and owns the payment relationship, so the risk of that choice belongs to it. The shops are still owed in full and the customer is never charged.

Other Ways considered and reasons I rejected them:
- Capture full $10 at checkout, refund rejections. 
 
  Rejected because: charges the customer for goods that may never move; puts "charge then refund" on the statement.

- Capture full at first handover, refund the rest:

  Rejected because: At first handover the rejected shops are already known (shops respond before a driver is assigned), so this charges for already-dead goods and corrects with refunds. 

- Capture per shop at each handover (Stripe multicapture). 

  Rejected because: the account is not eligible. Would do this if our account would have been eligible and it seems best way.


### 2: Handover defines entitlement; two-sided confirmation; unproven = zero

A shop is owed the value of whatever is handed to the driver. A **Handover** event is established by a two sided confirmation. The shop confirms by "Handover" event with driverID and the driver confirms by a "Received" event with shopID. If only one side confirms, the handover did not happen and the shop is owed nothing for it. If both confirm but with different quantities, the smaller quantity counts. 

Dealing with Partial Handovers. The only way is to make partial handovers a first class citizen in the system. If a shop hands over only part of its order, you record exactly what was handed over and you can only charge for that part, never for the full order. This is an exception case. This should be an inventory management problem and be solved by the service that is responsible for showing the customers what they can order but its not in scope of our system. However making partial handovers first class citizens does give a fall back for inconsistencies in upstream systems.

Costs and compromise: 

If only one side confirms the handover, the shop is owed zero even though the goods may have moved. This is a real gap I accept, because we can only pay for what can be proven, not for what can't be checked.

### 3: Owed ≠ charged; the platform loss account absorbs the gap

The amount of money a shop is owed is the value of handed over goods to the driver. We call it Shop Entitlement. However, what the customer is charged is not always the sum of all Shop Entitlements. It is that sum minus any slice known to have failed by the time of capture. If the failure is known before capture, that slice is left out and never charged. If it happens after capture, the customer is refunded. Either way, the difference goes to a **dedicated platform loss account**, which keeps the ledger at sum zero.


Why:

The two money rules in the assignment stop agreeing the moment goods are handed over and then lost on the way. Now the shop really did hand over its goods, so it must be paid. But the customer never got those goods, so they must not pay. Both statements are true at once, and they point in opposite directions.

If there is no third account, there is nowhere to put the difference. Every time a driver loses goods, you have to reopen the question "when do we capture?" and the design goes round in circles. With a third account i.e. a platform loss account, that difference has a home and both rules can hold at the same time:

- **Money owed to shops = money captured − money refunded + platform loss**
- **Money the customer paid = captured − refunded, and once an order is finished it is never more than the value of goods received**

In this way we have solution to invalid state problem without breaking our invariant. 

Take the following examples: 


Take shops A ($5) and B ($3), both handed over. That is $8 of goods.

| What happened | Captured | Refunded | Platform loss | Owed to shops | Customer pays |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Delivered normally | $8 | $0 | $0 | $8 | $8 |
| A's goods lost before capture | $3 | $0 | $5 | $8 | $3 |
| Driver gives up after collecting everything | Not captured, or refunded if it was; platform loss absorbs | Handed-over value stands | "Dana was unable to complete your delivery. Your order is cancelled and you will not be charged. If a charge was already taken, it will be refunded in full." |
| Nobody answers the door | No change; the driver can try again | Handed-over value stands | "The driver could not reach you. They will try again." |
| Delivery fails after capture | $8 | $8 | $8 | $8 | $0 |
| Capture fails, goods delivered | $0 | $0 | $8 | $8 | $0 |


Other Ways considered and reasons I rejected them:
- Treating owed and charged as one number

  Rejected because: This puts the losses outside the ledger, makes what a store is owed underivable, and breaks the `sum zero` state


Cost: The platform really does lose money in the failure cases. But there is no way that we do not acknowledge this. 

### Other decisions: 

- Customers are charged in USD.

- RLS is the security boundary, not API checks: assume a valid JWT and known table names, since only RLS lives inside the database.

- Clients can only read tables. There are no INSERT, UPDATE or DELETE policies; every change goes through a function, so a user can't reassign user_id or shop_id.

- Cross-tenant operations re-derive authority from the JWT, never from a shop_id in the body.

- Timeouts are events, not status updates: a slice_timed_out event keeps "ghosted us" distinguishable from "actively declined," same money outcome but different reputation and customer message.

- Shops see an order only after the authorization succeeds. If the card is declined or the customer abandons payment, no shop ever sees it.

- Shop response resolves before driver assignment, so a driver never arrives at a shop that hasn't accepted.

- A shop responds once per slice; a slice is amended at most once, and a second amendment requires a new order.

- Late handover after timeout is refused, or you owe a shop for goods you never captured.

- Substitutions that exceed the original price are refused at offer time.

- Two slices resolving together: lock the order row (SELECT … FOR UPDATE) before checking whether all slices are decided, or each transaction sees the other as unresolved and nobody captures.

- One capture per order: unique constraint on the capture record, plus an idempotency key made from the order ID and attempt number. If the outcome is unknown, retry with the same key; after a definite failure, use the next attempt number. Stripe also refuses a second capture on the same authorization.

- Cancellation resolves a slice immediately as not-handed-over.

- Driver dropout resolves a slice only when no replacement driver will be assigned; otherwise the slice stays pending and its handover deadline pauses, because a shop with no driver to hand to must not time out.

- `ended_at` on a driver assignment freezes what a past driver may still see.

- Customers read `order_events` and `claims` through an RPC, not directly, because those rows hold the login IDs of shop staff, drivers and support.

- Refund status is tracked from `refund.updated` and `refund.failed`, and a success is never reported to the customer until the webhook confirms succeeded.

- Pending → failed triggers an automatic retry, then support escalation

- Delivery proof is a timestamp, a geolocation, and a photo or signature. If a customer says an order never arrived, the platform decides on that evidence. The customer is refunded when delivery proof is disputed or absent, never automatically on a delivered record, and the platform absorbs the loss. The shop is owed the same either way.


### Decided while building

- When the payment is taken the customer is told: "Your payment of $8 was taken. Thank you."

- If the card hold expires before we could take the payment, the platform bears what the shops are owed. An order still on its way is cancelled: "Your payment hold expired, so your order was cancelled. You have not been charged." An order already delivered stays delivered, and the customer gets the message for a delivered order in the table below.

- If a driver gives up with goods on board after the customer was charged, the customer is refunded in full, the shops stay owed, and the platform bears it.

- Recording a delivery answers `delivered`, `delivered_without_code`, `wrong_code` or `code_locked`. A wrong code is an answer and not an error, because an error would roll back the count of wrong guesses. After five wrong codes only proof alone can deliver the order.

- After the first handover the customer can cancel only what has not been handed over. The rest keeps coming and is charged, because the shop is owed and the driver has the goods. Once everything is on its way nothing can be cancelled, but the customer can refuse the goods at the door: the driver records the delivery as failed and the customer is refunded in full.

- A claim can be opened at any time after delivery. This is provisional: there is no time window yet. It cannot be opened once the door code confirmed the receipt.

- A claim covers one shop's part of the order. A support operator decides it with a reason, never someone with a part in the order.

- A shop can also accept only a part, or offer a replacement. The customer gets one question about all the changes, after every shop has answered. If they decline or stay silent, only the changed items drop. An item that is simply missing is left out without asking.

- A declined card can be retried, or another card used, until the payment deadline.

- Drivers claim orders themselves, once every shop and the customer have answered. First come, first served, at most 3 active deliveries, and never an order from their own shop, because they would confirm both sides of the handover.

- A driver who gives up an order does not get it back. If they had collected everything, the order is cancelled at once.

- The door code is shown only to the customer, who gives it to the driver at the door. Delivered always needs proof; the code additionally confirms the receipt.

- If nobody answers the door, the driver can try again until the delivery deadline.

- A shop can see what it is owed per handed-over slice, and its total, but nothing about the customer or the driver.

- If only free goods were handed over there is nothing to charge, and the hold is released at once.

Time limits:

| Waiting for | Limit | Then |
| :--- | :--- | :--- |
| Payment | 30 minutes | Order cancelled |
| A shop's answer | 15 minutes | Counts as a rejection |
| The customer's answer to changes | 30 minutes | Changed items are left out |
| A first driver | 30 minutes | Order cancelled |
| Handover, from the driver's claim | 2 hours, paused while a replacement driver is sought | Not handed over |
| A replacement driver | 15 minutes | What was not collected is not handed over; order cancelled |
| Delivery, from going out | 2 hours | Delivery failed, refunded in full |

## When things go wrong

| Trigger | Money | Shop owed | Customer sees |
| :--- | :--- | :--- | :--- |
| Payment not completed in 30 minutes | Nothing captured; any hold released | $0 | "Your order was cancelled because payment was not completed within 30 minutes. You have not been charged. Start a new order whenever you are ready." |
| Shop rejects | Not captured; released | $0 | "Shop C rejected your items. You will not be charged the $2 for them. The rest of your order is not affected." |
| Shop times out | Not captured; released | $0 | "Shop C did not respond. You will not be charged the $2 for its items. The rest of your order is not affected." |
| Shop is out of an item | That item is not captured | $0 for that item | "Shop A is out of the 2 Milk you ordered. It will be left out and your order total is now $3." |
| Customer declines a shop's changes, or does not answer | Changed items not captured | Handed-over value only | **Declined:** "You declined the changes. The changed items will be left out and your order total is now $3. The rest of your order is not affected." **No answer:** "You did not confirm the changes within 30 minutes. The changed items will be left out and your order total is now $3." |
| No driver claims the order in 30 minutes | Nothing captured; authorization cancelled | $0 | "No driver was available within 30 minutes. Your order is cancelled and you will not be charged the $8." |
| Shop accepts but never hands over, or driver can't pick up | Not captured; released | $0 | "Shop B did not hand over your items. You will not be charged the $3 for them. The rest of your order is not affected." |
| No shop hands anything over | Nothing captured; authorization cancelled | $0 | "Shop A did not hand over your items. Shop B did not hand over your items. Nothing remains to deliver, so your order is cancelled and you will not be charged." |
| Shop hands over only part of its order | Only the handed-over value is captured | Handed-over value only | "Shop A could not supply all of your items. You will not be charged the $2 for the missing ones. The rest of your order is not affected." |
| Customer cancels before any handover | Nothing captured; authorization cancelled | $0 | "Your order is cancelled and you will not be charged the $10." |
| Customer cancels after A has handed over | A captured; the rest is released | A's handed-over value; others $0 | "Shop B's items are cancelled and you will not be charged the $3 for them. Shop A's items were already collected, so they are still coming and you will be charged $5." |
| Driver gives up before collecting anything | No change yet | No change yet | "Dana is no longer delivering your order. We are looking for another driver." |
| Driver disappears after collecting from A, before capture | A left out of the capture; platform loss absorbs | A's handed-over value | "Shop A's goods were lost in transit. You will not be charged the $5 for them. A replacement driver is being arranged to collect your remaining items from Shop B." |
| No replacement driver assigned after first driver disappears | Nothing captured; authorization cancelled | A's handed-over value (platform loss absorbs); B owed $0 | "No replacement driver was available. Your order is cancelled and you will not be charged the $8." |
| Delivery fails after capture | Captured, then refunded; platform loss absorbs | Handed-over value stands | **Refused or undeliverable:** "The driver could not complete your delivery. Your order is cancelled and your payment will be refunded in full." **Not delivered in 2 hours:** "Your delivery could not be completed in time. Your order is cancelled and your payment will be refunded in full." If nothing was charged yet, both end with "you will not be charged." |
| Customer says a shop's goods never arrived | Support decides, per shop. Accepted (proof disputed or absent): refunded, platform loss absorbs. Rejected: no change | Handed-over value stands | **Accepted:** "Your claim for Shop A's items was accepted. You will be refunded $5." **Rejected:** "Your claim for Shop A's items was rejected. Reason: ..." with the reason support gave. |
| Capture fails after handover | Nothing collected; retried until the authorization expires, then platform loss absorbs | Handed-over value stands | **Retrying:** "We could not take your $8 payment for Shop A and Shop B yet. Your order is still on its way and we are retrying the payment." **Final, order delivered:** "We could not take your $8 payment for Shop A and Shop B and have stopped trying. You will not be charged for this order." **Final, still on its way:** "Your payment hold expired, so your order was cancelled. You have not been charged." |
| Every shop rejects or times out | Nothing captured; authorization canceled | $0 | "No shop could fulfil your order. It is cancelled and you will not be charged the $10." |
| Refund fails after being reported complete | Failure added as a new event; auto-retry | Unaffected | **Retrying:** "We told you your $8 refund was complete, but it failed. We are retrying it." **Final:** "Your $8 refund failed again. Support will contact you." |

Exact terms: 
- **released** = hold freed, never charged; 
- **refunded** = charged then returned; 
- **not charged** = nothing was ever captured. The customer is told which one applies.

## Who can do what

| Role | Sees | Can change |
| :--- | :--- | :--- |
| Customer | Own orders and all slices within them, with payment, refunds and claims | Place order, pay, answer changes, cancel (full before any handover; partial after), open a claim |
| Shop | Only its own slices, and what it is owed | Accept/reject, accept a part, offer replacements, mark handed over (with quantities) |
| Driver | Orders on offer (shops and pickup addresses only) and orders assigned to them; the customer's address only while delivering | Claim an order, give it up, mark picked up, mark delivered (with proof) or failed |
| Support | Refunds that need a person | Decide claims |

## How to prove?

How would we prove that our 4 invariants hold true?

**1.  Nobody pays for what they don't receive.**

SQL check, once an order is finished (the capture comes before the delivery): `captured − refunded ≤ value of goods received` 
Here "value of goods received" comes from a delivery event with that proof attached, counted per slice and not assumed from the order, minus accepted claims.

**2. Each shop is owed what it handed over, nothing more**
 
Two SQL checks:

- **Per shop:** for every slice, `owed = value of the quantity both sides confirmed at handover`, calculated from the handover events and not from the ledger. No confirmed handover means owed must be $0.
- **Whole order:** `sum(owed) = captured − refunded + platform_loss`

The first proves each shop is owed the right amount. The second proves the ledger balances. Neither is enough alone.

**3. People only see and change what's theirs, even calling the backend directly**

Negative tests. Each of these attempts must be blocked; if one gets through, it's a bug:
- a customer reads another customer's order, or any slice in it → blocked

- a driver marks delivered on an order they don't own → blocked

- a shop marks a handover on a slice it never accepted → blocked

- a shop marks a handover quantity larger than the quantity it accepted → blocked

- a shop marks a handover twice for the same slice → blocked

- a shop reads or changes another shop's slice → blocked

and more tests like these. 

**4. The customer always knows what's coming, what isn't, and what they paid.**

Tests assert that every failure case produces the customer message from the "When things go wrong" table, and that the final order view shows each shop's outcome, what was charged and every refund.

## Not decided, and known gaps

- **Driver takes goods, never confirms**: shop owed zero; defended (pay only what's provable), but not closed.
- **Capture fails after handover**: the platform can lose the whole order amount (see decision 1). Accepted, not solved.
- **Authorization expiry**: holds last ~7 days, not two weeks; store `capture_before` and reconcile before it, and keep the handover deadline shorter than this window. When a hold expires, Stripe cancels the PaymentIntent: its status becomes `canceled`, with `expired` as the reason. `expired` is not a status of its own, so `canceled` is how we know a hold is gone.
- **Refunds that fail after being reported**: a refund can still fail after Stripe reports it as succeeded, so a customer may be told it's complete and then corrected.
- **Human review**: a handover the shop never accepted, a repeated handover, or a quantity above what the shop accepted needs a person to look at it, so these should go to customer support. This is not built in this version. Not decided: what happens to the slice's money during a review.
- **Claims have no time window**: see above, provisional.
- **Driver can't pick up**: the customer gets the same message as when the shop does not hand over, so it can name the wrong party.
- **No growing delay between retries**: a capture, refund or cancellation that keeps failing is tried again on every pass of the timer.
- **A refund without any answer from Stripe for 23 hours**: it is not sent again, because Stripe forgets keys after 24 hours and a second request could pay out twice. A person has to look at it, and the customer is told once: "We are still checking your $8 refund with our payment provider. You do not need to do anything; support will contact you."
- **Refunds left to support**: a refund that failed twice, or got no answer for 23 hours, shows up in `select * from list_refunds_needing_support();` with the customer, the amount and the PaymentIntent. Someone has to run it. Support cannot mark a refund as settled by hand yet, so the list only grows.
- **Not tested end to end**: webhooks delivered by Stripe itself, and a 3DS challenge completed in a browser.
- **No hosted version**: it runs locally with Docker, see README.md.
