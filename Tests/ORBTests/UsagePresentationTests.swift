import Foundation
import Testing

@testable import ORB
@testable import ORBDesign

@Suite("Settings: local spend presentation")
struct UsagePresentationTests {
    @Test("Unreported spend isn't displayed as free; partial spend is marked as a lower bound")
    func costCoverage() {
        #expect(UsageSpend(cost: 0, requests: 4, unpriced: 4).label == ORBMoney.unknown)
        #expect(UsageSpend(cost: 0, requests: 4, unpriced: 0).label == "$0.00")
        #expect(UsageSpend(cost: 0.0042, requests: 4, unpriced: 1).label == "≥ $0.0042")
        #expect(UsageSpend(cost: 0, requests: 0, unpriced: 0).label == ORBMoney.unknown)
    }

    @Test("Spend shares never turn unknown or invalid costs into a percentage")
    func shares() {
        let free = UsageSpend(cost: 0, requests: 1, unpriced: 0)
        let missing = UsageSpend(cost: 0, requests: 1, unpriced: 1)
        #expect(free.share(of: 1) == 0)
        #expect(missing.share(of: 1) == nil)
        #expect(free.share(of: 0) == nil)
        #expect(free.share(of: .infinity) == nil)
        #expect(UsageSpend(cost: 2, requests: 3, unpriced: 1).share(of: 8) == 25)
    }
}

@Suite("Settings: key draft privacy")
struct SettingsDraftPrivacyTests {
    @Test("Confirmed removal clears an unsaved replacement; failed removal preserves it")
    func clearDraftAfterRemoval() {
        var panel = InferenceKeyPanel()
        panel.reload(hasKey: true, masked: nil)
        panel.draft = "unsaved replacement"
        panel.didRemove(success: false)
        #expect(panel.draft == "unsaved replacement")
        panel.didRemove(success: true)
        #expect(panel.draft.isEmpty)
        #expect(!panel.hasKey)
    }
}
