import 'package:material_ui/material_ui.dart';

import '../app_scope.dart';
import '../app_state.dart';
import '../eporner_api.dart';
import '../l10n/app_localizations.dart';
import '../models.dart';
import '../net/errors.dart';
import '../net/http.dart';
import '../widgets/thumb.dart';

/// Search Eporner inside the app and send the chosen videos to the queue.
/// Keeps its own selection, separate from the pasted-link picker.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key, this.http});

  /// Replaceable in tests; defaults to the app's HTTP client.
  final Http? http;

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final _query = TextEditingController();
  final _hits = <SearchHit>[];
  final _selected = <String>{};
  String _order = searchOrders.first;
  SearchPage? _last;
  bool _loading = false;
  String? _error;

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  /// One request at a time, as the API asks: ignored while one is running.
  Future<void> _search({bool more = false}) async {
    if (_loading) return;
    final http = widget.http ?? AppScope.read(context).scraper.http;
    setState(() {
      _loading = true;
      _error = null;
      if (!more) {
        _hits.clear();
        _selected.clear();
        _last = null;
      }
    });
    try {
      final page = await searchEporner(
        http,
        _query.text,
        order: _order,
        page: more ? _last!.page + 1 : 1,
      );
      if (!mounted) return;
      // Pages can shift while browsing: skip videos already listed.
      final seen = {for (final h in _hits) h.video.id};
      _hits.addAll(page.hits.where((h) => seen.add(h.video.id)));
      _last = page;
    } catch (e) {
      if (!mounted) return;
      _error = friendlyError(e);
    }
    setState(() => _loading = false);
  }

  void _toggle(String id) => setState(() {
    _selected.contains(id) ? _selected.remove(id) : _selected.add(id);
  });

  void _download() {
    final app = AppScope.read(context);
    app.queue.add([
      for (final h in _hits)
        if (_selected.contains(h.video.id)) h.video,
    ]);
    app.tab.value = 1;
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  /// Button text: count, plus the total size of what is already known.
  String _downloadLabel(AppState app, AppLocalizations s) {
    var total = 0.0;
    var unknown = 0;
    for (final h in _hits.where((h) => _selected.contains(h.video.id))) {
      app.scraper.ensure(h.video); // also rows scrolled out of view
      final mb = app.sizeOf(h.video);
      mb == null ? unknown++ : total += mb;
    }
    final n = _selected.length;
    if (total == 0) return s.downloadN(n);
    return unknown > 0
        ? s.downloadNSizeUnknown(n, formatSize(total), unknown)
        : s.downloadNSize(n, formatSize(total));
  }

  String _orderLabel(AppLocalizations s, String order) => switch (order) {
    'latest' => s.orderLatest,
    'most-popular' => s.orderPopular,
    'top-weekly' => s.orderWeekly,
    'top-monthly' => s.orderMonthly,
    'top-rated' => s.orderRated,
    'longest' => s.orderLongest,
    _ => s.orderShortest,
  };

  @override
  Widget build(BuildContext context) {
    final app = AppScope.of(context);
    final s = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;
    final last = _last;
    return Scaffold(
      appBar: AppBar(title: Text(s.searchTitle)),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Column(
              children: [
                TextField(
                  controller: _query,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  decoration: InputDecoration(
                    hintText: s.searchHint,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: IconButton(
                      tooltip: s.searchTitle,
                      icon: const Icon(Icons.arrow_forward),
                      onPressed: _loading ? null : _search,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: DropdownMenu<String>(
                        expandedInsets: EdgeInsets.zero,
                        initialSelection: _order,
                        enabled: !_loading,
                        requestFocusOnTap: false,
                        dropdownMenuEntries: [
                          for (final o in searchOrders)
                            DropdownMenuEntry(
                              value: o,
                              label: _orderLabel(s, o),
                            ),
                        ],
                        onSelected: (o) {
                          if (o == null || o == _order) return;
                          _order = o;
                          if (last != null) _search();
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    // Same setting as on the home screen.
                    DropdownMenu<int>(
                      initialSelection: app.queue.maxQuality,
                      width: 128,
                      requestFocusOnTap: false,
                      dropdownMenuEntries: [
                        for (final q in kQualities)
                          DropdownMenuEntry(value: q, label: '${q}p'),
                      ],
                      onSelected: (q) {
                        if (q == null) return;
                        app.queue.maxQuality = q;
                        app.refresh();
                      },
                    ),
                  ],
                ),
                if (last != null)
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          last.totalCount == 0
                              ? s.msgNothingFound
                              : s.msgVideoCount(last.totalCount),
                          style: tt.labelLarge?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                      if (_hits.isNotEmpty)
                        IconButton(
                          tooltip: s.pickerAll,
                          icon: const Icon(Icons.select_all),
                          onPressed: () => setState(
                            () =>
                                _selected.addAll(_hits.map((h) => h.video.id)),
                          ),
                        ),
                      if (_selected.isNotEmpty)
                        IconButton(
                          tooltip: s.pickerNone,
                          icon: const Icon(Icons.deselect),
                          onPressed: () => setState(_selected.clear),
                        ),
                    ],
                  ),
              ],
            ),
          ),
          if (_loading) const LinearProgressIndicator(),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(_error!, style: TextStyle(color: cs.error)),
            ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
              itemCount: _hits.length + 1,
              itemBuilder: (context, i) {
                if (i == _hits.length) {
                  if (last == null || last.page >= last.totalPages) {
                    return const SizedBox.shrink();
                  }
                  return OutlinedButton(
                    onPressed: _loading ? null : () => _search(more: true),
                    child: Text(s.searchMore),
                  );
                }
                final h = _hits[i];
                final on = _selected.contains(h.video.id);
                final have = app.isDownloaded(h.video);
                app.scraper.ensure(h.video);
                return Card(
                  color: on ? cs.secondaryContainer : cs.surfaceContainerHigh,
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    onTap: () => _toggle(h.video.id),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                    leading: VideoThumb(h.video.thumb, width: 80, height: 52),
                    title: Text(
                      h.video.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    // Size comes from the video page, at the chosen quality.
                    subtitle: ListenableBuilder(
                      listenable: app.scraper,
                      builder: (_, _) => Text(
                        [
                          h.length,
                          app.sizeLabel(h.video),
                          if (have) s.alreadyDownloaded,
                        ].where((x) => x.isNotEmpty).join(' · '),
                      ),
                    ),
                    trailing: Checkbox(
                      value: on,
                      onChanged: (_) => _toggle(h.video.id),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton.icon(
            onPressed: _selected.isEmpty ? null : _download,
            icon: const Icon(Icons.download),
            label: ListenableBuilder(
              listenable: app.scraper,
              builder: (_, _) => Text(_downloadLabel(app, s)),
            ),
          ),
        ),
      ),
    );
  }
}
