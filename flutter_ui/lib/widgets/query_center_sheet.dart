import 'dart:async';

import 'package:flutter/material.dart';

import '../services/coordinate_parser.dart';
import '../services/offline_admin_area_service.dart';
import '../services/shelter_query_center.dart';

sealed class QueryCenterSheetAction {
  const QueryCenterSheetAction();
}

final class QueryCenterSheetSelected extends QueryCenterSheetAction {
  const QueryCenterSheetSelected(this.center);

  final PinnedQueryCenter center;
}

final class QueryCenterSheetStartMapPick extends QueryCenterSheetAction {
  const QueryCenterSheetStartMapPick();
}

typedef QueryCenterTabBuilder =
    Widget Function(
      BuildContext context,
      void Function(PinnedQueryCenter center) onConfirm,
    );

class QueryCenterSheetTab {
  const QueryCenterSheetTab({required this.label, required this.builder});

  final String label;
  final QueryCenterTabBuilder builder;
}

Future<QueryCenterSheetAction?> showQueryCenterSheet(
  BuildContext context, {
  List<QueryCenterSheetTab>? tabs,
  Future<AdminAreaCatalog> Function()? loadAdminAreas,
}) {
  return showModalBottomSheet<QueryCenterSheetAction>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) =>
        QueryCenterSheet(tabs: tabs, loadAdminAreas: loadAdminAreas),
  );
}

class QueryCenterSheet extends StatefulWidget {
  const QueryCenterSheet({super.key, this.tabs, this.loadAdminAreas});

  final List<QueryCenterSheetTab>? tabs;
  final Future<AdminAreaCatalog> Function()? loadAdminAreas;

  static List<QueryCenterSheetTab> defaultTabs({
    Future<AdminAreaCatalog> Function()? loadAdminAreas,
  }) {
    Future<AdminAreaCatalog>? cachedFuture;
    Future<AdminAreaCatalog> loadCatalog() => cachedFuture ??= Future.sync(
      loadAdminAreas ?? OfflineAdminAreaService.instance.loadCatalog,
    );

    return [
      QueryCenterSheetTab(
        label: '行政區',
        builder: (context, onConfirm) =>
            _AdminAreaInputTab(loadCatalog: loadCatalog, onConfirm: onConfirm),
      ),
      QueryCenterSheetTab(
        label: '座標',
        builder: (context, onConfirm) =>
            _CoordinateInputTab(onConfirm: onConfirm),
      ),
    ];
  }

  @override
  State<QueryCenterSheet> createState() => _QueryCenterSheetState();
}

class _QueryCenterSheetState extends State<QueryCenterSheet>
    with SingleTickerProviderStateMixin {
  late final List<QueryCenterSheetTab> _tabs;
  late final TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabs =
        widget.tabs ??
        QueryCenterSheet.defaultTabs(loadAdminAreas: widget.loadAdminAreas);
    _tabController = TabController(length: _tabs.length, vsync: this);
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  void _confirm(PinnedQueryCenter center) {
    Navigator.of(context).pop(QueryCenterSheetSelected(center));
  }

  void _startMapPick() {
    Navigator.of(context).pop(const QueryCenterSheetStartMapPick());
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(20, 4, 20, 16 + bottomInset),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '指定查詢地點',
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              TabBar(
                controller: _tabController,
                tabs: [for (final tab in _tabs) Tab(text: tab.label)],
              ),
              const SizedBox(height: 12),
              AnimatedBuilder(
                animation: _tabController,
                builder: (context, _) =>
                    _tabs[_tabController.index].builder(context, _confirm),
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const ValueKey('pick-on-map-action'),
                onPressed: _startMapPick,
                icon: const Icon(Icons.add_location_alt_outlined),
                label: const Text('改在地圖上選擇'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AdminAreaInputTab extends StatefulWidget {
  const _AdminAreaInputTab({
    required this.loadCatalog,
    required this.onConfirm,
  });

  final Future<AdminAreaCatalog> Function() loadCatalog;
  final void Function(PinnedQueryCenter center) onConfirm;

  @override
  State<_AdminAreaInputTab> createState() => _AdminAreaInputTabState();
}

class _AdminAreaInputTabState extends State<_AdminAreaInputTab> {
  AdminAreaCatalog? _catalog;
  Object? _loadError;
  bool _loading = true;
  String? _selectedCounty;
  String? _selectedTown;
  String? _selectedVillage;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final catalog = await widget.loadCatalog();
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        _loadError = null;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadError = error;
        _loading = false;
      });
    }
  }

  void _onCountyChanged(String? county) {
    setState(() {
      _selectedCounty = county;
      _selectedTown = null;
      _selectedVillage = null;
    });
  }

  void _onTownChanged(String? town) {
    setState(() {
      _selectedTown = town;
      _selectedVillage = null;
    });
  }

  void _onVillageChanged(String? village) {
    setState(() {
      _selectedVillage = village;
    });
  }

  void _submit() {
    final catalog = _catalog;
    final county = _selectedCounty;
    final town = _selectedTown;
    if (catalog == null || county == null || town == null) return;
    final area = catalog.findArea(county, town, _selectedVillage);
    if (area == null) return;
    widget.onConfirm(
      PinnedQueryCenter(
        latitude: area.latitude,
        longitude: area.longitude,
        label: area.displayLabel,
        source: QueryCenterSource.adminArea,
        bounds: area.bounds,
        representativeAreaName: area.specificName,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Padding(
        key: ValueKey('admin-area-loading'),
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(),
            SizedBox(height: 10),
            Text('正在載入行政區資料…', style: TextStyle(color: Colors.black54)),
          ],
        ),
      );
    }

    if (_loadError != null) {
      return Padding(
        key: const ValueKey('admin-area-load-error'),
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(
          '行政區資料載入失敗：$_loadError',
          style: TextStyle(
            color: Theme.of(context).colorScheme.error,
            fontSize: 13,
          ),
        ),
      );
    }

    final catalog = _catalog!;
    final counties = catalog.counties;
    final towns = _selectedCounty == null
        ? const <AdminArea>[]
        : catalog.townsOf(_selectedCounty!);
    final villages = (_selectedCounty == null || _selectedTown == null)
        ? const <AdminArea>[]
        : catalog.villagesOf(_selectedCounty!, _selectedTown!);
    final canConfirm =
        _selectedCounty != null &&
        _selectedTown != null &&
        catalog.findArea(_selectedCounty!, _selectedTown!, _selectedVillage) !=
            null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '縣市',
            border: OutlineInputBorder(),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('admin-area-county-dropdown'),
              isExpanded: true,
              value: _selectedCounty,
              hint: const Text('請選擇縣市'),
              items: [
                for (final county in counties)
                  DropdownMenuItem<String>(value: county, child: Text(county)),
              ],
              onChanged: _onCountyChanged,
            ),
          ),
        ),
        const SizedBox(height: 10),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '鄉鎮市區',
            border: OutlineInputBorder(),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String>(
              key: const ValueKey('admin-area-town-dropdown'),
              isExpanded: true,
              value: _selectedTown,
              hint: const Text('請選擇鄉鎮市區'),
              items: [
                for (final town in towns)
                  DropdownMenuItem<String>(
                    value: town.town,
                    child: Text(town.town),
                  ),
              ],
              onChanged: _selectedCounty == null ? null : _onTownChanged,
            ),
          ),
        ),
        const SizedBox(height: 10),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: '村里',
            border: OutlineInputBorder(),
            isDense: true,
            contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<String?>(
              key: const ValueKey('admin-area-village-dropdown'),
              isExpanded: true,
              value: _selectedTown == null ? null : _selectedVillage,
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('（不指定）'),
                ),
                for (final village in villages)
                  DropdownMenuItem<String?>(
                    value: village.village,
                    child: Text(village.village!),
                  ),
              ],
              onChanged: _selectedTown == null ? null : _onVillageChanged,
            ),
          ),
        ),
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('admin-area-confirm-button'),
          onPressed: canConfirm ? _submit : null,
          child: const Text('查詢'),
        ),
      ],
    );
  }
}

