import Foundation

// Entry point for the Linux-side core logic tests.
// Each module test file exposes a single runner returning a failure count.

var failures = 0
failures += kdRunZipTests()
failures += kdRunMachOTests()
failures += kdRunApkTests()

if failures == 0 {
    print("ALL TESTS PASSED")
} else {
    print("TESTS FAILED: \(failures)")
    exit(1)
}
