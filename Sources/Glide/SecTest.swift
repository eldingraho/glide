import Foundation

enum SecTest {
    private static var tally = TestTally()

    static func check(_ ok: Bool, _ name: String) { tally.check(ok, name) }

    static func run() -> Never {
        tally = TestTally()
        keychain()
        events()
        updater()
        ble()
        tally.finish("security")
    }
}
