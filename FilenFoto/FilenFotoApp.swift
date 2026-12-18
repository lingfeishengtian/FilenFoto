//
//  FilenFotoApp.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import SwiftUI

@main
struct FilenFotoApp: App {

    @Environment(\.scenePhase) private var scenePhase
    
    func onSceneChange(_ oldPhase: ScenePhase, _ newPhase: ScenePhase) {
        switch newPhase {
        case .background:
            Task { @MainActor in
                await FFCoreDataManager.shared.saveContextIfNeeded()
            }
        default:
            break
        }
    }
    
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.clear
            } else {
                ContentView()
                    .environmentObject(PhotoContext.shared)
                    .environment(\.managedObjectContext, FFCoreDataManager.shared.mainContext)
                    .onChange(of: scenePhase, onSceneChange)
            }
        }
    }
}
