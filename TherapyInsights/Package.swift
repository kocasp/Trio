// swift-tools-version:5.9
import PackageDescription

// Therapy Insights core: history summary, deterministic basal advisor and the validation every proposed
// settings change goes through before the person can apply it. Dependency-free so
// `swift test --package-path TherapyInsights` runs it alone; the app compiles the same files into its target.
let package = Package(
    name: "TherapyInsightsCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "TherapyInsightsCore", targets: ["TherapyInsightsCore"])
    ],
    targets: [
        .target(name: "TherapyInsightsCore"),
        .testTarget(name: "TherapyInsightsCoreTests", dependencies: ["TherapyInsightsCore"])
    ]
)
