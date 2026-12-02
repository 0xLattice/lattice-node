# The runtime

> **Status:** Current description.
> **Purpose:** What `NodeRuntime` is made of: what each part owns, what the
> loop may do, and how work leaves the loop and comes back. The loop's
> contract and every task's supersession rule are in
> [Sync architecture](sync-architecture.md#the-loops-contract); this page
> does not repeat them.

## One loop, parts that own their state

The core (`NodeCore`, one `ChainCore` a level) decides and performs no I/O.
The runtime runs what it decides. It is one task, the loop
(`NodeRuntime.Loop`), and a handful of parts the loop dispatches to:

| Part | Owns | Runs |
|---|---|---|
| Loop | The core; RPCs waiting on an answer; the operator's `.host`s; the wake timer | Each input: steps the core, then each effect, in order |
| `Sessions` | The overlay sessions, one per peer key, their hellos, and the hosts each level has met; publishes what the ready sessions advertised (`PeerCapabilities`) | Nothing: the loop opens, updates and closes them |
| `JobPool` | The worker queues and running jobs | Connects, proof derivations, mining jobs, reads, on workers |
| `BodyFetches` | Each body being fetched, its wait, each level's window | A task per body |
| `TransactionFetches` | Announced transactions being fetched | A task per announcement |
| `Retention` | Where each chain's state rows and working set were last left; the state fills; the changes to the set of chains the store holds | A fill per chain; one store change at a time |
| `ReadModel` | The views published to RPC | Nothing: the loop refreshes them |
| `Maintenance` | Peer search, provider announcements, each chain's current peers | One pass at a time |
| `NodeStorage` | What is kept | Nothing of its own: the loop, jobs and tasks call it |

A part never calls another. What one needs of another, the loop reads and
passes in (`BodyFetches.waiting(at:level:tip:)` reads the core's level, for
instance). When a change to one part calls for work in another, the part
returns what changed and the loop dispatches it: `Sessions` returns a
`Change` (one more session ready, the last one gone), and the loop starts a
maintenance pass and retries failed fills, or has maintenance announce
again. That is what keeps them orthogonal: each can be read, changed and
tested knowing only its own state and its inputs.

## What the loop does

The loop decides and dispatches. For each input it does at most three
things:

1. **Steps the core**, which returns effects.
2. **Writes the step**: its facts and state in one transaction, then
   publishes what they make true. This is the loop's one deliberate wait,
   and it is bounded by the step.
3. **Hands every other effect to the part that runs it**, which starts a
   job or a task and returns.

It does not wait for the network, for a read of a whole chain, or for a
deletion. Anything that can take longer than a step's own write runs as a
job or a task.

## How work leaves the loop and comes back

There is one shape, and every kind of work uses it:

- The part that owns the work starts it as a task or a job, and keeps its
  handle.
- The work ends by posting an input (`.jobDone`, `.bodyStored`,
  `.stateFilled`, `.released`, `.prepared`), carrying a number when a later
  start can supersede it.
- The loop takes that input like any other: the owning part records that
  the work ended, and the loop steps the core with the result.

Work that must not overlap is ordered by the part that owns it, not by the
loop waiting. `Retention` runs each change to the set of stores after the one
before it (`changeStore`): the release of a dropped chain and the reads of a
newly hosted one never run at once, and the loop waits for neither. An
operator's `.host` that starts a level is answered when that level's reads
come back (`.prepared`); a second `.host` waits behind the first, not the
loop.

## Where the code lives

| File | Concern |
|---|---|
| `NodeRuntime.swift` | Starting, booting and stopping; the inputs |
| `NodeRuntime+Loop.swift` | The loop's state and dispatch, and the read views |
| `NodeRuntime+Effects.swift` | A step and its effects |
| `NodeRuntime+Sessions.swift` | Overlay events into steps: connects, hellos, disconnects, messages in, and what a change to the ready sessions starts |
| `NodeRuntime+Hosting.swift` | The operator's `.host`: levels stopped and started while running |
| `NodeRuntime+Jobs.swift`, `NodeRuntime+Mining.swift` | What runs on workers |
| `NodeRuntime+API.swift` | The node's API: each call is an input, or a read of what the loop published |
| `NodeRuntime+Ivy.swift` | The overlay's delegate: messages in, as inputs |
| `JobPool`, `BodyFetches`, `TransactionFetches`, `Retention`, `ReadModel`, `Maintenance`, `Sessions` | One part each |

## Decisions

- **One loop, not one per chain.** A loop per chain would parallelise only
  the core's share of the work (9% to 16% of wall time on the sync
  benchmark) and would lose the single step order the simulator replays.
  Only two facts cross between chains, so a chain can move to a loop of its
  own later if a measurement asks for it.
- **No scheduler between the parts.** Each part orders its own work: the
  pool's three queues, one body task a body, one store change at a time.
  Ordering inside the part that owns the work keeps every rule in one
  place.
- **The step's write stays on the loop.** Persist, then publish, is what
  makes a published tip durable. Moving it off the loop would need a
  second ordering mechanism for what is published, for a wait that is
  already bounded by the step.
- **A part reports a change; it does not react to it elsewhere.** The
  sessions were a dictionary whose `didSet` published capabilities,
  started maintenance and retried fills on every write, a hello's resend
  included, so what a line triggered could not be read from the line.
  `Sessions` now returns a `Change` from each write and the loop calls
  `sessionsChanged`. One trigger narrowed: maintenance's "every session
  gone" reset ran on any write while no session was ready, and now runs
  when the last ready session goes. Nothing is announced while none is
  ready, so the extra resets were no-ops.
- **A `.host` is answered late, not early.** The operator's call returns
  once the levels it starts have started, as before. Returning early would
  make "hosted" mean "will be hosted", and every caller would have to poll.

## How other clients are built

- **geth.** Block import (`core/blockchain.go`, `InsertChain`) runs on the
  downloader's goroutine behind one chain mutex; the transaction pool has
  its own loop (`core/txpool/legacypool/legacypool.go`), and moving old
  blocks to the freezer (`core/rawdb/chain_freezer.go`) runs on a goroutine
  of its own, so deletion never holds import. That last part is the
  same rule as `Retention`'s store changes.
- **bitcoind.** One message-handler thread (`net.cpp`,
  `ThreadMessageHandler`) processes peers' messages and validates under
  `cs_main` (`net_processing.cpp`, `validation.cpp`), writing blocks and
  flushing state on that thread; script checks run on worker threads
  (`checkqueue.h`), and other background work on a scheduler thread
  (`scheduler.cpp`). Its pruning runs inline, which it can afford because
  it deletes whole block files of bounded size. A chain's deletion here is
  not bounded, so it runs off the loop.
