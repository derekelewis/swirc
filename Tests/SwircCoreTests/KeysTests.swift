import Testing
import TerminalUI
@testable import SwircCore

@Suite @MainActor struct KeysTests {
    @Test func ctrlZSuspends() {
        var decoder = KeyDecoder()
        let events = decoder.feed([0x1A])
        #expect(events == [.key(.ctrl("z"))])
        var suspended = 0
        var environment = ClientEnvironment()
        environment.statePath = nil
        environment.suspend = { suspended += 1 }
        var config = Config()
        config.logging.enabled = false
        let client = Client(config: config, environment: environment)
        client.start()
        for event in events { client.handleInput(event) }
        #expect(suspended == 1)
    }
}
