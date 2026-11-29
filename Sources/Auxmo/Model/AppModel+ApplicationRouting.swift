import Foundation
import AuxmoCore

/// 约束用户的路由选择；会话创建/释放仍只能回到 AppModel 的协调入口。
extension AppModel {
    /// 非多设备模式下，AuxmoAudioEngine 直接把单个应用路由到任意在线物理输出，不再依赖系统聚合设备。
    var isIndependentApplicationRoutingMode: Bool {
        !outputRouting.isSimultaneous && outputRouting.confirmed?.output.isAggregate == false
    }

    /// 路由入口在两类稳定场景出现：已确认的多设备组（>1 成员），或普通模式下存在两台及以上在线物理输出。
    var applicationAudioRoutingEnabled: Bool {
        guard applicationRouteConfigurationAvailable, audioCaptureAccess.allowsApplicationAudio,
              outputRouting.phase != .failed,
              !outputRouting.phase.isBusy,
              let context = applicationRouteContext else { return false }
        return Set(context.configuredUIDs.filter { !$0.isEmpty }).count > 1
    }

    /// 菜单只展示当前真实可播放的物理目标；暂时离线的 UID 会保留在持久化意图里等待重连恢复。
    var availableApplicationRouteOutputs: [AudioOutput] {
        applicationRouteContext?.activeOutputs ?? []
    }

    func hasStableApplicationRouteIdentity(_ applicationID: String) -> Bool {
        applicationRouteStorageKey(for: applicationID) != nil
    }

    func applicationAudioRoute(for applicationID: String) -> AppAudioRoute? {
        guard applicationRouteConfigurationAvailable else { return nil }
        guard let key = applicationRouteStorageKey(for: applicationID) else { return .allOutputs }
        return appAudioRoutes[key] ?? .allOutputs
    }

    func effectiveApplicationAudioRoute(for applicationID: String) -> EffectiveAppAudioRoute {
        guard let resolved = resolvedApplicationAudioRoute(for: applicationID) else { return .configurationUnavailable }
        return resolved.effective
    }

    /// 等待意图不等于已成功暂停；只有静音会话确实停止重放且没有清理失败时才显示暂停。
    func applicationRoutePlaybackPaused(for applicationID: String) -> Bool {
        effectiveApplicationAudioRoute(for: applicationID).isWaitingForDevices
            && mixStates[applicationID]?.failure == nil
            && cleanupErrors[applicationID] == nil
            && sessions[applicationID]?.isSuspendedForOutputChange == true
            && sessions[applicationID]?.isActive == false
    }

    func applicationRouteUnavailableDeviceUIDs(for applicationID: String) -> Set<String> {
        resolvedApplicationAudioRoute(for: applicationID)?.unavailableDeviceUIDs ?? []
    }

    func resolvedApplicationAudioRoute(for applicationID: String) -> ResolvedAppAudioRoute? {
        guard let stored = applicationAudioRoute(for: applicationID) else { return nil }
        // 组合切换、失败或目标离线时仍保留自定义意图；没有在线目标就进入等待，绝不用默认扬声器替代。
        let context = applicationRouteContext
        return AppAudioRouteResolver.resolve(
            stored: stored,
            configuredDeviceUIDs: context?.configuredUIDs ?? [],
            activeDeviceUIDs: context?.activeOutputs.map(\.uid) ?? []
        )
    }

