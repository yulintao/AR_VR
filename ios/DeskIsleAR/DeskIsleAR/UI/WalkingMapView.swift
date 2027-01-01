import MapKit
import SwiftUI

/// 行走地图：用「定位路线 + 今日步数」决定角色在地图上的行走路线。
///
/// - 定位路线只保存在本机内存，不上传、不落盘；
/// - 角色沿路线前进的距离 = 步数 × 步幅（步幅优先用健康数据里的 距离/步数 推算）；
/// - 步数走完整条路线后，角色沿同一条路线环形继续走，并记录圈数；
/// - 每 1000 步在地图上留下一个里程碑标记。
struct WalkingMapView: View {
    @ObservedObject var stage: ARStageController
    /// 路线记录器由舞台持有，关闭地图页后路线与记录状态不丢失。
    @ObservedObject var tracker: WalkingRouteTracker
    @Environment(\.dismiss) private var dismiss
    @State private var camera: MapCameraPosition = .automatic
    @State private var didFitRoute = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                mapLayer
                panel
            }
            .overlay(alignment: .topTrailing) { recenterButton }
            .navigationTitle(L10n.tr("walkmap.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L10n.tr("walkmap.done")) { dismiss() }
                        .accessibilityIdentifier("walkmap.done")
                }
            }
        }
        .onAppear { handleAppear() }
        .onChange(of: tracker.route.count) { _, _ in fitCameraIfNeeded() }
        .task { await runLiveStepRefresh() }
    }

    // MARK: - 数据

    private var isScreenshot: Bool { stage.isScreenshotTestMode }

    /// 截图测试固定注入演示步数，避免模拟器没有健康数据时角色一直停在起点。
    private var steps: Int {
        if isScreenshot { return WalkingRoutePlanner.demoSteps }
        return stage.isHealthSyncEnabled ? stage.healthSnapshot.steps : 0
    }

    private var stride: Double {
        WalkingRoutePlanner.strideMeters(
            steps: steps,
            distanceMeters: isScreenshot ? 0 : stage.healthSnapshot.distanceMeters)
    }

    private var plan: CharacterWalkPlan? {
        WalkingRoutePlanner.plan(route: tracker.route, steps: steps, strideMeters: stride)
    }

    // MARK: - 地图

    private var mapLayer: some View {
        Map(position: $camera, interactionModes: [.pan, .zoom]) {
            if tracker.route.count >= 2 {
                MapPolyline(coordinates: tracker.route.map(\.clCoordinate))
                    .stroke(Color.white.opacity(0.92),
                            style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            if let plan {
                if plan.walkedPath.count >= 2 {
                    MapPolyline(coordinates: plan.walkedPath.map(\.clCoordinate))
                        .stroke(YinYueProfile.silver,
                                style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                }
                ForEach(plan.stepMarkers) { marker in
                    Annotation("", coordinate: marker.coordinate.clCoordinate, anchor: .bottom) {
                        stepMarkerBadge(marker.steps)
                    }
                }
                Annotation("", coordinate: plan.coordinate.clCoordinate, anchor: .center) {
                    characterPin(heading: plan.headingDegrees)
                }
            }
            if let start = tracker.route.first {
                Annotation("", coordinate: start.clCoordinate, anchor: .center) {
                    endpointBadge(L10n.tr("walkmap.startPoint"), color: .green)
                }
            }
            if tracker.route.count >= 2, let end = tracker.route.last {
                Annotation("", coordinate: end.clCoordinate, anchor: .center) {
                    endpointBadge(L10n.tr("walkmap.endPoint"), color: .red)
                }
            }
        }
        .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
        .accessibilityIdentifier("walkmap.map")
    }

    private var recenterButton: some View {
        Button {
            fitCamera(force: true)
        } label: {
            Image(systemName: "scope")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .disabled(tracker.route.count < 2)
        .opacity(tracker.route.count < 2 ? 0.4 : 1)
        .accessibilityLabel(L10n.tr("walkmap.recenter"))
        .accessibilityIdentifier("walkmap.recenter")
        .padding(.trailing, 16)
        .padding(.top, 12)
    }

    private func characterPin(heading: Double) -> some View {
        VStack(spacing: 1) {
            ZStack {
                Circle()
                    .fill(Color.black.opacity(0.84))
                    .frame(width: 40, height: 40)
                Circle()
                    .stroke(YinYueProfile.silver, lineWidth: 2.5)
                    .frame(width: 40, height: 40)
                Text("月")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
            }
            Image(systemName: "location.north.fill")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(YinYueProfile.silver)
                .rotationEffect(.degrees(heading))
                .shadow(color: .black.opacity(0.6), radius: 1)
        }
    }

    private func stepMarkerBadge(_ steps: Int) -> some View {
        Text(String(format: L10n.tr("walkmap.markerSteps"), steps))
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.black)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(YinYueProfile.silver, in: Capsule())
    }

    private func endpointBadge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(color.opacity(0.9), in: Capsule())
    }

    // MARK: - 底部面板

    private var panel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let plan {
                HStack(alignment: .top, spacing: 8) {
                    metric(L10n.tr("walkmap.metricSteps"),
                           "\(steps)", id: "walkmap.steps")
                    metric(L10n.tr("walkmap.metricWalked"),
                           String(format: "%.0f m", plan.traveledMeters), id: "walkmap.distance")
                    metric(L10n.tr("walkmap.metricRoute"),
                           String(format: "%.0f m", plan.routeLengthMeters), id: "walkmap.route")
                    metric(L10n.tr("walkmap.metricProgress"),
                           "\(Int((plan.progress * 100).rounded()))%", id: "walkmap.progress")
                }
                Text(statusLine(for: plan))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("walkmap.status")
            } else {
                Text(L10n.tr("walkmap.empty"))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("walkmap.empty")
            }

            Text(L10n.tr(tracker.statusKey))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("walkmap.trackStatus")

            if isScreenshot {
                Text(debugLine)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("walkmap.debug")
            }

            HStack(spacing: 8) {
                Button {
                    if tracker.isTracking {
                        tracker.stopTracking()
                    } else {
                        tracker.startTracking()
                    }
                } label: {
                    Label(tracker.isTracking ? L10n.tr("walkmap.stop") : L10n.tr("walkmap.start"),
                          systemImage: tracker.isTracking ? "stop.circle.fill" : "location.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(tracker.isTracking ? Color.red.opacity(0.85) : Color.accentColor,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("walkmap.track")

                Button {
                    tracker.clearRoute()
                    didFitRoute = false
                    camera = .automatic
                } label: {
                    Label(L10n.tr("walkmap.clear"), systemImage: "trash")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(tracker.route.isEmpty)
                .opacity(tracker.route.isEmpty ? 0.45 : 1)
                .accessibilityIdentifier("walkmap.clear")

                Button {
                    Task { await refreshSteps() }
                } label: {
                    Label(L10n.tr("walkmap.refresh"), systemImage: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(Color.primary.opacity(0.08),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isScreenshot || !stage.isHealthSyncEnabled)
                .opacity(isScreenshot || !stage.isHealthSyncEnabled ? 0.45 : 1)
                .accessibilityIdentifier("walkmap.refresh")
            }

            Text(L10n.tr(tracker.usingDemoRoute ? "walkmap.demo" : "walkmap.privacy"))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("walkmap.privacy")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.08), lineWidth: 0.5)
        )
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
    }

    private func metric(_ title: String, _ value: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .accessibilityIdentifier(id)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statusLine(for plan: CharacterWalkPlan) -> String {
        let hasSteps = isScreenshot || (stage.isHealthSyncEnabled && stage.healthSnapshot.hasData)
        if !hasSteps, steps == 0 {
            return L10n.tr("walkmap.status.waitingSteps")
        }
        if plan.completedRoute {
            return String(format: L10n.tr("walkmap.status.lap"), plan.lapCount, plan.remainingSteps)
        }
        return String(format: L10n.tr("walkmap.status.walking"), plan.remainingSteps)
    }

    private var debugLine: String {
        guard let plan else {
            return "walk steps=\(steps) route=0 plan=none"
        }
        return String(format: "walk steps=%d stride=%.2f dist=%.0f route=%.0f progress=%.2f lap=%d markers=%d",
                      steps, stride, plan.traveledMeters, plan.routeLengthMeters,
                      plan.progress, plan.lapCount, plan.stepMarkers.count)
    }

    // MARK: - 行为

    private func handleAppear() {
        if isScreenshot, tracker.route.isEmpty {
            tracker.startTracking()
        }
        fitCameraIfNeeded()
    }

    /// 地图页停留期间定时刷新健康步数，让角色随步数增加沿定位路线前进；
    /// 离开地图页时 `.task` 自动取消。截图测试与未开启健康同步时不轮询。
    @MainActor
    private func runLiveStepRefresh() async {
        guard !isScreenshot, stage.isHealthSyncEnabled else { return }
        await stage.refreshHealthData(applyEvents: false)
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(20))
            } catch {
                break
            }
            if Task.isCancelled { break }
            await stage.refreshHealthData(applyEvents: false)
        }
    }

    private func refreshSteps() async {
        guard stage.isHealthSyncEnabled else { return }
        await stage.refreshHealthData(applyEvents: false)
    }

    private func fitCameraIfNeeded() {
        guard !didFitRoute else { return }
        fitCamera(force: false)
    }

    private func fitCamera(force: Bool) {
        guard tracker.route.count >= 2 else { return }
        if !force, didFitRoute { return }
        didFitRoute = true
        let latitudes = tracker.route.map(\.latitude)
        let longitudes = tracker.route.map(\.longitude)
        guard let minLat = latitudes.min(), let maxLat = latitudes.max(),
              let minLon = longitudes.min(), let maxLon = longitudes.max() else { return }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2,
                                            longitude: (minLon + maxLon) / 2)
        let span = MKCoordinateSpan(latitudeDelta: max((maxLat - minLat) * 1.6, 0.004),
                                    longitudeDelta: max((maxLon - minLon) * 1.6, 0.004))
        withAnimation(.easeInOut(duration: 0.35)) {
            camera = .region(MKCoordinateRegion(center: center, span: span))
        }
    }
}
