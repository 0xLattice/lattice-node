import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Glibc)
import Glibc
#endif
import XCTest
@testable import LatticeMiningCoordinator
import LatticeMinerCore
import UInt256

private actor StubNodeClient: MiningCoordinatorNodeClient {
    private var workResponses: [MiningCoordinatorWork?]
    private let submission: MiningSolutionSubmission
    private let submitError: Error?
    private(set) var submissions: [(workId: String, nonce: UInt64)] = []

    init(
        workResponses: [MiningCoordinatorWork?],
        submission: MiningSolutionSubmission = .init(
            accepted: true,
            disposition: "canonicalized",
            tipCID: "b"
        ),
        submitError: Error? = nil
    ) {
        self.workResponses = workResponses
        self.submission = submission
        self.submitError = submitError
    }

    func fetchWork() async throws -> MiningCoordinatorWork? {
        if workResponses.isEmpty { return nil }
        return workResponses.removeFirst()
    }

    func submit(workId: String, nonce: UInt64) async throws -> MiningSolutionSubmission {
        submissions.append((workId, nonce))
        if let submitError { throw submitError }
        return submission
    }

    func submissionCount() -> Int {
        submissions.count
    }
}

private enum TestTimeout: Error {
    case timedOut
}

/// Stub that fails the first `transientFailures` submit attempts with a
/// transient error, then accepts. `fetchWork` replays a queue so the
/// supersession re-check (isStale) sees a fresh tip per call.
private actor RetryingSubmitStub: MiningCoordinatorNodeClient {
    private var workResponses: [MiningCoordinatorWork?]
    private var remainingFailures: Int
    private let failure: Error
    private(set) var submissions: [(workId: String, nonce: UInt64)] = []

    init(
        workResponses: [MiningCoordinatorWork?],
        transientFailures: Int,
        failure: Error = MiningCoordinatorNodeClientError.invalidSubmissionResponse(statusCode: 503)
    ) {
        self.workResponses = workResponses
        self.remainingFailures = transientFailures
        self.failure = failure
    }

    func fetchWork() async throws -> MiningCoordinatorWork? {
        if workResponses.isEmpty { return nil }
        return workResponses.removeFirst()
    }

    func submit(workId: String, nonce: UInt64) async throws -> MiningSolutionSubmission {
        submissions.append((workId, nonce))
        if remainingFailures > 0 {
            remainingFailures -= 1
            throw failure
        }
        return MiningSolutionSubmission(
            accepted: true,
            disposition: "canonicalized",
            tipCID: "b"
        )
    }

    func recordedSubmissions() -> [(workId: String, nonce: UInt64)] {
        submissions
    }
}

/// Merged work over a fixed preimage prefix: an easy child target that about
/// half of all hashes clear, and a HARD parent target that exactly one nonce in
/// the span clears. A maximum parent target would let the first hit clear the
/// parent too, which is exactly the case that cannot show the parent starving.
private struct MergedWork: Sendable {
    static let span: UInt64 = 1 << 14

    let prefix: ContiguousArray<UInt8>
    let childTarget: UInt256
    let parentTarget: UInt256
    let parentNonce: UInt64
    let work: MiningCoordinatorWork

    init() {
        prefix = ContiguousArray("merged-mining-duty-cycle".utf8)
        let midstate = ProofOfWork.midstate(prefixBytes: prefix)
        var parentNonce: UInt64 = 0
        var parentTarget = UInt256.max
        for nonce in 0..<Self.span {
            let hash = ProofOfWork.hash(midstate: midstate, nonce: nonce)
            if hash < parentTarget {
                parentTarget = hash
                parentNonce = nonce
            }
        }
        childTarget = UInt256.max >> 1
        self.parentTarget = parentTarget
        self.parentNonce = parentNonce
        work = MiningCoordinatorWork(
            workId: "merged",
            blockHex: "00",
            prefixHex: prefix.map { String(format: "%02x", $0) }.joined(),
            targetHex: childTarget.toHexString(),
            targets: [childTarget, parentTarget],
            staleToken: "tip"
        )
    }

    func hash(_ nonce: UInt64) -> UInt256 {
        ProofOfWork.hash(midstate: ProofOfWork.midstate(prefixBytes: prefix), nonce: nonce)
    }

    var firstChildNonce: UInt64 {
        (0..<Self.span).first { hash($0) <= childTarget }!
    }

    /// A real CPU search of the assigned prefix, target, and range that records
    /// the effort it actually spent.
    func worker(id: String, ledger: SearchLedger) -> MiningCoordinatorWorker {
        MiningCoordinatorWorker(id: id) { assignment, range in
            let target = MinerLoopLogic.parseTarget(assignment.targetHex)!
            let nonce = ProofOfWork.searchBatch(
                midstate: ProofOfWork.midstate(prefixBytes: prefix),
                target: target,
                startNonce: range.startNonce,
                count: range.count
            )
            await ledger.record(SearchLedger.Search(
                target: target,
                startNonce: range.startNonce,
                hashed: nonce.map { $0 - range.startNonce + 1 } ?? range.count,
                cancelled: Task.isCancelled
            ))
            return nonce.map {
                MiningWorkerResult(workerId: id, workId: assignment.workId, nonce: $0)
            }
        }
    }
}

private actor SearchLedger {
    struct Search: Equatable {
        let target: UInt256
        let startNonce: UInt64
        let hashed: UInt64
        let cancelled: Bool
    }

    private(set) var searches: [Search] = []

    func record(_ search: Search) {
        searches.append(search)
    }
}

/// Decides each submission the way the node does: by hashing it. A hash that
/// clears the parent target produces the parent block; one that clears only the
/// child target is `childOnly`, which leaves the work open.
private actor MergedMiningNode: MiningCoordinatorNodeClient {
    private let merged: MergedWork
    private(set) var submissions: [UInt64] = []

    init(_ merged: MergedWork) {
        self.merged = merged
    }

    func fetchWork() async throws -> MiningCoordinatorWork? {
        merged.work
    }

    func submit(workId: String, nonce: UInt64) async throws -> MiningSolutionSubmission {
        submissions.append(nonce)
        let hash = merged.hash(nonce)
        if hash <= merged.parentTarget {
            return MiningSolutionSubmission(accepted: true, disposition: "canonicalized", tipCID: "parent")
        }
        if hash <= merged.childTarget {
            return MiningSolutionSubmission(accepted: false, disposition: "childOnly")
        }
        return MiningSolutionSubmission(accepted: false, disposition: "invalid")
    }
}

