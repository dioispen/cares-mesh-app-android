import 'package:flutter/foundation.dart';

import 'offline_public_facility_service.dart';

/// Map marker layers toggleable from the offline shelter map legend.
enum ShelterMapLayer {
  shelter,
  fireStation,
  policeStation,
  station,
  busStop;

  /// Matching [PublicFacilityType], or `null` for [shelter].
  PublicFacilityType? get facilityType => switch (this) {
    ShelterMapLayer.shelter => null,
    ShelterMapLayer.fireStation => PublicFacilityType.fireStation,
    ShelterMapLayer.policeStation => PublicFacilityType.policeStation,
    ShelterMapLayer.station => PublicFacilityType.station,
    ShelterMapLayer.busStop => PublicFacilityType.busStop,
  };
}

const Set<ShelterMapLayer> defaultShelterMapLayers = {
  ShelterMapLayer.shelter,
};

/// App-lifetime in-memory enabled map layers; never persisted to disk.
final ValueNotifier<Set<ShelterMapLayer>> shelterMapLayersNotifier =
    ValueNotifier<Set<ShelterMapLayer>>(defaultShelterMapLayers);

void resetShelterMapLayers() {
  shelterMapLayersNotifier.value = defaultShelterMapLayers;
}
