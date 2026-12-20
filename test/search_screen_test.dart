import 'package:bulk_dl/app_scope.dart';
import 'package:bulk_dl/app_state.dart';
import 'package:bulk_dl/eporner_api.dart';
import 'package:bulk_dl/l10n/app_localizations.dart';
import 'package:bulk_dl/screens/search_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_http.dart';

const _reply =
    '{"page":1,"total_count":61,"total_pages":3,"videos":[{"id":"abc",'
    '"title":"My Clip","url":"https://www.eporner.com/video-abc/my-clip/",'
    '"length_min":"24:04"}]}';

void main() {
  testWidgets('search, select and queue on a narrow phone', (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(360, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = AppState();
    app.queue.concurrency = 0; // never start real downloads
    final http = FakeHttp(
      pages: {searchUri('', 'latest', 1).toString(): _reply},
    );
    final s = lookupAppLocalizations(const Locale('en'));

    await tester.pumpWidget(
      AppScope(
        state: app,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            AppLocalizations.delegate,
          ],
          supportedLocales: AppLocalizations.supportedLocales,
          home: SearchScreen(http: http),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.arrow_forward));
    await tester.pumpAndSettle();
    expect(find.text('My Clip'), findsOneWidget);
    expect(find.text(s.searchMore), findsOneWidget);

    await tester.tap(find.text('My Clip'));
    await tester.pumpAndSettle(); // both "all" and "none" are now shown
    expect(tester.takeException(), isNull); // no overflow

    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(app.queue.tasks.single.video.id, 'abc');
    expect(app.tab.value, 1);
  });
}