/// Serves fixed work whose tip moves to a new block after `movesAfter`.
private actor MovingTipNode: MiningCoordinatorNodeClient {
    private let work: MiningCoordinatorWork
    private let movesAt: ContinuousClock.Instant
    private(set) var probes = 0

    init(work: MiningCoordinatorWork, movesAfter: Duration) {
        self.work = work
        movesAt = ContinuousClock.now + movesAfter
    }

    func fetchWork() async throws -> MiningCoordinatorWork? {
        work
    }

    func fetchStaleToken() async throws -> String? {
        probes += 1
        return ContinuousClock.now < movesAt ? work.staleToken : "moved-tip"
    }

    func submit(workId: String, nonce: UInt64) async throws -> MiningSolutionSubmission {
        MiningSolutionSubmission(accepted: true, disposition: "canonicalized")
    }
}

/// Submits through the real HTTP client against a stubbed daemon, and counts
/// every POST the coordinator makes.
private actor HTTPSubmittingNode: MiningCoordinatorNodeClient {
    private let work: MiningCoordinatorWork
    private let client: HTTPMiningCoordinatorNodeClient
    private(set) var submitAttempts = 0

    init(work: MiningCoordinatorWork, client: HTTPMiningCoordinatorNodeClient) {
        self.work = work
        self.client = client
    }

    func fetchWork() async throws -> MiningCoordinatorWork? {
        work
    }

    func fetchStaleToken() async throws -> String? {
        work.staleToken
    }

    func submit(workId: String, nonce: UInt64) async throws -> MiningSolutionSubmission {
        submitAttempts += 1
        return try await client.submit(workId: workId, nonce: nonce)
    }
}

private actor CancellationFlag {
    private(set) var cancelled = false

    func record(_ cancelled: Bool) {
        self.cancelled = cancelled
    }
}

private actor RangeRecorder {
    private(set) var ranges: [String: NonceSearchRange] = [:]
    private(set) var history: [NonceSearchRange] = []

    func record(workerId: String, range: NonceSearchRange) {
        ranges[workerId] = range
        history.append(range)
    }

    func snapshot() -> [String: NonceSearchRange] {
        ranges
    }

    func recordedRanges() -> [NonceSearchRange] {
        history
    }
}

final class MiningTemplateRequestBodyTests: XCTestCase {
    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
    }

    /// The filter reaches the request as a SEARCH plan and nothing else.
    /// There is no way to ask for it to be committed into blocks -- difficulty
    /// is what the chain reads from arrival rate, not what a miner declares.
    func testMinimumWorkReachesTheRequestAsASearchPlanOnly() throws {
        let body = try object(MiningTemplateRequestBody.make(
            recipients: [],
            minimumWork: ["Nexus=2^8"]
        ))
        XCTAssertEqual((body["minimumWork"] as? [Any])?.count, 1)
        XCTAssertNil(
            body["commitMinimumWorkTarget"],
            "a miner's filter must never travel as a commitment"
        )
    }

    /// `--recipient` entries reach the request as `recipients`, one per
    /// chain; the signed-reward `rewards` field is gone.
    func testRecipientsReachTheRequestOncePerChain() throws {
        let body = try object(MiningTemplateRequestBody.make(
            recipients: ["Nexus=addr-a", "Nexus/Payments=addr-b"],
            minimumWork: []
        ))
        let recipients = try XCTUnwrap(body["recipients"] as? [[String: Any]])
        XCTAssertEqual(recipients.count, 2)
        XCTAssertEqual(recipients[1]["chainPath"] as? [String], ["Nexus", "Payments"])
        XCTAssertEqual(recipients[1]["address"] as? String, "addr-b")
        XCTAssertNil(body["rewards"])
        for malformed in [["Nexus=a", "Nexus=b"], ["Nexus="], ["Other=a"], ["Nexus"]] {
            XCTAssertThrowsError(try MiningTemplateRequestBody.make(
                recipients: malformed,
                minimumWork: []
            ), "\(malformed)")
        }
    }
}

final class MiningCoordinatorTests: XCTestCase {
    private let work = MiningCoordinatorWork(
        workId: "work-1",
        blockHex: "00",
        targetHex: "ff",
        staleToken: "work-1"
    )

    private func waitUntil(
        timeout: Duration = .milliseconds(500),
        _ predicate: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await predicate() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await predicate()
    }

