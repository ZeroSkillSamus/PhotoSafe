//
//  MediaViewModel.swift
//  PhotoSafe
//
//  Created by Abraham Mitchell on 3/31/25.
//

import Foundation
import _PhotosUI_SwiftUI
import CoreData

enum VideoFormat {
    case mp4
    case hls
    case adaptive
    case unknown
}

@MainActor
final class MediaViewModel: ObservableObject {
    @Published var downloadProgress: [UUID: Double] = [:]
    
    private let mp4DownloadService: VideoDownloaderProtocol
    private let hlsDownloadService: VideoDownloaderProtocol
    private let mediaExportService: MediaExportServiceProtocol
    
    private let mediaFileVaultService: MediaFileVaultProtocol = MediaFileVaultService.shared
    
    private let userDefaults: UserDefaults
    
    @Published var medias: [SelectMediaEntity] = []
    
    @Published private(set) var photo_count: Int = 0
    @Published private(set) var video_count: Int = 0
    @Published private var display_alert: Bool = false
    @Published private(set) var alert_value: Float = 0.0
    @Published var toast: ToastItem?
    
    private var deleteOriginalMediaAfterImport: Bool {
        userDefaults.bool(forKey: StorageKeys.deleteOriginalMediaAfterImport)
    }
    
    // Getter & Setter for display_alert
    var progress_alert: Bool {
        get {
            self.display_alert
        }
        set {
            self.display_alert = newValue
        }
    }
    
    private let service: MediaServiceProtocol
    private let mediaSavingService: MediaHandler
    
    init(
        media_service: MediaServiceProtocol = MediaService(),
        mp4Downloader: VideoDownloaderProtocol = MP4Downloader(),
        hlsDownlaodService: VideoDownloaderProtocol = HLSDownloader(),
        mediaExportService: MediaExportServiceProtocol = MediaExportService(),
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        
        self.service = media_service
        self.mp4DownloadService = mp4Downloader
        self.hlsDownloadService = hlsDownlaodService
        self.mediaExportService = mediaExportService
        self.mediaSavingService = MediaHandler()
       
    }
    
    var selected_media: [SelectMediaEntity] {
        self.medias.filter({$0.select == .checked})
    }
  
    func reset_alert_value() {
        self.alert_value = 0
    }
    
    func setToast(message: String, status: Status) {
        self.toast = ToastItem(message: message, status: status)
    }
    
    /// Handles exporting media to the users photo library
    /// Still need to implement proper way to relay progress to user
    func exportSelectedMediaToPhotos() async {
        let (succeeded, total) = await self.mediaExportService.exportMany(selected_media)
        self.toast = ToastItem(message: "Exported \(succeeded) out of \(total)", status: .success)
    }
    
    func exportSingle(selected: SelectMediaEntity) async {
        self.toast = await self.mediaExportService.exportSingle(selected: selected)
    }
    
    /// Gets all selected elements
    /// Removes All selected elements from medias
    /// Proceeds to delete them from the coredata
    /// Adjust count to represent the changes
    func delete_selected() throws {
        // Get list of selected items
        try self.selected_media.forEach { selected in
            do {
                try self.service.delete(id: selected.id)
                
                self.delete_from_medias(selected: selected)
            } catch let error {
                throw error
            }
        }
        
        self.set_counts()
    }
    
    func delete(mediaId: UUID) throws {
        do {
            try self.service.delete(id: mediaId)
            
            // Delete from medias array
            self.medias.removeAll(where: {$0.id == mediaId })
        } catch let error {
            throw error
        }
        self.set_counts()
    }
    
    func set_media_and_counts(from album: AlbumEntity) {
        if let medias_sorted = album.sorted_list {
            self.medias = medias_sorted.map({SelectMediaEntity(media: $0)})
        }
        self.set_counts()
    }
    
    func downloadVideoToAlbum(
        id: UUID,
        from urlString: String,
        referer: String?,
        to album: AlbumEntity,
        cookies: [HTTPCookie]?
    ) async -> (ToastItem, MediaEntity?) {
        guard let url = URL(string: urlString) else { return (ToastItem(message: "Url not found!", status: .failure), nil) }
        let videoType = await self.detectVideoFormat(url: url, referer: referer, cookies: cookies)
        switch videoType {
        case .hls, .adaptive:
            do {
                async let permUrl = self.hlsDownloadService.download(
                    from: url,
                    referrer: cleanUrlForReferer(url: referer),
                    cookies: cookies,
                    onProgress: { [weak self] progress in
                        Task { @MainActor in
                            self?.downloadProgress[id] = progress
                        }
                    })

                guard let temporaryPlaintextVideoURL = try await permUrl else {
                    return (ToastItem(message: "Failed to download", status: .failure), nil)
                }
                
                guard let media = try await self.saveVideoToCoreData(to: album, temporaryPlaintextVideoURL: temporaryPlaintextVideoURL) else {
                    return (ToastItem(message: "Failed to download", status: .failure), nil)
                }
                
                return (ToastItem(message: "Successfully Downloaded Streamed Video", status: .success), media)
//                return (ToastItem(message: "Successfully Downloaded HLS Video", status: .success), entity)
            } catch (let error) {
                return (ToastItem(message: error.localizedDescription, status: .failure), nil)
            }
        case .mp4:
            // Download the file to a temporary location
            do {
                let permUrl = try await self.mp4DownloadService.download(from: url, referrer: referer, cookies: cookies, onProgress: { [weak self] progress in
                    Task { @MainActor in
                        self?.downloadProgress[id] = progress
                    }
                })
                guard let permUrl else {
                    return (ToastItem(message: "Failed to download", status: .failure), nil)
                }
                
                guard let media = try await self.saveVideoToCoreData(to: album, temporaryPlaintextVideoURL: permUrl) else {
                    return (ToastItem(message: "Failed to download", status: .failure), nil)
                }
                
                return (ToastItem(message: "Successfully Downloaded MP4 Video", status: .success), media)
            } catch (let error) {
                return (ToastItem(message: error.localizedDescription, status: .failure), nil)
            }
        case .unknown:
            return (ToastItem(message: "Failed to determine video type", status: .failure), nil)
        }
    }
    
