import Testing
import ReTiCAPushCore
@testable import ReTiCAMsgrCore

// Which APNs environment the app registers its token for. APNs checks the token against the
// environment the signing grants, so the provisioning profile's `aps-environment` wins over the
// build configuration whenever the bundle carries one.
@Suite struct PushEnvironmentChoiceTests {
    /// A Release build run from Xcode is development-signed: its token is a sandbox token, and
    /// registering it as production made APNs reject every push (BadDeviceToken).
    @Test func aSandboxProfileWinsInAReleaseBuild() {
        #expect(AppFeature.pushEnvironment(profile: .sandbox, isDebugBuild: false) == .sandbox)
    }

    /// A Debug build signed with a distribution profile gets production tokens.
    @Test func aProductionProfileWinsInADebugBuild() {
        #expect(AppFeature.pushEnvironment(profile: .production, isDebugBuild: true) == .production)
    }

    /// No profile (App Store builds, the simulator): the build configuration decides.
    @Test func withoutAProfileTheBuildConfigurationDecides() {
        #expect(AppFeature.pushEnvironment(profile: nil, isDebugBuild: true) == .sandbox)
        #expect(AppFeature.pushEnvironment(profile: nil, isDebugBuild: false) == .production)
    }
}