    private func assertCompletes(
        timeout: Duration = .milliseconds(300),
        operation: @escaping @Sendable () async -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    await operation()
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw TestTimeout.timedOut
                }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch {
            XCTFail("operation did not complete before timeout: \(error)", file: file, line: line)
        }
    }

    func testAllocatesNonOverlappingRangesAcrossWorkers() async {
        let recorder = RangeRecorder()
        let workers = (0..<3).map { i in
            MiningCoordinatorWorker(id: "w\(i)") { _, range in
                await recorder.record(workerId: "w\(i)", range: range)
                return nil
            }
        }
        let node = StubNodeClient(workResponses: [work, work])
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: workers,
            totalBatchSize: 10,
            nonceStart: { _ in 5 }
        )

        let result = await coordinator.runBatch()
        guard case .noSolution = result else {
            return XCTFail("expected no solution, got \(result)")
        }

        let ranges = await recorder.snapshot()
        XCTAssertEqual(Set(ranges.keys), ["w0", "w1", "w2"])
        XCTAssertEqual(ranges["w0"], NonceSearchRange(startNonce: 5, count: 4))
        XCTAssertEqual(ranges["w1"], NonceSearchRange(startNonce: 9, count: 3))
        XCTAssertEqual(ranges["w2"], NonceSearchRange(startNonce: 12, count: 3))

        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.currentWorkId, "work-1")
        XCTAssertEqual(metrics.activeWorkerCount, 3)
        XCTAssertEqual(metrics.assignedRangeCount, 3)
    }

    func testStaleWorkCancelsBatchWithoutSubmitting() async {
        let stale = MiningCoordinatorWork(
            workId: "work-2",
            blockHex: "00",
            targetHex: "ff",
            staleToken: "work-2"
        )
        let worker = MiningCoordinatorWorker(id: "slow") { work, _ in
            try? await Task.sleep(for: .milliseconds(150))
            return MiningWorkerResult(workerId: "slow", workId: work.workId, nonce: 1)
        }
        let node = StubNodeClient(workResponses: [work, stale])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [worker], totalBatchSize: 1)

        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .stale(workId: "work-1"))
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 0)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.staleAbortCount, 1)
        XCTAssertEqual(metrics.acceptedSolutionCount, 0)
        XCTAssertEqual(metrics.rejectedSolutionCount, 0)
    }

    func testStaleWorkIsRecheckedBeforeSubmittingFastWorkerResult() async {
        let stale = MiningCoordinatorWork(
            workId: "work-2",
            blockHex: "00",
            targetHex: "ff",
            staleToken: "work-2"
        )
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 1)
        }
        let node = StubNodeClient(workResponses: [work, stale, stale])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [worker], totalBatchSize: 1)

        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .stale(workId: "work-1"))
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 0)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.staleAbortCount, 1)
        XCTAssertEqual(metrics.acceptedSolutionCount, 0)
        XCTAssertEqual(metrics.rejectedSolutionCount, 0)
    }

    func testTransientProbeFailureDoesNotCancelValidWork() async {
        let worker = MiningCoordinatorWorker(id: "solver") { work, _ in
            try? await Task.sleep(for: .milliseconds(50))
            return MiningWorkerResult(workerId: "solver", workId: work.workId, nonce: 42)
        }
        let node = StubNodeClient(workResponses: [work, nil])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [worker], totalBatchSize: 1)

        let result = await coordinator.runBatch()

        guard case .submitted(let workId, let nonce, let submission) = result else {
            return XCTFail("expected valid work to continue through transient probe failure, got \(result)")
        }
        XCTAssertEqual(workId, "work-1")
        XCTAssertEqual(nonce, 42)
        XCTAssertTrue(submission.accepted)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.staleAbortCount, 0)
        XCTAssertEqual(metrics.acceptedSolutionCount, 1)
    }

    func testWorkAdoptsTemplateParentAsStableToken() {
        let withToken = MiningCoordinatorWork(template: TemplateResponse(
            workID: "candidate-cid",
            blockHex: "00",
            searchTarget: "ff",
            staleToken: "tip-hash"
        ))
        XCTAssertEqual(withToken?.workId, "candidate-cid")
        XCTAssertEqual(withToken?.staleToken, "tip-hash")
    }

    func testWorkAdoptsTemplateTargetsEasiestFirst() {
        func hex(_ value: UInt64) -> String { UInt256(value).toHexString() }
        let merged = MiningCoordinatorWork(template: TemplateResponse(
            workID: "candidate-cid",
            blockHex: "00",
            searchTarget: hex(1_000),
            targets: [hex(10), hex(4_000), hex(1_000), hex(10)]
        ))
        // Nothing easier than the search target is submittable.
        XCTAssertEqual(merged?.targets, [UInt256(1_000), UInt256(10)])
        XCTAssertEqual(merged?.targetHex, hex(1_000))

        let singleTarget = MiningCoordinatorWork(template: TemplateResponse(
            workID: "candidate-cid",
            blockHex: "00",
            searchTarget: hex(1_000)
        ))
        XCTAssertEqual(singleTarget?.targets, [UInt256(1_000)])

        XCTAssertNil(MiningCoordinatorWork(template: TemplateResponse(
            workID: "candidate-cid",
            blockHex: "00",
            searchTarget: hex(1_000),
            targets: ["not-hex"]
        )))
    }

    func testStableStaleTokenSubmitsDespiteWorkIdChurn() async {
        // Regression for the smoke-suite block-landing failure: the node restamps
        // the template timestamp every fetch, so the workId (candidate CID) churns
        // even while the tip is unchanged. With the probe keyed on the stable
        // staleToken (tip hash), a found solution must be SUBMITTED, not aborted
        // as stale. Before the fix (staleToken == workId), this churn made every
        // solution look stale and nothing was ever submitted.
        let initial = MiningCoordinatorWork(workId: "work-A", blockHex: "00", targetHex: "ff", staleToken: "tip-1")
        let churned = MiningCoordinatorWork(workId: "work-B", blockHex: "00", targetHex: "ff", staleToken: "tip-1")
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 7)
        }
        let node = StubNodeClient(workResponses: [initial, churned, churned])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [worker], totalBatchSize: 1)

        let result = await coordinator.runBatch()

        guard case .submitted(let workId, let nonce, let submission) = result else {
            return XCTFail("stable tip must submit despite workId churn, got \(result)")
        }
        XCTAssertEqual(workId, "work-A")
        XCTAssertEqual(nonce, 7)
        XCTAssertTrue(submission.accepted)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.staleAbortCount, 0)
        XCTAssertEqual(metrics.acceptedSolutionCount, 1)
    }

    func testWorkerFailureFailsClosedWithoutReportingNoSolution() async {
        let worker = MiningCoordinatorWorker(id: "broken-worker") { _, _ in
            throw MiningWorkerProcessError.missingExecutable("/definitely/missing")
        }
        let node = StubNodeClient(workResponses: [work])
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false
        )

        let result = await coordinator.runBatch()

        guard case .workerFailed(let workId, let workerId, let error) = result else {
            return XCTFail("expected worker failure to fail closed, got \(result)")
        }
        XCTAssertEqual(workId, "work-1")
        XCTAssertEqual(workerId, "broken-worker")
        XCTAssertTrue(error.contains("missingExecutable"))
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 0)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.workerFailureCount, 1)
    }

    /// A worker that exits instantly (as it does at genesis-max difficulty)
    /// must be reaped without wedging the coordinator: previously the parent
    /// held the pipe write-end open, so readDataToEndOfFile blocked on an EOF
    /// that never came — the "coordinator did not finish within 20 seconds"
    /// flake, hit under sustained instant-block mining on Linux. Hammering it
    /// under a low fd cap also guards against a per-spawn fd leak.
    func testFastExitingWorkersAreReapedWithoutWedgingOrLeaking() async throws {
        let stub = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-stub-\(UUID().uuidString).sh")
        try #"""
        #!/bin/sh
        echo '{"workId":"w","status":"exhausted","nonce":null,"rangeStart":0,"rangeCount":1}'
        exit 0
        """#.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: stub.path
        )
        defer { try? FileManager.default.removeItem(at: stub) }

        #if canImport(Glibc)
        let nofile = __rlimit_resource_t(RLIMIT_NOFILE.rawValue)
        #else
        let nofile = RLIMIT_NOFILE
        #endif
        var original = rlimit()
        XCTAssertEqual(getrlimit(nofile, &original), 0)
        // The cap is headroom above the fds already open, not an absolute
        // number: the test shares its process with every other suite, and
        // on Linux Process.run fails with EBADF when any open fd sits at or
        // above the soft limit. 128 spare fds is still far fewer than 200
        // spawns, so a per-spawn leak runs out and throws EMFILE.
        let openFDs = try FileManager.default.contentsOfDirectory(
            atPath: FileManager.default.fileExists(atPath: "/proc/self/fd")
                ? "/proc/self/fd" : "/dev/fd"
        ).compactMap { rlim_t($0) }
        let highestOpenFD = try XCTUnwrap(openFDs.max())
        var capped = original
        capped.rlim_cur = min(original.rlim_max, highestOpenFD + 1 + 128)
        XCTAssertEqual(setrlimit(nofile, &capped), 0)
        defer { setrlimit(nofile, &original) }

        let client = MiningWorkerProcessClient(executableURL: stub)
        for iteration in 0..<200 {
            // A wedge would hang here (the test times out); a leak throws EMFILE.
            let result = try await client.search(
                workerId: "fast-\(iteration)",
                work: work,
                range: NonceSearchRange(startNonce: 0, count: 1)
            )
            XCTAssertNil(result, "exhausted worker should yield no solution")
        }
    }

    /// A worker that writes far more than the 64 KB pipe buffer to stderr
    /// before exiting must not wedge the coordinator: stderr is drained
    /// concurrently, and the surfaced text is capped. Without the concurrent
    /// drain the worker blocks in write(), never exits, and search() hangs.
    func testLargeWorkerStderrIsDrainedAndCappedWithoutWedging() async throws {
        let stub = FileManager.default.temporaryDirectory
            .appendingPathComponent("worker-loud-\(UUID().uuidString).sh")
        // ~256 KB to stderr (4x the pipe buffer), then a nonzero exit.
        try #"""
        #!/bin/sh
        i=0
        while [ $i -lt 4096 ]; do
          printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\n' >&2
          i=$((i+1))
        done
        exit 3
        """#.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: stub.path
        )
        defer { try? FileManager.default.removeItem(at: stub) }

        let client = MiningWorkerProcessClient(executableURL: stub)
        // A wedge hangs here (the test times out); success is a bounded throw.
        do {
            _ = try await client.search(
                workerId: "loud",
                work: work,
                range: NonceSearchRange(startNonce: 0, count: 1)
            )
            XCTFail("expected nonzero worker to throw")
        } catch let error as MiningWorkerProcessError {
            guard case .nonzeroExit(let status, let stderr) = error else {
                return XCTFail("expected nonzeroExit, got \(error)")
            }
            XCTAssertEqual(status, 3)
            XCTAssertLessThanOrEqual(
                stderr.utf8.count, 4096, "stderr must be capped"
            )
        }
    }

    func testProcessWorkerNonzeroExitThrowsInsteadOfNoSolution() async throws {
        let client = MiningWorkerProcessClient(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo failed >&2; exit 1"]
        )

        do {
            _ = try await client.search(
                workerId: "exiting-worker",
                work: work,
                range: NonceSearchRange(startNonce: 0, count: 1)
            )
            XCTFail("expected nonzero worker process to throw")
        } catch let error as MiningWorkerProcessError {
            guard case .nonzeroExit(let status, let stderr) = error else {
                return XCTFail("expected nonzeroExit, got \(error)")
            }
            XCTAssertEqual(status, 1)
            XCTAssertTrue(stderr.contains("failed"))
        }
    }

    func testProcessWorkerTerminatesSubprocessOnCancellation() async throws {
        let client = MiningWorkerProcessClient(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            // `exec` so the shell is replaced by `sleep` and the tracked PID is a
            // direct child — matching how the coordinator spawns `LatticeMiner`.
            // Without it, dash forks `sleep` as a grandchild that survives the kill
            // and keeps the stdout pipe's write end open, blocking the read until
            // the natural 5s exit (the Linux-only failure this guards against).
            arguments: ["-c", "exec sleep 5"]
        )
        let work = self.work
        let task = Task {
            _ = try await client.search(
                workerId: "sleeping-worker",
                work: work,
                range: NonceSearchRange(startNonce: 0, count: 1)
            )
        }

        try await Task.sleep(for: .milliseconds(100))
        await assertCompletes(timeout: .milliseconds(700)) {
            task.cancel()
            _ = try? await task.value
        }
    }

    func testAssignedRangeCountTracksCurrentBatchFanout() async {
        let workers = (0..<2).map { i in
            MiningCoordinatorWorker(id: "w\(i)") { _, _ in nil }
        }
        let node = StubNodeClient(workResponses: [work, work, work, work])
        let coordinator = MiningCoordinator(nodeClient: node, workers: workers, totalBatchSize: 4)

        let first = await coordinator.runBatch()
        guard case .noSolution = first else {
            return XCTFail("expected first no-solution batch, got \(first)")
        }
        var metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.assignedRangeCount, 2)

        let second = await coordinator.runBatch()
        guard case .noSolution = second else {
            return XCTFail("expected second no-solution batch, got \(second)")
        }
        metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.assignedRangeCount, 2)
    }

    func testEachNewWorkIdStartsAtItsOwnNonceStart() async {
        let recorder = RangeRecorder()
        let worker = MiningCoordinatorWorker(id: "w0") { _, range in
            await recorder.record(workerId: "w0", range: range)
            return nil
        }
        let nextWork = MiningCoordinatorWork(
            workId: "work-2",
            blockHex: "00",
            targetHex: "ff",
            staleToken: "work-2"
        )
        let node = StubNodeClient(workResponses: [work, work, nextWork])
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 4,
            nonceStart: { $0 == "work-2" ? 100 : 5 },
            staleProbeEnabled: false
        )

        _ = await coordinator.runBatch()
        _ = await coordinator.runBatch()
        _ = await coordinator.runBatch()

        let ranges = await recorder.recordedRanges()
        XCTAssertEqual(ranges, [
            NonceSearchRange(startNonce: 5, count: 4),
            NonceSearchRange(startNonce: 9, count: 4),
            NonceSearchRange(startNonce: 100, count: 4)
        ])
    }

    func testRandomNonceStartLeavesTheUpperHalfAsHeadroom() {
        let starts = (0..<64).map { _ in MiningCoordinator.randomNonceStart("work-1") }
        XCTAssertTrue(starts.allSatisfy { $0 <= UInt64.max >> 1 })
        XCTAssertGreaterThan(Set(starts).count, 1, "a start is drawn per work, not fixed")
    }

    /// Two coordinators handed the same work (the node answers simultaneous
    /// template requests with one template) must not search the same nonces.
    func testTwoCoordinatorsOnTheSameWorkSearchDisjointRanges() async {
        var searched: [NonceSearchRange] = []
        for _ in 0..<2 {
            let recorder = RangeRecorder()
            let worker = MiningCoordinatorWorker(id: "w0") { _, range in
                await recorder.record(workerId: "w0", range: range)
                return nil
            }
            let coordinator = MiningCoordinator(
                nodeClient: StubNodeClient(workResponses: [work, work]),
                workers: [worker],
                totalBatchSize: 1_000,
                staleProbeEnabled: false
            )
            _ = await coordinator.runBatch()
            searched.append(contentsOf: await recorder.recordedRanges())
        }
        XCTAssertEqual(searched.count, 2)
        let (a, b) = (searched[0], searched[1])
        XCTAssertTrue(
            a.startNonce &+ a.count <= b.startNonce || b.startNonce &+ b.count <= a.startNonce,
            "\(a) overlaps \(b)"
        )
    }

    /// Random starts put nonces far above 2^53, where a floating-point
    /// number can no longer hold one exactly.
    func testWorkerResultKeepsANonceAbove2To53Exact() throws {
        let json = #"{"workId":"work-1","status":"found","nonce":9223372036854775805,"hash":null,"rangeStart":9223372036854775001,"rangeCount":1000}"#
        let result = try JSONDecoder().decode(MiningWorkerProcessResult.self, from: Data(json.utf8))
        XCTAssertEqual(result.nonce, 9_223_372_036_854_775_805)
        XCTAssertEqual(result.rangeStart, 9_223_372_036_854_775_001)
    }

    func testHTTPSubmitDecodesProtocolRejectionDespiteHTTPConflict() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/mining/work")!,
            statusCode: 409,
            httpVersion: nil,
            headerFields: nil
        ))
        let body = Data(
            #"{"accepted":false,"disposition":"duplicate","tipCID":null}"#.utf8
        )

        let submission = try HTTPMiningCoordinatorNodeClient.decodeSubmission(data: body, response: response)

        XCTAssertFalse(submission.accepted)
        XCTAssertEqual(submission.disposition, "duplicate")
    }

    func testHTTPSubmitRejectsNonJSONTransportFailure() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/mining/work")!,
            statusCode: 502,
            httpVersion: nil,
            headerFields: nil
        ))

        XCTAssertThrowsError(
            try HTTPMiningCoordinatorNodeClient.decodeSubmission(data: Data("<html>bad gateway</html>".utf8), response: response)
        ) { error in
            XCTAssertEqual(
                error as? MiningCoordinatorNodeClientError,
                .invalidSubmissionResponse(statusCode: 502)
            )
        }
    }

    /// The daemon refuses a submission with a 4xx whose body names the
    /// refusal (`{"error":{"message":"unknownWork"}}`). That is the node's final
    /// answer, not a transport failure to retry.
    func testHTTPSubmitTreatsDaemonRefusalAsFinalAnswer() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/mining/work")!,
            statusCode: 400,
            httpVersion: nil,
            headerFields: nil
        ))

        let submission = try HTTPMiningCoordinatorNodeClient.decodeSubmission(
            data: Data(#"{"error":{"message":"unknownWork"}}"#.utf8),
            response: response
        )

        XCTAssertFalse(submission.accepted)
        XCTAssertEqual(submission.disposition, "unknownWork")
    }

    /// A refused parent hit (e.g. its template was evicted from the node's
    /// book) is submitted once and reported with the node's reason.
    func testRefusedSubmissionIsNotRetried() async throws {
        StubTemplateURLProtocol.responder = { _ in
            (400, Data(#"{"error":{"message":"unknownWork"}}"#.utf8))
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let node = HTTPSubmittingNode(
            work: work,
            client: HTTPMiningCoordinatorNodeClient(
                apiBaseURL: URL(string: "http://127.0.0.1:1/api")!,
                session: URLSession(configuration: config)
            )
        )
        let worker = MiningCoordinatorWorker(id: "solver") { work, _ in
            MiningWorkerResult(workerId: "solver", workId: work.workId, nonce: 9)
        }
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false,
            retryBackoffDelay: .milliseconds(1)
        )

        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .submitted(
            workId: "work-1",
            nonce: 9,
            submission: MiningSolutionSubmission(accepted: false, disposition: "unknownWork")
        ))
        let attempts = await node.submitAttempts
        XCTAssertEqual(attempts, 1)
    }

    /// Every node request carries the cookie as it is NOW: a restarted node
    /// rotated it, and a long-running coordinator must follow.
    func testHTTPClientSendsTheCurrentCookie() async throws {
        let cookie = FileManager.default.temporaryDirectory.appendingPathComponent("cookie-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cookie) }
        try Data("__cookie__:first".utf8).write(to: cookie)
        func expect(_ authorization: String) {
            StubTemplateURLProtocol.responder = { request in
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), authorization)
                return (200, Data(#"{"tipCID":"t"}"#.utf8))
            }
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1")!,
            session: URLSession(configuration: config),
            cookieFile: cookie
        )
        expect("Basic " + Data("__cookie__:first".utf8).base64EncodedString())
        let token = try await client.fetchStaleToken()
        XCTAssertEqual(token, "t")
        try Data("__cookie__:second\n".utf8).write(to: cookie)
        expect("Basic " + Data("__cookie__:second".utf8).base64EncodedString())
        let rotated = try await client.fetchStaleToken()
        XCTAssertEqual(rotated, "t")
    }

    /// A coordinator mining through a node's operator listener sends its
    /// token file's bearer token, as the file holds it now.
    func testHTTPClientSendsTheTokenFilesBearerToken() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("miner-secret\n".utf8).write(to: file)
        StubTemplateURLProtocol.responder = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer miner-secret")
            return (200, Data(#"{"tipCID":"t"}"#.utf8))
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1")!,
            session: URLSession(configuration: config),
            tokenFile: file
        )
        let token = try await client.fetchStaleToken()
        XCTAssertEqual(token, "t")
    }

    func testHTTPSubmitTreatsJSONServerFailureAsRetryableTransportFailure() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/mining/work")!,
            statusCode: 503,
            httpVersion: nil,
            headerFields: nil
        ))

        XCTAssertThrowsError(
            try HTTPMiningCoordinatorNodeClient.decodeSubmission(
                data: Data(#"{"accepted":false,"disposition":"busy","tipCID":null}"#.utf8),
                response: response
            )
        ) { error in
            XCTAssertEqual(
                error as? MiningCoordinatorNodeClientError,
                .invalidSubmissionResponse(statusCode: 503)
            )
        }
    }

    func testHTTPSubmitUsesCurrentWorkRouteAndPayload() async throws {
        StubTemplateURLProtocol.responder = { request in
            XCTAssertEqual(request.url?.path, "/api/mining/work")
            XCTAssertEqual(request.httpMethod, "POST")
            let payload = requestBodyData(request).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual(payload?["workID"] as? String, "candidate")
            XCTAssertEqual(payload?["nonce"] as? UInt64, 7)
            XCTAssertNil(payload?["workId"])
            XCTAssertNil(payload?["hash"])
            return (200, Data(
                #"{"accepted":true,"disposition":"canonicalized","tipCID":"tip"}"#.utf8
            ))
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1/api")!,
            session: URLSession(configuration: config)
        )

        let submission = try await client.submit(
            workId: "candidate",
            nonce: 7
        )

        XCTAssertTrue(submission.accepted)
        XCTAssertEqual(submission.disposition, "canonicalized")
        XCTAssertEqual(submission.tipCID, "tip")
    }

    func testHTTPSubmitClassifiesUnauthorizedAsFatalAuthError() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/mining/work")!,
            statusCode: 401,
            httpVersion: nil,
            headerFields: nil
        ))

        XCTAssertThrowsError(
            try HTTPMiningCoordinatorNodeClient.decodeSubmission(data: Data(#"{"error":"Unauthorized"}"#.utf8), response: response)
        ) { error in
            XCTAssertEqual(
                error as? MiningCoordinatorNodeClientError,
                .unauthorized(statusCode: 401)
            )
        }
    }

    func testFirstValidWorkerResultWinsAndSubmitsOnce() async {
        let slow = MiningCoordinatorWorker(id: "slow") { work, _ in
            try? await Task.sleep(for: .milliseconds(100))
            return MiningWorkerResult(workerId: "slow", workId: work.workId, nonce: 20)
        }
        let fast = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 7)
        }
        let node = StubNodeClient(workResponses: [work, work])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [slow, fast], totalBatchSize: 2)

        let result = await coordinator.runBatch()

        guard case .submitted(let workId, let nonce, let submission) = result else {
            return XCTFail("expected submitted, got \(result)")
        }
        XCTAssertEqual(workId, "work-1")
        XCTAssertEqual(nonce, 7)
        XCTAssertTrue(submission.accepted)
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 1)
        let submissions = await node.submissions
        XCTAssertEqual(submissions.first?.workId, "work-1")
        XCTAssertEqual(submissions.first?.nonce, 7)

        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.acceptedSolutionCount, 1)
        XCTAssertEqual(metrics.rejectedSolutionCount, 0)
    }

    func testRejectedSubmissionDoesNotLoopDuplicateSubmitsAcrossBatches() async {
        let workers = [
            MiningCoordinatorWorker(id: "a") { work, range in
                MiningWorkerResult(workerId: "a", workId: work.workId, nonce: range.startNonce)
            },
            MiningCoordinatorWorker(id: "b") { work, range in
                MiningWorkerResult(workerId: "b", workId: work.workId, nonce: range.startNonce)
            }
        ]
        let node = StubNodeClient(
            workResponses: [work, work],
            submission: .init(accepted: false, disposition: "invalid")
        )
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: workers,
            totalBatchSize: 2,
            nonceStart: { _ in 0 },
            staleProbeEnabled: false
        )

        let first = await coordinator.runBatch()
        let second = await coordinator.runBatch()

        guard case .submitted(_, _, let firstSubmission) = first else {
            return XCTFail("expected first rejected submission, got \(first)")
        }
        guard case .submitted(_, _, let secondSubmission) = second else {
            return XCTFail("expected second rejected submission, got \(second)")
        }
        XCTAssertFalse(firstSubmission.accepted)
        XCTAssertFalse(secondSubmission.accepted)
        XCTAssertEqual(firstSubmission.disposition, "invalid")
        XCTAssertEqual(secondSubmission.disposition, "invalid")
        let submissions = await node.submissions
        XCTAssertEqual(submissions.count, 2)
        XCTAssertEqual(submissions.map(\.workId), ["work-1", "work-1"])
        XCTAssertLessThan(submissions[0].nonce, 2)
        XCTAssertGreaterThanOrEqual(submissions[1].nonce, 2)
        XCTAssertLessThan(submissions[1].nonce, 4)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.acceptedSolutionCount, 0)
        XCTAssertEqual(metrics.rejectedSolutionCount, 2)
    }

    /// (a): a transient 5xx/network error during SUBMIT must not forfeit
    /// the solved block. The coordinator retries the SAME solution and lands it
    /// on a later attempt.
    func testTransientSubmitFailureResubmitsSameSolution() async {
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 99)
        }
        // 2 transient submit failures, then accept. fetchWork queue must cover the
        // initial fetch + the stale-recheck between each retry (same tip => fresh).
        let fresh = { MiningCoordinatorWork(workId: "work-1", blockHex: "00", targetHex: "ff", staleToken: "work-1") }
        let node = RetryingSubmitStub(
            workResponses: [fresh(), fresh(), fresh(), fresh(), fresh()],
            transientFailures: 2
        )
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false,
            retryBackoffDelay: .milliseconds(1),
            maxSubmitRetries: 3
        )

        let result = await coordinator.runBatch()

        guard case .submitted(let workId, let nonce, let submission) = result else {
            return XCTFail("expected eventual successful resubmit, got \(result)")
        }
        XCTAssertEqual(workId, "work-1")
        XCTAssertEqual(nonce, 99)
        XCTAssertTrue(submission.accepted, "solution must be accepted on the retry")

        let submissions = await node.recordedSubmissions()
        XCTAssertEqual(submissions.count, 3, "the same solution is POSTed 3 times (2 failures + 1 accept)")
        XCTAssertTrue(submissions.allSatisfy { $0.workId == "work-1" && $0.nonce == 99 },
                      "every retry must re-POST the same work ID and nonce")
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.acceptedSolutionCount, 1)
        XCTAssertEqual(metrics.rejectedSolutionCount, 0)
    }

    /// (b): if the tip is superseded mid-retry, the coordinator abandons
    /// the stale solution cleanly (a single .stale result, no infinite loop).
    func testSupersededTipMidRetryAbandonsWithoutInfiniteLoop() async {
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 7)
        }
        // Initial work (tip-1); submit fails transiently; the stale-recheck then
        // observes a NEW tip (tip-2) => abandon.
        let initial = MiningCoordinatorWork(workId: "work-1", blockHex: "00", targetHex: "ff", staleToken: "tip-1")
        let moved = MiningCoordinatorWork(workId: "work-2", blockHex: "00", targetHex: "ff", staleToken: "tip-2")
        let node = RetryingSubmitStub(
            workResponses: [initial, moved, moved, moved],
            transientFailures: 5 // would loop forever if supersession didn't bound it
        )
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false,
            retryBackoffDelay: .milliseconds(1),
            maxSubmitRetries: 10
        )

        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .stale(workId: "work-1"), "superseded tip must abandon as stale")
        let submissions = await node.recordedSubmissions()
        XCTAssertEqual(submissions.count, 1, "exactly one POST before supersession abandons the retry")
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.staleAbortCount, 1)
        XCTAssertEqual(metrics.acceptedSolutionCount, 0)
    }

    /// (c1): a 401/403 during submit stays FATAL — surfaced as nodeFailed,
    /// not retried.
    func testUnauthorizedSubmitIsFatalAndNotRetried() async {
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 7)
        }
        let node = StubNodeClient(
            workResponses: [work, work, work],
            submitError: MiningCoordinatorNodeClientError.unauthorized(statusCode: 403)
        )
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false,
            retryBackoffDelay: .milliseconds(1)
        )

        let result = await coordinator.runBatch()

        guard case .nodeFailed = result else {
            return XCTFail("401/403 during submit must be fatal, got \(result)")
        }
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 1, "fatal auth error must not be retried")
    }

    /// (c2): a clean accepted:false is a DEFINITIVE answer, not a
    /// transient — it must be POSTed exactly once, never retried.
    func testCleanRejectionIsNotRetried() async {
        let worker = MiningCoordinatorWorker(id: "fast") { work, _ in
            MiningWorkerResult(workerId: "fast", workId: work.workId, nonce: 7)
        }
        let node = StubNodeClient(
            workResponses: [work, work, work],
            submission: .init(accepted: false, disposition: "invalid")
        )
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeEnabled: false,
            retryBackoffDelay: .milliseconds(1)
        )

        let result = await coordinator.runBatch()

        guard case .submitted(_, _, let submission) = result else {
            return XCTFail("expected submitted with clean rejection, got \(result)")
        }
        XCTAssertFalse(submission.accepted)
        XCTAssertEqual(submission.disposition, "invalid")
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 1, "a clean accepted:false must not be retried")
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.rejectedSolutionCount, 1)
    }

    func testBackoffWhenNodeHasNoWork() async {
        let node = StubNodeClient(workResponses: [nil])
        let coordinator = MiningCoordinator(nodeClient: node, workers: [], totalBatchSize: 1)

        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .backoff)
        let submissionCount = await node.submissionCount()
        XCTAssertEqual(submissionCount, 0)
        let metrics = await coordinator.metrics()
        XCTAssertEqual(metrics.retryBackoffCount, 1)
    }

    func testStartStopLifecycleAppliesBackoffAndStopsLoop() async {
        let node = StubNodeClient(workResponses: [nil])
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [],
            totalBatchSize: 1,
            retryBackoffDelay: .milliseconds(200)
        )

        let started = await coordinator.start()
        XCTAssertTrue(started)
        let observedBackoff = await waitUntil {
            await coordinator.metrics().retryBackoffCount >= 1
        }
        XCTAssertTrue(observedBackoff)
        let metrics = await coordinator.metrics()
        XCTAssertGreaterThanOrEqual(metrics.retryBackoffCount, 1)

        await coordinator.stop()
        let afterStop = await coordinator.metrics().retryBackoffCount
        try? await Task.sleep(for: .milliseconds(240))
        let afterSleep = await coordinator.metrics().retryBackoffCount
        XCTAssertEqual(afterSleep, afterStop)
    }

    func testStartIsIdempotentAndShutdownCancelsBackoffSleep() async {
        let node = StubNodeClient(workResponses: [nil])
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [],
            totalBatchSize: 1,
            retryBackoffDelay: .seconds(5)
        )

        let started = await coordinator.start()
        XCTAssertTrue(started)
        let startedAgain = await coordinator.start()
        XCTAssertFalse(startedAgain)
        let observedBackoff = await waitUntil {
            await coordinator.metrics().retryBackoffCount == 1
        }
        XCTAssertTrue(observedBackoff)

        await assertCompletes {
            await coordinator.shutdown()
        }
        let restarted = await coordinator.start()
        XCTAssertTrue(restarted)
        await coordinator.stop()
    }

    /// a 503 from the template route (e.g. "No parent-state-continuous
    /// child candidate" while the node waits to learn a parent-state transition)
    /// must be TRANSIENT for the coordinator — `fetchWork()` maps it to nil, which
    /// `runBatch()` turns into `.backoff` (sleep + retry), never a fatal error
    /// that stops the mining loop. Driven through the real HTTP client.
    func testHTTPFetchWorkTreats503AsTransientBackoffNotFatal() async throws {
        StubTemplateURLProtocol.responder = { request in
            XCTAssertEqual(request.url?.path, "/api/mining/templates")
            XCTAssertEqual(request.httpMethod, "POST")
            let payload = requestBodyData(request).flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            }
            XCTAssertEqual((payload?["recipients"] as? [Any])?.count, 0)
            return (
                503,
                Data(#"{"error":"No parent-state-continuous child candidate"}"#.utf8)
            )
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1/api")!,
            session: URLSession(configuration: config)
        )

        // No throw, no work: the 503 is "no work right now", not a failure.
        let work = try await client.fetchWork()
        XCTAssertNil(work, "a 503 template response must map to nil work (transient), not throw")

        // And the coordinator loop turns that into a retryable backoff cycle.
        let coordinator = MiningCoordinator(nodeClient: client, workers: [], totalBatchSize: 1)
        let result = await coordinator.runBatch()
        XCTAssertEqual(result, .backoff, "a 503 cycle must back off and retry, not stop the loop")
    }

    /// Contrast: 401/403 ARE fatal (`unauthorized`) — only auth failures may
    /// abort the fetch with an error.
    func testHTTPFetchWorkClassifiesUnauthorizedAsFatal() async throws {
        StubTemplateURLProtocol.responder = { _ in (401, Data(#"{"error":"Unauthorized"}"#.utf8)) }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1/api")!,
            session: URLSession(configuration: config)
        )

        do {
            _ = try await client.fetchWork()
            XCTFail("a 401 must throw unauthorized")
        } catch {
            XCTAssertEqual(error as? MiningCoordinatorNodeClientError, .unauthorized(statusCode: 401))
        }
    }

    /// Issue #63: a hit that clears only the easy child target is submitted,
    /// and the same range keeps being searched toward the hard parent target
    /// until the parent block is found.
    func testChildTargetHitKeepsSearchingTowardHardParentTarget() async {
        let merged = MergedWork()
        let childNonce = merged.firstChildNonce
        XCTAssertLessThan(merged.parentTarget, UInt256.max >> 10, "the parent target must be hard")
        XCTAssertGreaterThan(merged.hash(childNonce), merged.parentTarget)
        XCTAssertGreaterThan(merged.parentNonce, childNonce)
        let ledger = SearchLedger()
        let node = MergedMiningNode(merged)
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [merged.worker(id: "w0", ledger: ledger)],
            totalBatchSize: MergedWork.span,
            nonceStart: { _ in 0 },
            staleProbeEnabled: false
        )

        let result = await coordinator.runBatch()

        let submissions = await node.submissions
        XCTAssertEqual(submissions, [childNonce, merged.parentNonce])
        XCTAssertEqual(result, .submitted(
            workId: "merged",
            nonce: merged.parentNonce,
            submission: MiningSolutionSubmission(
                accepted: true,
                disposition: "canonicalized",
                tipCID: "parent"
            )
        ))
        // The effort actually spent: up to the child hit against the child
        // target, then every following nonce against the parent target.
        let searches = await ledger.searches
        XCTAssertEqual(searches, [
            SearchLedger.Search(
                target: merged.childTarget,
                startNonce: 0,
                hashed: childNonce + 1,
                cancelled: false
            ),
            SearchLedger.Search(
                target: merged.parentTarget,
                startNonce: childNonce + 1,
                hashed: merged.parentNonce - childNonce,
                cancelled: false
            ),
        ])
    }

    /// With several workers, one child hit is submitted; the other workers'
    /// hits on the already-cleared child target are not, and every worker moves
    /// on to the parent target until one of them finds it.
    func testChildHitIsSubmittedOnceAcrossWorkersAndParentIsStillFound() async throws {
        let merged = MergedWork()
        let ledger = SearchLedger()
        let node = MergedMiningNode(merged)
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: (0..<4).map { merged.worker(id: "w\($0)", ledger: ledger) },
            totalBatchSize: MergedWork.span,
            nonceStart: { _ in 0 },
            staleProbeEnabled: false
        )

        let result = await coordinator.runBatch()

        let submissions = await node.submissions
        XCTAssertEqual(submissions.count, 2, "submissions: \(submissions)")
        XCTAssertLessThanOrEqual(merged.hash(submissions[0]), merged.childTarget)
        XCTAssertGreaterThan(merged.hash(submissions[0]), merged.parentTarget)
        XCTAssertEqual(submissions.last, merged.parentNonce)
        guard case .submitted(_, merged.parentNonce, let submission) = result else {
            return XCTFail("expected the parent block, got \(result)")
        }
        XCTAssertTrue(submission.accepted)
        // The parent block came from a search against the parent target that
        // resumed right after a child hit in its own worker's range.
        let searches = await ledger.searches
        let parentSearch = searches.first {
            $0.target == merged.parentTarget
                && !$0.cancelled
                && $0.startNonce + $0.hashed - 1 == merged.parentNonce
        }
        let resumedAfter = try XCTUnwrap(parentSearch).startNonce - 1
        XCTAssertLessThanOrEqual(merged.hash(resumedAfter), merged.childTarget)
    }

    /// A reported nonce that clears no target at all is a worker fault: it is
    /// submitted so the node's refusal surfaces, never silently re-searched.
    func testHitThatClearsNothingIsSubmittedNotResearched() async {
        let merged = MergedWork()
        let bogus = (0..<MergedWork.span).first { merged.hash($0) > merged.childTarget }!
        let calls = SearchLedger()
        let worker = MiningCoordinatorWorker(id: "faulty") { assignment, range in
            await calls.record(SearchLedger.Search(
                target: MinerLoopLogic.parseTarget(assignment.targetHex)!,
                startNonce: range.startNonce,
                hashed: 0,
                cancelled: false
            ))
            return MiningWorkerResult(workerId: "faulty", workId: assignment.workId, nonce: bogus)
        }
        let node = MergedMiningNode(merged)
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: MergedWork.span,
            staleProbeEnabled: false
        )

        let result = await coordinator.runBatch()

        let submissions = await node.submissions
        XCTAssertEqual(submissions, [bogus])
        XCTAssertEqual(result, .submitted(
            workId: "merged",
            nonce: bogus,
            submission: MiningSolutionSubmission(accepted: false, disposition: "invalid")
        ))
        let searches = await calls.searches
        XCTAssertEqual(searches.count, 1)
    }

    /// The tip can move long after the batch's first freshness probe. The
    /// round must notice and stop, not grind dead work until a hard-target
    /// hit finally reaches the node.
    func testTipChangeMidRoundAbandonsTheBatch() async {
        let work = MiningCoordinatorWork(
            workId: "work-1",
            blockHex: "00",
            targetHex: "ff",
            staleToken: "tip"
        )
        let node = MovingTipNode(work: work, movesAfter: .milliseconds(300))
        let flag = CancellationFlag()
        let worker = MiningCoordinatorWorker(id: "grinder") { _, _ in
            try? await Task.sleep(for: .seconds(5))
            await flag.record(Task.isCancelled)
            return nil
        }
        let coordinator = MiningCoordinator(
            nodeClient: node,
            workers: [worker],
            totalBatchSize: 1,
            staleProbeInterval: .milliseconds(50)
        )

        let started = ContinuousClock.now
        let result = await coordinator.runBatch()

        XCTAssertEqual(result, .stale(workId: "work-1"))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3))
        let cancelled = await flag.cancelled
        XCTAssertTrue(cancelled)
        let probes = await node.probes
        XCTAssertGreaterThan(probes, 1)
    }

    func testHTTPFetchStaleTokenUsesChainInfoTipWithoutTemplateFetch() async throws {
        StubTemplateURLProtocol.responder = { request in
            guard request.url?.path == "/api/status" else {
                return (500, Data(#"{"error":"template should not be fetched for stale token"}"#.utf8))
            }
            return (200, Data(#"{"tipCID":"child-tip"}"#.utf8))
        }
        defer { StubTemplateURLProtocol.responder = nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubTemplateURLProtocol.self]
        let client = HTTPMiningCoordinatorNodeClient(
            apiBaseURL: URL(string: "http://127.0.0.1:1/api")!,
            session: URLSession(configuration: config)
        )

        let token = try await client.fetchStaleToken()

        XCTAssertEqual(token, "child-tip")
    }
}

/// Minimal URLProtocol stub: answers every request with the configured
/// status/body so `HTTPMiningCoordinatorNodeClient.fetchWork()`'s status-code
/// classification is testable without a node process.
final class StubTemplateURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responder: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let (status, body) = Self.responder?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func requestBodyData(_ request: URLRequest) -> Data? {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }

    var body = Data()
    var buffer = [UInt8](repeating: 0, count: 1_024)
    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        guard count >= 0 else { return nil }
        guard count > 0 else { return body }
        body.append(contentsOf: buffer.prefix(count))
    }
}
