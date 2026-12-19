// WASM policy modules: the CID a spec's `wasmPolicies` names a module by,
// computed the same way `child create` matches a `--policy-module` file.

import ArgumentParser
import Foundation
import Lattice
import LatticeNodeConfig
import LatticeNodeCore
import LatticeNodeAPI
import LatticeCtlCore

struct Policy: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "WASM policy modules.",
        subcommands: [Cid.self]
    )

    /// Print a module's CID, or with `--entry` the whole `wasmPolicies`
    /// entry for a spec, checked against the policy ABI first.
    struct Cid: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print a WASM policy module's CID, as a spec's wasmPolicies names it."
        )

        @Argument(help: "The WASM policy module file.")
        var file: String

        @Flag(help: "Print the spec's wasmPolicies entry for the module (checked against the policy ABI) instead of the bare CID.")
        var entry = false

        @Option(help: "With --entry: transaction or action.")
        var scope: String = WasmPolicyRef.Scope.transaction.rawValue

        func run() throws {
            let bytes: Data
            do {
                bytes = try Data(contentsOf: URL(fileURLWithPath: file))
            } catch {
                throw CtlError("cannot read \(file): \(error.localizedDescription)")
            }
            let cid = try WasmPolicyModuleHeader(node: WasmPolicyModule(bytes: bytes)).rawCID
            guard entry else {
                print(cid)
                return
            }
            guard let scope = WasmPolicyRef.Scope(rawValue: scope) else {
                throw CtlError("--scope is transaction or action, not \(scope)")
            }
            let policy = WasmPolicyRef(moduleCID: cid, scope: scope)
            do {
                try WasmPolicyEvaluator.validate(policy: policy, moduleBytes: bytes)
            } catch {
                throw CtlError("\(file) is not a valid module for policy \(policy.entrypoint): \(error)")
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(policy), as: UTF8.self))
        }
    }
}
