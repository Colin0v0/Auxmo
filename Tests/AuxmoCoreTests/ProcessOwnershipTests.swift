import Foundation
import Darwin
import Testing
@testable import AuxmoCore

struct ProcessOwnershipTests {
    private let chrome = RunningApplicationInfo(processID: 10, bundleID: "com.google.Chrome", name: "Google Chrome",
                                                bundleURL: URL(fileURLWithPath: "/Applications/Google Chrome.app"))

    @Test func nonAppKitHelperIsMergedByVerifiedParentGraph() {
        let helper = AudioProcessRecord(objectID: 101, processID: 12, bundleID: "com.google.Chrome.helper", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(applications: [chrome], records: [helper], executableURLs: [:],
                                            parentPIDs: [12: 11, 11: 10, 10: 1], processNames: [12: "Chrome Helper"])
        let playing = ApplicationCatalog.playingRows(from: rows)
        #expect(playing.count == 1)
        #expect(playing[0].label == "Google Chrome")
        #expect(playing[0].applicationURL == chrome.bundleURL)
        #expect(playing[0].group?.objectIDs == [101])
    }

    @Test func executablePathAndParentEvidenceMergeIntoOneHost() {
        let records = [AudioProcessRecord(objectID: 100, processID: 10, bundleID: "com.google.Chrome", isRunningOutput: false),
                       AudioProcessRecord(objectID: 101, processID: 12, bundleID: "com.google.Chrome.helper", isRunningOutput: true)]
        let rows = ApplicationCatalog.rows(applications: [chrome], records: records,
                                            executableURLs: [12: URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/Helper")],
                                            parentPIDs: [12: 10], processNames: [12: "Chrome Helper"])
        #expect(rows.count == 1)
        #expect(rows[0].group?.objectIDs == [100, 101])
    }

    @Test func webKitXPCIsMergedIntoHostBySharedLaunchdCoalition() {
        let magpie = RunningApplicationInfo(processID: 10, bundleID: "com.yetone.magpie", name: "magpie",
                                             bundleURL: URL(fileURLWithPath: "/Applications/magpie.app"))
        let helper = AudioProcessRecord(objectID: 101, processID: 20,
                                        bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(
            applications: [magpie], records: [helper], executableURLs: [:],
            parentPIDs: [20: 1], processNames: [20: "com.apple.WebKit.GPU"],
            coalitionIDs: [10: 1100, 20: 1100]
        )

        #expect(rows.count == 1)
        #expect(rows[0].label == "magpie")
        #expect(rows[0].group?.objectIDs == [101])
        #expect(rows[0].isRunningOutput)
    }

    @Test func launchdCoalitionOneNeverCreatesOwnership() {
        let helper = AudioProcessRecord(objectID: 101, processID: 20,
                                        bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(
            applications: [chrome], records: [helper], executableURLs: [:],
            parentPIDs: [20: 1], processNames: [20: "com.apple.WebKit.GPU"],
            coalitionIDs: [10: 1, 20: 1]
        )

        #expect(rows.count == 2)
        #expect(rows.first { $0.id == "bundle:com.google.Chrome" }?.group == nil)
        #expect(rows.first { $0.id == "unassigned:bundle:com.apple.WebKit.GPU" }?.group?.objectIDs == [101])
    }

    @Test func sharedCoalitionWithMultipleApplicationsRemainsAmbiguous() {
        let first = RunningApplicationInfo(processID: 10, bundleID: "test.first", name: "First",
                                            bundleURL: URL(fileURLWithPath: "/Applications/First.app"))
        let second = RunningApplicationInfo(processID: 11, bundleID: "test.second", name: "Second",
                                             bundleURL: URL(fileURLWithPath: "/Applications/Second.app"))
        let helper = AudioProcessRecord(objectID: 101, processID: 20,
                                        bundleID: "com.apple.WebKit.GPU", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(
            applications: [first, second], records: [helper], executableURLs: [:],
            parentPIDs: [20: 1], processNames: [20: "com.apple.WebKit.GPU"],
            coalitionIDs: [10: 1100, 11: 1100, 20: 1100]
        )

        #expect(rows.count == 3)
        #expect(rows.filter { $0.group != nil }.map(\.id) == ["unassigned:bundle:com.apple.WebKit.GPU"])
    }

    @Test func mixersAndTheirHelpersNeverBecomeAudioSources() {
        #expect(AudioProcessRoles.isMixer(bundleID: "com.colin0v0.auxmo.develop"))
        #expect(AudioProcessRoles.isMixer(bundleID: "com.colin0v0.auxmo.app"))
        let mixer = RunningApplicationInfo(processID: 20, bundleID: "com.finetuneapp.FineTune", name: "FineTune",
                                           bundleURL: URL(fileURLWithPath: "/Applications/FineTune.app"))
        let records = [AudioProcessRecord(objectID: 100, processID: 20, bundleID: "com.finetuneapp.FineTune", isRunningOutput: true),
                       AudioProcessRecord(objectID: 101, processID: 21, bundleID: "some.helper", isRunningOutput: true),
                       AudioProcessRecord(objectID: 102, processID: 22, bundleID: "com.colin0v0.auxmo.app", isRunningOutput: true)]
        let rows = ApplicationCatalog.rows(applications: [mixer, chrome], records: records, executableURLs: [:],
                                            parentPIDs: [21: 20], processNames: [21: "MixerHelper"])
        #expect(ApplicationCatalog.playingRows(from: rows).isEmpty)
        #expect(!rows.contains { $0.bundleID == mixer.bundleID })
    }

    @Test func systemSoundAndAudioDaemonsAreNotApps() {
        let records = [AudioProcessRecord(objectID: 100, processID: 20, bundleID: "systemsoundserverd", isRunningOutput: true),
                       AudioProcessRecord(objectID: 101, processID: 21, bundleID: "", isRunningOutput: true)]
        let rows = ApplicationCatalog.rows(applications: [chrome], records: records, executableURLs: [:],
                                            processNames: [20: "systemsoundserverd", 21: "coreaudiod"])
        #expect(ApplicationCatalog.playingRows(from: rows).isEmpty)
    }

    @Test func realAppleApplicationsAreNotBlanketFiltered() {
        let music = RunningApplicationInfo(processID: 20, bundleID: "com.apple.Music", name: "音乐", bundleURL: nil)
        let record = AudioProcessRecord(objectID: 100, processID: 20, bundleID: "com.apple.Music", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(applications: [music], records: [record], executableURLs: [:])
        #expect(ApplicationCatalog.playingRows(from: rows).first?.label == "音乐")
    }

    @Test func unknownSourceUsesAKernelNameNotAnOpaqueBundleID() {
        let record = AudioProcessRecord(objectID: 100, processID: 20, bundleID: "org.unknown.bundle", isRunningOutput: true)
        let rows = ApplicationCatalog.rows(applications: [], records: [record], executableURLs: [:], processNames: [20: "AudioPlayer"])
        #expect(rows.first?.label == "AudioPlayer")
        #expect(ApplicationCatalog.rows(applications: [], records: [record], executableURLs: [:]).isEmpty)
    }

    @Test func publicProcessInventoryReadsTheCurrentProcess() {
        let facts = ProcessInventory.capture(processIDs: [getpid()])
        #expect(facts.parentPIDs[getpid()] != nil)
        #expect(facts.executableURLs[getpid()] != nil)
        #expect(facts.names[getpid()]?.isEmpty == false)
        #expect(facts.coalitionIDs[getpid()] != nil)
    }
}
