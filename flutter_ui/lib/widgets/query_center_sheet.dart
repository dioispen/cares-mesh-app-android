import 'package:flutter/material.dart';

import '../services/coordinate_parser.dart';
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
}) {
  return showModalBottomSheet<QueryCenterSheetAction>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => QueryCenterSheet(tabs: tabs),
  );
}

class QueryCenterSheet extends StatefulWidget {
  const QueryCenterSheet({super.key, this.tabs});

  final List<QueryCenterSheetTab>? tabs;

  static List<QueryCenterSheetTab> defaultTabs() => [
    QueryCenterSheetTab(
      label: '座標',
      builder: (context, onConfirm) =>
          _CoordinateInputTab(onConfirm: onConfirm),
    ),
  ];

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
    _tabs = widget.tabs ?? QueryCenterSheet.defaultTabs();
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
