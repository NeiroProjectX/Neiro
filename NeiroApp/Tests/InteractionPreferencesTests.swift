import Foundation
import XCTest
@testable import Neiro

@MainActor
final class InteractionPreferencesTests: XCTestCase {
    private var defaultsSuiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaultsSuiteName = "NeiroInteractionPrefsTest.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuiteName)!
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    override func tearDown() {
        defaults?.removePersistentDomain(forName: defaultsSuiteName)
        defaults = nil
        super.tearDown()
    }

    func testDefaultsAndFallbacksMatchDocumentedBaselines() {
        XCTAssertEqual(InteractionPreferences.defaultHomeFeed(defaults: defaults), .latest)
        XCTAssertEqual(InteractionPreferences.defaultHomeOrder(defaults: defaults), .createdAt)
        XCTAssertEqual(InteractionPreferences.defaultHomeSort(for: .createdAt, defaults: defaults), .desc)
        XCTAssertEqual(InteractionPreferences.defaultHomePageSize(defaults: defaults), 20)
        XCTAssertEqual(InteractionPreferences.cardTagDensity(defaults: defaults), .detail)
        XCTAssertEqual(InteractionPreferences.listCoverEffect(defaults: defaults), .standard)
        XCTAssertEqual(InteractionPreferences.workCardLayoutMode(defaults: defaults), .grid)
        XCTAssertFalse(InteractionPreferences.defaultSubtitleOnly(defaults: defaults))
        XCTAssertTrue(InteractionPreferences.isHapticFeedbackEnabled(defaults: defaults))
        XCTAssertTrue(InteractionPreferences.keepsScreenAwakeDuringPlayback(defaults: defaults))
        XCTAssertTrue(InteractionPreferences.recordsSearchHistory(defaults: defaults))
        XCTAssertTrue(InteractionPreferences.isLaunchSplashEnabled(defaults: defaults))

        defaults.set("invalid_feed", forKey: InteractionPreferencesKeys.defaultHomeFeed)
        defaults.set("invalid_order", forKey: InteractionPreferencesKeys.defaultHomeOrder)
        defaults.set(999, forKey: InteractionPreferencesKeys.defaultHomePageSize)
        defaults.set("invalid_density", forKey: InteractionPreferencesKeys.cardTagDensity)
        defaults.set("invalid_cover", forKey: InteractionPreferencesKeys.listCoverEffect)
        defaults.set("invalid_layout", forKey: InteractionPreferencesKeys.workCardLayoutMode)

        XCTAssertEqual(InteractionPreferences.defaultHomeFeed(defaults: defaults), .latest)
        XCTAssertEqual(InteractionPreferences.defaultHomeOrder(defaults: defaults), .createdAt)
        XCTAssertEqual(InteractionPreferences.defaultHomePageSize(defaults: defaults), 20)
        XCTAssertEqual(InteractionPreferences.cardTagDensity(defaults: defaults), .detail)
        XCTAssertEqual(InteractionPreferences.listCoverEffect(defaults: defaults), .standard)
        XCTAssertEqual(InteractionPreferences.workCardLayoutMode(defaults: defaults), .grid)

        defaults.set(ListCoverEffect.fade.rawValue, forKey: InteractionPreferencesKeys.listCoverEffect)
        XCTAssertEqual(InteractionPreferences.listCoverEffect(defaults: defaults), .fade)

        defaults.set(false, forKey: InteractionPreferencesKeys.launchSplashEnabled)
        XCTAssertFalse(InteractionPreferences.isLaunchSplashEnabled(defaults: defaults))
    }

    func testHomeViewModelAndSearchViewModelHonorPersistedPreferences() {
        defaults.set(HomeFeed.popular.rawValue, forKey: InteractionPreferencesKeys.defaultHomeFeed)
        defaults.set(WorkOrder.rating.rawValue, forKey: InteractionPreferencesKeys.defaultHomeOrder)
        defaults.set(WorkSort.asc.rawValue, forKey: InteractionPreferencesKeys.defaultHomeSort)
        defaults.set(80, forKey: InteractionPreferencesKeys.defaultHomePageSize)
        defaults.set(CardDensity.compact.rawValue, forKey: InteractionPreferencesKeys.cardTagDensity)
        defaults.set(true, forKey: InteractionPreferencesKeys.defaultSubtitleOnly)

        let client = APIClient(baseURL: URL(string: "https://api.asmr-200.com")!)
        let api = AsmrAPI(client: client)
        let homeVM = HomeViewModel(api: api, defaults: defaults)
        XCTAssertEqual(homeVM.feed, .popular)
        XCTAssertEqual(homeVM.order, .rating)
        XCTAssertEqual(homeVM.sort, .asc)
        XCTAssertEqual(homeVM.pageSize, 80)
        XCTAssertEqual(homeVM.density, .compact)
        XCTAssertTrue(homeVM.subtitle)

        let searchVM = SearchViewModel(api: api, defaults: defaults)
        XCTAssertEqual(searchVM.pageSize, 80)
        XCTAssertFalse(searchVM.subtitle)
    }

    func testSearchHistoryPushRespectsRecordSearchHistoryPreference() {
        let sentinel = "neiro_test_query_\(UUID().uuidString)"
        let store = SearchHistoryStore.shared
        defer { store.remove(sentinel) }

        defaults.set(false, forKey: InteractionPreferencesKeys.recordSearchHistory)
        store.push(sentinel, defaults: defaults)
        XCTAssertFalse(store.entries.contains(sentinel))

        defaults.set(true, forKey: InteractionPreferencesKeys.recordSearchHistory)
        store.push(sentinel, defaults: defaults)
        XCTAssertTrue(store.entries.contains(sentinel))
    }

    func testSeekStepNormalizationAndLoopModeUniqueOutlineIcons() {
        for step in PlayerPreferencesKeys.supportedSeekSteps {
            XCTAssertEqual(PlayerPreferencesKeys.normalizedSeekStep(step), step)
        }
        for invalid in [0, -5, 10, 45, 60] {
            XCTAssertEqual(PlayerPreferencesKeys.normalizedSeekStep(invalid), 15)
        }

        XCTAssertEqual(LoopMode.allCases, [.list, .single, .random])
        let icons = LoopMode.allCases.map(\.iconName)
        XCTAssertEqual(Set(icons).count, LoopMode.allCases.count)
        for mode in LoopMode.allCases {
            XCTAssertFalse(mode.iconName.split(separator: ".").contains("fill"))
        }
    }

    func testPreferSleepVersionPrioritizesSleepPresentationFolder() throws {
        let standardTrack = try TrackNode(type: .audio, title: "01.mp3", hash: "1/std")
        let sleepTrack = try TrackNode(type: .audio, title: "01.mp3", hash: "1/sleep")
        let standardFolder = try TrackNode(type: .folder, title: "効果音あり 通常", hash: nil, children: [standardTrack])
        let sleepFolder = try TrackNode(type: .folder, title: "効果音あり 安眠用", hash: nil, children: [sleepTrack])
        let nodes = [standardFolder, sleepFolder]

        let defaultSelected = TrackSelectionPolicy.selectedAudioPaths(
            in: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: false,
            preferSleepVersion: false
        )
        XCTAssertEqual(defaultSelected, [[0, 0]])

        let sleepSelected = TrackSelectionPolicy.selectedAudioPaths(
            in: nodes,
            formatOrder: TrackSelectionPolicy.defaultAudioFormats,
            preferNoSoundEffects: false,
            preferSleepVersion: true
        )
        XCTAssertEqual(sleepSelected, [[1, 0]])
    }
}