class _CoordinateInputTab extends StatefulWidget {
  const _CoordinateInputTab({required this.onConfirm});

  final void Function(PinnedQueryCenter center) onConfirm;

  @override
  State<_CoordinateInputTab> createState() => _CoordinateInputTabState();
}

class _CoordinateInputTabState extends State<_CoordinateInputTab> {
  final TextEditingController _controller = TextEditingController();
  CoordinateParseResult _parseResult = const CoordinateParseFailure(
    kind: CoordinateParseErrorKind.empty,
    message: '',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    setState(() {
      _parseResult = parseTaiwanCoordinate(value);
    });
  }

  void _submit() {
    final result = _parseResult;
    if (result is! CoordinateParseSuccess) return;
    widget.onConfirm(
      PinnedQueryCenter(
        latitude: result.latitude,
        longitude: result.longitude,
        label: formatCoordinateLabel(result.latitude, result.longitude),
        source: QueryCenterSource.coordinates,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final result = _parseResult;
    final success = result is CoordinateParseSuccess ? result : null;
    final errorMessage =
        result is CoordinateParseFailure &&
            result.kind != CoordinateParseErrorKind.empty
        ? result.message
        : null;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('coordinate-input-field'),
          controller: _controller,
          onChanged: _onChanged,
          onSubmitted: (_) => _submit(),
          textInputAction: TextInputAction.done,
          decoration: InputDecoration(
            labelText: '輸入座標（支援十進位或度分秒）',
            hintText: '例如 25.0330, 121.5654 或 25°01\'58.8"N 121°33\'55.4"E',
            border: const OutlineInputBorder(),
            isDense: true,
            suffixIcon: _controller.text.isEmpty
                ? null
                : IconButton(
                    tooltip: '清除輸入',
                    onPressed: () {
                      _controller.clear();
                      _onChanged('');
                    },
                    icon: const Icon(Icons.close_rounded),
                  ),
          ),
        ),
        const SizedBox(height: 8),
        if (success != null)
          Text(
            formatCoordinatePreview(success.latitude, success.longitude),
            key: const ValueKey('coordinate-parse-preview'),
            style: const TextStyle(
              color: Color(0xFF1B5E20),
              fontSize: 13,
              fontWeight: FontWeight.w500,
            ),
          )
        else if (errorMessage != null)
          Text(
            errorMessage,
            key: const ValueKey('coordinate-parse-error'),
            style: TextStyle(
              color: Theme.of(context).colorScheme.error,
              fontSize: 13,
            ),
          )
        else
          const Text(
            '支援以逗號或空白分隔的經緯度，可自動對調經緯順序',
            style: TextStyle(color: Colors.black54, fontSize: 12),
          ),
        const SizedBox(height: 12),
        FilledButton(
          key: const ValueKey('coordinate-confirm-button'),
          onPressed: success == null ? null : _submit,
          child: const Text('以此座標查詢'),
        ),
      ],
    );
  }
}
