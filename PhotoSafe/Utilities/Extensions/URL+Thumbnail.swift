//
//  URL+Thumbnail.swift
//  PhotoSafe
//
//  Created by Abraham Mitchell on 4/2/25.
//

import SwiftUI
import AVKit
import OSLog

enum VideoThumbnailError: LocalizedError {
    case generationFailed(Error)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .generationFailed(let error):
            let nsError = error as NSError
            return "The downloaded file is not a readable video (\(nsError.domain) \(nsError.code))."
        case .encodingFailed:
            return "The video thumbnail could not be encoded."
        }
    }
}

extension URL {
    func generateVideoThumbnail() async throws -> Data {
        let asset = AVURLAsset(url: self)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        imageGenerator.requestedTimeToleranceBefore = .positiveInfinity
        imageGenerator.requestedTimeToleranceAfter = .positiveInfinity
        
        do {
            // A small offset is more reliable than zero for remuxed HLS files whose
            // first decodable keyframe begins after the container timeline starts.
            let requestedTime = CMTime(seconds: 0.1, preferredTimescale: 600)
            let cgImage = try await imageGenerator.image(at: requestedTime).image
            guard let data = UIImage(cgImage: cgImage).jpegData(compressionQuality: 1) else {
                throw VideoThumbnailError.encodingFailed
            }
            return data
        } catch {
            let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PhotoSafe", category: "VideoThumbnail")
            logger.error("Could not read video at \(self.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            if let thumbnailError = error as? VideoThumbnailError {
                throw thumbnailError
            }
            throw VideoThumbnailError.generationFailed(error)
        }
    }
    
//    func generateMovpkgThumbnail() async -> Data? {
//          let asset = AVURLAsset(url: self)
//
//          do {
//              let tracks = try await asset.loadTracks(withMediaType: .video)
//              guard let videoTrack = tracks.first else { return nil }
//      
//              let reader = try AVAssetReader(asset: asset)
//              let output = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
//                  kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
//              ])
//              reader.add(output)
//              reader.startReading()
//      
//              guard let sampleBuffer = output.copyNextSampleBuffer(),
//                    let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
//
//              let ciImage = CIImage(cvPixelBuffer: imageBuffer)
//              let context = CIContext()
//              guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
//
//              return UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.5)
	//          } catch {
	//              return nil
	//          }
//      }
}
