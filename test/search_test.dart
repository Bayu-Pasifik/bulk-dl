import 'package:bulk_dl/eporner_api.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_http.dart';

const _reply =
    '{"count":1,"per_page":30,"page":1,"total_count":61,"total_pages":3,'
    '"videos":[{"id":"abc","title":"My Clip",'
    '"url":"https://www.eporner.com/video-abc/my-clip/",'
    '"length_min":"24:04",'
    '"default_thumb":{"src":"https://img.test/1.jpg"}}]}';

void main() {
  test('search builds items the eporner extractor can resolve', () async {
    final url = searchUri(' two words ', 'top-rated', 1).toString();
    final http = FakeHttp(pages: {url: _reply});

    final page = await searchEporner(http, ' two words ', order: 'top-rated');

    expect(Uri.parse(url).queryParameters['query'], 'two words');
    expect(Uri.parse(url).queryParameters['thumbs'], 'default');
    expect(page.totalPages, 3);
    expect(page.totalCount, 61);
    final v = page.hits.single.video;
    expect(v.id, 'abc');
    expect(v.path, '/video-abc/my-clip/');
    expect(v.origin, 'https://www.eporner.com');
    expect(v.extractor, 'eporner');
    expect(v.thumb, 'https://img.test/1.jpg');
    expect(page.hits.single.length, '24:04');
  });

  test('empty query means all', () {
    expect(searchUri('  ', 'latest', 2).queryParameters['query'], 'all');
  });
}
