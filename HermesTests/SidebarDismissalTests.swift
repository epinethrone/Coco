import Foundation
import Testing
@testable import Hermes

@Suite("Sidebar direct manipulation")
struct SidebarDismissalTests {
    @Test("Cumulative translations do not accumulate on repeated callbacks")
    func repeatedSamples() {
        let drag = SidebarDismissal(width: 326, start: 326)
        for _ in 0..<20 {
            #expect(drag.displacement(translation: -25) == 301,
                    "A stationary finger must not move the window")
        }
        #expect(drag.displacement(translation: -26) == 300)
    }

    @Test("A single pan tracks both directions, even after reaching the closed boundary")
    func reversibleDrag() {
        let drag = SidebarDismissal(width: 326, start: 326)
        let translations: [CGFloat] = [-10, -70, -160, -100, -326, -250, -90, 0]
        let expected: [CGFloat] = [316, 256, 166, 226, 0, 76, 236, 326]
        for (translation, offset) in zip(translations, expected) {
            #expect(drag.displacement(translation: translation) == offset,
                    "Window must track cumulative translation \(translation), not a newly captured origin")
        }
    }

    @Test("Dragging past the commitment threshold does not commit before release")
    func reverseBeforeRelease() {
        let drag = SidebarDismissal(width: 326, start: 326)
        #expect(drag.displacement(translation: -250) == 76)
        #expect(drag.displacement(translation: -10) == 316)
        #expect(!drag.shouldClose(translation: -10, velocity: 0))
    }

    @Test("Horizontal admission is symmetric; vertical and ambiguous movement are declined")
    func intent() {
        #expect(SidebarDismissal.isHorizontal(x: -100, y: 10))
        #expect(SidebarDismissal.isHorizontal(x: 100, y: 10))
        #expect(!SidebarDismissal.isHorizontal(x: -10, y: 100))
        #expect(!SidebarDismissal.isHorizontal(x: 30, y: 30))
        #expect(!SidebarDismissal.isHorizontal(x: 0, y: 0))
        #expect(!SidebarDismissal.isHorizontal(x: .nan, y: 1))
    }

    @Test("Release preserves the original 70-point threshold and respects velocity")
    func release() {
        let drag = SidebarDismissal(width: 326, start: 326)
        #expect(!drag.shouldClose(translation: -69, velocity: 0))
        #expect(!drag.shouldClose(translation: -70, velocity: 0))
        #expect(drag.shouldClose(translation: -71, velocity: 0))
        #expect(drag.shouldClose(translation: -35, velocity: -500))
        #expect(!drag.shouldClose(translation: -100, velocity: 500))
        #expect(!drag.shouldClose(translation: -10, velocity: .infinity))
    }

    @Test("Progress is bounded, and an interior starting position is not rebased")
    func bounds() {
        let drag = SidebarDismissal(width: 326, start: 200)
        #expect(drag.displacement(translation: 0) == 200)
        #expect(drag.displacement(translation: -40) == 160)
        #expect(drag.displacement(translation: 40) == 240)
        #expect(drag.displacement(translation: -500) == 0)
        #expect(drag.displacement(translation: 500) == 326)
        #expect(drag.displacement(translation: .nan) == 200)
    }
}
