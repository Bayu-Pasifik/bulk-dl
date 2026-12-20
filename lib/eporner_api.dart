/// Client for the public Eporner search API (https://www.eporner.com/api/v2/).
///
/// The API only lists videos; downloading still goes through the extractor.
library;

import 'dart:convert';

import 'package:dio/dio.dart';

import 'models.dart';
import 'net/http.dart';

/// Values accepted by the `order` parameter.
const searchOrders = [
  'latest',
  'most-popular',
  'top-weekly',
  'top-monthly',
  'top-rated',
  'longest',
  'shortest',
];

class SearchHit {
  SearchHit(this.video, this.length);
  final VideoItem video;
  final String length; // "mm:ss" as sent by the API, may be empty
}

class SearchPage {
  SearchPage(this.hits, this.page, this.totalPages, this.totalCount);
  final List<SearchHit> hits;
  final int page;
  final int totalPages;
  final int totalCount;
}

Uri searchUri(String query, String order, int page) =>
    Uri.https('www.eporner.com', '/api/v2/video/search/', {
      'query': query.trim().isEmpty ? 'all' : query.trim(),
      'order': order,
      'page': '$page',
      'per_page': '30',
      'thumbsize': 'medium',
      'thumbs': 'default', // default_thumb only; 'none' drops that too
      'format': 'json',
    });

SearchPage parseSearch(String body) {
  final m = jsonDecode(body) as Map<String, dynamic>;
  final hits = <SearchHit>[];
  for (final v in (m['videos'] as List).cast<Map<String, dynamic>>()) {
    final u = Uri.parse(v['url'] as String);
    hits.add(
      SearchHit(
        VideoItem(
          id: v['id'] as String,
          path: u.path,
          origin: '${u.scheme}://${u.authority}',
          title: v['title'] as String,
          thumb: (v['default_thumb'] as Map?)?['src'] as String?,
          extractor: 'eporner',
        ),
        '${v['length_min'] ?? ''}',
      ),
    );
  }
  return SearchPage(
    hits,
    int.parse('${m['page']}'),
    int.parse('${m['total_pages']}'),
    int.parse('${m['total_count']}'),
  );
}

/// Fetches one page. A 503 is retried once after its `Retry-After`, as the
/// API documentation asks.
Future<SearchPage> searchEporner(
  Http http,
  String query, {
  String order = 'latest',
  int page = 1,
}) async {
  final url = searchUri(query, order, page).toString();
  try {
    return parseSearch(await http.getText(url));
  } on DioException catch (e) {
    if (e.response?.statusCode != 503) rethrow;
    final wait = int.tryParse(e.response?.headers.value('retry-after') ?? '');
    await Future<void>.delayed(Duration(seconds: (wait ?? 5).clamp(1, 30)));
    return parseSearch(await http.getText(url));
  }
}
