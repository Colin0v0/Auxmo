import CoreAudio
import Foundation
import Testing
@testable import Auxmo
@testable import AuxmoCore

@MainActor
struct StabilityRegressionTests {
    @Test func globalSafetyMuteReportsUncoveredPlayingAppThatHasPreexistingLatchedFailure() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        // 模拟应用启动接管失败且没有建立静音 tap，失败已锁存。
        fixture.audio.startError = AudioFailure("注入：Tap 创建失败")
        model.setApplicationGain(0.5, for: fixture.id)
        #expect(model.mixStates[fixture.id]?.failure != nil)
        #expect(model.sessions[fixture.id] == nil)

        // 开启全局安全静音：不能悄悄清除原有真实故障，但必须显式暴露未覆盖的播放应用。
        model.setGlobalSafetyMute(true)
        #expect(model.globalSafetyMuteEnabled)
        #expect(model.mixStates[fixture.id]?.failure != nil)
        #expect(model.globalSafetyMuteUncoveredApplicationIDs == [fixture.id])
        #expect(model.operationError?.contains("全局安全静音未覆盖") == true)
    }

    @Test func systemSleepPreservesPreexistingRealFailureAndBlocksUnmanagedCustomRouteResumeDuringSleep() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        let browserID = "bundle:test.browser"
        let browserGroup = AudioProcessGroup(id: browserID, bundleID: "test.browser", processIDs: [43], objectIDs: [43])
        let browserRow = ApplicationAudioRow(id: browserID, bundleID: "test.browser", name: "Chrome",
                                             applicationURL: nil, group: browserGroup, isRunningOutput: true)
        fixture.audio.additionalRows = [browserRow]
        model.refresh()

        #expect(model.startSimultaneousOutput(["speaker", "headphone"]))
        // Music 触发真实处理失败；Chrome 仅设置组内自定义路由（未手动调音量，managed == false）。
        fixture.audio.startError = AudioFailure("existing DSP failure")
        model.setApplicationGain(0.6, for: fixture.id)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        fixture.audio.startError = nil

        model.setApplicationAudioRoute(.custom(deviceUIDs: ["headphone"]), for: browserID)
        let browserSession = try #require(model.sessions[browserID] as? MemoryAudioSession)
        #expect(browserSession.isActive && browserSession.playbackUIDs == ["headphone"])
        #expect(model.mixStates[browserID]?.managed == false)

        // 进入睡眠：Music 的真实错误不能被 `.systemSleep` 覆盖；Chrome 暂停后在睡眠期间调用 refresh() 绝不能提前恢复。
        model.handleSystemWillSleep()
        #expect(model.isSystemSleeping)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        #expect(!browserSession.isActive && browserSession.isSuspendedForOutputChange)

        model.refresh()
        #expect(!browserSession.isActive)

        // 唤醒后：Music 原有真实故障依然保留（不被误清除）；Chrome 自动恢复独立路由。
        model.handleSystemDidWake()
        #expect(!model.isSystemSleeping)
        #expect(model.mixStates[fixture.id]?.failure == "existing DSP failure")
        #expect(browserSession.isActive && browserSession.playbackUIDs == ["headphone"])
    }

    @Test func delayedWakeConfirmationStillRecoversManagedAppsPausedForSleep() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setApplicationGain(0.4, for: fixture.id)
        let session = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(session.isActive)

        model.handleSystemWillSleep()
        #expect(model.mixStates[fixture.id]?.failureReason == .systemSleep)
        #expect(!session.isActive)

        // 唤醒首瞬间快照暂未收敛（confirmed == nil）。
        fixture.hardware.pendingSnapshot = true
        model.handleSystemDidWake()
        #expect(model.mixStates[fixture.id]?.failureReason == .systemSleep)

        // 稍后硬件快照收敛，应用必须自动从 `.systemSleep` 恢复而非永久卡死静音。
        fixture.hardware.pendingSnapshot = false
        model.refresh()
        #expect(model.mixStates[fixture.id]?.failure == nil)
        #expect(session.isActive)
    }

    @Test func simultaneousGroupMuteWritesToAllMembersEvenWhenFirstMemberReturnsPending() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        #expect(model.startSimultaneousOutput(["speaker", "headphone", "usb"]))
        fixture.hardware.deferMute = true
        model.setSimultaneousOutputMuted(true)

        // 首台返回 AudioDeviceMutePending 后仍必须继续对另外两台下发静音写入，不能停在第一台。
        let writtenIDs = Set(fixture.hardware.muteWrites.filter { $0.0 == true }.map(\.1))
        #expect(writtenIDs == Set([1, 2, 3]))
        #expect(model.operationError == nil)
    }

    @Test func appModelRebindsActiveSessionWhenSameUIDChangesDeviceHandle() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setApplicationGain(0.5, for: fixture.id)
        let session = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(session.output.id == 1)

        // 同 UID `speaker` 被 HAL 换号成 101。
        fixture.hardware.outputs[0] = AudioOutput(id: 101, uid: "speaker", name: "测试扬声器",
                                                  transport: kAudioDeviceTransportTypeBuiltIn)
        fixture.hardware.selected = 101
        fixture.hardware.systemSelected = 101
        model.refresh()

        #expect(session.output.id == 101)
        #expect(session.isActive)
    }

    @Test func openMeteringPanelDoesNotBlockLegitimateExternalOutputSwitch() throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let model = fixture.model

        model.setMeteringVisible(true, for: .popover)
        let meter = try #require(model.sessions[fixture.id] as? MemoryAudioSession)
        #expect(meter.mode == .metering && meter.isActive)

        // 用户外部切到耳机且进程迁移到耳机：只读电平会话不能被误判为本地发声而把输出抢回扬声器。
        fixture.hardware.selected = 2
        fixture.hardware.systemSelected = 2
        fixture.hardware.activePlayback = [2]
        model.refresh()

        #expect(model.outputRouting.confirmed?.output.uid == "headphone")
        #expect(!fixture.hardware.selections.contains(1))
    }

    @MainActor private final class Fixture {
        let hardware = RoutingTestHardware()
        let audio = SessionFixture()
        let suite = "Auxmo.StabilityRegression.\(UUID().uuidString)"
        let defaults: UserDefaults
        let model: AppModel
        var id: String { audio.row.id }

        init() throws {
            defaults = try #require(UserDefaults(suiteName: suite))
            model = AppModel(outputHardware: hardware.hardware, startsMonitoring: false,
                             applicationAudio: audio.environment,
                             appAudioRouteStore: AppAudioRouteStore(defaults: defaults),
                             appAudioEffectStore: AppAudioEffectStore(defaults: defaults))
        }

        func close() {
            #expect(model.shutdown())
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
