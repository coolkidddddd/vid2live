import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct VideoSelection {
    let url: URL
    let duration: Double
}

struct LivePhotoPreview {
    let livePhoto: PHLivePhoto
    let stillURL: URL
    let videoURL: URL
}

enum VideoError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

struct ContentView: View {
    @State private var pickerItem: PhotosPickerItem?
    @State private var showFileImporter = false
    @State private var video: VideoSelection?
    @State private var keyTime: Double = 0
    @State private var thumbnail: UIImage?
    @State private var preview: LivePhotoPreview?
    @State private var saved = false
    @State private var busy = false
    @State private var busyText = ""
    @State private var errorMessage: String?

    var body: some View {
        ZStack {
            backgroundGradient

            ScrollView {
                VStack(spacing: 24) {
                    header
                    content
                }
                .padding(.horizontal, 20)
                .padding(.top, 34)
                .padding(.bottom, 48)
            }
            .scrollIndicators(.hidden)

            if busy {
                busyOverlay
            }
        }
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.movie],
            allowsMultipleSelection: false
        ) { result in
            importFile(result)
        }
        .alert("Something went wrong", isPresented: alertBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var content: some View {
        if saved {
            savedCard
        } else if let preview {
            previewCard(preview)
        } else if let video {
            editorCard(video)
        } else {
            pickerCard
        }
    }

    private var header: some View {
        VStack(spacing: 8) {
            Text("Vid2Live")
                .font(.system(size: 42, weight: .black, design: .rounded))
                .foregroundStyle(
                    LinearGradient(
                        colors: [
                            Color(red: 0.55, green: 0.85, blue: 1.0),
                            Color(red: 0.72, green: 0.50, blue: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

            Text("Turn any video into a Live Photo")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
    }

    private var pickerCard: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white.opacity(0.04))

                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(0.16),
                        style: StrokeStyle(lineWidth: 1.5, dash: [7, 6])
                    )

                VStack(spacing: 12) {
                    Image(systemName: "livephoto.play")
                        .font(.system(size: 46, weight: .light))
                        .foregroundStyle(.white.opacity(0.75))

                    Text("Pick a video from your library")
                        .font(.headline)

                    Text("We keep a 3-second window around the frame you choose and save it as a Live Photo.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 24)
                }
                .padding(.vertical, 36)
            }
            .frame(height: 260)

            PhotosPicker(selection: $pickerItem, matching: .videos, photoLibrary: .shared()) {
                Label("Choose Video", systemImage: "photo.on.rectangle.angled")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(accentGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }
            .onChange(of: pickerItem) { item in
                guard let item else { return }
                Task { await load(item) }
            }

            Button {
                showFileImporter = true
            } label: {
                Text("or import from Files")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
    }

    private func editorCard(_ selection: VideoSelection) -> some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black)

                if let thumbnail {
                    Image(uiImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                } else {
                    ProgressView()
                        .tint(.white)
                }

                VStack {
                    HStack {
                        Text(timecode(keyTime))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.55), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(12)
            }
            .frame(height: 320)

            VStack(spacing: 10) {
                HStack {
                    Text("Key photo")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text("\(timecode(windowStart(selection))) – \(timecode(windowEnd(selection)))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Slider(value: $keyTime, in: 0...max(0.1, selection.duration - 0.1))
                    .tint(Color(red: 0.58, green: 0.46, blue: 1.0))

                Text("Slide to pick the still frame. The Live Photo keeps 3 seconds around it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                Task { await createPreview(selection) }
            } label: {
                Label("Create Live Photo", systemImage: "sparkles")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(accentGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }

            Button {
                reset()
            } label: {
                Text("Choose a different video")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
        .task(id: keyTime) {
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            let image = await Thumbnailer.image(for: selection.url, at: keyTime)
            guard !Task.isCancelled else { return }
            thumbnail = image
        }
    }

    private func previewCard(_ preview: LivePhotoPreview) -> some View {
        VStack(spacing: 16) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black)

                LivePhotoViewRepresentable(livePhoto: preview.livePhoto)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            }
            .frame(height: 400)

            Text("Press and hold the photo to play it")
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                Task { await save(preview) }
            } label: {
                Label("Save to Photos", systemImage: "square.and.arrow.down")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(accentGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }

            Button {
                self.preview = nil
            } label: {
                Text("Back")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.65))
            }
        }
    }

    private var savedCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 64))
                .foregroundStyle(Color(red: 0.35, green: 0.85, blue: 0.60))

            Text("Saved to Photos")
                .font(.title2.bold())

            Text("Open Photos and press and hold the new picture to see it move.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)

            Button {
                reset()
            } label: {
                Text("Make another")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 15)
                    .background(accentGradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .foregroundStyle(.white)
            }
            .padding(.top, 8)
        }
        .padding(.vertical, 30)
    }

    private var busyOverlay: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()

            VStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)

                Text(busyText)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white.opacity(0.9))
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 26)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .transition(.opacity)
    }

    // MARK: - Actions

    @MainActor
    private func load(_ item: PhotosPickerItem) async {
        busy = true
        busyText = "Reading video…"
        defer { busy = false }

        do {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                throw VideoError.message("That video couldn't be loaded. Try another one.")
            }
            try await adopt(movie.url)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func adopt(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds

        guard duration.isFinite, duration > 0.1 else {
            throw VideoError.message("That video is too short.")
        }

        video = VideoSelection(url: url, duration: duration)
        keyTime = min(1.5, max(0.05, duration / 2))
        thumbnail = nil
        preview = nil
        saved = false
    }

    @MainActor
    private func createPreview(_ selection: VideoSelection) async {
        busy = true
        busyText = "Cutting the clip…"
        defer { busy = false }

        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Vid2Live-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let output = try await LivePhotoBuilder.make(
                from: selection.url,
                keyTimeSeconds: keyTime,
                outputDirectory: directory
            )

            busyText = "Pairing Live Photo…"

            let placeholder = UIImage(cgImage: output.keyImage)
            guard let live = await LivePhotoLoader.load(
                still: output.stillImageURL,
                video: output.videoURL,
                placeholder: placeholder
            ) else {
                throw VideoError.message("iOS couldn't pair the photo and video. Try a different moment.")
            }

            preview = LivePhotoPreview(
                livePhoto: live,
                stillURL: output.stillImageURL,
                videoURL: output.videoURL
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func save(_ preview: LivePhotoPreview) async {
        busy = true
        busyText = "Saving to Photos…"
        defer { busy = false }

        do {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                throw VideoError.message("Allow Vid2Live to add photos in Settings → Privacy → Photos.")
            }

            let stillURL = preview.stillURL
            let videoURL = preview.videoURL

            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                request.addResource(with: .pairedVideo, fileURL: videoURL, options: options)
                request.addResource(with: .photo, fileURL: stillURL, options: options)
            }

            saved = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func reset() {
        pickerItem = nil
        video = nil
        thumbnail = nil
        preview = nil
        saved = false
        keyTime = 0
    }

    private func importFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }

            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }

            do {
                let ext = url.pathExtension.isEmpty ? "mov" : url.pathExtension
                let copy = FileManager.default.temporaryDirectory
                    .appendingPathComponent("vid2live-import-\(UUID().uuidString).\(ext)")
                try? FileManager.default.removeItem(at: copy)
                try FileManager.default.copyItem(at: url, to: copy)

                Task { @MainActor in
                    busy = true
                    busyText = "Reading video…"
                    defer { busy = false }
                    do {
                        try await adopt(copy)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            } catch {
                errorMessage = error.localizedDescription
            }

        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private var accentGradient: LinearGradient {
        LinearGradient(
            colors: [
                Color(red: 0.33, green: 0.58, blue: 1.0),
                Color(red: 0.61, green: 0.35, blue: 0.97)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private var backgroundGradient: some View {
        LinearGradient(
            colors: [
                Color(red: 0.07, green: 0.08, blue: 0.14),
                Color(red: 0.02, green: 0.02, blue: 0.05)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private func windowStart(_ selection: VideoSelection) -> Double {
        let window = min(LivePhotoBuilder.maxDuration, selection.duration)
        let key = min(max(keyTime, 0), selection.duration)
        var start = key - window / 2
        start = min(max(start, 0), max(selection.duration - window, 0))
        return start
    }

    private func windowEnd(_ selection: VideoSelection) -> Double {
        let window = min(LivePhotoBuilder.maxDuration, selection.duration)
        return windowStart(selection) + window
    }

    private func timecode(_ seconds: Double) -> String {
        let total = max(0, seconds)
        let minutes = Int(total) / 60
        let wholeSeconds = Int(total) % 60
        let tenths = Int((total - floor(total)) * 10)
        return String(format: "%d:%02d.%d", minutes, wholeSeconds, tenths)
    }
}

// MARK: - PHLivePhotoView bridge

struct LivePhotoViewRepresentable: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.livePhoto = livePhoto
        return view
    }

    func updateUIView(_ view: PHLivePhotoView, context: Context) {
        if view.livePhoto !== livePhoto {
            view.livePhoto = livePhoto
        }
    }
}

// MARK: - Loading a PHLivePhoto from files

enum LivePhotoLoader {
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false

        func run(_ body: () -> Void) {
            lock.lock()
            if finished {
                lock.unlock()
                return
            }
            finished = true
            lock.unlock()
            body()
        }
    }

    static func load(still: URL, video: URL, placeholder: UIImage) async -> PHLivePhoto? {
        await withCheckedContinuation { (continuation: CheckedContinuation<PHLivePhoto?, Never>) in
            let once = Once()

            _ = PHLivePhoto.request(
                withResourceFileURLs: [still, video],
                placeholderImage: placeholder,
                targetSize: CGSize(width: 1200, height: 1200),
                contentMode: .aspectFit
            ) { photo, info in
                if let degraded = info[PHLivePhotoInfoIsDegradedKey] as? Bool, degraded {
                    return
                }
                once.run {
                    continuation.resume(returning: photo)
                }
            }

            // Never leave the UI spinning if Photos stays silent.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                once.run {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

// MARK: - Frame thumbnails

enum Thumbnailer {
    static func image(for url: URL, at seconds: Double) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1200, height: 1200)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 20)

        do {
            let frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600))
            return UIImage(cgImage: frame.image)
        } catch {
            return nil
        }
    }
}
