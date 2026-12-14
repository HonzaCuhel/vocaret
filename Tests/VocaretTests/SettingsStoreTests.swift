import XCTest
@testable import VocaretCore

final class SettingsStoreTests: XCTestCase {
    private var suiteName: String!
    private var suiteDefaults: UserDefaults!
    private var store: SettingsStore!

    override func setUp() {
        super.setUp()
        suiteName = "VocaretTests-\(UUID().uuidString)"
        suiteDefaults = UserDefaults(suiteName: suiteName)
        store = SettingsStore(defaults: suiteDefaults)
    }

    override func tearDown() {
        suiteDefaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testLiveInsertionRequiresAnExplicitChoiceAndPersists() {
        XCTAssertFalse(store.liveInsertion)
        store.liveInsertion = true
        XCTAssertTrue(SettingsStore(defaults: suiteDefaults).liveInsertion)
    }

    func testDefaults() {
        XCTAssertEqual(store.language, "auto")
        XCTAssertEqual(store.autoLanguages, [])
        XCTAssertEqual(store.asrEngine, "nemotron")
        XCTAssertEqual(store.sonioxRegion, "eu")
        XCTAssertFalse(store.cleanDictation)
        XCTAssertEqual(store.dictationCleanupModel, "local")
        XCTAssertTrue(store.cleanMeetings)
        XCTAssertFalse(store.keepRecordings) // other people's voices are not kept by default
        XCTAssertTrue(store.keepModelLoaded)
        XCTAssertEqual(store.dictationKeyCode, 2) // D — not Space (macOS input-source switch)
        XCTAssertEqual(store.dictationModifiers, 0x1800) // control | option
        XCTAssertEqual(store.meetingKeyCode, 46)
        XCTAssertEqual(store.meetingModifiers, 0x1800)
        XCTAssertEqual(store.dictationHotkeyLabel, "⌃⌥D")
        XCTAssertEqual(store.meetingHotkeyLabel, "⌃⌥M")
        XCTAssertNil(store.llamaServerPath)
        XCTAssertNil(store.llmModelPath)
        XCTAssertEqual(store.llmPort, 8765)
    }

    func testDictationLanguageInheritsOldSettingsAndPersistsIndependently() {
        store.language = "en"
        XCTAssertEqual(store.dictationLanguage, "en")
        XCTAssertNil(suiteDefaults.object(forKey: "dictationLanguage"))

        store.dictationLanguage = "cs"
        store.setMeetingLanguage("de")

        let reread = SettingsStore(defaults: suiteDefaults)
        XCTAssertEqual(reread.dictationLanguage, "cs")
        XCTAssertEqual(reread.language, "de")

        reread.dictationLanguage = "auto"
        XCTAssertEqual(store.dictationLanguage, "auto")
        XCTAssertEqual(store.language, "de")
    }

    func testChangingMeetingLanguageKeepsPreviouslyInheritedDictationLanguage() {
        store.language = "cs"
        store.setMeetingLanguage("en")

        XCTAssertEqual(store.language, "en")
        XCTAssertEqual(store.dictationLanguage, "cs")
    }

    func testDictationAutomaticPolicyRemainsSeparateFromMeetings() {
        store.autoLanguages = ["cs"]
        XCTAssertEqual(store.dictationAutoLanguages, ["cs"])

        store.setMeetingAutoLanguages(["en"])
        XCTAssertEqual(store.dictationAutoLanguages, ["cs"])
        store.savedDictationAutoLanguages = []
        XCTAssertEqual(store.savedDictationAutoLanguages, [])
        XCTAssertEqual(store.autoLanguages, ["en"])

        store.savedDictationAutoLanguages = nil
        let reread = SettingsStore(defaults: suiteDefaults)
        XCTAssertNil(reread.savedDictationAutoLanguages)
        XCTAssertEqual(reread.autoLanguages, ["en"])
    }

    func testNewMeetingRestrictionDoesNotRestrictDictation() {
        store.setMeetingAutoLanguages(["en"])
        XCTAssertNil(store.savedDictationAutoLanguages)
        XCTAssertEqual(store.autoLanguages, ["en"])
    }

    func testUnsetAndExplicitUnrestrictedDetectionAreDistinct() {
        XCTAssertEqual(store.language, "auto")
        XCTAssertTrue(store.autoLanguages.isEmpty)
        XCTAssertNil(store.savedAutoLanguages)
        XCTAssertNil(suiteDefaults.object(forKey: "autoLanguages"), "Reading defaults must not persist a language restriction")

        store.autoLanguages = []
        let reread = SettingsStore(defaults: suiteDefaults)
        XCTAssertEqual(reread.autoLanguages, [])
        XCTAssertEqual(reread.savedAutoLanguages, [])

        reread.savedAutoLanguages = nil
        XCTAssertTrue(store.autoLanguages.isEmpty)
        XCTAssertNil(store.savedAutoLanguages)
    }

    func testSavedLanguageRestrictionIsPreserved() {
        suiteDefaults.set(["cs", "en"], forKey: "autoLanguages")
        XCTAssertEqual(store.autoLanguages, ["cs", "en"])

        store.autoLanguages = ["de", "fr", "en"]
        let reread = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reread.autoLanguages, ["de", "fr", "en"])
    }

