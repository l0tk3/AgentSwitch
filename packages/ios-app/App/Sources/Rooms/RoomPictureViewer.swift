import AgentSwitchKit
import ImageIO
import SwiftUI
import UIKit

/// A room's pictures large, over everything (user #813: 打开群里的图片后不能左右滑动切到别的图片): swiped left and right
/// to the one sent before and after it, as far as the Mac's RoomPictureViewer pages with ‹ › (`RoomPictureSet`); `3 / 7`,
/// who sent it and when at the top. Pinched or tapped twice it is zoomed, and a drag then moves about it — pages turn
/// again only once it is back at its size.
struct RoomPictureViewer: View {
    let set: RoomPictureSet
    /// The Mac the room is on.
    let mac: String?
    let room: String
    /// The room's shared folder on the Mac.
    let folder: String
    /// Where the pictures are drawn small (`roomPictureZoom`): it opens out of the one tapped and closes into the one on
    /// show (user #978).
    var zoom: Namespace.ID? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLook) private var look
    @State private var index: Int?
    /// The page zoomed in, which keeps the pages from turning.
    @State private var zoomed: Int?
    /// The bar at the top, hidden by a tap on the picture.
    @State private var bare = false

    init(set: RoomPictureSet, mac: String?, room: String, folder: String, zoom: Namespace.ID? = nil) {
        self.set = set
        self.mac = mac
        self.room = room
        self.folder = folder
        self.zoom = zoom
        _index = State(initialValue: set.start)
    }

    private var at: Int { index ?? set.start }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(set.items.indices, id: \.self) { i in
                        RoomPicturePage(ref: RoomFileRef(mac: mac, room: room, path: set.items[i].path, folder: folder),
                                        zoomed: { on in if on { zoomed = i } else if zoomed == i { zoomed = nil } },
                                        tapped: { withAnimation(.easeOut(duration: 0.15)) { bare.toggle() } })
                            .containerRelativeFrame(.horizontal)
                            .id(i)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $index)
            .scrollIndicators(.hidden)
            .scrollDisabled(zoomed != nil)
            .ignoresSafeArea()
            if !bare { bar.transition(.opacity) }
        }
        .statusBarHidden(bare)
        .preferredColorScheme(.dark)
        // Closed, it goes back into the picture now on show, where the page has it; elsewhere it fades.
        .roomPictureZoom(set.items.indices.contains(at) ? set.items[at].zoomID : nil, in: zoom)
        #if DEBUG
        .onAppear { probe() }
        #endif
    }

    #if DEBUG
    /// The sample screens: turned to the second page, as a swipe ends; zoomed, as a pinch leaves it — and whether the
    /// pages may still turn then, in the log.
    private func probe() {
        guard DemoRooms.isDemo else { return }
        let screen = UserDefaults.standard.string(forKey: "uiDemoScreen")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            switch screen {
            case "roompicturepage":
                withAnimation { index = min(1, set.items.count - 1) }
            case "roompictureopen":
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { dismiss() }
            case "roompictureback":
                withAnimation { index = max(set.start - 1, 0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { dismiss() }
            case "roompicturezoom":
                let pages = RoomZoomScroll.all()
                let outer = pages.first.flatMap { sequence(first: $0.superview, next: { $0?.superview }).compactMap { $0 as? UIScrollView }.first }
                NSLog("[probe813] before zoom: pages turn = %d", outer?.isScrollEnabled == true ? 1 : 0)
                pages.first { $0.window != nil && $0.frame.width > 0 && $0.convert($0.bounds, to: nil).minX.magnitude < 1 }?.setZoomScale(2.5, animated: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    NSLog("[probe813] zoomed: pages turn = %d", outer?.isScrollEnabled == true ? 1 : 0)
                }
            default: break
            }
        }
    }
    #endif

    private var bar: some View {
        let item = set.items.indices.contains(at) ? set.items[at] : nil
        let mono = !look.isClassic
        return ZStack {
            VStack(spacing: 2) {
                Text("\(at + 1) / \(set.items.count)")
                    .font(.system(size: 16, weight: .semibold, design: mono ? .monospaced : .default).monospacedDigit())
                    .accessibilityLabel("第 \(at + 1) 张，共 \(set.items.count) 张")
                if let item, item.seq > 0 {
                    Text("\(RoomWords.who(item.from)) · \(RoomWords.time(item.date))")
                        .font(.system(size: 12, design: mono ? .monospaced : .default))
                        .foregroundStyle(.white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            HStack {
                Button { dismiss() } label: {
                    if mono {
                        LookGlyph(icon: .close, symbol: "xmark", size: 15, tier: .bar)
                            .frame(width: 36, height: 36)
                            .background(Rectangle().fill(.white.opacity(0.16)))
                            .overlay(Rectangle().strokeBorder(.white.opacity(0.32), lineWidth: 1))
                            .contentShape(Rectangle())
                    } else {
                        Image(systemName: "xmark").font(.system(size: 15, weight: .semibold))
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.white.opacity(0.16)))
                            .contentShape(Circle())
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        .background(LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }
}

/// Where a room's pictures are drawn small, for the viewer to open out of and close into (user #978).
extension EnvironmentValues {
    @Entry var roomPictureZoom: Namespace.ID? = nil
    /// The Mac the room on the page is on, whichever is shown by now.
    @Entry var roomMac: String? = nil
}

extension View {
    /// A picture of the timeline the viewer opens out of, by its message and path (`RoomPictureSet.zoomID`; iOS 18:
    /// before, the viewer comes at once).
    @ViewBuilder func roomPictureSource(_ id: String, in zoom: Namespace.ID?, radius: CGFloat) -> some View {
        if #available(iOS 18.0, *), let zoom {
            matchedTransitionSource(id: id, in: zoom) { $0.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous)) }
        } else {
            self
        }
    }

    /// The viewer, opening out of the picture `id` and closing into it.
    @ViewBuilder func roomPictureZoom(_ id: String?, in zoom: Namespace.ID?) -> some View {
        if #available(iOS 18.0, *), let zoom, let id {
            navigationTransition(.zoom(sourceID: id, in: zoom))
        } else {
            self
        }
    }
}

/// Opens the viewer: out of the picture tapped (iOS 18), else at once — not the cover sliding up black over the page.
@MainActor func openRoomPictures(_ set: RoomPictureSet, into viewing: Binding<RoomPictureSet?>) {
    if #available(iOS 18.0, *) {
        viewing.wrappedValue = set
    } else {
        var now = Transaction()
        now.disablesAnimations = true
        withTransaction(now) { viewing.wrappedValue = set }
    }
}

/// One picture of the viewer: small as the timeline has it at once, then whole as it comes.
private struct RoomPicturePage: View {
    let ref: RoomFileRef
    let zoomed: (Bool) -> Void
    let tapped: () -> Void
    @Environment(AppModel.self) private var app
    @State private var image: UIImage?
    @State private var whole = false
    @State private var problem: String?

    init(ref: RoomFileRef, zoomed: @escaping (Bool) -> Void, tapped: @escaping () -> Void) {
        self.ref = ref
        self.zoomed = zoomed
        self.tapped = tapped
        // From its first frame what the timeline drew (user #978: it was black until the task ran).
        let store = RoomFileStore.shared
        let large = store.heldLarge(ref)
        _image = State(initialValue: large ?? store.held(ref))
        _whole = State(initialValue: large != nil)
    }

    var body: some View {
        ZStack {
            RoomZoomView(image: image, zoomed: zoomed, tapped: tapped)
            if image == nil, problem == nil { BrailleSpinner(color: .white) }
            if let problem {
                Text(problem).font(.system(size: 14)).foregroundStyle(.white.opacity(0.8))
                    .multilineTextAlignment(.center).padding(.horizontal, 40)
            } else if !whole, image != nil {
                VStack { Spacer(); BrailleSpinner(color: .white).padding(.bottom, 40) }.allowsHitTesting(false)
            }
        }
        .task(id: ref.key) {
            let store = RoomFileStore.shared
            if let large = store.heldLarge(ref) { image = large; whole = true; return }
            image = store.held(ref)
            if image == nil { image = await store.picture(ref, api: app.api, files: app.fileSource).image }
            do {
                image = try await store.large(ref, api: app.api, files: app.fileSource)
                whole = true
            } catch is CancellationError {
            } catch {
                // What was drawn small stays; with nothing, why.
                whole = true
                if image == nil { problem = RoomFileStore.sentence(error, mac: app.profile?.name ?? "Mac") }
            }
        }
    }
}

/// A picture fitted to the screen that pinches and double-taps to 4× its size; a drag moves about it only when it is
/// larger than the screen, so at its size a swipe goes to the pages around it.
private struct RoomZoomView: UIViewRepresentable {
    let image: UIImage?
    let zoomed: (Bool) -> Void
    let tapped: () -> Void

    func makeUIView(context: Context) -> RoomZoomScroll {
        let view = RoomZoomScroll()
        view.zoomed = zoomed
        view.tapped = tapped
        view.show(image)
        return view
    }

    func updateUIView(_ view: RoomZoomScroll, context: Context) {
        view.zoomed = zoomed
        view.tapped = tapped
        view.show(image)
    }
}

final class RoomZoomScroll: UIScrollView, UIScrollViewDelegate {
    var zoomed: ((Bool) -> Void)?
    var tapped: (() -> Void)?
    private let picture = UIImageView()
    private var fittedTo: CGSize = .zero
    private var wasZoomed = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 4
        bouncesZoom = true
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        decelerationRate = .fast
        picture.contentMode = .scaleAspectFit
        picture.accessibilityIgnoresInvertColors = true
        addSubview(picture)
        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice(_:)))
        twice.numberOfTapsRequired = 2
        addGestureRecognizer(twice)
        let once = UITapGestureRecognizer(target: self, action: #selector(tappedOnce))
        once.require(toFail: twice)
        addGestureRecognizer(once)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A new picture is fitted afresh; the same one larger (the whole after the small) takes the place it had, zoomed
    /// as it was.
    func show(_ image: UIImage?) {
        guard picture.image !== image else { return }
        let old = picture.image?.size
        picture.image = image
        let sameShape = old.map { o in image.map { abs(o.width / max(o.height, 1) - $0.size.width / max($0.size.height, 1)) < 0.01 } ?? false } ?? false
        if !sameShape { fit() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size != fittedTo { fit() }
    }

    private func fit() {
        fittedTo = bounds.size
        zoomScale = 1
        guard let size = picture.image?.size, size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else {
            picture.frame = .zero
            contentSize = .zero
            center()
            return
        }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
        picture.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        center()
        tell()
    }

    /// Smaller than the screen it sits in its middle.
    private func center() {
        let dx = max(0, (bounds.width - contentSize.width) / 2)
        let dy = max(0, (bounds.height - contentSize.height) / 2)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }

    private func tell() {
        let now = zoomScale > minimumZoomScale + 0.01
        guard now != wasZoomed else { return }
        wasZoomed = now
        zoomed?(now)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { center(); tell() }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { tell() }

    @objc private func tappedTwice(_ tap: UITapGestureRecognizer) {
        guard picture.image != nil else { return }
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = tap.location(in: picture)
            let scale: CGFloat = 2.5
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }

    @objc private func tappedOnce() { tapped?() }

    #if DEBUG
    static func all() -> [RoomZoomScroll] {
        var found: [RoomZoomScroll] = []
        func walk(_ v: UIView) { if let z = v as? RoomZoomScroll { found.append(z) }; v.subviews.forEach(walk) }
        for scene in UIApplication.shared.connectedScenes { for w in (scene as? UIWindowScene)?.windows ?? [] { walk(w) } }
        return found
    }
    #endif
}

/// A picture read small enough to keep, off the main thread.
enum RoomPictureDecode {
    nonisolated static func image(_ data: Data, side: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side]
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}