    /// 设置自定义路由会实际通过 AuxmoAudioEngine 重连该应用的 Sink 边，而不是只改界面勾选。
    func setApplicationAudioRoute(_ route: AppAudioRoute, for applicationID: String) {
        guard applicationRouteConfigurationAvailable else { return }
        guard refreshAudioCaptureAccess() else { return }
        guard let key = applicationRouteStorageKey(for: applicationID) else {
            operationError = "该应用没有稳定身份，不能设置持久应用路由"
            return
        }
        if case .custom(let deviceUIDs) = route {
            guard applicationAudioRoutingEnabled, let context = applicationRouteContext else {
                operationError = "至少需要两台可用输出设备才能自定义应用路由"
                return
            }
            guard !deviceUIDs.isEmpty else {
                operationError = "至少选择一台输出设备"
                return
            }
            guard let current = applicationAudioRoute(for: applicationID) else { return }
            let allowed = Set(context.configuredUIDs).union(current.customDeviceUIDs)
            guard deviceUIDs.isSubset(of: allowed) else {
                operationError = outputRouting.isSimultaneous
                    ? "应用路由目标必须来自当前多设备输出组"
                    : "应用路由目标必须是当前可用的物理输出设备"
                return
            }
        }
        // 恢复默认（全部输出/跟随系统输出）是明确解除限制的操作；即使目标离线，也允许取消自定义路由。

        var nextRoutes = appAudioRoutes
        if route == .allOutputs {
            nextRoutes.removeValue(forKey: key)
        } else {
            nextRoutes[key] = route
        }
        guard routes.save(nextRoutes) else { return }
        if let app = applications.first(where: { $0.id == applicationID }) {
            reconcile(app)
        }
    }

    /// 复选框只操作当前可播放物理目标；普通模式下从默认态点击某设备直接一步路由至该设备。
    func toggleApplicationAudioRouteDevice(_ deviceUID: String, for applicationID: String) {
        guard refreshAudioCaptureAccess() else { return }
        guard applicationAudioRoutingEnabled, let context = applicationRouteContext else {
            operationError = "至少需要两台可用输出设备才能自定义应用路由"
            return
        }
        guard context.activeOutputs.contains(where: { $0.uid == deviceUID }) else {
            operationError = outputRouting.isSimultaneous
                ? "应用路由目标必须来自当前多设备输出组"
                : "应用路由目标必须是当前可用的物理输出设备"
            return
        }

        guard let current = applicationAudioRoute(for: applicationID) else { return }
        if !current.isCustom, !outputRouting.isSimultaneous {
            setApplicationAudioRoute(.custom(deviceUIDs: [deviceUID]), for: applicationID)
            return
        }
        var selected = current.isCustom
            ? current.customDeviceUIDs
            : Set(context.activeOutputs.map(\.uid))
        if selected.contains(deviceUID) {
            // 最后一个输出不允许从应用路由中移除；这是无效操作，不产生顶部错误提示。
            guard selected.count > 1 else { return }
            selected.remove(deviceUID)
        } else {
            selected.insert(deviceUID)
        }
        setApplicationAudioRoute(.custom(deviceUIDs: selected), for: applicationID)
    }

    func resetApplicationAudioRoute(for applicationID: String) {
        setApplicationAudioRoute(.allOutputs, for: applicationID)
    }

    var applicationRouteContext: (configuredUIDs: [String], activeOutputs: [AudioOutput])? {
        guard applicationRouteConfigurationAvailable, audio != nil, outputRouting.phase != .failed,
              !outputRouting.phase.isBusy,
              let confirmed = outputRouting.confirmed else { return nil }
        if outputRouting.isSimultaneous, confirmed.intent.isSimultaneous {
            let configured = outputRouting.configured?.memberUIDs ?? confirmed.intent.memberUIDs
            let unavailable = Set(outputRouting.unavailableMemberUIDs)
            let active = (confirmed.aggregate?.outputs ?? [confirmed.output]).filter { !unavailable.contains($0.uid) }
            return (configured.filter { !$0.isEmpty }, active)
        }
        guard !confirmed.output.isAggregate else { return nil }
        let active = alivePhysicalOutputs
        guard !active.isEmpty else { return nil }
        return (active.map(\.uid), active)
    }

    func applicationRouteStorageKey(for applicationID: String) -> String? {
        let app = applications.first { $0.id == applicationID }
            ?? playingApplications.first { $0.id == applicationID }
        guard let app, !app.bundleID.isEmpty else { return nil }
        return "bundle:\(app.bundleID)"
    }

    /// 读取失败不覆盖已有真实错误；只有已知的失效/未知属性观察错误可获恢复资格。
}
