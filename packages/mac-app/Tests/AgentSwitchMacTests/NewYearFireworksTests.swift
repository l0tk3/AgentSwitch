import AgentSwitchMacCore
import AppKit
import QuartzCore
import SwiftUI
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
        var clock: CFTimeInterval = NewYearFireworksClock.processStart + 5.0
        let view = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        view.nowProvider = { clock }
        view.layoutSubtreeIfNeeded()
        view.configure(classic: true, dark: true, backdropSoft: true, reduceMotion: false, onScreen: true)

        // Pausing BEFORE first animated start must NOT freeze `timeOffset = 0` as paused.
        view.applyMotionState(false)
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 0.0 && $0.speed == 0.0 && $0.isHidden && $0.emitterCells == nil })

        clock += 2.0
        view.applyMotionState(true)
        for em in view.emitterLayers {
            let prewarm = clock - em.beginTime
            XCTAssertGreaterThanOrEqual(prewarm, 2.0 - 0.001)
            XCTAssertLessThan(prewarm, 8.0 + 0.001)
        }

        // Pause zeroes birthRate & speed immediately and shows static fallback.
        clock += 1.5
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

        // Animated mode: 880x176 -> 0x0 -> 880x176 stops and resumes preserving exact QA1673 local clock.
        clock += 3.0
        view.applyMotionState(true)
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 1.0 && $0.speed == 1.0 && !$0.isHidden })

        clock += 2.0
        let localBeforeCollapse = view.emitterLayers.map { $0.convertTime(clock, from: nil) }
        view.frame = NSRect(x: 0, y: 0, width: 0, height: 0)
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(view.emitterLayers.allSatisfy { $0.birthRate == 0.0 && $0.speed == 0.0 && $0.isHidden })

        clock += 5.0
        view.frame = NSRect(x: 0, y: 0, width: 880, height: 176)
        view.layoutSubtreeIfNeeded()
        for (idx, em) in view.emitterLayers.enumerated() {
            XCTAssertEqual(em.birthRate, 1.0)
            XCTAssertEqual(em.speed, 1.0)
            XCTAssertFalse(em.isHidden)
            XCTAssertEqual(em.convertTime(clock, from: nil), localBeforeCollapse[idx], accuracy: 0.0001)
        }
    }

    func testQA1673PauseAndResumePreserveLocalClockAcrossWindowSwitches() {
        var clock: CFTimeInterval = NewYearFireworksClock.processStart + 10.0
        let view = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        view.nowProvider = { clock }
        view.layoutSubtreeIfNeeded()
        view.configure(classic: true, dark: true, backdropSoft: true, reduceMotion: false, onScreen: true)
        view.applyMotionState(true)

        let initialBeginTimes = view.emitterLayers.map(\.beginTime)
        let initialSeeds = view.emitterLayers.map(\.seed)

        // Run for 3.5s, then simulate switching away from window.
        clock += 3.5
        let expectedLocalAtPause = view.emitterLayers.map { $0.convertTime(clock, from: nil) }
        view.applyMotionState(false)

        for (idx, em) in view.emitterLayers.enumerated() {
            XCTAssertEqual(em.speed, 0.0)
            XCTAssertEqual(em.birthRate, 0.0)
            XCTAssertTrue(em.isHidden)
            XCTAssertEqual(em.timeOffset, expectedLocalAtPause[idx], accuracy: 0.0001)
        }

        // Redundant pause while away must NOT overwrite frozen `timeOffset`.
        clock += 4.0
        view.applyMotionState(false)
        for (idx, em) in view.emitterLayers.enumerated() {
            XCTAssertEqual(em.timeOffset, expectedLocalAtPause[idx], accuracy: 0.0001)
        }

        // Switch back 10s total after first pause: local time resumes seamlessly where paused.
        clock += 6.0
        view.applyMotionState(true)
        for (idx, em) in view.emitterLayers.enumerated() {
            XCTAssertEqual(em.speed, 1.0)
            XCTAssertEqual(em.birthRate, 1.0)
            XCTAssertEqual(em.timeOffset, 0.0)
            XCTAssertFalse(em.isHidden)
            XCTAssertEqual(em.seed, initialSeeds[idx])
            XCTAssertEqual(em.beginTime, initialBeginTimes[idx] + 10.0, accuracy: 0.0001)
            XCTAssertEqual(em.convertTime(clock, from: nil), expectedLocalAtPause[idx], accuracy: 0.0001)
        }

        // Second pause/resume cycle continues advancing cleanly.
        clock += 2.2
        let expectedLocalSecondPause = view.emitterLayers.map { $0.convertTime(clock, from: nil) }
        view.applyMotionState(false)
        clock += 7.5
        view.applyMotionState(true)
        for (idx, em) in view.emitterLayers.enumerated() {
            XCTAssertEqual(em.convertTime(clock, from: nil), expectedLocalSecondPause[idx], accuracy: 0.0001)
            XCTAssertEqual(em.beginTime, initialBeginTimes[idx] + 17.5, accuracy: 0.0001)
            XCTAssertEqual(em.seed, initialSeeds[idx])
        }
    }

    func testWidthOnlyResizePreservesRunningEmittersWithoutRestarting() {
        var clock: CFTimeInterval = NewYearFireworksClock.processStart + 20.0
        let view = NewYearFireworksNSView(frame: NSRect(x: 0, y: 0, width: 880, height: 176))
        view.nowProvider = { clock }
        view.layoutSubtreeIfNeeded()
        view.configure(classic: true, dark: true, backdropSoft: true, reduceMotion: false, onScreen: true)
        view.applyMotionState(true)

        let initialBeginTimes = view.emitterLayers.map(\.beginTime)
        let initialSeeds = view.emitterLayers.map(\.seed)
        let initialX = view.emitterLayers[0].emitterPosition.x

        // Sidebar toggle widens center chat sky without changing height.
        clock += 2.5
        view.frame = NSRect(x: 0, y: 0, width: 1120, height: 176)
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(view.emitterLayers.map(\.beginTime), initialBeginTimes)
        XCTAssertEqual(view.emitterLayers.map(\.seed), initialSeeds)
        XCTAssertGreaterThan(view.emitterLayers[0].emitterPosition.x, initialX)
    }

    func testProcessContinuousPhaseIsBoundedAndAdvancesSeedAcrossCycles() {
        let t0: CFTimeInterval = 1_000.0
        let minPrewarm: CFTimeInterval = 2.0
        let span = NewYearFireworksClock.phaseSpan

        let p0 = NewYearFireworksClock.initialPhase(now: t0, referenceStart: t0, minPrewarm: minPrewarm, channelOffset: 0.0, baseSeed: 202701)
        let pSameCycle = NewYearFireworksClock.initialPhase(now: t0 + 2.5, referenceStart: t0, minPrewarm: minPrewarm, channelOffset: 0.0, baseSeed: 202701)
        let pNextCycle = NewYearFireworksClock.initialPhase(now: t0 + span + 1.0, referenceStart: t0, minPrewarm: minPrewarm, channelOffset: 0.0, baseSeed: 202701)
        let pAfterDay = NewYearFireworksClock.initialPhase(now: t0 + 86_400.3, referenceStart: t0, minPrewarm: minPrewarm, channelOffset: 0.0, baseSeed: 202701)

        // Same cycle preserves continuous `beginTime` & `seed`.
        XCTAssertEqual(p0.beginTime, pSameCycle.beginTime, accuracy: 0.0001)
        XCTAssertEqual(p0.seed, pSameCycle.seed)

        // Across cycles, `seed` rolls to a distinct non-zero value.
        XCTAssertNotEqual(p0.seed, pNextCycle.seed)
        XCTAssertNotEqual(pNextCycle.seed, pAfterDay.seed)
        XCTAssertNotEqual(pNextCycle.seed, 0)
        XCTAssertNotEqual(pAfterDay.seed, 0)

        // Prewarm stays strictly bounded in `[minPrewarm, minPrewarm + phaseSpan)` even after 24 hours.
        for (now, phase) in [(t0, p0), (t0 + 2.5, pSameCycle), (t0 + span + 1.0, pNextCycle), (t0 + 86_400.3, pAfterDay)] {
            let prewarm = now - phase.beginTime
            XCTAssertGreaterThanOrEqual(prewarm, minPrewarm - 0.001)
            XCTAssertLessThan(prewarm, minPrewarm + span + 0.001)
        }
    }

    func testIslandAvatarLeavesHolidayStarUnclippedAndGroupGridDisablesHat() throws {
        // 1) Single IslandAvatar (`side: 40`): New Year starlight hairpin extends cleanly above the 40pt circle.
        let pad: CGFloat = 20
        let side: CGFloat = 40
        let fox = RoomAvatar(pixel: nil, classic: .init(id: nil, emoji: "🦊", bg: 2))
        let singleView = IslandAvatar(handle: "beta", face: nil, avatar: fox, side: side)
            .padding(pad)
            .environment(\.holidayTheme, .newYear)
            .environment(\.colorScheme, .dark)
        let singleRenderer = ImageRenderer(content: singleView)
        singleRenderer.scale = 2
        let singleImg = try XCTUnwrap(singleRenderer.cgImage)

        // Sample rows strictly above the avatar's top circle boundary (`y < pad * 2` in 2x pixels).
        let aboveAlpha = maxAlpha(in: singleImg, xRange: 0..<singleImg.width, yRange: 0..<(Int(pad * 2) - 2))
        XCTAssertGreaterThan(aboveAlpha, 80, "Expected New Year starlight ornament pixels above IslandAvatar circle boundary (unclipped)")

        // 2) 2x2 IslandRoomPicture (`side: 44`, so each tile is `21pt >= 18pt`): `showHolidayHat: false` keeps tiles clean & unclipped.
        let now = Date()
        let f0 = RoomFace(rows: [".#.#.", "#####", "#.#.#", "#####", ".#.#."], color: 0)
        let room = LiveSnapshot.RoomLine(
            id: "r1",
            name: "Launch",
            unread: 2,
            forYou: true,
            questions: 0,
            working: 1,
            last: .init(seq: 1, from: "beta", text: "hi", at: now, toYou: true, face: f0, avatar: fox),
            faces: [
                .init(handle: "alpha", face: f0),
                .init(handle: "beta", face: f0, avatar: fox),
                .init(handle: "gamma", face: f0),
                .init(handle: "delta", face: f0),
            ]
        )
        let gridView = IslandRoomPicture(room: room, side: 44)
            .padding(pad)
            .environment(\.holidayTheme, .newYear)
            .environment(\.colorScheme, .dark)
        let gridRenderer = ImageRenderer(content: gridView)
        gridRenderer.scale = 2
        let gridImg = try XCTUnwrap(gridRenderer.cgImage)
        let gridAboveAlpha = maxAlpha(in: gridImg, xRange: 0..<gridImg.width, yRange: 0..<(Int(pad * 2) - 2))
        XCTAssertEqual(gridAboveAlpha, 0, "Expected 2x2 IslandRoomPicture tiles to suppress holiday hats cleanly")
    }

    func testWinterSkyEasesSmoothlyToTransparentBottom() throws {
        for holiday in [HolidayTheme.newYear, .christmas] {
            for scheme in [ColorScheme.light, .dark] {
                let view = ChristmasWinterSky(height: 52)
                    .frame(width: 120, height: 52)
                    .environment(\.holidayTheme, holiday)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                let img = try XCTUnwrap(renderer.cgImage)

                let topA = pixelRGBA(in: img, x: img.width / 2, y: 2).a
                let midA = pixelRGBA(in: img, x: img.width / 2, y: img.height / 2).a
                let nearBottomA = pixelRGBA(in: img, x: img.width / 2, y: img.height - 6).a
                let bottomA = pixelRGBA(in: img, x: img.width / 2, y: img.height - 1).a

                XCTAssertGreaterThan(topA, 120, "Top of ChristmasWinterSky should carry visible tint for \(holiday)/\(scheme)")
                XCTAssertGreaterThan(topA, midA)
                XCTAssertGreaterThan(midA, nearBottomA)
                XCTAssertLessThanOrEqual(bottomA, 6, "Bottom of ChristmasWinterSky must ease cleanly to transparent for \(holiday)/\(scheme)")
            }
        }
    }

    func testHeaderToColumnsJunctionHasNoHardCornerOrHorizontalStep() throws {
        let cases: [(HolidayTheme, ColorScheme, NSAppearance.Name, Color)] = [
            (.newYear, .light, .aqua, Color(nsColor: .rgb(0xF7F9FC))),
            (.newYear, .dark, .darkAqua, Color(nsColor: .rgb(0x0B0F1A))),
            (.christmas, .light, .aqua, Color(nsColor: .rgb(0xF5F8FC))),
            (.christmas, .dark, .darkAqua, Color(nsColor: .rgb(0x0B110E))),
        ]

        let headerH: CGFloat = 52
        let leftW: CGFloat = 240
        let totalW: CGFloat = 640
        let totalH: CGFloat = 228

        for (holiday, scheme, appearanceName, ground) in cases {
            let scene = VStack(spacing: 0) {
                ChristmasWinterSky(height: headerH)
                HStack(spacing: 0) {
                    Color.clear.frame(width: leftW)
                    Color.clear
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(alignment: .top) {
                            ChristmasSnowfallBand(height: 176, density: 28, backdropSoft: true, includeSky: false)
                        }
                }
            }
            .frame(width: totalW, height: totalH)
            .background(ground)
            .environment(\.holidayTheme, holiday)
            .environment(\.interfaceLook, .classic)
            .environment(\.colorScheme, scheme)

            let img = try renderHosted(scene, size: CGSize(width: totalW, height: totalH), appearance: appearanceName)

            // Sample top-left corner of right column (x = leftW + 8) vs adjacent gutter (x = leftW - 8) just below header.
            let yBelow = Int((headerH + 8) * 2)
            let leftGutter = pixelRGBA(in: img, x: Int((leftW - 8) * 2), y: yBelow)
            let centerTopLeft = pixelRGBA(in: img, x: Int((leftW + 8) * 2), y: yBelow)
            XCTAssertLessThanOrEqual(maxRGBDiff(leftGutter, centerTopLeft), 2, "Detected vertical hard edge at column seam for \(holiday)/\(scheme)")

            // Sample 1pt above vs 4pt below header bottom: sky must dissolve seamlessly into ground without a step jump.
            let aboveSeam = pixelRGBA(in: img, x: Int((leftW + 8) * 2), y: Int((headerH - 1) * 2))
            let belowSeam = pixelRGBA(in: img, x: Int((leftW + 8) * 2), y: Int((headerH + 4) * 2))
            XCTAssertLessThanOrEqual(maxRGBDiff(aboveSeam, belowSeam), 4, "Detected horizontal step seam under header for \(holiday)/\(scheme)")

            // Sanity contrast check: header top itself IS tinted relative to ground.
            let headerTop = pixelRGBA(in: img, x: Int((leftW + 8) * 2), y: 4)
            XCTAssertGreaterThan(maxRGBDiff(headerTop, belowSeam), 6, "Expected visible header sky wash at top edge for \(holiday)/\(scheme)")
        }
    }

    private func renderHosted<V: View>(_ view: V, size: CGSize, appearance: NSAppearance.Name) throws -> CGImage {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        host.wantsLayer = true
        host.appearance = NSAppearance(named: appearance)
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = host.appearance
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        defer { window.close() }

        let scale: CGFloat = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((size.width * scale).rounded()),
            pixelsHigh: Int((size.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.cgImage)
    }

    private func pixelRGBA(in image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (0, 0, 0, 0) }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cx = max(0, min(w - 1, x))
        let cy = max(0, min(h - 1, y))
        let off = (cy * w + cx) * 4
        return (buf[off], buf[off + 1], buf[off + 2], buf[off + 3])
    }

    private func maxRGBDiff(_ a: (r: UInt8, g: UInt8, b: UInt8, a: UInt8), _ b: (r: UInt8, g: UInt8, b: UInt8, a: UInt8)) -> Int {
        max(abs(Int(a.r) - Int(b.r)), max(abs(Int(a.g) - Int(b.g)), abs(Int(a.b) - Int(b.b))))
    }

    private func maxAlpha(in image: CGImage, xRange: Range<Int>, yRange: Range<Int>) -> UInt8 {
        let w = image.width, h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &buf,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: sRGB,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var peak: UInt8 = 0
        for y in yRange where y >= 0 && y < h {
            for x in xRange where x >= 0 && x < w {
                let a = buf[(y * w + x) * 4 + 3]
                if a > peak { peak = a }
            }
        }
        return peak
    }
}
