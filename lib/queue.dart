import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'extractors/mitaku.dart';
import 'hls.dart';
import 'library.dart';
import 'net/dns.dart';
import 'net/errors.dart';
import 'net/multi.dart';
import 'net/proxy.dart';
import 'net/vpn.dart';
import 'naming.dart';
import 'scraper.dart';

enum Status { waiting, resolving, downloading, done, failed, canceled }

class _Canceled implements Exception {}

class Task extends ChangeNotifier {
  Task(this.video);
  final VideoItem video;
  Status status = Status.waiting;
  double progress = 0;
  String? error;
  String? file;
  int? quality;
  CancelToken? token;

  /// True while a `_run` is in flight (guards against double runs).
  bool busy = false;

  int attempts = 0; // auto-retries used
  bool transient = false; // last failure worth retrying
  bool pausedByNet = false; // paused because Wi-Fi-only is on

  int received = 0;
  int total = 0;
  double speed = 0; // bytes/s, smoothed
  DateTime _t = DateTime.now();
  int _b = 0;

  void startMeter(int rec, int tot) {
    received = rec;
    total = tot;
    speed = 0;
    _t = DateTime.now();
    _b = rec;
  }

  void sample(int rec) {
    received = rec;
    final now = DateTime.now();
    final dt = now.difference(_t).inMilliseconds;
    if (dt < 1000) return;
    final inst = (rec - _b) * 1000 / dt;
    speed = speed == 0 ? inst : speed * 0.6 + inst * 0.4;
    _t = now;
    _b = rec;
  }

  void update({Status? s, double? p, String? e}) {
    if (s != null) status = s;
    if (p != null) progress = p;
    if (e != null) error = e;
    notifyListeners();
  }
}

String formatSpeed(double bps) => '${(bps / 1048576).toStringAsFixed(1)} MB/s';

