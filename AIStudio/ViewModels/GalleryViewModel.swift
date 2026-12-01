//
//  GalleryViewModel.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import Foundation
import AppKit

@MainActor
class GalleryViewModel: ObservableObject {
    @Published var items: [MediaItem] = []
    @Published var filteredItems: [MediaItem] = []
    @Published var selectedItem: MediaItem?
    @Published var filterType: MediaType?
    @Published var searchText: String = ""
    @Published var isLoading: Bool = false
    @Published var sortOrder: SortOrder = .newest
    @Published var filter = GalleryFilter()
    /// When set, the grid shows images similar to this one, most similar first.
    @Published private(set) var similarTo: MediaItem?
    @Published private(set) var isSearchingSimilar = false
    private var similarRanking: [String: Float] = [:]
    private let similarity: ImageSimilarityIndex

    init(similarity: ImageSimilarityIndex = .shared) {
        self.similarity = similarity
    }

    private let galleryService = GalleryService()

    enum SortOrder: String, CaseIterable {
        case newest = "Newest First"
        case oldest = "Oldest First"
        case nameAsc = "Name A-Z"
        case nameDesc = "Name Z-A"
    }

    func loadGallery() {
        isLoading = true
        Task {
            let scanned = await galleryService.scanOutputDirectory()
            let withThumbs = await galleryService.generateThumbnails(for: scanned)
            items = withThumbs
            applyFilters()
            isLoading = false
        }
    }

    func applyFilters() {
        var result = items

        // Filter by type
        if let filterType {
            result = result.filter { $0.type == filterType }
        }

        // Filter by generation settings
        if filter.isActive {
            result = result.filter { filter.matches($0.metadata) }
        }

        // Filter by search text
        if !searchText.isEmpty {
            let query = searchText.lowercased()
            result = result.filter { item in
                item.fileName.lowercased().contains(query) ||
                item.metadata.values.contains { $0.lowercased().contains(query) }
            }
        }

        // Sort
        switch sortOrder {
        case .newest:
            result.sort { $0.createdAt > $1.createdAt }
        case .oldest:
            result.sort { $0.createdAt < $1.createdAt }
        case .nameAsc:
            result.sort { $0.fileName < $1.fileName }
        case .nameDesc:
            result.sort { $0.fileName > $1.fileName }
        }

        // Similar-image mode: only the ranked neighbours, most similar first.
        if similarTo != nil {
            result = result.filter { similarRanking[$0.filePath] != nil }
            result.sort { similarRanking[$0.filePath, default: .infinity] < similarRanking[$1.filePath, default: .infinity] }
        }

        filteredItems = result
    }

    // MARK: - Similar images

    func findSimilar(to item: MediaItem) {
        guard item.type == .image else { return }
        isSearchingSimilar = true
        let candidates = items.filter { $0.type == .image }.map(\.filePath)
        Task {
            await showSimilar(to: item, candidates: candidates)
            isSearchingSimilar = false
        }
    }

    func showSimilar(to item: MediaItem, candidates: [String]) async {
        do {
            let ranked = try await similarity.similar(to: item.filePath, among: candidates)
            similarRanking = Dictionary(ranked.map { ($0.path, $0.distance) }, uniquingKeysWith: { a, _ in a })
            similarTo = item
            applyFilters()
        } catch {
            logError("Similar-image search failed: \(error.localizedDescription)", category: "Gallery")
        }
    }

    func clearSimilar() {
        similarTo = nil
        similarRanking = [:]
        applyFilters()
    }

    var models: [String] { GalleryFilter.distinct(items) { GalleryFilter.value($0, GalleryFilter.modelKeys) } }
    var samplers: [String] { GalleryFilter.distinct(items) { GalleryFilter.value($0, GalleryFilter.samplerKeys) } }
    var sizes: [String] { GalleryFilter.distinct(items, GalleryFilter.size) }

    func deleteSelected() {
        guard let item = selectedItem else { return }
        Task {
            do {
                try await galleryService.deleteItem(item)
                items.removeAll { $0.id == item.id }
                selectedItem = nil
                applyFilters()
            } catch {
                logError("Failed to delete: \(error)", category: "Gallery")
            }
        }
    }

    func revealInFinder() {
        guard let item = selectedItem else { return }
        MediaExportService.revealFileInFinder(item.filePath)
    }

    func openOutputFolder() {
        MediaExportService.revealInFinder()
    }
}
