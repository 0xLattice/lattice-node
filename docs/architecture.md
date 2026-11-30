# Lattice node architecture

How `lattice-node` is built: what one process hosts, how decisions are
separated from I/O, how storage and recovery work, and how sync, reads and
mining attach. It describes the code as it stands.

Related pages:

| For | Read |
|---|---|
| Messages between nodes | [Peer protocol](protocol.md) |
| The claims the simulators and tests check | [Correctness invariants](correctness-invariants.md) |
| The rules a change to sync, storage or the wire is reviewed against | [Sync architecture](design/sync-architecture.md) |
| What the node is for, how each part compares with other clients, measurements | [Node design](design/node-design.md) |
| Why a part is built the way it is | [Design documents](design/README.md) |
| The source tree, directory by directory | [Development](development.md#code-layout) |

## One process, one tree of chains

One `lattice-node` process hosts a Nexus-rooted tree. Nexus is always the
runtime root; the `hostedChains` setting adds the child paths that this
operator chooses to serve. A nested child is valid only when every ancestor is hosted
by the same process.

```text
lattice-node
  Nexus
  Nexus/Alpha
  Nexus/Alpha/Beta
```

The process has:

- one identity;
- one Ivy overlay;
- one serial runtime loop;
- one fact database (`state.db`), one block store per hosted chain and the
  node's own Volume store;
- one loopback operator HTTP listener, and optionally a remote operator
  listener and a public read listener ([HTTP API](rpc-api.md)).

Each hosted path still has independent consensus state, fork choice, sync
state and mempool, and a path-keyed stream in the node's fact journal.
Messages, transactions, reads and mining work identify the path they
concern.

## Core and shell

The node is split into a deterministic core and an I/O shell:

```text
HTTP requests ─┐
Ivy messages ──┼─> NodeRuntime ─> NodeCore.step(event) ─> ordered effects
timers/jobs ───┘        │                                  │
                       │                                  ├─> NodeStorage
                       │                                  ├─> content fetch
                       │                                  └─> Ivy send
                       └─> published snapshots ─> ChainReads ─> HTTP responses
```

The dependency points inward. `LatticeNodeCore` knows consensus values and
plain events, but it does not know SQLite, Ivy, HTTP, files, clocks or
tasks. `LatticeNode` owns the runtime and executes the core's effects
through the storage, network, read and mining modules. The daemon only maps
HTTP requests and responses.

| Module | Role |
|---|---|
| `LatticeNodeCore` | The deterministic state machines: `Chain/` (`ChainCore`, selection, bodies, child proofs), `Host/` (`NodeCore` and multi-level coordination), `Mempool/`, `Mining/`, `Sync/`. |
| `LatticeNode` | `NodeRuntime`, the production shell, with the node configuration and metrics. |
| `LatticeNodeStore` | SQLite facts and indexes, the Volume stores, boot recovery, retention, locks. |
| `LatticeNodeNet` | Handshake, overlay frames, sync codec, the Ivy content source. |
| `LatticeNodeReads` | Read operations (`ChainReads`). |
| `LatticeNodeMining` | Template assembly and multi-level mining plans. |
| `LatticeNodeAPI` | Request and response models. |
| `LatticeNodeConfig` | Operator configuration, topology and the Nexus genesis. |
| `LatticeNodeDaemon` | The CLI and HTTP adapters. |

## Deterministic core

`ChainCore` is the state machine for one chain path. It owns:

- header synchronization and fork choice;
- body acquisition and execution scheduling;
- child-proof admission;
- the mempool and mining-template state;
- the immutable snapshot published to readers.

`NodeCore` owns one `ChainCore` per hosted path. Its synchronous `step`
method routes a `NodeEvent` to the right level, coordinates parent/child
facts, and returns ordered `NodeEffect` values. A mined subtree is handled
in one node step, so all contributing levels agree on what the submitted
grind changed.

Time is an input to `step`. Work such as execution and proof verification
is represented by a job effect whose result returns as another event. This
makes the same core usable by production and deterministic simulation.

## Production runtime

`NodeRuntime` is the production shell around `NodeCore`. One serial task
owns the core and is the only code that calls `step`. Network messages, RPC
writes, timer firings, content arrivals and worker results all enter that
task as plain inputs.

All ingress follows one sequence:

```text
acquire
  -> verify
  -> produce one path-keyed NodeBatch
  -> retain complete selected volumes
  -> atomically commit every affected level and cursor
  -> publish the resulting level snapshots
```

For each turn the runtime preserves the core's effect order:

1. Persist the `NodeBatch` and referenced content.
2. Publish the new per-level snapshots and read views.
3. Execute sends, fetches, jobs, timers, disconnects and RPC replies.

The transaction is the durability boundary. Success means the complete tree
batch is durable; failure publishes none of it and stops the runtime. A
persistence failure is fail-stop because publishing state that was not
durably recorded would make restart behavior disagree with the live
process. Live execution and recovery consume the same immutable facts.

Network ingress is bounded before it reaches the loop. Worker tasks never
mutate core state; they post their results back as events. The loop's
contract and the table of jobs are in
[Sync architecture](design/sync-architecture.md#the-loops-contract).

## Storage and recovery

`NodeStorage` is the runtime's storage gateway. It owns one tree-wide
`NodeStore`, a block store per hosted chain, the node's own `DiskBroker`
with its retained-root scopes, and the durable local mempool journal. Facts, accepted-block indexes and stream cursors
carry their absolute chain path.

### Files

```text
<storage>/
  state.db             facts, headers, child proofs, indexes, cursors, each chain's state, local mempool
  blocks/<hash>.db     each hosted chain's block bodies (`BlockStore`), named by the SHA-256 of
                       its path: rows appended, a block's together, one index by CID
  volumes/node.db      the node's own content and retained roots: constants, specs and policy
                       modules, the operator's pins and the mempool's
```

Weighed header material and credited child proofs live in `state.db` beside
the facts that reference them. A sync header can arrive before the full
block Volume, so this data cannot be inserted into the immutable Volume
store as though it were a complete boundary.

A block's rows name the roots its bundle serves: there is no bundle cache.
A block is stored once; a transaction two blocks carry is a row of each,
and letting go of a block deletes its rows alone.

There are no storage migrations. `state.db`, `blocks/` and `volumes/` are
one recovery unit and must be wiped together when the schema changes. The operator's
view of these files is in [Storage](storage.md).

### Write order

Persistence is content-first: referenced Volumes become durable before the
fact transaction that names them.

1. One admission's body is one transaction of its chain's block store, after
   its spec and policy modules in the node's store. An admission is a block's Volumes once its
   execution found it valid or it was mined here.
2. The complete `NodeBatch` then commits in one SQLite transaction across
   every affected chain path, including each path's headers, child proofs
   and sync cursors, and each path's state, moved to its act-on tip (below).

A crash cannot leave part of a block's content, a parent-level half of a
multi-level grind, or state that is not some step's.

### What keeps content

Content stays in its chain's Volume store because a retention scope names
it, and each scope says why.

| Content | Named by | Let go of |
|---|---|---|
| A block's body (its own Volume and its transactions') | That block on its chain, so a transaction two blocks carry stays until both are let go of | When its block is found invalid; and, when the operator keeps no bodies beyond the ones the node operates on (`blockBodies: none`), when another block becomes its chain's tip |
| Specs, policy modules and the Nexus genesis block | The chain | When the chain is no longer hosted, for a child's rules |
| What a block mined here reads, on `state: recent` and `none` | That block | When it executes |
| A Volume the operator pins | The operator scope | When it is unpinned |

A block found valid is stored without the state it read, its parent's,
which the state tables keep or peers serve.

Kept state is a cache: whatever reads state the store lacks (execution, a
submitted transaction's check, a state read) reads it from peers.

### State

Each hosted chain's state is in `state.db`, beside its facts, in three
tables (node design §4.9c):

- `state_nodes`: each node of the state of the chain's act-on tip, keyed by
  its place in the state (the root at the empty path, a sub-trie under its
  name, a trie node under the key part it and its ancestors spell), with an
  index by CID. A block's changes overwrite their places; nothing is
  counted.
- `state_recent`: each node a move took out of `state_nodes`, and each node
  of a state executed off the act-on chain, by CID, with the height of the
  block that did. With `state: recent` what is older than the window
  (`--state-window`, the tip counted; `none` is a window of one) goes in
  each step; with `all` nothing goes.
- `state_tips`: the block the rows are the state of.

**Moving.** Each step's transaction moves each chain's rows: every state
its executions produced over the rows' own goes into them, any other state
is kept by hash, and the rows then move to the act-on tip. A move walks the
target state from its root and writes only what differs: a node whose CID
is the row's at its place stays with everything below it. A reorganization
within the window is a move like any other, reading what it needs from
`state_recent`.

**Reads.** Every read by CID (execution, templates, a submitted
transaction's check, state reads and proofs, a peer's request for a state
node as a one-entry Volume) asks the state tables first, then the chain's
Volume store, then peers. A node leaves `state_nodes` for `state_recent` in
the transaction that replaces it, so a read of any state in the window
finds it whatever it began reading.

**What a move lacks.** A move short of a node (a reorganization deeper than
the window, a store that lost state) leaves the rows where they are, at a
state they hold, and the loop fills what the tip's state lacks from peers
off the loop, each node checked against its CID and kept by hash; the next
move then reaches the tip. Until then reads of the tip's state still work,
reading what is not held from peers.

### What a start does to the store

Pins are in the store and a start leaves them as it finds them, except
that it lets go of what an executed block's reads scope still names. It
then sweeps what no scope names, and moves each chain's rows to its act-on
tip.

### Reading content the store lacks

A fact does not depend on its content being held, so a store that lacks
content its facts name is not damaged.

- **Executing a block** reads what its body fetch brought: the block and
  the state it touches come from this store or from peers. The parent's own
  node comes from its header record when its body is not held.
- **Building a template, and storing a mined block and the child blocks it
  carries,** read this store, then a block's header record, then peers.
  What a read asked of peers is remembered in memory, within the operator's
  budget for one fetch, so a template's reads can serve the block mined on
  it.
- **What a peer sent** is never written to the Volume store as it came. A
  peer chooses what else it sends with a Volume: none of that is
  remembered. The store's Volumes are only the ones this node derives when
  it stores a block, and a block a peer sent is stored only once its
  execution has found it valid: until then its body is read into memory,
  and read again whole from peers if memory let it go.
- **A public read of a block body, or of content by CID,** reads this store
  alone: anyone may read, and such a read does not spend this node's
  requests to its peers.
- **Checking a submitted transaction** reads this store first, so what it
  refuses there (a bad signature, the wrong chain, a stale nonce) costs no
  request to peers. State of the tip the store lacks is then read from
  peers, and the transaction is judged again.

Every entry is checked against its CID. A read nobody can serve is no
verdict: a block parks and is asked for again, and a template is not built.

### Recovery

`state.db` keeps each fact once, in DAG-CBOR, with the level's staged
batch that first held it and its place in that batch: the block index
Bitcoin keeps for good. A fact is known to be held through its block's
`accepted_blocks` row (where its block fact is, whether it was executed or
excluded, the work held), not a second index by id. Facts are never deleted. A block fact carries no state diff; the
undo data is `state_recent`, kept for the state window.

At a start:

1. `BootRecovery` validates the databases before networking starts.
2. Boot reads no content to restore. It stores the Nexus genesis block
   again when the store lacks it, since nothing else can supply that
   block's own node.
3. `NodeRuntime.boot` rebuilds each hosted level's `ChainCore`, parent
   before child, from that level's facts read in the order it first took
   them (`ChainTree.restore(facts:)`): one key range per level. The weigh
   log rebuilt from it keeps every position a peer's stream cursor names.

A saved child proof names its entries by CID: block nodes and child indexes
are read from `headers` and `child_indexes`, and the rest from
`proof_entries`, so it is served byte for byte as credited. Each commits in
the transaction of the work fact it produced.

## Networking and synchronization

The Ivy adapter has three distinct wire responsibilities:

- `ChainHandshake` establishes the Nexus identity and chain-root context;
- `ChainSyncWire` translates decoded `SyncMessage` values to bounded
  overlay frames for a specific hosted path;
- `OverlayWire` carries process-level announcements such as transaction
  availability.

The messages themselves are in the [peer protocol](protocol.md).

Wire validation and canonical decoding happen at the adapter boundary.
Policy decisions remain in `NodeCore` and `ChainCore`. The sync state
itself is split into `HeaderSync`, `BodyPipeline` and `ChildProofSync` so a
header, its body, and the work proving a child block are not conflated.

A child header is not a second kind of block. It is an ordinary block
header for a child path plus one or more `ChildBlockProof` values showing
which ancestor grind contributed work to it. `ChildProofs.swift` owns proof
admission and verification; ordinary header synchronization stays in
`Sync/`.

Child levels sync top-down by weight:

- A child level reads its peers only once its parent level has weighed a
  peer's whole log (the parent's one-way `headersSynced` latch), since its
  work and runs come from parent blocks the parent has weighed.
- It does not wait for the parent to execute them: a child block's
  execution waits, block by block, for the parent state it names.
- A page's peer proofs are checked in one job off the loop and applied in
  one step. A grind the parent's committing block lets this node derive is
  derived, not checked.

See [Proof-derived child work](design/proof-derived-work.md#top-down-weighing)
and [Body acquisition](design/block-fetching.md).

## API and reads

The HTTP surface has one unversioned set of routes, listed in the
[HTTP API](rpc-api.md). The daemon decodes a request, calls `NodeRuntime`
for mutations or `ChainReads` for reads, and encodes the returned API
model. There is no second service actor and no version-routing layer.

The listeners share handlers. The public read listener
(`--public-read-port`) serves only a bounded, non-mutating read allowlist,
and the same routes are registered on the loopback listener so the two
cannot drift. `/health` is served from an ungated snapshot and omits the
template digest.

RPC mutations are core events with reply IDs:

- submit a transaction;
- request a mining template;
- submit mined work.

Reads do not enter the serial loop. `NodeRuntime` publishes immutable
`ChainSnapshot` and `NodeReadView` values; `ChainReads` combines those with
content-verified reads from `NodeStorage`. Each hosted child has its own
`ChainReads` instance. A request for a path this node does not host is a
404.

## Hosted children and merged mining

Every hosted child has its own `ChainCore`. Merged-mining candidates pass
in-process: one template job reads an immutable epoch copy of every hosted
level and recursively builds at most one candidate per directory. A parent
template may carry the latest candidate from each direct child, and that
candidate may recursively carry its own child.

### What a template carries

| The child level | Its candidate |
|---|---|
| has an executed tip | builds on that tip |
| has no root and a configured spec | is a genesis built from the spec and the carrier's entering state |
| has a root that is weighed but not yet executed | waits |

There is no template mode or deployment transaction. A sibling built before
a child imports another carried block is ordinary fork input: the child's
fork choice settles it just as it settles stale blocks in conventional
merged mining.

Template requests may name one reward recipient per absolute chain path.
The node partitions those recipients through the hierarchy, carries a
child's block only when it pays the recipient named for that chain, and
issues only the final parent template.

The template digest includes every hosted level, so a change to what a
child's next block would carry, a new child candidate, or a child block
makes existing miner work stale.

### After a parent reorganization

A child candidate commits its carrier's entering state as its
`parentState`, and Lattice requires a child's anchor to move only forward
along the parent's history (spec §5.3 step 6). After a parent
reorganization the child's act-on tip may be anchored on the abandoned
parent branch, where no candidate on the canonical parent can extend it.
The template then builds on the heaviest executed child tip whose anchor
the entering state advances from (`NodeRuntime.anchoredTip`), carrying
neither the pool, which stays on the act-on tip, nor children. Honest work
therefore moves to that branch, and the child reorganizes with its parent
once the branch is heavier.

### Nested children

A nested child's first block can be built only after its parent has
executed a block of its own. Consensus binds the child genesis to the
parent's state. If the parent pays no block rewards and otherwise never
changes state, it cannot produce the distinct state needed to host a nested
child. Operators must fund state progression on a parent chain before
expecting a nested child to start.

### Submitted work

Candidate content is retained with the issued work and becomes durable only
if the submitted grind actually secures that level. When work is submitted:

1. `NodeStorage` stores only child blocks for which the grind's verified
   proof contributes work.
2. `NodeCore` weighs the root and all qualifying carried children in path
   order, in one step. The root and every carried block whose target the
   hash meets contribute to one path-keyed `NodeBatch`; all affected facts
   and cursors commit together before any new snapshot is published.

## External mining

```text
lattice-mining-coordinator
  │ POST /mining/templates
  ▼
lattice-node
  │ immutable candidate + search target
  ▼
lattice-miner workers
  │ nonce result
  ▼
lattice-mining-coordinator
  │ POST /mining/work
  ▼
lattice-node runtime and durable effects
```

The node owns chain truth, template construction and submission validation.
It never runs a nonce-search loop. The coordinator owns work lifecycle and
range allocation. Workers only search nonces for an immutable assignment.
The full contract is in
[Mining role boundaries](design/mining-role-boundaries.md).
