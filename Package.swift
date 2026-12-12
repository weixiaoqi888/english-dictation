// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EnglishDictationCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "DictationDomain", targets: ["DictationDomain"]),
        .library(name: "DictationImport", targets: ["DictationImport"]),
        .library(name: "DictationPersistence", targets: ["DictationPersistence"]),
        .executable(name: "EnglishDictation", targets: ["EnglishDictation"]),
        .executable(name: "RecoveryProbe", targets: ["RecoveryProbe"])
    ],
    dependencies: [],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "DictationDomain"),
        .target(name: "DictationImport", dependencies: ["DictationDomain"]),
        .target(name: "DictationPersistence", dependencies: ["DictationDomain", "DictationImport", "CSQLite"],
                resources: [.copy("Migrations")]),
        .target(name: "DictationAppSupport", dependencies: ["DictationPersistence", "DictationDomain", "DictationImport"]),
        .executableTarget(name: "EnglishDictation", dependencies: ["DictationAppSupport"]),
        .testTarget(name: "DictationAppSupportTests", dependencies: ["DictationAppSupport", "DictationPersistence"]),
        .executableTarget(name: "RecoveryProbe", dependencies: ["DictationPersistence", "DictationDomain", "DictationImport", "CSQLite"]),
        .testTarget(name: "DictationImportTests", dependencies: ["DictationImport"]),
        .testTarget(name: "DictationDomainTests", dependencies: ["DictationDomain"]),
        .testTarget(name: "DictationPersistenceTests", dependencies: ["DictationPersistence", "DictationDomain", "DictationImport", "CSQLite"])
    ]
)
