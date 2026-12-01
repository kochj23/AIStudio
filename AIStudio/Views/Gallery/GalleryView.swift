//
//  GalleryView.swift
//  AIStudio
//
//  Created by Jordan Koch on 2026-02-19.
//  Copyright © 2026 Jordan Koch. All rights reserved.
//

import SwiftUI

struct GalleryView: View {
    @StateObject private var viewModel = GalleryViewModel()

    var body: some View {
        HSplitView {
            // Grid + filters
            VStack(spacing: 0) {
                // Toolbar
                HStack {
                    // Search
                    HStack {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(.secondary)
                        TextField("Search...", text: $viewModel.searchText)
                            .textFieldStyle(.plain)
                            .onChange(of: viewModel.searchText) { _, _ in
                                viewModel.applyFilters()
                            }
                    }
                    .padding(6)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(6)

                    // Type filter
                    Picker("", selection: $viewModel.filterType) {
                        Text("All").tag(Optional<MediaType>.none)
                        ForEach(MediaType.allCases, id: \.self) { type in
                            Label(type.rawValue.capitalized, systemImage: type.icon)
                                .tag(Optional(type))
                        }
                    }
                    .frame(width: 120)
                    .onChange(of: viewModel.filterType) { _, _ in
                        viewModel.applyFilters()
                    }

                    // Sort
                    Picker("", selection: $viewModel.sortOrder) {
                        ForEach(GalleryViewModel.SortOrder.allCases, id: \.self) { order in
                            Text(order.rawValue).tag(order)
                        }
                    }
                    .frame(width: 120)
                    .onChange(of: viewModel.sortOrder) { _, _ in
                        viewModel.applyFilters()
                    }

                    Spacer()

                    Button(action: { viewModel.loadGallery() }) {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)

                    Button(action: { viewModel.openOutputFolder() }) {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.plain)

                    Text("\(viewModel.filteredItems.count) items")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(8)

                filterBar

                if let similar = viewModel.similarTo {
                    HStack {
                        Image(systemName: "photo.stack")
                        Text("Most similar to \(similar.fileName)").lineLimit(1)
                        Spacer()
                        Button("Show All") { viewModel.clearSimilar() }
                    }
                    .font(.caption)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                } else if viewModel.isSearchingSimilar {
                    HStack { ProgressView().controlSize(.small); Text("Finding similar images…").font(.caption) }
                        .padding(.bottom, 6)
                }

                Divider()

                // Grid
                GalleryGridView(
                    items: viewModel.filteredItems,
                    selectedItem: $viewModel.selectedItem
                )
            }

            // Detail panel
            if let item = viewModel.selectedItem {
                MediaDetailView(
                    item: item,
                    onDelete: { viewModel.deleteSelected() },
                    onReveal: { viewModel.revealInFinder() },
                    onFindSimilar: { viewModel.findSimilar(to: item) }
                )
                .frame(minWidth: 280, idealWidth: 320, maxWidth: 400)
            }
        }
        .onAppear {
            viewModel.loadGallery()
        }
    }

    /// Filters on the settings saved with each image.
    private var filterBar: some View {
        HStack(spacing: 8) {
            TextField("Seed", text: $viewModel.filter.seed)
                .textFieldStyle(.roundedBorder)
                .frame(width: 110)
            picker("Model", $viewModel.filter.model, viewModel.models)
            picker("Sampler", $viewModel.filter.sampler, viewModel.samplers)
            picker("Size", $viewModel.filter.size, viewModel.sizes)
            TextField("Min steps", value: $viewModel.filter.minSteps, format: .number)
                .textFieldStyle(.roundedBorder)
                .frame(width: 80)
            if viewModel.filter.isActive {
                Button("Clear") { viewModel.filter = GalleryFilter() }.controlSize(.small)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
        .onChange(of: viewModel.filter) { _, _ in viewModel.applyFilters() }
    }

    private func picker(_ title: String, _ selection: Binding<String>, _ values: [String]) -> some View {
        Picker(title, selection: selection) {
            Text("Any \(title.lowercased())").tag("")
            ForEach(values, id: \.self) { Text($0).tag($0) }
        }
        .labelsHidden()
        .frame(maxWidth: 160)
        .disabled(values.isEmpty)
    }
}
