//
//  ContentView.swift
//  FilenFoto
//
//  Created by Hunter Han on 8/23/25.
//

import SwiftUI

struct ContentView: View {
    @EnvironmentObject var photoContext: PhotoContext
    let dependencies: AppDependencies

    var body: some View {
        ZStack {
            switch (photoContext.filenClient, photoContext.rootPhotoDirectory) {
            case (nil, nil):
                LoginView()
            case (_, nil):
                RootDirSelection()
            case (_, _):
                PhotoGallery(photoDataSource: dependencies.photoDataSource, syncController: dependencies.syncController)
            }
            
            ErrorMessages()
        }
    }
}

#Preview {
    let dependencies = AppDependencies.preview()
    ContentView(dependencies: dependencies)
        .environmentObject(dependencies.session)
}
