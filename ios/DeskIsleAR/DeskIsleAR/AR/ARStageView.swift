import SwiftUI
import RealityKit
import ARKit

/// SwiftUI 与 ARView 的桥。视图本身不做任何业务，全部交给 ARStageController。
struct ARStageView: UIViewRepresentable {
    @ObservedObject var controller: ARStageController

    func makeUIView(context: Context) -> ARView {
        controller.makeARView()
    }

    func updateUIView(_ uiView: ARView, context: Context) {}

    static func dismantleUIView(_ uiView: ARView, coordinator: ()) {
        uiView.session.pause()
    }
}