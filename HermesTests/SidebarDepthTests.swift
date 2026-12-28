import Testing
@testable import Hermes

/// The displaced conversation washes toward the adaptive canvas in step with
/// the slide, and returns to its original contrast when the sidebar closes.
@Suite("Sidebar depth")
struct SidebarDepthTests {
    @Test("A closed sidebar leaves the conversation at full contrast")
    func closedIsClear() {
        #expect(SidebarDepth.contrastWash(progress: 0, increasedContrast: false) == 0)
    }

    @Test("The wash follows the slide: linear, never decreasing as the sidebar opens")
    func followsTheFinger() {
        var last = -1.0
        for step in 0...20 {
            let value = SidebarDepth.contrastWash(progress: Double(step) / 20, increasedContrast: false)
            #expect(value >= last)
            last = value
        }
        let half = SidebarDepth.contrastWash(progress: 0.5, increasedContrast: false)
        let full = SidebarDepth.contrastWash(progress: 1, increasedContrast: false)
        #expect(abs(half - full / 2) < 1e-12)
    }

    @Test("Fully open washes almost halfway toward the canvas")
    func fullyOpen() {
        #expect(SidebarDepth.contrastWash(progress: 1, increasedContrast: false) == 0.48)
    }

    @Test("A rubber-banded or broken progress never over-washes or flashes")
    func clamps() {
        #expect(SidebarDepth.contrastWash(progress: -0.4, increasedContrast: false) == 0)
        #expect(SidebarDepth.contrastWash(progress: 1.7, increasedContrast: false) == 0.48)
        #expect(SidebarDepth.contrastWash(progress: .nan, increasedContrast: false) == 0)
        #expect(SidebarDepth.contrastWash(progress: .infinity, increasedContrast: false) == 0)
    }

    @Test("Increase Contrast halves the wash so text stays readable")
    func increasedContrast() {
        let normal = SidebarDepth.contrastWash(progress: 1, increasedContrast: false)
        let raised = SidebarDepth.contrastWash(progress: 1, increasedContrast: true)
        #expect(abs(raised - normal / 2) < 1e-12)
    }
}
