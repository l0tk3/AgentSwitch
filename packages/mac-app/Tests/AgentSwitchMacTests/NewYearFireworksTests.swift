import AppKit
import QuartzCore
import XCTest
@testable import AgentSwitchMac

@MainActor
final class NewYearFireworksTests: XCTestCase {
    func testEmitterLayersBuildThreeLevelParticlesAndRespectRenderModes() {
        let view = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        view.layoutSubtreeIfNeeded()

        for classic in [true, false] {
            for dark in [true, false] {
                view.configure(classic: classic, dark: dark, backdropSoft: true, reduceMotion: false, onScreen: true)
                view.applyMotionState(true)

                XCTAssertEqual(view.emitterLayers.count, 4)
                XCTAssertTrue(view.staticLayer.isHidden)

                for em in view.emitterLayers {
                    XCTAssertFalse(em.isHidden)
                    XCTAssertEqual(em.birthRate, 1.0)
                    XCTAssertEqual(em.speed, 1.0)
                    XCTAssertEqual(em.emitterShape, .rectangle)
                    XCTAssertEqual(em.renderMode, (dark && classic) ? .additive : .unordered)

                    let rocket = try? XCTUnwrap(em.emitterCells?.first)
                    XCTAssertEqual(rocket?.name, "rocket")
                    XCTAssertEqual(rocket?.lifetimeRange, 0.0)
                    XCTAssertNotNil(rocket?.contents)
                    XCTAssertEqual(rocket?.emissionLongitude ?? 0, .pi / 2.0, accuracy: 0.001)
                    XCTAssertLessThan(rocket?.yAcceleration ?? 0, 0)

                    let burst = rocket?.emitterCells?.first(where: { $0.name == "burst" })
                    XCTAssertNotNil(burst)
                    XCTAssertLessThan(burst?.yAcceleration ?? 0, 0)
                    XCTAssertGreaterThan(burst?.velocityRange ?? 0, 0)

                    let sparkTrail = burst?.emitterCells?.first(where: { $0.name == "sparkTrail" })
                    XCTAssertNotNil(sparkTrail)
                    XCTAssertNotNil(sparkTrail?.contents)

                    let hasFlash = rocket?.emitterCells?.contains(where: { $0.name == "flash" }) ?? false
                    XCTAssertEqual(hasFlash, classic)
                }
            }
        }
    }

    func testSlimAndTallCorridorsStayClearOfTitleAndLeftTimestamps() {
        let slim = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 46))
        slim.layoutSubtreeIfNeeded()
        slim.configure(classic: true, dark: true, backdropSoft: false, reduceMotion: false, onScreen: true)
        slim.applyMotionState(true)

        for (idx, em) in slim.emitterLayers.enumerated() {
            let minX = em.emitterPosition.x - em.emitterSize.width * 0.5
            let maxX = em.emitterPosition.x + em.emitterSize.width * 0.5
            if idx % 2 == 0 {
                XCTAssertGreaterThanOrEqual(minX, 1200 * 0.17)
                XCTAssertLessThanOrEqual(maxX, 1200 * 0.34)
            } else {
                XCTAssertGreaterThanOrEqual(minX, 1200 * 0.66)
                XCTAssertLessThanOrEqual(maxX, 1200 * 0.81)
            }
        }

        let tall = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        tall.layoutSubtreeIfNeeded()
        tall.configure(classic: true, dark: true, backdropSoft: true, reduceMotion: false, onScreen: true)
        tall.applyMotionState(true)

        for em in tall.emitterLayers {
            let minX = em.emitterPosition.x - em.emitterSize.width * 0.5
            XCTAssertGreaterThanOrEqual(minX, 880 * 0.49)
        }
    }

    func testPauseAndZeroSizeCollapseRecoverInBothAnimatedAndStaticModes() {
        let view = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        view.layoutSubtreeIfNeeded()
        view.configure(classic: true, dark: true, backdropSoft: true, reduceMotion: false, onScreen: true)
        view.applyMotionState(true)

        // Pause zeroes birthRate & speed immediately and shows static fallback.
        view.applyMotionState(false)
        for em in view.emitterLayers {
            XCTAssertEqual(em.birthRate, 0.0)
            XCTAssertEqual(em.speed, 0.0)
            XCTAssertTrue(em.isHidden)
        }
        XCTAssertFalse(view.staticLayer.isHidden)
        XCTAssertNotNil(view.staticLayer.contents)

        // Static mode: 880x176 -> 0x0 -> 880x176 restores static bitmap cleanly (#7758 fix).
        view.frame = NSRect(x: 0, y: 0, width: 0, height: 0)
        view.layoutSubtreeIfNeeded()
        XCTAssertNil(view.staticLayer.contents)

        view.frame = NSRect(x: 0, y: 0, width: 880, height: 176)
        view.layoutSubtreeIfNeeded()
        XCTAssertNotNil(view.staticLayer.contents)

        // Animated mode: 880x176 -> 0x0 -> 880x176 stops and resumes cleanly.
        view.applyMotionState(true)
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 1.0 && $0.speed == 1.0 && !$0.isHidden })

        view.frame = NSRect(x: 0, y: 0, width: 0, height: 0)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 0.0 && $0.speed == 0.0 && $0.isHidden })

        view.frame = NSRect(x: 0, y: 0, width: 880, height: 176)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 1.0 && $0.speed == 1.0 && !$0.isHidden })
    }
}
