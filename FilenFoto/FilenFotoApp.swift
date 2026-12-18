//
//  FilenFotoApp.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import SwiftUI

@main
@MainActor
struct FilenFotoApp: App {

    @Environment(\.scenePhase) private var scenePhase
    private let dependencies: AppDependencies?

    init() {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            dependencies = nil
        } else {
            dependencies = AppDependencies()
        }
    }
    
    func onSceneChange(_ oldPhase: ScenePhase, _ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            Task { @MainActor in
                await dependencies?.persistence.saveContextIfNeeded()
            }
        default:
            break
        }
    }
    
    var body: some Scene {
        WindowGroup {
            if let dependencies {
                ContentView(dependencies: dependencies)
                    .environmentObject(dependencies.session)
                    .onChange(of: scenePhase, onSceneChange)
            } else {
                Color.clear
            }
        }
    }
}
