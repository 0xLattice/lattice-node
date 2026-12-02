# Exchange integration

How an exchange, custodian or wallet service runs a node, credits incoming
Nexus and sends withdrawals. Everything here uses the node's own HTTP API;
there is no separate wallet daemon.

## At a glance

| | Nexus |
|---|---|
| Consensus | Proof-of-work, recursive merged mining ([protocol](protocol.md)) |
| Target block time | 1 hour (`targetBlockTime` 3,600,000 ms) |
| Account model | Accounts with balances and nonces, not UTXOs |
| Signatures | Ed25519 |
| Address | A CID (CIDv1, dag-cbor, sha2-256) of the account's public key |
| Amounts | Integers in NEX; the protocol has no decimal places |
| Memo or tag field | None: give each customer their own address |
| Finality | None in the protocol; probabilistic, by work |
| Genesis | `bafyreiggtg4ezifboyekbf4gxst2jr3mpjqcxsbmopy7w6fp46g4ngpgxa`, committed on Bitcoin ([Bitcoin-anchored genesis](design/bitcoin-anchored-genesis.md)) |
| Supply | [`GET /api/supply`](api-reads-and-transactions.md#get-apisupply) |

## Run a node

Follow [Getting started](getting-started.md) and
[Running in production](operations.md). An exchange's node:

- hosts Nexus only, unless you list a child chain too;
- keeps its RPC port on loopback (the default) and does not need the public
  read listener;
- keeps [node-local finality](configuration.md#node-local-finality) off, so
  it always follows the heaviest chain;
- is built from a verified release ([Release verification](release-verification.md),
  [Reproducible builds](reproducible-builds.md)).

Check that the node is on the real network: `nexusGenesisCID` in
[`GET /health`](api-reads-and-transactions.md#get-health) must equal the
genesis above, and that CID can be checked against Bitcoin without trusting
this repository.

## Addresses

`lattice key generate --out <file>` writes a key file holding the address,
private key and public key, with mode `0600`. The address is derived from
the public key; an address is valid only as the CID shape that derivation
produces, and the node answers `400` for one that is not a CID.

There is no memo field, so give each customer a distinct deposit address and
keep its key in your own custody system. Address generation is offline and
free: an address needs no transaction to exist, and its first credit creates
the account.

## Amounts

Every amount on the wire is a decimal string of an unsigned 64-bit integer.

**The display unit is NEX.** One NEX is the protocol's base unit: there are
no decimal places and no smaller unit, so an amount on the wire is already
the amount to display. Nexus's block reward starts at 1,048,576 NEX.

## Crediting incoming coin

Nothing is indexed by address, so follow the chain block by block:

1. Read the tip: [`GET /api/block/latest`](api-reads-and-transactions.md#get-apiblocklatest).
2. For each new height, read the block:
   [`GET /api/block/:height`](api-reads-and-transactions.md#get-apiblockheight-or-cid),
   and keep its `hash` and `previousBlock`.
3. Page its transactions:
   [`GET /api/block/:cid/transactions`](api-reads-and-transactions.md#get-apiblockcidtransactions).
4. Read each transaction:
   [`GET /api/transaction/:cid`](api-reads-and-transactions.md#get-apitransactioncid).
   An incoming transfer is an `accountActions` entry whose `owner` is one of
   your addresses and whose `delta` is positive. One transaction can credit
   several owners.
5. Credit the customer once the block has the required confirmations.

**Reorganizations.** Store each block's hash. When a new block's
`previousBlock` is not the hash you stored for the height below it, walk
back to the common ancestor and reverse anything credited above it. Read
blocks by height only to discover them; a block read by CID is immutable.

**Reconcile balances.** A block's reward and fees are credited to its
`rewardRecipient` without any transaction action. If a customer mines to a
deposit address, the balance rises with no transfer to see. Compare
[`GET /api/state/account/:addr`](api-reads-and-transactions.md#get-apistateaccountaddr)
against your ledger and treat any difference as needing review.

"Deposit" in the protocol's API ([deposits and receipts](api-reads-and-transactions.md#deposits-and-receipts))
means coin locked for a cross-chain exchange, not an incoming customer
transfer. You do not need those routes to list Nexus.

### Confirmations

**The depth is each operator's choice.** Lattice has no protocol finality:
a block is as safe as the work built on it, and how much work is enough
depends on the value at risk. Choose it as you would for any proof-of-work
coin:

- Weigh what an attacker would have to redo, the network's hash rate over
  the blocks you wait for, against the largest deposit you credit at that
  depth. Many exchanges scale the depth with the amount.
- At a one-hour block time, every confirmation is about an hour.
- Watch for reorganizations as [above](#crediting-incoming-coin), whatever
  depth you choose.

This is not the node's [node-local finality](configuration.md#node-local-finality)
window, which an exchange's node keeps off.

## Sending withdrawals

Use `lattice tx send` ([operator CLI](operator-cli.md#keys-and-transactions)),
or build, sign and submit the transaction yourself with
[`POST /transactions`](api-reads-and-transactions.md#post-transactions),
following [Sending a transaction, start to finish](api-reads-and-transactions.md#sending-a-transaction-start-to-finish).

- **One pending transaction per account.** A transaction carries its first
  signer's next nonce, read from `GET /api/state/account/:addr`. The pool
  admits only transactions ready on the executed tip and refuses a nonce
  ahead of it ([Mempool](mempool.md)), so an account has at most one
  transaction waiting at a time, and its next can be sent only once that one
  is in a block. At a one-hour block time, that is about one transaction per
  account per hour.
- **Batch withdrawals.** One transaction can credit many owners: put each
  customer's withdrawal in its own `accountActions` credit, with one debit
  from the hot wallet. To send more often than once a block, spread
  withdrawals over several hot-wallet accounts.
- **Fees.** A fee is what the transaction debits beyond what it credits.
  Pay at least `minRelayFee`
  ([`GET /api/chain/info`](api-reads-and-transactions.md#get-apichaininfo)),
  and more when [`GET /api/fees`](api-reads-and-transactions.md#get-apifees)
  shows full blocks ahead.
- **Tracking.** Keep the `transactionCID` the node answers, and poll
  `GET /api/transaction/:cid` until it carries `blockHeight`, then count
  confirmations as for incoming coin. Inclusion follows reorganizations, so a
  withdrawal can drop back to pending.

## Supply

[`GET /api/supply`](api-reads-and-transactions.md#get-apisupply) reports the
premine, the coin issued through the tip and the maximum supply, from the
reward schedule. [`GET /api/supply/issued`](api-reads-and-transactions.md#get-apisupplyissued-and-get-apisupplymax)
and `GET /api/supply/max` answer the same figures as bare numbers.
`issued` is an upper bound: coin burned by blocks with no reward recipient
is not subtracted.

| Nexus parameter | Value |
|---|---|
| Initial block reward | 1,048,576 |
| Halving interval | 876,600 blocks (about 100 years); the first public halving is at height 701,280 |
| Premine | 175,320 blocks' rewards: 183,836,344,320 |
| Maximum supply | 1,838,361,518,024 |

## Upgrades

Consensus has not changed since release 4.0.0: every release since
validates the same chain, and upgrading does not affect balances or history.

Most upgrades are a binary swap and a restart. A release that changes the
node's storage schema is the exception: it does not migrate stored data, so
the node refuses to start on the old store and must delete its chain storage
and sync again ([Upgrades](operations.md#upgrades)).

A node that syncs again gets every block from its peers. The wipe costs only
that node's time as long as other nodes still hold and serve the chain, so:

- upgrade nodes one at a time, and let each reach the tip before the next
  is wiped. Releases interoperate, so a node not yet upgraded serves one
  that is;
- if you run one node, check before wiping that it has peers at the tip;
- never wipe every node that holds a chain. Nothing else has its blocks.

Keys live outside chain storage and are not touched; back them up
separately all the same.

Pause deposits and withdrawals across an upgrade, and resume them once the
node is back at the network's tip.
