import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/geo_distance.dart';
import '../services/location_service.dart';
import '../services/map_viewport_selector.dart';
import '../services/offline_admin_area_service.dart';
import '../services/offline_public_facility_service.dart';
import '../services/offline_shelter_service.dart';
import '../services/shelter_map_layers.dart';
import '../services/shelter_query_center.dart';
import '../services/taiwan_mbtiles_source.dart';
import '../widgets/query_center_sheet.dart';

class OfflineTilePreviewScreen extends StatefulWidget {
  const OfflineTilePreviewScreen({
    super.key,
    this.getCurrentPosition,
    this.positionStream,
    this.loadShelterSites,
    this.loadFacilities,
    this.loadAdminAreas,
    this.queryCenterNotifier,
    this.mapLayersNotifier,
  });

  static const int maxVisibleShelterSites =
      ViewportMarkerSelector.maxShelterSites;
  static const int maxVisibleFacilitiesPerType =
      ViewportMarkerSelector.maxFacilitiesPerType;

  final Future<Position> Function()? getCurrentPosition;
  final Stream<Position> Function()? positionStream;
  final Future<List<ShelterSite>> Function()? loadShelterSites;
  final Future<List<PublicFacilityLocation>> Function()? loadFacilities;
  final Future<AdminAreaCatalog> Function()? loadAdminAreas;
  final ValueNotifier<QueryCenter>? queryCenterNotifier;
  final ValueNotifier<Set<ShelterMapLayer>>? mapLayersNotifier;

  @override
  State<OfflineTilePreviewScreen> createState() =>
      _OfflineTilePreviewScreenState();
}

class _OfflineTilePreviewScreenState extends State<OfflineTilePreviewScreen> {
  static const _minZoom = 10.0;
  static const _maxZoom = 19.0;
  static const _defaultZoom = 15.0;
  static const _coordinatePinZoom = 16.0;
  static const _initialLatitude = 25.033;
  static const _initialLongitude = 121.5654;
  static const _longPressDuration = Duration(milliseconds: 500);
  static const _longPressMoveSlop = 10.0;
  static const _gpsRecomputeThresholdMeters = 100.0;

  final GlobalKey<ScaffoldMessengerState> _scaffoldMessengerKey =
      GlobalKey<ScaffoldMessengerState>();
  final Map<int, Offset> _activePointers = {};
  final ValueNotifier<Offset> _dragOffset = ValueNotifier(Offset.zero);
  final LinkedHashMap<String, Future<Uint8List?>> _tileLoads = LinkedHashMap();

  TaiwanMbtilesSource? _source;
  StreamSubscription<Position>? _positionSubscription;
  int _locationRequestId = 0;
  int _queryCenterRevision = 0;
  Object? _loadError;
  bool _locationLoading = false;
  String? _locationError;
  Position? _position;
  double _centerLatitude = _initialLatitude;
  double _centerLongitude = _initialLongitude;
  double _zoom = _defaultZoom;
  Size _mapViewportSize = Size.zero;
  bool _mapViewUpdateScheduled = false;
  bool _pinchZoomChanged = false;
  bool _pickMode = false;
  bool _updatingQueryCenter = false;
  bool _updatingMapLayers = false;
  Timer? _longPressTimer;
  int? _longPressPointer;
  Offset? _longPressPosition;
  double _longPressTotalMovement = 0;
  int? _markerPointerDownId;
  bool _longPressTriggered = false;
  List<ShelterSite> _allShelterSites = const [];
  Map<PublicFacilityType, List<PublicFacilityLocation>> _facilitiesByType =
      const {};
  final Map<PublicFacilityType, List<NearbyPublicFacility>>
  _visibleFacilitiesByType = {};
  bool _sheltersLoaded = false;
  bool _pendingFallbackFit = true;
  bool _pendingAdminAreaFit = false;
  String? _shelterLoadError;
  String? _facilityLoadError;
  List<NearbyShelterSite> _visibleShelterSites = const [];
  List<NearbyPublicFacility> _visibleFacilities = const [];
  int _sheltersWithinRadiusCount = 0;
  bool _shelterSitesTruncated = false;
  double? _fallbackNearestDistanceMeters;
  (double, double)? _lastComputedGpsReference;
  NearbyShelterSite? _selectedShelterSite;
  NearbyPublicFacility? _selectedFacility;

  ValueNotifier<QueryCenter> get _queryCenterNotifier =>
      widget.queryCenterNotifier ?? shelterQueryCenterNotifier;

  QueryCenter get _queryCenter => _queryCenterNotifier.value;

  ValueNotifier<Set<ShelterMapLayer>> get _mapLayersNotifier =>
      widget.mapLayersNotifier ?? shelterMapLayersNotifier;

  Set<ShelterMapLayer> get _enabledLayers => _mapLayersNotifier.value;

  bool get _isShelterLayerEnabled =>
      _enabledLayers.contains(ShelterMapLayer.shelter);

  bool get _hasValidPosition => _position != null && _locationError == null;

  bool get _showInitialLocationOverlay =>
      !_pickMode &&
      !_queryCenter.isPinned &&
      _position == null &&
      _locationError == null;

  @override
  void initState() {
    super.initState();
    _queryCenterNotifier.addListener(_onExternalQueryCenterChanged);
    _mapLayersNotifier.addListener(_onExternalMapLayersChanged);
    if (_queryCenter case PinnedQueryCenter(
      :final latitude,
      :final longitude,
      :final source,
      :final bounds,
    )) {
      _centerLatitude = latitude;
      _centerLongitude = longitude;
      _zoom = source == QueryCenterSource.coordinates
          ? _coordinatePinZoom
          : _defaultZoom;
      _pendingAdminAreaFit = bounds != null;
      _pendingFallbackFit = true;
    }
    unawaited(_openSource());
    unawaited(_loadOfflineData());
    unawaited(_refreshLocation());
  }

  @override
  void didUpdateWidget(covariant OfflineTilePreviewScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldNotifier =
        oldWidget.queryCenterNotifier ?? shelterQueryCenterNotifier;
    final nextNotifier = _queryCenterNotifier;
    var needsRecompute = false;
    if (oldNotifier != nextNotifier) {
      oldNotifier.removeListener(_onExternalQueryCenterChanged);
      nextNotifier.addListener(_onExternalQueryCenterChanged);
      _queryCenterRevision++;
      _hideCurrentSnackBar();
      _lastComputedGpsReference = null;
      needsRecompute = true;
    }
    final oldLayersNotifier =
        oldWidget.mapLayersNotifier ?? shelterMapLayersNotifier;
    final nextLayersNotifier = _mapLayersNotifier;
    if (oldLayersNotifier != nextLayersNotifier) {
      oldLayersNotifier.removeListener(_onExternalMapLayersChanged);
      nextLayersNotifier.addListener(_onExternalMapLayersChanged);
      _pruneSelectedMarkersForEnabledLayers();
      needsRecompute = true;
    }
    if (needsRecompute) {
      _recomputeAllMarkers();
    }
  }

  @override
  void dispose() {
    _locationRequestId++;
    _cancelLongPress();
    _queryCenterNotifier.removeListener(_onExternalQueryCenterChanged);
    _mapLayersNotifier.removeListener(_onExternalMapLayersChanged);
    _dragOffset.dispose();
    unawaited(_positionSubscription?.cancel());
    _positionSubscription = null;
    unawaited(_source?.close());
    super.dispose();
  }

  void _hideCurrentSnackBar() {
    _scaffoldMessengerKey.currentState?.hideCurrentSnackBar();
  }

  void _setQueryCenterValue(QueryCenter next) {
    _queryCenterRevision++;
    _updatingQueryCenter = true;
    try {
      _queryCenterNotifier.value = next;
    } finally {
      _updatingQueryCenter = false;
    }
  }

