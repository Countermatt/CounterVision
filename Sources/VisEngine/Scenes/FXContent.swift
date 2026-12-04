import Foundation

/// Catalog of the visual-fx P0 content (for the operator UI, auto-pilot and tests).
public enum FXContent {
    public struct SceneFactory: Sendable {
        public let name: String
        public let make: @Sendable () -> any VisualScene
    }
    public struct EffectFactory: Sendable {
        public let name: String
        public let make: @Sendable () -> any PostEffect
    }

    public static let sceneFactories: [SceneFactory] = [
        SceneFactory(name: "Sacred Geometry") { SacredGeometryScene() },
        SceneFactory(name: "Kaleido Fractal") { KaleidoFractalScene() },
        SceneFactory(name: "Glitch") { GlitchScene() },
        SceneFactory(name: "Geometric Tunnel") { GeometricTunnelScene() },
        SceneFactory(name: "Sacred Logo") { SacredLogoScene() },
        SceneFactory(name: "Idle") { IdleScene() },
    ]

    public static let effectFactories: [EffectFactory] = [
        EffectFactory(name: "Chroma Split") { ChromaSplitEffect() },
        EffectFactory(name: "Slice Shift") { SliceShiftEffect() },
        EffectFactory(name: "VHS") { VHSEffect() },
        EffectFactory(name: "Kaleido Mirror") { KaleidoMirrorEffect() },
        EffectFactory(name: "Invert on Kick") { InvertOnKickEffect() },
        EffectFactory(name: "Feedback Zoom") { FeedbackZoomEffect() },
        EffectFactory(name: "Code Rain") { CodeRainEffect() },
        EffectFactory(name: FaceOnKickEffect.effectName) { FaceOnKickEffect() },
        EffectFactory(name: BouncingFaceEffect.effectName) { BouncingFaceEffect(source: nil) },
    ]

    /// The post chain as the app builds it: like `effectFactories`, but Face on Kick gets the operator's photo
    /// folder (nil = no folder: that effect is a passthrough) and Bouncing Face shows Face on Kick's photos (one set in
    /// memory; Face on Kick comes first in the chain, so its photos are loaded before Bouncing Face is prepared).
    public static func makeEffects(facePhotoFolder: URL?) -> [any PostEffect] {
        let face = FaceOnKickEffect(folder: facePhotoFolder)
        return effectFactories.map { f in
            switch f.name {
            case FaceOnKickEffect.effectName: face
            case BouncingFaceEffect.effectName: BouncingFaceEffect(source: face)
            default: f.make()
            }
        }
    }
}
