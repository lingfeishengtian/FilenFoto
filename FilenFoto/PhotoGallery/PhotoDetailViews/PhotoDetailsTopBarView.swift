//
//  PhotoDetailsTopBarView.swift
//  FilenFoto
//
//  Created by Hunter Han on 11/15/25.
//

import SwiftUI

struct PhotoDetailsTopBarView: View {
    @ObservedObject var workingSetFotoAsset: ValueBridge<WorkingSetFotoAsset>
    
    var body: some View {
        Button {
            
        } label: {
            Text(workingSetFotoAsset.value.placemarkName ?? "")
                .fontWeight(.bold)
        }
        .padding()
        .buttonStyle(.glass)
    }
}

#Preview {
    PhotoDetailsTopBarView(
        workingSetFotoAsset: ValueBridge(FFMockDataGenerator.generateWorkingSetFotoAsset())
    )
}