  void _setMapLayersValue(Set<ShelterMapLayer> next) {
    _updatingMapLayers = true;
    try {
      _mapLayersNotifier.value = Set<ShelterMapLayer>.unmodifiable(next);
    } finally {
      _updatingMapLayers = false;
    }
  }

  void _pruneSelectedMarkersForEnabledLayers() {
    if (!_isShelterLayerEnabled) {
      _selectedShelterSite = null;
    }
    final selectedFacilityType = _selectedFacility?.location.type;
    if (selectedFacilityType != null) {
      final stillEnabled = _enabledLayers.any(
        (layer) => layer.facilityType == selectedFacilityType,
      );
      if (!stillEnabled) {
        _selectedFacility = null;
      }
    }
  }

  void _onExternalMapLayersChanged() {
    if (_updatingMapLayers || !mounted) return;
    setState(() {
      _pruneSelectedMarkersForEnabledLayers();
      _recomputeShelters(allowFallbackAutoFit: false);
      _recomputeFacilities();
    });
  }

  void _onExternalQueryCenterChanged() {
    if (_updatingQueryCenter || !mounted) return;
    _queryCenterRevision++;
    _hideCurrentSnackBar();
    setState(() {
      final isPinned = _queryCenter.isPinned;
      _lastComputedGpsReference = null;
      if (_queryCenter case PinnedQueryCenter(
        :final latitude,
        :final longitude,
        :final bounds,
      )) {
        _centerLatitude = latitude;
        _centerLongitude = longitude;
        _pendingAdminAreaFit = bounds != null;
      } else {
        _pendingAdminAreaFit = false;
      }
      _recomputeAllMarkers(allowFallbackAutoFit: isPinned);
    });
  }

  Future<void> _loadOfflineData() async {
    await Future.wait([_loadSheltersData(), _loadFacilitiesData()]);
  }

  Future<void> _loadSheltersData() async {
    try {
      final sites =
          await (widget.loadShelterSites?.call() ??
              OfflineShelterService.instance.loadSites());
      if (!mounted) return;
      setState(() {
        _allShelterSites = sites;
        _sheltersLoaded = true;
        _shelterLoadError = null;
        _recomputeShelters(allowFallbackAutoFit: _pendingFallbackFit);
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _shelterLoadError = '避難所資料載入失敗：$error';
      });
    }
  }

  Map<PublicFacilityType, List<PublicFacilityLocation>> _groupFacilitiesByType(
    List<PublicFacilityLocation> facilities,
  ) {
    final grouped = <PublicFacilityType, List<PublicFacilityLocation>>{};
    for (final facility in facilities) {
      (grouped[facility.type] ??= <PublicFacilityLocation>[]).add(facility);
    }
    return grouped;
  }

  Future<void> _loadFacilitiesData() async {
    try {
      final facilities =
          await (widget.loadFacilities?.call() ??
              OfflinePublicFacilityService.instance.loadAll());
      if (!mounted) return;
      setState(() {
        _facilitiesByType = _groupFacilitiesByType(facilities);
        _facilityLoadError = null;
        _recomputeFacilities();
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _facilityLoadError = '公共設施資料載入失敗：$error';
      });
    }
  }

  Future<void> _openSource() async {
    setState(() {
      _loadError = null;
    });
    try {
      final source = await TaiwanMbtilesSource.openFromAppFiles().timeout(
        const Duration(seconds: 12),
      );
      if (!mounted) {
        await source.close();
        return;
      }
      setState(() {
        _source = source;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = error;
      });
    }
  }

