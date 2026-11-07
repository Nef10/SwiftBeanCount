import Foundation
import PackagePlugin

/// Adds prepared Swift bindings to the build without writing into package sources.
@main
struct RustLedgerBindingsPlugin: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) -> [Command] {
        // SwiftPM also plans plugins on unused targets in SwiftParser builds.
        guard let swiftTarget = target as? SwiftSourceModuleTarget,
              swiftTarget.compilationConditions.contains("RustLedger") else {
            return []
        }
        return preparedCommands(context: context)
    }

    private func preparedCommands(context: PluginContext) -> [Command] {
        let root = context.package.directoryURL
        let manifest = root.appendingPathComponent("Artifacts/RustLedger/current/manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            Diagnostics.error("Prepare RustLedger with `python3 Scripts/prepare-rustledger-xcode.py`, then run the build again. "
                              + "If Xcode is open, close and reopen the project.")
            return []
        }
        return [
            .prebuildCommand(
                displayName: "Validate prepared RustLedger and copy Swift bindings",
                executable: URL(fileURLWithPath: "/usr/bin/python3"),
                arguments: [
                    root.appendingPathComponent("Scripts/rustledger_xcode.py").path,
                    "--root", root.path, "--output", context.pluginWorkDirectoryURL.appendingPathComponent("bindings").path
                ],
                outputFilesDirectory: context.pluginWorkDirectoryURL.appendingPathComponent("bindings")
            )
        ]
    }
}
