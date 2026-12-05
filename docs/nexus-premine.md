# The Nexus premine

> **Published:** 4 December 2026.
> **Purpose:** What the Nexus premine is, who holds it, what it is for, and
> how anyone can watch it.

## What it is

The Nexus genesis credits **183,836,344,320 NEX** to one key: the rewards of
the first 175,320 blocks of the schedule, at the initial reward of
1,048,576. That is 10% of the maximum supply of 1,838,361,518,024 NEX.

The amount is fixed. It is part of the genesis block, whose CID is committed
on Bitcoin ([Bitcoin-anchored genesis](design/bitcoin-anchored-genesis.md)),
and no rule of the protocol can add to it.

| | |
|---|---|
| Address | `bafyreiflupnvbnmqaf4v6n4kqrukyxiepynlzy3rd2itjn42jgbkhuqiwa` |
| Public key | `ed01fe416588df6e7fa5213c0d3e430f504bb5203172120c86b874826b55f53bdb7d` |
| Amount at genesis | 183,836,344,320 NEX |

## What it is for

The premine belongs to the creators and developers of Lattice. It is their
incentive to build the chain and to expand it: it is worth something only if
Nexus grows, so the people who hold it gain the same way every miner and
holder does.

It is not a foundation treasury, a community fund or a grant pool, and it is
not held on anyone else's behalf.

## What is not promised

There is no lock, no vesting schedule and no burn. The protocol could not
enforce one: Nexus has no timelocks and no multisig. The key can sign a
transfer at any time, and nothing published here says it will not.

What holds the premine in place is the incentive above, not a rule. Weigh
that as it is.

## What has moved

One transaction, as of block 7,224:

| Block | Date | Amount | To | Transaction |
|---|---|---|---|---|
| 4,907 | 9 October 2026 | 10,000 NEX, plus a fee of 1 | `bafyreihoqrzximo6nqjdbls27o6varwtbclr2whnlqoh53z6zian4ht4xa` | `bafyreihcky7nrtyzx76fw6u3nro3bxmcnzboctyhpd7ybbdcedu7derzde` |

The address holds 183,836,334,319 NEX.

## Checking it

The address is public, so every move is visible. Read its balance on any
node:

```bash
curl -s http://127.0.0.1:8080/api/state/account/bafyreiflupnvbnmqaf4v6n4kqrukyxiepynlzy3rd2itjn42jgbkhuqiwa
```

`balance` falls only when the premine moves, and `nonce` counts the
transactions the key has sent. `GET /api/transaction/<cid>` shows where a
transfer went.

## Its share of the supply

At block 7,224 the premine is about 96% of all NEX in existence. Mining adds
about 9.2 billion NEX a year (8,766 one-hour blocks of 1,048,576), and the
first halving is about 80 years away, so mined coin passes the premine only
after about 20 years.