    func addPhotoFromWebToAlbum(from urlString: String, to album: AlbumEntity) async -> (ToastItem, MediaEntity?)  {
        self.progress_alert = true
        
        guard let url = URL(string: urlString) else { return (ToastItem(message: "Url not found!", status: .failure), nil) }
        do {
            // Perform the network fetch
            let (data, response) = try await URLSession.shared.data(from: url)
            
            // Validate HTTP response status
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                return (ToastItem(message: "Server error!", status: .failure), nil)
            }
            
            if let thumbnail = UIImage(data: data)?.thumbnail(), let compressed_img = thumbnail.jpegData(compressionQuality: 0.5)  {
                let entity = self.add_media(
                    to: album,
                    type: data.isGIF  ? .GIF : .Photo,
                    image_data: data,
                    thumbnail: compressed_img
                )
                return (ToastItem(message: "Saved", status: .success), entity)
            }
            
            return (ToastItem(message: "Failed to load image data", status: .failure), nil)
            //
        } catch {
            return (ToastItem(message: "Failed to load image data", status: .failure), nil)
        }
    }
    
    func add_imported_photos(to album: AlbumEntity, from photos_list: [PhotosPickerItem]) async {
        self.reset_alert_value()
        let canDeleteOrignals = await canDeleteOriginals()
        let shouldDeleteOriginals = deleteOriginalMediaAfterImport && canDeleteOrignals
        self.progress_alert = true
        var asset_to_delete: [PHAsset] = []
        
        for item in photos_list {
            // Handle adding to photos list which will be batched delete from user library
            if shouldDeleteOriginals, let identifier = item.itemIdentifier, let asset = mediaSavingService.fetchAsset(with: identifier) {
                asset_to_delete.append(asset)
            }
            
            // Handles Saving Media to CoreData
            do {
                if let temporaryPlaintextVideoURL = try await item.loadTransferable(type: VideoFileTranferable.self)?.url {
                    try await saveVideoToCoreData(to: album, temporaryPlaintextVideoURL: temporaryPlaintextVideoURL)
                } else if let image_data = try? await item.loadTransferable(type: Data.self) {
                    // Code determines if image is either a gif
                    let supported_types = item.supportedContentTypes
                    let isGIF = supported_types.contains(UTType.gif)
                    let type = isGIF ? MediaType.GIF : MediaType.Photo
                    guard let thumbnailImage = UIImage(data: image_data)?.thumbnail(),
                          let thumbnailCompressed = thumbnailImage.jpegData(compressionQuality: 0.5) else {
                              continue
                          }
                    
                    let _ = self.add_media(
                        to: album,
                        type: type,
                        image_data: image_data,
                        thumbnail: thumbnailCompressed
                    )
                }
            } catch {
                
            }
        }
        if shouldDeleteOriginals {  mediaSavingService.deleteAssets(asset_to_delete) } // Batch delete
        
        // Done Looping, Time to Clear Out SelectedMedia
        self.progress_alert = false
    }
    
    /// Loops through all selected items and attempts to move them to the specified album
    ///   Calls delete_from_medias(selected) to remove from medias array
    func move_selected(to album: AlbumEntity) {
        // Get All Selected Media
        selected_media.forEach { selected in
            do {
                //let media = self.selected_media.first(matchingCategory: selected.id)
                // Fetch media entity to do the move
                try self.service.move(id: selected.id, to: album)
                self.delete_from_medias(selected: selected)
                self.set_counts()
            } catch {}
        }
    }
    
    func move(to album: AlbumEntity, selectedId: UUID) throws {
        do {
            try self.service.move(id: selectedId, to: album)
            
            self.medias.removeAll(where: {$0.id == selectedId})
        } catch let error {
            throw error
        }
    }
  
    /// Depending on what is_select_all is set to we will do the following
    /// If is_select_all is true -> .blank
    /// if is_select_all is false -> .checked
    func change_all(to selector: SelectMediaEntity.Select) {
        self.medias = self.medias.map { media in
            var change_media = media
            change_media.select = selector
            return change_media
        }
    }

    func toggleFavorite(id: UUID, status: FavoriteStatus) -> MediaEntity? {
        do {
            var media: MediaEntity? = nil
            switch status {
            case .Like:
                media = try self.service.favorite(for: id)
            case .Unlike:
                media = try self.service.unfavorite(for: id)
            }
            
            return media
        } catch {
            return nil
        }
    }
    
    @discardableResult
    private func saveVideoToCoreData(to album: AlbumEntity, temporaryPlaintextVideoURL: URL) async throws -> MediaEntity? {
        defer {
            try? mediaFileVaultService.deletePlainTextVideo(
                at: temporaryPlaintextVideoURL
            )
        }
        
        let id = UUID()
        
        // Generate thumbnail and handle compression
        let thumbnailImageData = try await temporaryPlaintextVideoURL.generateVideoThumbnail()
        guard let thumbnailImage = UIImage(data: thumbnailImageData),
              let compressedImage = thumbnailImage.jpegData(compressionQuality: 0.5) else {
            throw VideoThumbnailError.encodingFailed
        }
        
        // Encrypt Video File
        let encryptedFilePath = try mediaFileVaultService.encryptVideoFile(at: temporaryPlaintextVideoURL, id: id)
        let media = self.add_media(
            to: album,
            id: id,
            type: MediaType.Video,
            image_data: thumbnailImageData,
            thumbnail: compressedImage,
            video_path: encryptedFilePath.lastPathComponent
        )
        
        // Failed to generate coredata for some entry
        guard let media else {
            try? mediaFileVaultService.deleteEncryptedVideo(at: encryptedFilePath)
            return nil
        }
        
        return media
    }
    
    private func canDeleteOriginals() async -> Bool {
        let currentStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

        switch currentStatus {
        case .authorized:
            return true

        case .notDetermined:
            let newStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return newStatus == .authorized

        case .limited, .denied, .restricted:
            return false

        @unknown default:
            return false
        }
    }
    
    // Added to see if downloading anime was possible
    private func cleanUrlForReferer(url: String?) -> String? {
        return url?.replacingOccurrences(of: "api", with: "") ?? url
    }
    
    private func detectVideoFormat(url: URL, referer: String?, cookies: [HTTPCookie]?) async -> VideoFormat {
        // Fast path: check path extension (ignores query params)
        let ext = url.pathExtension.lowercased()
        if url.host?.lowercased() == "video.twimg.com", ext == "mp4" {
            // Twitter commonly exposes fragmented/ranged MP4 sources to its MSE
            // player. Remux them through FFmpeg instead of storing one response
            // body as though it were already a standalone movie.
            return .adaptive
        }
        if ext == "mp4" || ext == "mov" { return .mp4 }
        if ext == "m3u8" { return .hls }
        if ext == "mpd" { return .adaptive }

        // Fallback: HEAD request for Content-Type
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if let cookies, !cookies.isEmpty {
            let cookieHeader = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              let contentType = http.value(forHTTPHeaderField: "Content-Type") else {
            return .unknown
        }

        let ct = contentType.lowercased()
        if ct.contains("video/mp4") || ct.contains("video/quicktime") { return .mp4 }
        if ct.contains("mpegurl") || ct.contains("m3u8") { return .hls }
        if ct.contains("dash+xml") { return .adaptive }

        return .unknown
    }
    
    private func add_media(
        to album: AlbumEntity,
        id: UUID = UUID(),
        type: MediaType,
        image_data: Data,
        thumbnail: Data,
        video_path: String? = nil
    ) -> MediaEntity? {
        if let media_entity = try? self.service.save_media(
            to: album,
            id: id,
            type: type,
            imageData: image_data,
            thumbnail: thumbnail,
            videoPath: video_path
        ) {
            let select_media = SelectMediaEntity(media: media_entity)
            self.medias.append(select_media) // add to list
            self.increment_alert_value()
            
            switch type {
            case .Video:
                self.video_count = self.video_count + 1
            case .GIF, .Photo:
                self.photo_count = self.photo_count + 1
            }
            return media_entity
        }
        return nil
    }
    
    private func increment_alert_value() {
        self.alert_value += 1
    }
    
    /// FInds the index of selected and deletes the item at that location from medias
    private func delete_from_medias(selected: SelectMediaEntity) {
        if let index = self.medias.firstIndex(of: selected) {
            self.medias.remove(at: index) //remove from list
        }
    }
    
    ///  Sets the photo_count and video_count
    ///     Note: Photo_Count will count photos and gifs
    private func set_counts() {
        // Set corresponding counts
        self.photo_count = self.medias.filter({$0.type == MediaType.Photo.rawValue || $0.type == MediaType.GIF.rawValue}).count
        self.video_count = self.medias.filter({$0.type == MediaType.Video.rawValue}).count
    }
}
