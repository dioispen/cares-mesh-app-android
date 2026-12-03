import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';

import '../services/mascot_service.dart';
import '../services/offline_admin_area_service.dart';
import '../services/offline_public_facility_service.dart';
import '../services/offline_shelter_service.dart';
import '../services/shelter_map_layers.dart';
import '../services/shelter_query_center.dart';
import 'offline_tile_preview_screen.dart';

class ShelterScreen extends StatefulWidget {
  const ShelterScreen({
    super.key,
    this.getCurrentPosition,
    this.positionStream,
    this.loadShelterSites,
    this.loadFacilities,
    this.loadAdminAreas,
    this.queryCenterNotifier,
    this.mapLayersNotifier,
  });

  final Future<Position> Function()? getCurrentPosition;
  final Stream<Position> Function()? positionStream;
  final Future<List<ShelterSite>> Function()? loadShelterSites;
  final Future<List<PublicFacilityLocation>> Function()? loadFacilities;
  final Future<AdminAreaCatalog> Function()? loadAdminAreas;
  final ValueNotifier<QueryCenter>? queryCenterNotifier;
  final ValueNotifier<Set<ShelterMapLayer>>? mapLayersNotifier;

  @override
  State<ShelterScreen> createState() => _ShelterScreenState();
}

class _ShelterScreenState extends State<ShelterScreen> with RouteAware {
  @override
  void initState() {
    super.initState();
    mascotOptionsNotifier.value = shelterOptions;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    mascotRouteObserver.subscribe(this, ModalRoute.of(context)!);
  }

  @override
  void dispose() {
    mascotRouteObserver.unsubscribe(this);
    super.dispose();
  }

  @override
  void didPush() {
    mascotOptionsNotifier.value = shelterOptions;
  }

  @override
  void didPopNext() {
    mascotOptionsNotifier.value = shelterOptions;
  }

  @override
  Widget build(BuildContext context) => OfflineTilePreviewScreen(
    getCurrentPosition: widget.getCurrentPosition,
    positionStream: widget.positionStream,
    loadShelterSites: widget.loadShelterSites,
    loadFacilities: widget.loadFacilities,
    loadAdminAreas: widget.loadAdminAreas,
    queryCenterNotifier: widget.queryCenterNotifier,
    mapLayersNotifier: widget.mapLayersNotifier,
  );
}
