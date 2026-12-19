// SPDX-License-Identifier: Apache-2.0
import MCPServiceLifecycle
import Testing

@Suite("MCPServiceLifecycleError")
struct ErrorValueTests {
    @Test("Errors carry their code and state, and describe themselves")
    func values() {
        let ended = MCPServiceLifecycleError.endedBeforeReady(.failed)
        #expect(ended.code == .endedBeforeReady)
        #expect(ended.state == .failed)
        #expect(ended != .endedBeforeReady(.stopped))
        #expect(ended.description.hasPrefix("endedBeforeReady: "))
        #expect(MCPServiceLifecycleError.alreadyRun.code == .alreadyRun)
        #expect(MCPServiceLifecycleError.alreadyRun.state == nil)
        #expect(MCPServiceLifecycleError.Code.alreadyRun.description == "alreadyRun")
        let custom = MCPServiceLifecycleError(.alreadyRun, "Twice")
        #expect(custom.description == "alreadyRun: Twice")
    }
}