String formatEta(int sec) {
  final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

class QueueStats {
  QueueStats(this.active, this.waiting, this.speed, this.fraction, this.eta);
  final int active;
  final int waiting;
  final double speed; // bytes/s
  final double fraction; // 0..1 over unfinished work
  final int? eta; // seconds, null when unknown
}

class DownloadQueue extends ChangeNotifier {
  DownloadQueue(this.scraper);
  final Scraper scraper;
  final Library lib = Library();
  final List<Task> tasks = [];
  int _maxQuality = 720; // 1080p+ needs a login on the site
  int _concurrency = 2;
  int _connections = 16; // parallel connections per download (1-64)

  int _maxPages = 10; // listing pages scanned per playlist link

  int get maxPages => _maxPages;
  set maxPages(int v) {
    _maxPages = v;
    _saveSettings();
  }

  int get maxQuality => _maxQuality;
  set maxQuality(int v) {
    _maxQuality = v;
    _saveSettings();
  }

  int get concurrency => _concurrency;
  set concurrency(int v) {
    _concurrency = v;
    _saveSettings();
    _pump();
  }

  int get connections => _connections;
  set connections(int v) {
    _connections = v.clamp(1, kMaxConnections);
    _saveSettings();
  }

  String lastUrl = '';

  Future<void> loadSettings() async {
    try {
      final p = await SharedPreferences.getInstance();
      _maxQuality = p.getInt('s_quality') ?? _maxQuality;
      _concurrency = p.getInt('s_parallel') ?? _concurrency;
      _connections = (p.getInt('s_conns') ?? _connections).clamp(
        1,
        kMaxConnections,
      );
      _maxPages = p.getInt('s_pages') ?? _maxPages;
      _wifiOnly = p.getBool('s_wifi') ?? _wifiOnly;
      _scheduleOn = p.getBool('s_sched_on') ?? _scheduleOn;
      _schedStart = p.getInt('s_sched_start') ?? _schedStart;
      _schedEnd = p.getInt('s_sched_end') ?? _schedEnd;
      _watchSchedule();
      lastUrl = p.getString('s_url') ?? '';
      final cj = p.getString('s_cookies');
      if (cj != null) {
        (jsonDecode(cj) as Map<String, dynamic>).forEach(
          (h, c) => scraper.cookies[h] = c as String,
        );
      }
      // Migrate the old single cookie to the host of the last link.
      final old = p.getString('s_cookie');
      if (old != null && old.isNotEmpty) {
        final h = Uri.tryParse(lastUrl)?.host;
        scraper.cookies[(h == null || h.isEmpty) ? 'www.eporner.com' : h] = old;
        await p.remove('s_cookie');
        await p.setString('s_cookies', jsonEncode(scraper.cookies));
      }
      final dm = p.getString('s_dns');
      DnsResolver.instance.mode = DnsMode.values.firstWhere(
        (m) => m.name == dm,
        orElse: () => DnsResolver.instance.mode,
      );
      DnsResolver.instance.custom = p.getString('s_dns_custom') ?? '';
      final pj = p.getString('s_proxy');
      if (pj != null) {
        ProxySettings.instance.config = ProxyConfig.fromJson(
          jsonDecode(pj) as Map<String, dynamic>,
        );
      }
      wgConfig = p.getString('s_wg') ?? '';
      wgAutoConnect = p.getBool('s_wg_auto') ?? false;
      vpnUp = await Vpn.instance.isUp();
      notifyListeners();
    } catch (_) {}
  }

  ProxyConfig get proxy => ProxySettings.instance.config;

  Future<void> setProxy(ProxyConfig c) async {
    ProxySettings.instance.config = c;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('s_proxy', jsonEncode(c.toJson()));
    } catch (_) {}
    notifyListeners();
  }

  // --- in-app WireGuard VPN ---------------------------------------------
  String wgConfig = '';
  bool wgAutoConnect = false;
  bool vpnUp = false;
  bool vpnBusy = false;
  String? vpnError;

  Future<void> setWgConfig(String text, {bool? auto}) async {
    wgConfig = text.trim();
    if (auto != null) wgAutoConnect = auto;
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('s_wg', wgConfig);
      await p.setBool('s_wg_auto', wgAutoConnect);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> setVpn(bool on) async {
    if (vpnBusy) return;
    vpnBusy = true;
    vpnError = null;
    notifyListeners();
    try {
      if (on) {
        final c = checkWgConfig(wgConfig);
        if (!c.ok) throw c.error!;
        await Vpn.instance.up(wgConfig);
      } else {
        await Vpn.instance.down();
      }
      vpnUp = await Vpn.instance.isUp();
      DnsResolver.instance.clearCache();
    } catch (e) {
      vpnError = e.toString();
      vpnUp = await Vpn.instance.isUp();
    }
    vpnBusy = false;
    notifyListeners();
  }

  DnsMode get dnsMode => DnsResolver.instance.mode;
  String get dnsCustom => DnsResolver.instance.custom;

  Future<void> setDns(DnsMode mode, String custom) async {
    final r = DnsResolver.instance;
    r.mode = mode;
    r.custom = custom.trim();
    r.clearCache();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('s_dns', mode.name);
      await p.setString('s_dns_custom', r.custom);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> _saveSettings() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt('s_quality', _maxQuality);
      await p.setInt('s_parallel', _concurrency);
      await p.setInt('s_conns', _connections);
      await p.setInt('s_pages', _maxPages);
      await p.setBool('s_wifi', _wifiOnly);
      await p.setBool('s_sched_on', _scheduleOn);
      await p.setInt('s_sched_start', _schedStart);
      await p.setInt('s_sched_end', _schedEnd);
      await p.setString('s_url', lastUrl);
    } catch (_) {}
  }

  Future<void> setCookie(String host, String? c) async {
    final v = (c == null || c.trim().isEmpty) ? null : c.trim();
    v == null ? scraper.cookies.remove(host) : scraper.cookies[host] = v;
    scraper.done.clear(); // links/sizes may differ when logged in
    scraper.failed.clear();
    scraper.retryFailed(const []);
    _refused.clear();
    _pump();
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString('s_cookies', jsonEncode(scraper.cookies));
    } catch (_) {}
    notifyListeners();
  }

  void rememberUrl(String url) {
    lastUrl = url;
    _saveSettings();
  }

  int _active = 0;

  /// Some videos need a login on every quality, so one refusal proves nothing.
  /// This many in a row from one origin means the download quota ran out: its
  /// waiting tasks are then held. Reset by a download, retry, add or cookie.
  static const refusalLimit = 10;
  final Map<String, int> _refused = {};
  bool _limited(String origin) => (_refused[origin] ?? 0) >= refusalLimit;

  // --- network policy -------------------------------------------------
  static const maxAttempts = 3;
  bool _wifiOnly = false;
  bool _onWifi = true;
  StreamSubscription<List<ConnectivityResult>>? _netSub;

  bool get wifiOnly => _wifiOnly;
  bool get blockedByWifi => _wifiOnly && !_onWifi;
  bool get blocked => blockedByWifi || outsideSchedule;

  // --- schedule: only download inside a daily time window --------------
  bool _scheduleOn = false;
  int _schedStart = 23 * 60; // minutes since midnight
  int _schedEnd = 6 * 60;
  Timer? _schedTimer;
  bool _wasBlocked = false;

  /// Clock source (replaceable in tests).
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  bool get scheduleOn => _scheduleOn;
  int get scheduleStart => _schedStart;
  int get scheduleEnd => _schedEnd;

  /// True when [now] (minutes since midnight) is inside [start, end).
  /// The window may wrap past midnight; start == end means always.
  static bool inWindow(int now, int start, int end) {
    if (start == end) return true;
    return start < end ? now >= start && now < end : now >= start || now < end;
  }

  bool get outsideSchedule {
    if (!_scheduleOn) return false;
    final n = clock();
    return !inWindow(n.hour * 60 + n.minute, _schedStart, _schedEnd);
  }

  void setSchedule({bool? on, int? start, int? end}) {
    _scheduleOn = on ?? _scheduleOn;
    _schedStart = start ?? _schedStart;
    _schedEnd = end ?? _schedEnd;
    _saveSettings();
    _watchSchedule();
    _enforceNet();
  }

  /// Re-checks the window every 30 s while the schedule is on.
  void _watchSchedule() {
    _schedTimer?.cancel();
    _schedTimer = null;
    _wasBlocked = blocked;
    if (!_scheduleOn) return;
    _schedTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (blocked != _wasBlocked) {
        _wasBlocked = blocked;
        _enforceNet();
      }
    });
  }

  set wifiOnly(bool v) {
    _wifiOnly = v;
    _saveSettings();
    _enforceNet();
  }

  bool _isWifi(List<ConnectivityResult> r) =>
      r.contains(ConnectivityResult.wifi) ||
      r.contains(ConnectivityResult.ethernet);

  Future<void> initNet() async {
    _onWifi = _isWifi(await Connectivity().checkConnectivity());
    _netSub = Connectivity().onConnectivityChanged.listen((r) {
      _onWifi = _isWifi(r);
      _enforceNet();
    });
    _enforceNet();
  }

  /// Pause running downloads when blocked, resume waiting ones otherwise.
  void _enforceNet() {
    _wasBlocked = blocked;
    if (blocked) {
      for (final t in tasks.where((t) => t.busy)) {
        t.pausedByNet = true;
        t.token?.cancel('nowifi');
      }
    } else {
      _pump();
    }
    notifyListeners();
  }

  QueueStats stats() {
    var active = 0, waiting = 0;
    var speed = 0.0, got = 0.0, all = 0.0;
    for (final t in tasks) {
      if (t.busy && t.status == Status.downloading) {
        active++;
        speed += t.speed;
        got += t.received;
        all += t.total;
      } else if (t.status == Status.waiting || t.status == Status.resolving) {
        waiting++;
        final l = scraper.done[t.video.id];
        final mb = l == null ? null : Scraper.pick(l, maxQuality)?.mb;
        if (mb != null) all += mb * 1048576;
      }
    }
    final eta = speed > 0 && all > got ? ((all - got) / speed).ceil() : null;
    return QueueStats(active, waiting, speed, all > 0 ? got / all : 0, eta);
  }

  Future<Directory> outDir() async {
    final base =
        await getExternalStorageDirectory() ??
        await getApplicationDocumentsDirectory();
    final d = Directory('${base.path}/BulkDL');
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  bool _stale(File f) =>
      DateTime.now().difference(f.lastModifiedSync()).inDays >= 7;

  /// Removes `.part` files older than 7 days (fresh ones are resumable).
  Future<void> cleanupPartials() async {
    final d = await outDir();
    await for (final f in d.list()) {
      if (f is File && f.path.endsWith('.part') && _stale(f)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    }
  }

  static const _qKey = 'queue_v1';

  Future<void> _persist() async {
    try {
      final p = await SharedPreferences.getInstance();
      await p.setString(
        _qKey,
        jsonEncode([
          for (final t in tasks)
            {
              'id': t.video.id,
              'path': t.video.path,
              'origin': t.video.origin,
              'title': t.video.title,
              'thumb': t.video.thumb,
              'extractor': t.video.extractor,
              'url': t.video.url,
              'status': t.status.name,
              'quality': t.quality,
              'file': t.file,
            },
        ]),
      );
    } catch (_) {}
  }

  /// Reloads the queue from the last session. Unfinished tasks come back
  /// as canceled so the user can resume them (partial files are kept).
  Future<void> restore() async {
    try {
      final p = await SharedPreferences.getInstance();
      final raw = p.getString(_qKey);
      if (raw == null) return;
      for (final m in jsonDecode(raw) as List) {
        final v = VideoItem(
          id: m['id'],
          path: m['path'],
          origin: m['origin'] ?? 'https://www.eporner.com',
          title: m['title'],
          thumb: m['thumb'],
          extractor: m['extractor'] ?? 'eporner',
          url: m['url'],
        );
        if (tasks.any((t) => t.video.id == v.id)) continue;
        final t = Task(v)..quality = m['quality'];
        if (m['status'] == 'done' && m['file'] != null) {
          if (!await lib.exists(m['file'])) continue;
          t.file = m['file'];
          t.status = Status.done;
          t.progress = 1;
        } else {
          t.status = Status.canceled;
        }
        tasks.add(t);
      }
      notifyListeners();
    } catch (_) {}
  }

  void add(Iterable<VideoItem> items) {
    for (final v in items) {
      if (tasks.any((t) => t.video.id == v.id)) continue;
      tasks.add(Task(v));
      _refused.remove(v.origin);
    }
    notifyListeners();
    _persist();
    _pump();
  }

  void cancel(Task t) {
    t.token?.cancel('canceled');
    if (t.status == Status.waiting) t.update(s: Status.canceled);
  }

  void retry(Task t) {
    // Old run still unwinding: ignore; it ends in a retryable state soon.
    if (t.busy) return;
    if (t.status != Status.failed && t.status != Status.canceled) return;
    t.attempts = 0;
    _refused.remove(t.video.origin);
    t.update(s: Status.waiting, p: 0);
    _pump();
  }

  void clearFinished() {
    tasks.removeWhere(
      (t) =>
          !t.busy &&
          (t.status == Status.done ||
              t.status == Status.canceled ||
              t.status == Status.failed),
    );
    notifyListeners();
    _persist();
  }

  @override
  void dispose() {
    _netSub?.cancel();
    _schedTimer?.cancel();
    _tick?.cancel();
    super.dispose();
  }

  Timer? _tick;

  /// 1 Hz refresh of aggregate stats/notification while anything runs.
  void _syncTicker() {
    if (_active > 0) {
      _tick ??= Timer.periodic(
        const Duration(seconds: 1),
        (_) => notifyListeners(),
      );
    } else {
      _tick?.cancel();
      _tick = null;
    }
  }

  void _pump() {
    if (blocked) return;
    while (_active < concurrency) {
      final next = tasks
          .where((t) => t.status == Status.waiting && !_limited(t.video.origin))
          .firstOrNull;
      if (next == null) break; // still start the 1 Hz ticker below
      _active++;
      next.busy = true;
      next.status = Status.resolving;
      _run(next).whenComplete(() {
        _active--;
        _pump();
        _syncTicker();
      });
    }
    _syncTicker();
  }

  Future<void> _run(Task t) async {
    final token = t.token = CancelToken();
    t.update(s: Status.resolving);
    var end = Status.failed;
    String? err;
    try {
      var links = await scraper.links(t.video);
      if (MitakuExtractor.needsSniff(t.video)) {
        await MitakuExtractor.sniff(t.video);
        scraper.done.remove(t.video.id);
        links = await scraper.links(t.video);
      }
      if (token.isCancelled) throw _Canceled();
      final cands = Scraper.candidates(links, maxQuality);
      if (cands.isEmpty) throw 'No download link';
      final dir = await outDir();

      // Already in the public library: skip.
      final known = await lib.find(t.video.id);
      if (known != null) {
        t.quality = known.quality;
        t.file = known.uri;
        t.progress = 1;
        end = Status.done;
        return;
      }

      // Already downloaded at one of the wanted qualities: skip.
      for (final c in cands) {
        if (!_legacy(t.video)) break; // others: unique names, library check
        final f = File('${dir.path}/${legacyName(t.video, c.quality)}');
        if (await f.exists() && await f.length() > 0) {
          t.quality = c.quality;
          t.file = f.path;
          t.progress = 1;
          end = Status.done;
          return;
        }
      }

      // High qualities may redirect to a login page: skip to the next one.
      // A leftover .part file is resumed with an HTTP Range request.
      ResponseBody? body;
      DownloadLink? link;
      var offset = 0;
      String? fname;
      var isHls = false;
      var canRange = false;
      String? realUrl;
      for (final c in cands) {
        final cname = await targetName(dir, t.video, c);
        if (c.hls) {
          link = c;
          fname = cname;
          isHls = true;
          break;
        }
        final pf = File('${dir.path}/$cname.part');
        var have = await pf.exists() ? await pf.length() : 0;
        Response<ResponseBody> r;
        while (true) {
          r = await scraper.dio.get<ResponseBody>(
            c.url,
            cancelToken: token,
            options: Options(
              responseType: ResponseType.stream,
              headers: have > 0 ? {'Range': 'bytes=$have-'} : null,
              validateStatus: (s) => s != null && (s < 300 || s == 416),
            ),
          );
          if (r.statusCode == 416) {
            // Stale/oversized partial: start over.
            await pf.delete();
            have = 0;
            continue;
          }
          break;
        }
        final type = r.headers.value('content-type') ?? '';
        if (type.contains('text/html')) {
          await r.data!.stream.listen((_) {}).cancel();
          continue;
        }
        body = r.data;
        realUrl = r.realUri.toString(); // after redirects: chunks skip /dload/
        canRange = (r.headers.value('accept-ranges') ?? '')
            .toLowerCase()
            .contains('bytes');
        link = c;
        fname = cname;
        offset = r.statusCode == 206 ? have : 0; // 200 = server ignored Range
        break;
      }
      if (link == null || (body == null && !isHls)) {
        final o = t.video.origin;
        if (t.video.extractor == 'eporner') {
          _refused[o] = (_refused[o] ?? 0) + 1;
          if (_limited(o)) {
            throw 'Site download limit likely reached. Queue for this site is '
                'paused; retry later, change IP or set a cookie';
          }
        }
        throw 'Login required (no free quality available)';
      }
      _refused.remove(t.video.origin);

      t.quality = link.quality;
      var name = fname!;
      var path = '${dir.path}/$name';
      var mime = mimeFor(link.ext);
      if (isHls) {
        // Segments are fetched and joined; no resume (restarts from zero).
        final part = '$path.part';
        t.startMeter(0, 0);
        t.update(s: Status.downloading, p: 0);
        final ext = await downloadHls(
          scraper.dio,
          link.url,
          File(part),
          token: token,
          parallel: _connections,
          onProgress: (done, total, bytes) {
            t.sample(bytes);
            t.update(p: done / total);
          },
        );
        if (ext != extOf(name)) {
          name = '${stemOf(name)}.$ext';
          path = '${dir.path}/$name';
          mime = mimeFor(ext);
        }
        await File(part).rename(path);
      } else {
        final part = '$path.part';
        final len = body!.contentLength;
        final total = len > 0 ? len + offset : 0;
        var received = offset;
        t.startMeter(received, total);
        t.update(s: Status.downloading, p: total > 0 ? received / total : 0);
        final sw = Stopwatch()..start();
        try {
          var multi = false;
          var stream = body.stream;
          if (canRange && offset == 0 && total >= 2 * 1048576) {
            // Server supports Range: split across up to 64 connections.
            await stream.listen((_) {}).cancel();
            try {
              await downloadRanged(
                scraper.dio,
                realUrl ?? link.url,
                File(part),
                total,
                token: token,
                connections: _connections,
                onProgress: (n) {
                  received = n;
                  t.sample(n);
                  t.update(p: n / total);
                },
              );
              multi = true;
            } on RangeUnsupported {
              final r = await scraper.dio.get<ResponseBody>(
                link.url,
                cancelToken: token,
                options: Options(responseType: ResponseType.stream),
              );
              stream = r.data!.stream;
              received = 0;
            }
          }
          if (!multi) {
            final sink = File(part)
                .openWrite(mode: offset > 0 ? FileMode.append : FileMode.write);
            try {
              await for (final chunk in stream) {
                sink.add(chunk);
                received += chunk.length;
                t.sample(received);
                if (total > 0) t.update(p: received / total);
              }
            } finally {
              await sink.close();
            }
          }
        } finally {
          final secs = sw.elapsedMilliseconds / 1000;
          final mb = (received - offset) / 1048576;
          debugPrint(
            'SPEED ${mb.toStringAsFixed(1)}MB in '
            '${secs.toStringAsFixed(1)}s = '
            '${(mb / (secs > 0 ? secs : 1)).toStringAsFixed(2)}MB/s '
            '${link.quality} ${Uri.parse(link.url).host}',
          );
        }
        if (total > 0 && received != total) {
          t.transient = true;
          throw 'Incomplete download ($received/$total bytes)';
        }
        await File(part).rename(path);
      }
      t.file = path;
      // Move to public Movies/BulkDL so it shows in the gallery.
      final uri = await lib.export(path, name, mime);
      if (uri != null) {
        await File(path).delete();
        await lib.add(t.video.id, uri, link.quality);
        t.file = uri;
      }
      t.progress = 1;
      end = Status.done;
    } on _Canceled {
      end = Status.canceled;
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) {
        end = Status.canceled;
      } else {
        err = _dioMessage(e);
        t.transient = isTransient(e);
      }
    } on HlsException catch (e) {
      err = e.message;
    } on Object catch (e) {
      if (e is HttpException ||
          e is SocketException ||
          e is TimeoutException ||
          e is HandshakeException) {
        err = friendlyError(e);
        t.transient = true;
      } else {
        err = '$e';
      }
    } finally {
      t.busy = false;
      t.speed = 0;
      if (end == Status.canceled && t.pausedByNet) {
        end = Status.waiting; // resumes (Range) once Wi-Fi is back
      }
      t.pausedByNet = false;
      if (end == Status.done) t.attempts = 0;
      if (end == Status.failed && t.transient && t.attempts < maxAttempts) {
        t.attempts++;
        final wait = [2, 6, 15][t.attempts - 1];
        err = '$err — retry ${t.attempts}/$maxAttempts in ${wait}s';
        Future.delayed(Duration(seconds: wait), () {
          if (t.status == Status.failed && !t.busy) {
            _pump();
          }
        });
      }
      t.transient = false;
      t.update(s: end, e: err);
      notifyListeners();
      _persist();
    }
  }

  @visibleForTesting
  bool isTransient(DioException e) {
    switch (e.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.receiveTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.connectionError:
        return true;
      case DioExceptionType.badResponse:
        final c = e.response?.statusCode ?? 0;
        return c >= 500 || c == 429;
      default:
        return false;
    }
  }

  String _dioMessage(DioException e) => friendlyError(e);

  bool _legacy(VideoItem v) => v.extractor == 'eporner';

  /// File name to write [l] of [v] to inside [dir]. Legacy sites use a fixed
  /// name; others get `name.ext`, `name (1).ext`... skipping finished files
  /// but reusing a leftover `.part` (resume).
  @visibleForTesting
  Future<String> targetName(Directory dir, VideoItem v, DownloadLink l) async {
    if (_legacy(v)) return legacyName(v, l.quality);
    final base = sanitize(l.fileName ?? '${v.title}.${l.ext}');
    final stem = stemOf(base), ext = extOf(base).isEmpty ? l.ext : extOf(base);
    for (var n = 0; n < 1000; n++) {
      final name = numbered(stem, ext, n);
      if (await File('${dir.path}/$name.part').exists()) return name;
      if (!await File('${dir.path}/$name').exists()) return name;
    }
    return numbered(stem, ext, DateTime.now().millisecondsSinceEpoch);
  }
}
