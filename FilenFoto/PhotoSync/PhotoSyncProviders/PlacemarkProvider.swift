//
//  PlacemarkProvider.swift
//  FilenFoto
//
//  Created by Hunter Han on 11/16/25.
//

import MapKit

struct PlacemarkFields: Sendable {
    let name: String?
    let fullAddress: String?
    let regionRaw: String?
    let cityName: String?
    let cityWithContext: String?

    func apply(to placemark: FotoPlacemark) {
        placemark.name = name
        placemark.fullAddress = fullAddress
        placemark.regionRaw = regionRaw
        placemark.cityName = cityName
        placemark.cityWithContext = cityWithContext
    }
}

actor PlacemarkProvider: PhotoActionProviderDelegate {
    let version: Int16 = 1

    func prepare(_ operation: ProviderOperation, for workingAsset: WorkingSetFotoAsset,
                 metadata: PhotoMetadata) async throws -> ProviderOutput {
        guard operation == .generate else { return .unchanged }
        guard metadata.hasLocation else { return .placemark(nil) }
        let location = CLLocation(latitude: metadata.latitude, longitude: metadata.longitude)
        guard let request = MKReverseGeocodingRequest(location: location),
              let item = try await request.mapItems.first else { return .placemark(nil) }
        return .placemark(PlacemarkFields(
            name: item.name,
            fullAddress: item.address?.fullAddress,
            regionRaw: item.addressRepresentations?.region?.identifier,
            cityName: item.addressRepresentations?.cityName,
            cityWithContext: item.addressRepresentations?.cityWithContext
        ))
    }
}