    func testExplicitGermanSelectionIsPreserved() {
        store.language = "de"
        store.autoLanguages = []

        let reread = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reread.language, "de")
        XCTAssertTrue(reread.autoLanguages.isEmpty)
    }

    func testRoundTrip() {
        store.language = "cs"
        store.autoLanguages = ["en"]
        store.cleanDictation = true
        store.dictationCleanupModel = "gpt-5-nano"
        store.cleanMeetings = false
        store.keepRecordings = true
        store.dictationKeyCode = 11
        store.dictationModifiers = 0x100
        store.llamaServerPath = "/opt/homebrew/bin/llama-server"
        store.llmModelPath = "/tmp/model.gguf"
        store.llmPort = 9999

        // Read through a fresh store over the same suite to prove persistence.
        let reread = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reread.language, "cs")
        XCTAssertEqual(reread.autoLanguages, ["en"])
        XCTAssertTrue(reread.cleanDictation)
        XCTAssertEqual(reread.dictationCleanupModel, "gpt-5-nano")
        XCTAssertFalse(reread.cleanMeetings)
        XCTAssertTrue(reread.keepRecordings)
        XCTAssertEqual(reread.dictationKeyCode, 11)
        XCTAssertEqual(reread.dictationModifiers, 0x100)
        XCTAssertEqual(reread.llamaServerPath, "/opt/homebrew/bin/llama-server")
        XCTAssertEqual(reread.llmModelPath, "/tmp/model.gguf")
        XCTAssertEqual(reread.llmPort, 9999)
    }

    func testLegacyOfflineSelectionRemainsLocalUntilSonioxIsExplicitlyChosen() {
        store.asrEngine = "soniox"
        store.offlineDictation = true
        XCTAssertEqual(store.speechSelection, .localWithSonioxMeetings)
        XCTAssertEqual(store.dictationEngine, "nemotron")
        XCTAssertEqual(store.asrEngine, "soniox")

        store.speechSelection = .soniox
        let reread = SettingsStore(defaults: suiteDefaults)
        XCTAssertFalse(reread.offlineDictation)
        XCTAssertEqual(reread.dictationEngine, "soniox")
        XCTAssertEqual(reread.asrEngine, "soniox")
    }

    func testSelectingSpeechModeSetsBothRoutesAndClearsStaleOverrides() {
        store.speechSelection = .localWithSonioxMeetings
        XCTAssertTrue(store.offlineDictation)
        XCTAssertEqual(store.dictationEngine, "nemotron")
        XCTAssertEqual(store.asrEngine, "soniox")
        store.speechSelection = .parakeet
        XCTAssertFalse(store.offlineDictation)
        XCTAssertEqual(store.dictationEngine, "parakeet")
        XCTAssertEqual(store.asrEngine, "parakeet")
        store.speechSelection = .nemotron
        XCTAssertEqual(store.dictationEngine, "nemotron")
        XCTAssertEqual(store.asrEngine, "nemotron")
    }

    func testSonioxEngineAndRegionRoundTrip() {
        store.asrEngine = "SONIOX"
        store.sonioxRegion = "us"

        let reread = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!)
        XCTAssertEqual(reread.asrEngine, "soniox")
        XCTAssertEqual(reread.sonioxRegion, "us")
    }

    func testInvalidEngineAndRegionFallBackToSafeDefaults() {
        store.asrEngine = "unknown"
        store.sonioxRegion = "unknown"

        XCTAssertEqual(store.asrEngine, "nemotron")
        XCTAssertEqual(store.sonioxRegion, "eu")
    }

    func testInvalidCleanupModelFallsBackToLocal() {
        store.dictationCleanupModel = "unknown"

        XCTAssertEqual(store.dictationCleanupModel, "local")
    }

    func testLegacyWhisperSelectionKeepsLanguagePreferencesAndUsesNemotron() {
        suiteDefaults.set("whisper", forKey: "asrEngine")
        suiteDefaults.set(["cs", "en"], forKey: "autoLanguages")

        XCTAssertEqual(store.asrEngine, "nemotron")
        XCTAssertEqual(store.autoLanguages, ["cs", "en"])
    }

    func testNemotronCanBeSelectedAcrossLaunches() {
        store.asrEngine = "nemotron"
        XCTAssertEqual(store.asrEngine, "nemotron")
    }

    func testSonioxDoesNotRequireLocalModelPreload() {
        XCTAssertEqual(ModelLifecyclePolicy.preloadTarget(engine: "soniox"), .none)
    }

    func testOnlyWarmSelectedLocalModelsAndNeverDownloadNemotronAtLaunch() {
        XCTAssertFalse(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "nemotron", keepLoaded: true, cachedStream: false))
        XCTAssertTrue(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "nemotron", keepLoaded: true, cachedStream: true))
        XCTAssertFalse(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "nemotron", keepLoaded: false, cachedStream: true))
        XCTAssertFalse(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "soniox", keepLoaded: true, cachedStream: true))
        XCTAssertTrue(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "parakeet", keepLoaded: true, cachedStream: false))
        XCTAssertFalse(ModelLifecyclePolicy.shouldPreloadOnLaunch(engine: "parakeet", keepLoaded: false, cachedStream: false))
    }

    func testSwitchingBetweenSonioxAndNemotronKeepsCachedCompatibleModelWarm() {
        XCTAssertTrue(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "soniox", compatibleLanguage: true, cached: true, keepLoaded: true))
        XCTAssertTrue(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "nemotron", compatibleLanguage: true, cached: true, keepLoaded: true))
        XCTAssertFalse(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "soniox", compatibleLanguage: true, cached: false, keepLoaded: true))
        XCTAssertFalse(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "soniox", compatibleLanguage: true, cached: true, keepLoaded: false))
        XCTAssertFalse(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "soniox", compatibleLanguage: false, cached: true, keepLoaded: true))
        XCTAssertFalse(ModelLifecyclePolicy.keepsNemotronWarm(
            engine: "parakeet", compatibleLanguage: true, cached: true, keepLoaded: true))
    }

    func testStaleEngineSelectionIsIgnored() {
        XCTAssertTrue(ModelLifecyclePolicy.shouldApplySelection(
            requestedEngine: "soniox",
            currentEngine: "soniox"
        ))
        XCTAssertFalse(ModelLifecyclePolicy.shouldApplySelection(
            requestedEngine: "parakeet",
            currentEngine: "soniox"
        ))
    }

    func testCloudFallbackOnlyUnloadsItsOwnGeneration() {
        XCTAssertTrue(ModelLifecyclePolicy.shouldUnloadCloudFallback(
            startingGeneration: 3,
            currentGeneration: 3,
            currentEngine: "soniox"
        ))
        XCTAssertFalse(ModelLifecyclePolicy.shouldUnloadCloudFallback(
            startingGeneration: 3,
            currentGeneration: 4,
            currentEngine: "soniox"
        ))
        XCTAssertFalse(ModelLifecyclePolicy.shouldUnloadCloudFallback(
            startingGeneration: 3,
            currentGeneration: 3,
            currentEngine: "parakeet"
        ))
    }

    func testDirectoriesAreCreated() {
        let dirs = [store.appSupportDir, store.modelsDir, store.meetingsDir, store.recordingsDir]
        for dir in dirs {
            var isDirectory: ObjCBool = false
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDirectory), dir.path)
            XCTAssertTrue(isDirectory.boolValue, dir.path)
        }
    }
}
