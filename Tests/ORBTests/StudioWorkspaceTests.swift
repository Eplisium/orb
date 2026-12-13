import Foundation
import Testing

@testable import ORB
@testable import ORBCore
@testable import ORBDesign

@Suite("Studio workspace")
struct StudioWorkspaceTests {
    @Test("A requested ID wins over defaults, and a later direct choice wins over a load")
    func selectionOrder() {
        var intent = StudioModelIntent()
        let ids = ["vendor/a", "vendor/b"]
        let initial = intent.resolve(current: "", ids: ids)
        #expect(initial == "vendor/a")
        intent.request("vendor/b")
        let selected = intent.resolve(current: initial, ids: ids)
        #expect(selected == "vendor/b")
        #expect(intent.requestedID == nil)
        intent.request("vendor/a")
        intent.clear()
        let refreshed = intent.resolve(current: selected, ids: ids)
        #expect(refreshed == selected)
    }

    @Test("A missing ID is never replaced by a billable fallback; retry can resolve it")
    func unsupported() {
        var intent = StudioModelIntent()
        intent.request("vendor/Missing")
        let missing = intent.resolve(current: "vendor/a", ids: ["vendor/a", "vendor/missing"])
        #expect(missing.isEmpty)
        #expect(intent.requestedID == "vendor/Missing")
        #expect(!intent.permits("vendor/a", ids: ["vendor/a"]))
        let found = intent.resolve(current: missing, ids: ["vendor/a", "vendor/Missing"])
        #expect(found == "vendor/Missing")
        #expect(intent.permits(found, ids: [found]))
        #expect(!intent.permits(found, ids: ["vendor/a"]))
        #expect(!intent.permits("", ids: [""]))
    }

    @Test("A Library selection supersedes a pending browser choice in the same studio")
    @MainActor func librarySupersedesIntent() {
        let store = StudioStore()
        let box = store.box("SpeechView.modelId.intent", initial: { StudioModelIntent() })
        box.value.request("older/model")
        let plan = StudioReusePlan(section: .speech, values: ["SpeechView.modelId": "saved/model"], speechMode: .tts)
        plan.apply(store: store)
        let id = store.box("SpeechView.modelId", initial: { "" }).value
        let selection = box.value.resolve(current: id, ids: ["older/model", "saved/model"])
        #expect(selection == "saved/model")
    }

    @Test("Visual model rows use the provider's actual units and advertised capabilities")
    func visualRates() throws {
        let endpoint = #"""
            {"provider_name":"Example","provider_slug":"example","supported_parameters":{},
             "allowed_passthrough_parameters":[],"supports_streaming":false,
             "pricing":[{"billable":"output_image","unit":"megapixel","cost_usd":0.04}]}
            """#
        let image = try JSONDecoder().decode(ImageModelEndpoint.self, from: Data(endpoint.utf8))
        #expect(StudioModelOption.imageRate([image]) == "$0.040 / megapixel")
        #expect(StudioModelOption.imageRate([]) == nil)
        let videoData = #"""
            {"id":"example/test","name":"Example","generate_audio":true,"supported_resolutions":["720p"],
             "pricing_skus":{"per_second_720p":"0.03"}}
            """#
        let video = try JSONDecoder().decode(VideoGenModel.self, from: Data(videoData.utf8))
        let option = StudioModelOption.video(video)
        #expect(option.matches("Audio 720p"))
        #expect(option.rate == "$0.030/s (720p)")
    }

    @Test("Catalog search combines model name, provider ID and capabilities")
    func search() {
        let option = StudioModelOption(id: "acme/test", name: "Studio One", capabilities: "Audio · 720p", rate: nil)
        #expect(option.matches(" acme   ONE 720P "))
        #expect(option.matches(""))
        #expect(!option.matches("test 4K"))
    }

    @Test("Catalog rates retain units, unknown pricing and optional voices")
    func rates() throws {
        let data = Data(#"{"id":"acme/test","name":"One","supported_voices":["a","b"],"pricing":{"prompt":"0.000001"}}"#.utf8)
        let model = try JSONDecoder().decode(GenerateCatalogModel.self, from: data)
        let speech = StudioModelOption.catalog(model, kind: .speech)
        #expect(speech.capabilities.contains("2 voices"))
        #expect(speech.rate == "$0.0010 / 1K characters")
        #expect(StudioModelOption.catalog(model, kind: .embedding).rate == "$1.00 / 1M tokens")
        let unknown = try JSONDecoder().decode(GenerateCatalogModel.self, from: Data(#"{"id":"a/b","name":"B"}"#.utf8))
        #expect(StudioModelOption.catalog(unknown, kind: .speech).rate == nil)
    }

    @Test("Aspect icons reject malformed values and keep the original catalog tags")
    func ratios() {
        #expect(StudioAspectPicker.ratio("16:9") == 16.0 / 9.0)
        #expect(StudioAspectPicker.ratio("2:3") == 2.0 / 3.0)
        for value in ["auto", "1:0", "nan:5", "1:2:3", "-1:4", "1::2"] {
            #expect(StudioAspectPicker.ratio(value) == nil)
        }
    }
}