  Future<void> _refreshLocation() async {
    if (!mounted) return;
    final requestId = ++_locationRequestId;
    final previousSubscription = _positionSubscription;
    _positionSubscription = null;
    unawaited(previousSubscription?.cancel());
    setState(() {
      _locationLoading = true;
      _locationError = null;
    });
    try {
      final position =
          await (widget.getCurrentPosition?.call() ??
              LocationService().getCurrentPosition());
      if (!mounted || requestId != _locationRequestId) return;
      _applyPosition(position, requestId: requestId, recenter: true);
      if (!mounted || requestId != _locationRequestId) return;
      final stream =
          widget.positionStream?.call() ??
          Geolocator.getPositionStream(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 5,
            ),
          );
      _positionSubscription = stream.listen(
        (position) => _handleStreamPosition(position, requestId: requestId),
        onError: (Object error, StackTrace stackTrace) {
          if (!mounted || requestId != _locationRequestId) return;
          _positionSubscription = null;
          setState(() {
            _locationLoading = false;
            _locationError = _formatLocationStreamError(error);
            if (!_queryCenter.isPinned) {
              _selectedShelterSite = null;
              _selectedFacility = null;
              _clearAllMarkers();
            }
          });
        },
        onDone: () {
          if (requestId == _locationRequestId) {
            _positionSubscription = null;
          }
        },
        cancelOnError: true,
      );
    } on LocationServiceException catch (error) {
      if (!mounted || requestId != _locationRequestId) return;
      setState(() {
        _locationLoading = false;
        _locationError = error.message;
        if (!_queryCenter.isPinned) {
          _selectedShelterSite = null;
          _selectedFacility = null;
          _clearAllMarkers();
        }
      });
    } catch (error) {
      if (!mounted || requestId != _locationRequestId) return;
      setState(() {
        _locationLoading = false;
        _locationError = '無法取得目前定位：$error';
        if (!_queryCenter.isPinned) {
          _selectedShelterSite = null;
          _selectedFacility = null;
          _clearAllMarkers();
        }
      });
    }
  }

  void _handleStreamPosition(Position position, {required int requestId}) {
    try {
      _applyPosition(position, requestId: requestId);
    } catch (error) {
      if (!mounted || requestId != _locationRequestId) return;
      setState(() {
        _locationLoading = false;
        _locationError = '定位更新失敗：$error';
        if (!_queryCenter.isPinned) {
          _selectedShelterSite = null;
          _selectedFacility = null;
          _clearAllMarkers();
        }
      });
    }
  }

  String _formatLocationStreamError(Object error) {
    if (error is LocationServiceException) return error.message;
    if (error is LocationServiceDisabledException) {
      return '定位服務已關閉，請重新開啟定位後重試。';
    }
    if (error is PermissionDeniedException) {
      return '定位權限已撤銷，請至系統設定允許定位。';
    }
    return '定位更新失敗：$error';
  }

  void _applyPosition(
    Position position, {
    required int requestId,
    bool recenter = false,
  }) {
    if (!mounted || requestId != _locationRequestId) return;
    setState(() {
      _position = position;
      _locationLoading = false;
      _locationError = null;
      if (!_queryCenter.isPinned) {
        if (recenter) {
          _centerLatitude = position.latitude;
          _centerLongitude = position.longitude;
          _zoom = _defaultZoom;
        }
        final lastRef = _lastComputedGpsReference;
        final shouldRecompute =
            lastRef == null ||
            distanceMetersBetween(
                  lastRef.$1,
                  lastRef.$2,
                  position.latitude,
                  position.longitude,
                ) >=
                _gpsRecomputeThresholdMeters;
        if (shouldRecompute) {
          _recomputeAllMarkers(allowFallbackAutoFit: recenter);
        }
      }
    });
  }

  (double, double)? get _referencePoint => switch (_queryCenter) {
    PinnedQueryCenter(:final latitude, :final longitude) => (
      latitude,
      longitude,
    ),
    FollowGpsQueryCenter() =>
      _hasValidPosition ? (_position!.latitude, _position!.longitude) : null,
  };

  void _clearShelterState({bool clearPendingFallbackFit = true}) {
    _visibleShelterSites = const [];
    _sheltersWithinRadiusCount = 0;
    _shelterSitesTruncated = false;
    _fallbackNearestDistanceMeters = null;
    if (clearPendingFallbackFit) {
      _pendingFallbackFit = false;
    }
  }

  void _clearAllMarkers({bool clearPendingFallbackFit = true}) {
    _clearShelterState(clearPendingFallbackFit: clearPendingFallbackFit);
    _visibleFacilitiesByType.clear();
    _visibleFacilities = const [];
    _lastComputedGpsReference = null;
  }

  void _applyPendingCameraFits() {
    if (_mapViewportSize.width <= 0 || _mapViewportSize.height <= 0) {
      return;
    }

    if (_pendingAdminAreaFit) {
      _pendingAdminAreaFit = false;
      if (_queryCenter case PinnedQueryCenter(
        :final latitude,
        :final longitude,
        :final bounds?,
      )) {
        final target = ViewportMarkerSelector.fitCameraToBounds(
          bounds,
          fallbackLatitude: latitude,
          fallbackLongitude: longitude,
          viewportWidth: _mapViewportSize.width,
          viewportHeight: _mapViewportSize.height,
          minZoom: _minZoom,
          maxZoom: _coordinatePinZoom,
        );
        _centerLatitude = target.latitude;
        _centerLongitude = target.longitude;
        _zoom = target.zoom;
      }
    }

    if (_pendingFallbackFit &&
        _isShelterLayerEnabled &&
        _sheltersLoaded &&
        _referencePoint != null &&
        _fallbackNearestDistanceMeters != null &&
        _visibleShelterSites.isNotEmpty) {
      _pendingFallbackFit = false;
      final extraPoints = switch (_queryCenter) {
        PinnedQueryCenter(:final latitude, :final longitude) => [
          (latitude, longitude),
        ],
        FollowGpsQueryCenter() => const <(double, double)>[],
      };
      final target = ViewportMarkerSelector.fitCameraToShelterSites(
        _visibleShelterSites,
        viewportWidth: _mapViewportSize.width,
        viewportHeight: _mapViewportSize.height,
        minZoom: _minZoom,
        maxZoom: _queryCenter.isPinned ? _zoom : _defaultZoom,
        extraPoints: extraPoints,
      );
      _centerLatitude = target.latitude;
      _centerLongitude = target.longitude;
      _zoom = target.zoom;
    }
  }

  void _recomputeAllMarkers({bool allowFallbackAutoFit = false}) {
    _applyPendingCameraFits();
    _recomputeShelters(allowFallbackAutoFit: allowFallbackAutoFit);
    _recomputeFacilities();
  }

  void _recomputeShelters({bool allowFallbackAutoFit = false}) {
    if (!_isShelterLayerEnabled) {
      _clearShelterState(clearPendingFallbackFit: true);
      return;
    }
    final ref = _referencePoint;
    if (ref == null) {
      _clearShelterState(clearPendingFallbackFit: false);
      if (allowFallbackAutoFit) _pendingFallbackFit = true;
      return;
    }
    final (refLat, refLon) = ref;
    if (_queryCenter is FollowGpsQueryCenter) {
      _lastComputedGpsReference = ref;
    }
    if (!_sheltersLoaded) {
      if (allowFallbackAutoFit) _pendingFallbackFit = true;
      return;
    }
    if (_allShelterSites.isEmpty) {
      _clearShelterState(clearPendingFallbackFit: true);
      return;
    }

    final result = ViewportMarkerSelector.selectShelterSitesWithinRadius(
      _allShelterSites,
      referenceLatitude: refLat,
      referenceLongitude: refLon,
      radiusMeters: ViewportMarkerSelector.fallbackRadiusMeters,
      maxCount: OfflineTilePreviewScreen.maxVisibleShelterSites,
    );
    _sheltersWithinRadiusCount = result.totalMembersWithinRadius;
    _shelterSitesTruncated = result.isTruncated;
    if (result.totalSitesWithinRadius > 0) {
      _visibleShelterSites = result.items;
      _fallbackNearestDistanceMeters = null;
      _pendingFallbackFit = false;
      return;
    }

    final nearest = ViewportMarkerSelector.selectNearestShelterSites(
      _allShelterSites,
      latitude: refLat,
      longitude: refLon,
    );
    _visibleShelterSites = nearest;
    _fallbackNearestDistanceMeters = nearest.isEmpty
        ? null
        : nearest.first.distanceMeters;
    if (allowFallbackAutoFit && nearest.isNotEmpty) {
      _pendingFallbackFit = true;
      _applyPendingCameraFits();
    } else if (!allowFallbackAutoFit) {
      _pendingFallbackFit = false;
    }
  }

  void _rebuildVisibleFacilitiesList() {
    final selected = <NearbyPublicFacility>[];
    for (final layer in ShelterMapLayer.values) {
      final type = layer.facilityType;
      if (type == null || !_enabledLayers.contains(layer)) continue;
      final items = _visibleFacilitiesByType[type];
      if (items != null) selected.addAll(items);
    }
    _visibleFacilities = selected;
  }

  void _recomputeFacilityType(PublicFacilityType type, double refLat, double refLon) {
    final candidates = _facilitiesByType[type];
    if (candidates == null || candidates.isEmpty) {
      _visibleFacilitiesByType.remove(type);
      return;
    }
    final result = ViewportMarkerSelector.selectFacilitiesWithinRadius(
      candidates,
      referenceLatitude: refLat,
      referenceLongitude: refLon,
      radiusMeters: ViewportMarkerSelector.fallbackRadiusMeters,
      maxCount: OfflineTilePreviewScreen.maxVisibleFacilitiesPerType,
    );
    _visibleFacilitiesByType[type] = result.items;
  }

  void _recomputeFacilities() {
    _visibleFacilitiesByType.clear();
    final ref = _referencePoint;
    if (ref == null) {
      _visibleFacilities = const [];
      return;
    }
    final (refLat, refLon) = ref;
    if (_queryCenter is FollowGpsQueryCenter) {
      _lastComputedGpsReference = ref;
    }
    for (final layer in ShelterMapLayer.values) {
      final type = layer.facilityType;
      if (type == null || !_enabledLayers.contains(layer)) continue;
      _recomputeFacilityType(type, refLat, refLon);
    }
    _rebuildVisibleFacilitiesList();
  }

  int get _sourceZoom => sourceZoomFor(_zoom);
  double get _sourceScale => sourceScaleFor(_zoom);

  Offset _worldPosition(double latitude, double longitude) {
    final worldPixels = worldPixelsForZoom(_zoom);
    return Offset(
      (longitude + 180) / 360 * worldPixels,
      mercatorY(latitude) * worldPixels,
    );
  }

  (double, double) _unprojectScreenPosition(Offset screenPosition) {
    final adjusted = screenPosition - _dragOffset.value;
    final dx = adjusted.dx - _mapViewportSize.width / 2;
    final dy = adjusted.dy - _mapViewportSize.height / 2;
    final worldPixels = worldPixelsForZoom(_zoom);
    final longitude = normalizeLongitude(
      _centerLongitude + dx / worldPixels * 360.0,
    );
    final nextY = (mercatorY(_centerLatitude) + dy / worldPixels).clamp(
      0.0,
      1.0,
    );
    final latitude = inverseMercatorY(nextY);
    return (latitude, longitude);
  }

  Future<Uint8List?> _tileData(int zoom, int column, int row) {
    final source = _source;
    if (source == null) return Future.value(null);
    final key = '$zoom:$column:$row';
    final cached = _tileLoads[key];
    if (cached != null) return cached;
    final future = source.getTile(zoom, column, row);
    _tileLoads[key] = future;
    if (_tileLoads.length >= 256) {
      _tileLoads.remove(_tileLoads.keys.first);
    }
    return future;
  }

  List<_VisibleTile> _visibleTiles() {
    final zoom = _sourceZoom;
    final tileCount = 1 << zoom;
    final scale = _sourceScale;
    final tileSize = 256.0 * scale;
    final center = _worldPosition(_centerLatitude, _centerLongitude);
    final halfWidth = _mapViewportSize.width / 2;
    final halfHeight = _mapViewportSize.height / 2;
    final firstColumn = ((center.dx - halfWidth) / tileSize).floor() - 1;
    final lastColumn = ((center.dx + halfWidth) / tileSize).floor() + 1;
    final firstRow = ((center.dy - halfHeight) / tileSize).floor() - 1;
    final lastRow = ((center.dy + halfHeight) / tileSize).floor() + 1;
    final result = <_VisibleTile>[];

    for (
      var worldColumn = firstColumn;
      worldColumn <= lastColumn;
      worldColumn++
    ) {
      final column = (worldColumn % tileCount + tileCount) % tileCount;
      for (var row = firstRow; row <= lastRow; row++) {
        if (row < 0 || row >= tileCount) continue;
        result.add(
          _VisibleTile(
            zoom: zoom,
            column: column,
            row: row,
            left: worldColumn * tileSize - center.dx + halfWidth,
            top: row * tileSize - center.dy + halfHeight,
            size: tileSize,
          ),
        );
      }
    }
    return result;
  }

  void _scheduleMapUpdate(VoidCallback update) {
    update();
    if (_mapViewUpdateScheduled) return;
    _mapViewUpdateScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _mapViewUpdateScheduled = false;
      if (!mounted) return;
      setState(() {});
    });
  }

  void _startLongPress(int pointer, Offset position) {
    _cancelLongPress();
    _longPressPointer = pointer;
    _longPressPosition = position;
    _longPressTotalMovement = 0;
    _longPressTimer = Timer(_longPressDuration, () {
      _triggerLongPress(pointer);
    });
  }

  void _cancelLongPress() {
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressPointer = null;
    _longPressPosition = null;
    _longPressTotalMovement = 0;
  }

  void _triggerLongPress(int pointer) {
    if (!mounted ||
        _pickMode ||
        _longPressPointer != pointer ||
        _activePointers.length != 1) {
      _cancelLongPress();
      return;
    }
    final pressPosition = _longPressPosition;
    _cancelLongPress();
    if (pressPosition == null) return;

    final (lat, lon) = _unprojectScreenPosition(pressPosition);
    final previous = _queryCenter;
    final pinned = PinnedQueryCenter(
      latitude: lat,
      longitude: lon,
      label: formatCoordinateLabel(lat, lon),
      source: QueryCenterSource.longPress,
    );

    _longPressTriggered = true;
    _dragOffset.value = Offset.zero;
    _setQueryCenterValue(pinned);
    final expectedRevision = _queryCenterRevision;
    setState(() {
      _lastComputedGpsReference = null;
      _pendingFallbackFit = false;
      _pendingAdminAreaFit = false;
      _selectedShelterSite = null;
      _selectedFacility = null;
      _recomputeAllMarkers(allowFallbackAutoFit: true);
    });
    unawaited(HapticFeedback.mediumImpact());

    final messenger = _scaffoldMessengerKey.currentState;
    messenger?.hideCurrentSnackBar();
    messenger?.showSnackBar(
      SnackBar(
        content: const Text('已將此處設為查詢點'),
        duration: const Duration(seconds: 5),
        persist: false,
        action: SnackBarAction(
          label: '復原',
          onPressed: () => _restoreQueryCenter(
            previous,
            expectedRevision: expectedRevision,
          ),
        ),
      ),
    );
  }

  void _restoreQueryCenter(
    QueryCenter previous, {
    required int expectedRevision,
  }) {
    if (!mounted || _queryCenterRevision != expectedRevision) return;
    _setQueryCenterValue(previous);
    setState(() {
      _lastComputedGpsReference = null;
      _pendingAdminAreaFit = false;
      _selectedShelterSite = null;
      _selectedFacility = null;
      _recomputeAllMarkers(allowFallbackAutoFit: false);
    });
  }

  void _onPointerDown(PointerDownEvent event) {
    final startedOnMarker = _markerPointerDownId == event.pointer;
    _markerPointerDownId = null;

    if (_activePointers.isNotEmpty) {
      _cancelLongPress();
      _commitDrag();
    }
    _activePointers[event.pointer] = event.localPosition;

    if (_activePointers.length == 1 && !_pickMode && !startedOnMarker) {
      _startLongPress(event.pointer, event.localPosition);
    }
  }

  void _onPointerMove(PointerMoveEvent event) {
    final previous = _activePointers[event.pointer];
    if (previous == null) return;

    if (_activePointers.length >= 2) {
      _cancelLongPress();
      final other = _activePointers.entries
          .where((entry) => entry.key != event.pointer)
          .firstOrNull;
      if (other != null) {
        final previousDistance = (previous - other.value).distance;
        final nextDistance = (event.localPosition - other.value).distance;
        if (previousDistance > 0 && nextDistance > 0) {
          final nextZoom =
              (_zoom + math.log(nextDistance / previousDistance) / math.ln2)
                  .clamp(_minZoom, _maxZoom);
          _pinchZoomChanged = true;
          _pendingFallbackFit = false;
          _pendingAdminAreaFit = false;
          _scheduleMapUpdate(() {
            _zoom = nextZoom.toDouble();
          });
        }
      }
    } else if (!_longPressTriggered) {
      final delta = event.localPosition - previous;
      if (_longPressPointer == event.pointer) {
        _longPressTotalMovement += delta.distance;
        if (_longPressTotalMovement > _longPressMoveSlop) {
          _cancelLongPress();
        }
      }
      _dragOffset.value += delta;
    }
    _activePointers[event.pointer] = event.localPosition;
  }

  void _onPointerUp(PointerUpEvent event) {
    if (_longPressPointer == event.pointer) _cancelLongPress();
    _activePointers.remove(event.pointer);
    if (_activePointers.length < 2 && _pinchZoomChanged) _commitPinchZoom();
    if (_activePointers.isEmpty) {
      if (_longPressTriggered) {
        _longPressTriggered = false;
        _dragOffset.value = Offset.zero;
      } else {
        _commitDrag();
      }
    }
  }

  void _onPointerCancel(PointerCancelEvent event) {
    if (_longPressPointer == event.pointer) _cancelLongPress();
    _activePointers.remove(event.pointer);
    if (_activePointers.length < 2 && _pinchZoomChanged) _commitPinchZoom();
    if (_activePointers.isEmpty) {
      if (_longPressTriggered) {
        _longPressTriggered = false;
        _dragOffset.value = Offset.zero;
      } else {
        _commitDrag();
      }
    }
  }

  void _commitPinchZoom() {
    _pinchZoomChanged = false;
  }

  void _commitDrag() {
    final offset = _dragOffset.value;
    if (offset == Offset.zero) return;

    final worldSize = worldPixelsForZoom(_zoom);
    final longitudeDelta = -offset.dx / worldSize * 360;
    final centerY = mercatorY(_centerLatitude);
    final nextY = (centerY - offset.dy / worldSize).clamp(0.0, 1.0);
    final latitude = inverseMercatorY(nextY);
    setState(() {
      _pendingFallbackFit = false;
      _pendingAdminAreaFit = false;
      _centerLongitude = normalizeLongitude(_centerLongitude + longitudeDelta);
      _centerLatitude = latitude;
      _dragOffset.value = Offset.zero;
    });
  }

  void _changeZoom(int delta) {
    setState(() {
      _pendingFallbackFit = false;
      _pendingAdminAreaFit = false;
      _zoom = (_zoom.round() + delta).clamp(_minZoom, _maxZoom).toDouble();
    });
  }

  void _moveToCurrentPosition() {
    final position = _position;
    if (position == null || _locationError != null) return;
    setState(() {
      _pendingFallbackFit = false;
      _pendingAdminAreaFit = false;
      _centerLatitude = position.latitude;
      _centerLongitude = position.longitude;
      _zoom = _defaultZoom;
    });
  }

  Future<void> _openQueryCenterSheet() async {
    final action = await showQueryCenterSheet(
      context,
      loadAdminAreas: widget.loadAdminAreas,
    );
    if (!mounted || action == null) return;
    switch (action) {
      case QueryCenterSheetSelected(:final center):
        _applyPinnedFromSheet(center);
      case QueryCenterSheetStartMapPick():
        _enterPickMode();
    }
  }

  void _applyPinnedFromSheet(PinnedQueryCenter center) {
    _setQueryCenterValue(center);
    _hideCurrentSnackBar();
    setState(() {
      _lastComputedGpsReference = null;
      _pickMode = false;
      _pendingFallbackFit = false;
      _selectedShelterSite = null;
      _selectedFacility = null;
      _centerLatitude = center.latitude;
      _centerLongitude = center.longitude;
      if (center.bounds != null) {
        _pendingAdminAreaFit = true;
      } else {
        _pendingAdminAreaFit = false;
        _zoom = _coordinatePinZoom;
      }
      _recomputeAllMarkers(allowFallbackAutoFit: true);
    });
  }

  void _clearQueryCenter() {
    _setQueryCenterValue(const QueryCenter.followGps());
    _hideCurrentSnackBar();
    setState(() {
      _lastComputedGpsReference = null;
      _pendingAdminAreaFit = false;
      _selectedShelterSite = null;
      _selectedFacility = null;
      if (_hasValidPosition) {
        _centerLatitude = _position!.latitude;
        _centerLongitude = _position!.longitude;
        _zoom = _defaultZoom;
        _recomputeAllMarkers(allowFallbackAutoFit: true);
      } else {
        _clearAllMarkers();
      }
    });
  }

  void _enterPickMode() {
    _cancelLongPress();
    _hideCurrentSnackBar();
    setState(() {
      _pickMode = true;
    });
  }

  void _cancelPickMode() {
    setState(() {
      _pickMode = false;
    });
  }

  void _confirmMapPick() {
    _commitDrag();
    final pinned = PinnedQueryCenter(
      latitude: _centerLatitude,
      longitude: _centerLongitude,
      label: formatCoordinateLabel(_centerLatitude, _centerLongitude),
      source: QueryCenterSource.mapPick,
    );
    _setQueryCenterValue(pinned);
    _hideCurrentSnackBar();
    setState(() {
      _lastComputedGpsReference = null;
      _pickMode = false;
      _pendingFallbackFit = false;
      _pendingAdminAreaFit = false;
      _selectedShelterSite = null;
      _selectedFacility = null;
      _recomputeAllMarkers(allowFallbackAutoFit: true);
    });
  }

  void _toggleMapLayer(ShelterMapLayer layer, bool selected) {
    final next = Set<ShelterMapLayer>.of(_enabledLayers);
    if (selected) {
      next.add(layer);
    } else {
      next.remove(layer);
    }
    _setMapLayersValue(next);
    setState(() {
      if (!selected) {
        if (layer == ShelterMapLayer.shelter) {
          _selectedShelterSite = null;
        } else if (_selectedFacility?.location.type == layer.facilityType) {
          _selectedFacility = null;
        }
      }
      if (layer == ShelterMapLayer.shelter) {
        _recomputeShelters(allowFallbackAutoFit: false);
      } else {
        final type = layer.facilityType!;
        if (!selected) {
          _visibleFacilitiesByType.remove(type);
          _rebuildVisibleFacilitiesList();
        } else {
          final ref = _referencePoint;
          if (ref == null) {
            _visibleFacilitiesByType.remove(type);
            _rebuildVisibleFacilitiesList();
          } else {
            final (refLat, refLon) = ref;
            if (_queryCenter is FollowGpsQueryCenter) {
              _lastComputedGpsReference = ref;
            }
            _recomputeFacilityType(type, refLat, refLon);
            _rebuildVisibleFacilitiesList();
          }
        }
      }
    });
  }

  IconData _layerIcon(ShelterMapLayer layer) => switch (layer) {
    ShelterMapLayer.shelter => Icons.location_on_rounded,
    final other => _facilityIcon(other.facilityType!),
  };

  Color _layerColor(ShelterMapLayer layer) => switch (layer) {
    ShelterMapLayer.shelter => const Color(0xFFB45F42),
    final other => _facilityColor(other.facilityType!),
  };

  String _layerLabel(ShelterMapLayer layer) => switch (layer) {
    ShelterMapLayer.shelter => '避難所',
    final other => _facilityTypeLabel(other.facilityType!),
  };

  IconData _facilityIcon(PublicFacilityType type) => switch (type) {
    PublicFacilityType.hospital => Icons.local_hospital_rounded,
    PublicFacilityType.station => Icons.train_rounded,
    PublicFacilityType.busStop => Icons.directions_bus_rounded,
    PublicFacilityType.fireStation => Icons.local_fire_department_rounded,
    PublicFacilityType.policeStation => Icons.local_police_rounded,
  };

  Color _facilityColor(PublicFacilityType type) => switch (type) {
    PublicFacilityType.hospital => const Color(0xFFC62828),
    PublicFacilityType.station => const Color(0xFF1565C0),
    PublicFacilityType.busStop => const Color(0xFF008577),
    PublicFacilityType.fireStation => const Color(0xFFEF6C00),
    PublicFacilityType.policeStation => const Color(0xFF283593),
  };

  String _facilityTypeLabel(PublicFacilityType type) => switch (type) {
    PublicFacilityType.hospital => '醫院',
    PublicFacilityType.station => '車站',
    PublicFacilityType.busStop => '公車站',
    PublicFacilityType.fireStation => '消防局',
    PublicFacilityType.policeStation => '警察局',
  };

  List<Widget> _buildDistanceLines({
    required double targetLatitude,
    required double targetLongitude,
  }) {
    if (_queryCenter case final PinnedQueryCenter pinned) {
      final pinnedDistanceMeters = distanceMetersBetween(
        pinned.latitude,
        pinned.longitude,
        targetLatitude,
        targetLongitude,
      );
      final distanceText = formatDistanceMeters(pinnedDistanceMeters);
      final areaName = pinned.effectiveRepresentativeAreaName;
      final primaryLine =
          pinned.isAdminAreaRepresentative && areaName != null
          ? '距離查詢點約 $distanceText（以$areaName代表點估算）'
          : '距離查詢點 $distanceText';
      final lines = <Widget>[Text(primaryLine)];
      if (_hasValidPosition) {
        final gpsDistanceMeters = distanceMetersBetween(
          _position!.latitude,
          _position!.longitude,
          targetLatitude,
          targetLongitude,
        );
        lines.add(Text('距離目前位置 ${formatDistanceMeters(gpsDistanceMeters)}'));
      }
      return lines;
    }
    if (_hasValidPosition) {
      final gpsDistanceMeters = distanceMetersBetween(
        _position!.latitude,
        _position!.longitude,
        targetLatitude,
        targetLongitude,
      );
      return [Text('距離目前位置 ${formatDistanceMeters(gpsDistanceMeters)}')];
    }
    return const [];
  }

  Future<void> _showShelterDetails(ShelterLocation shelter) async {
    final distanceLines = _buildDistanceLines(
      targetLatitude: shelter.latitude,
      targetLongitude: shelter.longitude,
    );
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                shelter.name,
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              ...distanceLines,
              const SizedBox(height: 6),
              Text('緯度 ${shelter.latitude.toStringAsFixed(6)}'),
              Text('經度 ${shelter.longitude.toStringAsFixed(6)}'),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showShelterSiteList(ShelterSite site) async {
    final distanceLines = _buildDistanceLines(
      targetLatitude: site.latitude,
      targetLongitude: site.longitude,
    );
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (context) {
        final maxHeight = MediaQuery.sizeOf(context).height * 0.75;
        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '此地點有 ${site.members.length} 處避難所',
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  if (distanceLines.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    ...distanceLines,
                  ],
                  const SizedBox(height: 6),
                  Text('緯度 ${site.latitude.toStringAsFixed(6)}'),
                  Text('經度 ${site.longitude.toStringAsFixed(6)}'),
                  const SizedBox(height: 12),
                  const Divider(height: 1),
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      itemCount: site.members.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (context, index) => Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: Text(
                          site.members[index].name,
                          style: Theme.of(context).textTheme.bodyLarge,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showFacilityDetails(NearbyPublicFacility facility) async {
    final distanceLines = _buildDistanceLines(
      targetLatitude: facility.location.latitude,
      targetLongitude: facility.location.longitude,
    );
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    _facilityIcon(facility.location.type),
                    color: _facilityColor(facility.location.type),
                  ),
                  const SizedBox(width: 8),
                  Text(_facilityTypeLabel(facility.location.type)),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                facility.location.name,
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              if (facility.location.address.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(facility.location.address),
              ],
              const SizedBox(height: 8),
              ...distanceLines,
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showDataSources() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('資料來源與授權'),
        content: SizedBox(
          width: double.maxFinite,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _dataSourceItem(
                  title: '離線底圖',
                  details:
                      '內政部國土測繪中心電子地圖資料供應服務。'
                      '正式再散布條件及產品署名要求尚待確認。',
                  uri: Uri.parse(
                    'https://maps.nlsc.gov.tw/MbIndex_qryPage.action?fun=8',
                  ),
                ),
                _dataSourceItem(
                  title: '防空避難所',
                  details:
                      '警政署防空疏散避難設施資料，由 kiang/npa.gov.tw 彙整。'
                      'GeoJSON 最近資料更新 commit：2025-06-19。'
                      'MIT 僅適用於該專案程式碼；原始資料授權尚未確認。',
                  uri: Uri.parse('https://github.com/kiang/npa.gov.tw'),
                ),
                _dataSourceItem(
                  title: '警察局',
                  details:
                      '警政署資料集 #5958，政府資料開放授權條款第 1 版。'
                      '來源頁 metadata 更新日期：2026-11-06；'
                      '來源檔 PoliceAddress1_1151106.csv。',
                  uri: Uri.parse('https://data.gov.tw/dataset/5958'),
                ),
                _dataSourceItem(
                  title: '消防局',
                  details:
                      '消防署資料集 #5969，政府資料開放授權條款第 1 版。'
                      '來源頁 metadata 更新日期：2025-12-16；'
                      '提供檔案於 2026-11-17 下載。',
                  uri: Uri.parse('https://data.gov.tw/dataset/5969'),
                ),
                _dataSourceItem(
                  title: '公車站',
                  details:
                      '交通部 TDX GIS-T，使用條款要求標示原資料提供機關。'
                      '提供的快照日期為 2026-10-01，但檔案 Updatetime '
                      '為 2026-10-28 至 2026-10-30，日期尚待確認。'
                      '本機檔案於 2026-11-17 下載。',
                  uri: Uri.parse('https://tdx.transportdata.tw/'),
                ),
                _dataSourceItem(
                  title: '醫療機構',
                  details:
                      '衛福部資料集 #15393，政府資料開放授權條款第 1 版。'
                      'ODS 版本日期 2025-12-31，來源頁 metadata 更新日期 '
                      '2025-08-29。資料沒有經緯度，無法產生可靠標記，'
                      '因此地圖不顯示醫院。',
                  uri: Uri.parse('https://data.gov.tw/dataset/15393'),
                ),
                _dataSourceItem(
                  title: '行政區界',
                  details:
                      '內政部國土測繪中心鄉鎮市區界線(TWD97經緯度)資料集 #7441'
                      '（檔案版本 1140318，來源頁 metadata 更新日期 2025-12-24）'
                      '與村里界圖(TWD97經緯度)資料集 #7438'
                      '（檔案版本 1151126，來源頁 metadata 更新日期 2026-11-30），'
                      '皆採政府資料開放授權條款第 1 版。',
                  uri: Uri.parse('https://data.gov.tw/dataset/7441'),
                  linkLabel: '開啟鄉鎮市區界線來源 (#7441)',
                  extraLinks: [
                    (
                      '開啟村里界圖來源 (#7438)',
                      Uri.parse('https://data.gov.tw/dataset/7438'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('關閉'),
          ),
        ],
      ),
    );
  }

  Widget _dataSourceItem({
    required String title,
    required String details,
    required Uri uri,
    String linkLabel = '開啟來源',
    List<(String, Uri)> extraLinks = const [],
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 4),
          Text(details),
          Wrap(
            spacing: 8,
            children: [
              TextButton.icon(
                onPressed: () => _openDataSource(uri),
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: Text(linkLabel),
              ),
              for (final (label, extraUri) in extraLinks)
                TextButton.icon(
                  onPressed: () => _openDataSource(extraUri),
                  icon: const Icon(Icons.open_in_new_rounded, size: 16),
                  label: Text(label),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _openDataSource(Uri uri) async {
    try {
      if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
    } catch (error) {
      if (!mounted) return;
      _scaffoldMessengerKey.currentState?.showSnackBar(
        SnackBar(content: Text('無法開啟資料來源：$error')),
      );
      return;
    }
    if (!mounted) return;
    _scaffoldMessengerKey.currentState?.showSnackBar(
      const SnackBar(content: Text('無法開啟資料來源連結')),
    );
  }

  Widget _buildQueryCenterField() {
    switch (_queryCenter) {
      case PinnedQueryCenter(:final label):
        return Material(
          color: const Color(0xFFF3E5F5),
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            key: const ValueKey('query-center-field'),
            borderRadius: BorderRadius.circular(10),
            onTap: _openQueryCenterSheet,
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: const Color(0xFFCE93D8)),
                borderRadius: BorderRadius.circular(10),
              ),
              padding: const EdgeInsets.fromLTRB(12, 2, 4, 2),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '📌 $label',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF4A148C),
                      ),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('query-center-clear'),
                    tooltip: '清除查詢點',
                    visualDensity: VisualDensity.compact,
                    onPressed: _clearQueryCenter,
                    icon: const Icon(
                      Icons.close_rounded,
                      size: 20,
                      color: Color(0xFF4A148C),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      case FollowGpsQueryCenter():
        if (_locationError != null) {
          return Container(
            key: const ValueKey('query-center-location-error'),
            width: double.infinity,
            decoration: BoxDecoration(
              color: const Color(0xFFFFF3E0),
              border: Border.all(color: const Color(0xFFEF6C00)),
              borderRadius: BorderRadius.circular(10),
            ),
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '⚠ 無法取得定位',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: Color(0xFFE65100),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  _locationError!,
                  style: const TextStyle(
                    color: Color(0xFF795548),
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    OutlinedButton(
                      key: const ValueKey('location-error-retry'),
                      onPressed: _refreshLocation,
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text('重試'),
                    ),
                    FilledButton.tonal(
                      key: const ValueKey('location-error-manual'),
                      onPressed: _openQueryCenterSheet,
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                      ),
                      child: const Text('手動指定地點'),
                    ),
                  ],
                ),
              ],
            ),
          );
        }
        return Material(
          color: Colors.white,
          borderRadius: BorderRadius.circular(10),
          child: InkWell(
            key: const ValueKey('query-center-field'),
            borderRadius: BorderRadius.circular(10),
            onTap: _openQueryCenterSheet,
            child: Container(
              decoration: BoxDecoration(
                border: Border.all(color: Colors.black26),
                borderRadius: BorderRadius.circular(10),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: const Row(
                children: [
                  Expanded(
                    child: Text(
                      '📍 目前位置',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  Icon(Icons.edit_rounded, size: 18, color: Colors.black54),
                ],
              ),
            ),
          ),
        );
    }
  }

  Widget _buildControlPanel() {
    final showShelterSummary = _isShelterLayerEnabled && _referencePoint != null;
    final shelterCountLabel = _queryCenter.isPinned
        ? '查詢點 10 公里內避難所 $_sheltersWithinRadiusCount 處'
        : '目前位置 10 公里內避難所 $_sheltersWithinRadiusCount 處';
    return Material(
      color: Colors.white.withValues(alpha: 0.96),
      elevation: 4,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _buildQueryCenterField(),
            if (showShelterSummary) ...[
              const SizedBox(height: 6),
              Row(
                children: [
                  const Icon(
                    Icons.health_and_safety_rounded,
                    size: 18,
                    color: Color(0xFFB45F42),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      shelterCountLabel,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ],
              ),
              if (_shelterSitesTruncated)
                const Padding(
                  padding: EdgeInsets.only(top: 2),
                  child: Text(
                    '顯示最近的 ${OfflineTilePreviewScreen.maxVisibleShelterSites} 個地點',
                    key: ValueKey('shelter-cap-hint'),
                    style: TextStyle(color: Color(0xFF9A6700), fontSize: 12),
                  ),
                ),
              if (_fallbackNearestDistanceMeters != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    '最近的避難所在 ${(_fallbackNearestDistanceMeters! / 1000).toStringAsFixed(1)} 公里外',
                    key: const ValueKey('shelter-fallback-distance-hint'),
                    style: const TextStyle(
                      color: Color(0xFF9A6700),
                      fontSize: 12,
                    ),
                  ),
                ),
            ],
            const SizedBox(height: 6),
            SizedBox(
              height: 38,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final layer in ShelterMapLayer.values) ...[
                    FilterChip(
                      label: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _layerIcon(layer),
                            size: 16,
                            color: _layerColor(layer),
                          ),
                          const SizedBox(width: 4),
                          Text(_layerLabel(layer)),
                        ],
                      ),
                      selected: _enabledLayers.contains(layer),
                      onSelected: (selected) =>
                          _toggleMapLayer(layer, selected),
                    ),
                    const SizedBox(width: 6),
                  ],
                ],
              ),
            ),
            if (_shelterLoadError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _shelterLoadError!,
                  key: const ValueKey('shelter-load-error'),
                  style: const TextStyle(
                    color: Color(0xFF9A6700),
                    fontSize: 12,
                  ),
                ),
              ),
            if (_facilityLoadError != null)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  _facilityLoadError!,
                  key: const ValueKey('facility-load-error'),
                  style: const TextStyle(
                    color: Color(0xFF9A6700),
                    fontSize: 12,
                  ),
                ),
              ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const ValueKey('offline-map-data-sources'),
                onPressed: _showDataSources,
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
                icon: const Icon(Icons.info_outline_rounded, size: 18),
                label: const Text('資料來源與授權'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMapActionButtons() {
    final canRecenterToGps = _hasValidPosition;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        FloatingActionButton.small(
          heroTag: 'tile_preview_zoom_in',
          onPressed: _zoom < _maxZoom ? () => _changeZoom(1) : null,
          tooltip: '放大',
          child: const Icon(Icons.add),
        ),
        const SizedBox(height: 8),
        FloatingActionButton.small(
          heroTag: 'tile_preview_zoom_out',
          onPressed: _zoom > _minZoom ? () => _changeZoom(-1) : null,
          tooltip: '縮小',
          child: const Icon(Icons.remove),
        ),
        const SizedBox(height: 8),
        FloatingActionButton.small(
          key: const ValueKey('map-location-fab'),
          heroTag: 'tile_preview_recenter',
          onPressed: canRecenterToGps
              ? _moveToCurrentPosition
              : _refreshLocation,
          tooltip: canRecenterToGps ? '回到目前位置' : '重新定位',
          child: _locationLoading
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  canRecenterToGps
                      ? Icons.navigation_rounded
                      : Icons.refresh_rounded,
                ),
        ),
      ],
    );
  }

  Widget _buildControlsAndButtons() {
    return Positioned(
      left: 12,
      right: 12,
      top: 10,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (_pickMode)
            Align(
              alignment: Alignment.center,
              child: Material(
                color: Colors.white.withValues(alpha: 0.94),
                elevation: 3,
                borderRadius: BorderRadius.circular(20),
                child: const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Text(
                    '拖曳地圖以對準要查詢的位置',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ),
            )
          else
            _buildControlPanel(),
          const SizedBox(height: 10),
          _buildMapActionButtons(),
        ],
      ),
    );
  }

  Widget _buildPickModeOverlay() {
    return Stack(
      children: [
        const Positioned.fill(
          child: IgnorePointer(
            child: Center(
              child: Icon(
                Icons.gps_fixed_rounded,
                key: ValueKey('map-pick-crosshair'),
                size: 36,
                color: Color(0xFF7B1FA2),
                shadows: [Shadow(color: Colors.white, blurRadius: 6)],
              ),
            ),
          ),
        ),
        Positioned(
          left: 12,
          right: 12,
          bottom: 12,
          child: SafeArea(
            top: false,
            child: Material(
              key: const ValueKey('map-pick-bottom-bar'),
              color: Colors.white.withValues(alpha: 0.96),
              elevation: 6,
              borderRadius: BorderRadius.circular(12),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        key: const ValueKey('map-pick-cancel'),
                        onPressed: _cancelPickMode,
                        child: const Text('取消'),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton(
                        key: const ValueKey('map-pick-confirm'),
                        onPressed: _confirmMapPick,
                        child: const Text('以此處為查詢點'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMap(Size size) {
    final shelterSites = _visibleShelterSites;
    final facilities = _visibleFacilities;
    final worldPixels = worldPixelsForZoom(_zoom);
    final halfWorldPixels = worldPixels / 2;
    final centerX = (_centerLongitude + 180) / 360 * worldPixels;
    final centerY = mercatorY(_centerLatitude) * worldPixels;
    final halfWidth = size.width / 2;
    final halfHeight = size.height / 2;
    final maxX = size.width + 30;
    final maxY = size.height + 30;

    Offset project(double latitude, double longitude) {
      var deltaX = (longitude + 180) / 360 * worldPixels - centerX;
      if (deltaX > halfWorldPixels) deltaX -= worldPixels;
      if (deltaX < -halfWorldPixels) deltaX += worldPixels;
      return Offset(
        halfWidth + deltaX,
        halfHeight + mercatorY(latitude) * worldPixels - centerY,
      );
    }

    bool isOnScreen(Offset point) =>
        point.dx >= -30 &&
        point.dx <= maxX &&
        point.dy >= -30 &&
        point.dy <= maxY;

    final stackChildren = <Widget>[
      for (final tile in _visibleTiles())
        Positioned(
          key: ValueKey('tile-${tile.zoom}-${tile.column}-${tile.row}'),
          left: tile.left,
          top: tile.top,
          width: tile.size,
          height: tile.size,
          child: RepaintBoundary(
            child: FutureBuilder<Uint8List?>(
              key: ValueKey(
                'tile-future-${tile.zoom}-${tile.column}-${tile.row}',
              ),
              future: _tileData(tile.zoom, tile.column, tile.row),
              builder: (context, snapshot) {
                final data = snapshot.data;
                if (snapshot.hasError) {
                  return const ColoredBox(color: Color(0xFFFFE6E6));
                }
                if (data == null) {
                  return const ColoredBox(color: Color(0xFFE7E9E7));
                }
                return Image.memory(
                  data,
                  fit: BoxFit.fill,
                  filterQuality: FilterQuality.low,
                  gaplessPlayback: true,
                );
              },
            ),
          ),
        ),
    ];

    if (_hasValidPosition) {
      final point = project(_position!.latitude, _position!.longitude);
      if (isOnScreen(point)) {
        stackChildren.add(
          Positioned(
            key: const ValueKey('current-location-arrow'),
            left: point.dx - 18,
            top: point.dy - 18,
            width: 36,
            height: 36,
            child: Transform.rotate(
              angle:
                  ((_position!.heading.isFinite && _position!.heading >= 0
                      ? _position!.heading
                      : 0) *
                  math.pi /
                  180),
              child: const Icon(
                Icons.navigation_rounded,
                size: 36,
                color: Color(0xFF1976D2),
                shadows: [Shadow(color: Colors.white, blurRadius: 5)],
              ),
            ),
          ),
        );
      }
    }

    for (final entry in shelterSites) {
      final site = entry.site;
      final point = project(site.latitude, site.longitude);
      if (!isOnScreen(point)) continue;
      final selected = identical(_selectedShelterSite?.site, site);
      final memberCount = site.members.length;
      final isMulti = memberCount > 1;
      final pinIcon = Icon(
        Icons.location_on_rounded,
        size: selected ? 44 : 38,
        color: selected ? const Color(0xFFD84315) : const Color(0xFFB45F42),
        shadows: const [Shadow(color: Colors.white, blurRadius: 4)],
      );
      final onTap = _pickMode
          ? null
          : () {
              setState(() {
                _pendingFallbackFit = false;
                _pendingAdminAreaFit = false;
                _selectedShelterSite = entry;
                _centerLatitude = site.latitude;
                _centerLongitude = site.longitude;
                _zoom = 17;
              });
              if (memberCount == 1) {
                unawaited(_showShelterDetails(site.members.first));
              } else {
                unawaited(_showShelterSiteList(site));
              }
            };
      stackChildren.add(
        Positioned(
          left: isMulti ? point.dx - 24 : point.dx - 20,
          top: isMulti ? point.dy - 42 : point.dy - 40,
          width: isMulti ? 48 : 40,
          height: isMulti ? 48 : 44,
          child: Listener(
            onPointerDown: (event) => _markerPointerDownId = event.pointer,
            child: GestureDetector(
              behavior: isMulti
                  ? HitTestBehavior.opaque
                  : HitTestBehavior.deferToChild,
              onTap: onTap,
              child: isMulti
                  ? Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.center,
                      children: [
                        pinIcon,
                        Positioned(
                          top: 0,
                          right: 0,
                          child: Container(
                            key: ValueKey('shelter-site-count-$memberCount'),
                            constraints: const BoxConstraints(
                              minWidth: 20,
                              minHeight: 20,
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFB45F42),
                              border: Border.all(
                                color: Colors.white,
                                width: 1.5,
                              ),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Center(
                              widthFactor: 1,
                              heightFactor: 1,
                              child: Text(
                                memberCount > 99 ? '99+' : '$memberCount',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                  height: 1.1,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    )
                  : pinIcon,
            ),
          ),
        ),
      );
    }

    for (final facility in facilities) {
      final point = project(
        facility.location.latitude,
        facility.location.longitude,
      );
      if (!isOnScreen(point)) continue;
      final selected = _selectedFacility?.location.id == facility.location.id;
      stackChildren.add(
        Positioned(
          left: point.dx - 18,
          top: point.dy - 20,
          width: 36,
          height: 40,
          child: Listener(
            onPointerDown: (event) => _markerPointerDownId = event.pointer,
            child: GestureDetector(
              onTap: _pickMode
                  ? null
                  : () {
                      setState(() {
                        _pendingFallbackFit = false;
                        _pendingAdminAreaFit = false;
                        _selectedFacility = facility;
                        _centerLatitude = facility.location.latitude;
                        _centerLongitude = facility.location.longitude;
                        _zoom = 17;
                      });
                      unawaited(_showFacilityDetails(facility));
                    },
              child: Icon(
                _facilityIcon(facility.location.type),
                size: selected ? 36 : 32,
                color: _facilityColor(facility.location.type),
                shadows: const [Shadow(color: Colors.white, blurRadius: 4)],
              ),
            ),
          ),
        ),
      );
    }

    if (_queryCenter case PinnedQueryCenter(
      :final latitude,
      :final longitude,
    )) {
      final point = project(latitude, longitude);
      if (isOnScreen(point)) {
        stackChildren.add(
          Positioned(
            key: const ValueKey('pinned-query-center-marker'),
            left: point.dx - 18,
            top: point.dy - 34,
            width: 36,
            height: 36,
            child: const IgnorePointer(
              child: Icon(
                Icons.push_pin,
                size: 34,
                color: Color(0xFF7B1FA2),
                shadows: [Shadow(color: Colors.white, blurRadius: 5)],
              ),
            ),
          ),
        );
      }
    }

    final mapLayer = RepaintBoundary(
      child: Stack(clipBehavior: Clip.none, children: stackChildren),
    );
    return Stack(
      clipBehavior: Clip.hardEdge,
      children: [
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _onPointerDown,
            onPointerMove: _onPointerMove,
            onPointerUp: _onPointerUp,
            onPointerCancel: _onPointerCancel,
            child: ValueListenableBuilder<Offset>(
              key: const ValueKey('offline-map-drag-layer'),
              valueListenable: _dragOffset,
              child: mapLayer,
              builder: (context, offset, child) =>
                  Transform.translate(offset: offset, child: child),
            ),
          ),
        ),
        if (!_pickMode)
          Positioned(
            left: 12,
            bottom: 12,
            child: Material(
              color: Colors.white.withValues(alpha: 0.92),
              borderRadius: BorderRadius.circular(8),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 6,
                ),
                child: Text(
                  '離線 MBTiles · EPSG:3857 · L${_zoom.round()} / $_maxZoom',
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ScaffoldMessenger(
      key: _scaffoldMessengerKey,
      child: Scaffold(
        appBar: AppBar(title: const Text('防災避難所・離線地圖')),
        body: LayoutBuilder(
          key: const ValueKey('offline-map-viewport'),
          builder: (context, constraints) {
            final size = constraints.biggest;
            if (_mapViewportSize != size) {
              _mapViewportSize = size;
              _applyPendingCameraFits();
            }
            return Stack(
              fit: StackFit.expand,
              children: [
                _buildMap(size),
                if (_showInitialLocationOverlay)
                  Positioned.fill(
                    key: const ValueKey('initial-location-overlay'),
                    child: IgnorePointer(
                      child: ColoredBox(
                        color: Colors.white.withValues(alpha: 0.72),
                        child: const Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              CircularProgressIndicator(),
                              SizedBox(height: 12),
                              Text(
                                '正在取得定位…',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.black87,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                _buildControlsAndButtons(),
                if (_pickMode) _buildPickModeOverlay(),
                if (_loadError != null && !_pickMode)
                  Positioned(
                    left: 12,
                    right: 12,
                    bottom: 52,
                    child: Material(
                      color: Colors.white.withValues(alpha: 0.96),
                      borderRadius: BorderRadius.circular(10),
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Row(
                          children: [
                            const Icon(Icons.warning_amber_rounded),
                            const SizedBox(width: 8),
                            Expanded(
                              // 可選取，方便使用者複製路徑或回報錯誤原文。
                              child: SelectableText(
                                describeMbtilesLoadError(_loadError!),
                                key: const ValueKey('offline-map-load-error'),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                            IconButton(
                              onPressed: _openSource,
                              tooltip: '重試',
                              icon: const Icon(Icons.refresh),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _VisibleTile {
  const _VisibleTile({
    required this.zoom,
    required this.column,
    required this.row,
    required this.left,
    required this.top,
    required this.size,
  });

  final int zoom;
  final int column;
  final int row;
  final double left;
  final double top;
  final double size;
}
