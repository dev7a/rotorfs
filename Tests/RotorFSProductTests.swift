/// One binary for the product core and both peer-control suites: their
/// sources nest, so the gate compiles them once.
@main
private enum RotorFSProductTests {
    static func main() throws {
        // A suite re-runs this binary with a helper flag to hold a lock from
        // another process; that run does the helper's job and nothing else.
        if try runStoreTestHelperIfRequested() ||
            RotorFSPeerControlServerTests.runHelperIfRequested() {
            return
        }
        try TLProductCoreTests.main()
        try RotorFSPeerControlServerTests.main()
        try RotorFSPeerControlTests.main()
    }
}
