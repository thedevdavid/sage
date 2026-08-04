//
//  sageApp.swift
//  sage
//
//  Menu bar app: shows billing cycle + API usage for OpenAI, Anthropic and
//  Kimi. All data is read from / written to ~/.sage/ (shared with the CLI).
//

import SwiftUI

@main
struct sageApp: App {
    @State private var store = SageStore()

    var body: some Scene {
        MenuBarExtra("sage", systemImage: "leaf") {
            ContentView(store: store)
        }
        .menuBarExtraStyle(.window)
    }
}
