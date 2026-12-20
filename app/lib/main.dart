import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:path_provider/path_provider.dart';

// ---------------- helpers ----------------
String dur(int s) {
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, x = s % 60;
  final xs = x.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$xs' : '$m:$xs';
}

String paceStr(int secs, double meters) {
  if (meters < 10) return '--';
  final p = secs / (meters / 1000);
  return '${p ~/ 60}:${(p % 60).floor().toString().padLeft(2, '0')} /km';
}

String kmStr(double m) => (m / 1000).toStringAsFixed(2);

String numStr(dynamic v) {
  final d = (v as num).toDouble();
  return d == d.roundToDouble() ? d.toInt().toString() : d.toString();
}

String dateStr(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  const mo = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return '${d.day} ${mo[d.month - 1]} ${d.year}, ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}

double e1rm(num w, num r) => w * (1 + r / 30);

int volume(Map<String, dynamic> log) {
  double v = 0;
  for (final e in (log['ex'] as List)) {
    for (final s in (e['sets'] as List)) {
      v += (s['w'] as num) * (s['r'] as num);
    }
  }
  return v.round();
}

Widget stat(String label, String value) => Column(children: [
      Text(value, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
      Text(label),
    ]);

Future<bool> confirmDlg(BuildContext context, String msg) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(content: Text(msg), actions: [
      TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
      TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
    ]),
  );
  return r ?? false;
}

// ---------------- storage ----------------
class Store extends ChangeNotifier {
  static final Store i = Store._();
  Store._();

  List<Map<String, dynamic>> templates = [], logs = [], acts = [];
  List<String> exercises = [];
  late File _f;
  Map<String, dynamic> cfg = {};
  Set<String> synced = {};

  static const defaults = [
    'Squat', 'Bench Press', 'Deadlift', 'Overhead Press', 'Barbell Row', 'Pull Up',
    'Romanian Deadlift', 'Lat Pulldown', 'Incline Dumbbell Press', 'Dumbbell Curl',
    'Triceps Pushdown', 'Leg Press', 'Lunge', 'Plank'
  ];

  List<Map<String, dynamic>> _l(dynamic x) =>
      List<Map<String, dynamic>>.from(((x ?? []) as List).map((e) => Map<String, dynamic>.from(e as Map)));

  Future<void> load() async {
    final d = await getApplicationDocumentsDirectory();
    _f = File('${d.path}/train.json');
    try {
      if (await _f.exists()) {
        final m = jsonDecode(await _f.readAsString()) as Map<String, dynamic>;
        templates = _l(m['templates']);
        logs = _l(m['logs']);
        acts = _l(m['acts']);
        exercises = List<String>.from((m['exercises'] ?? []) as List);
        cfg = Map<String, dynamic>.from((m['cfg'] ?? {}) as Map);
        synced = Set<String>.from((m['synced'] ?? []) as List);
      }
    } catch (_) {}
    if (exercises.isEmpty) exercises = List<String>.from(defaults);
  }

  Future<void> save() async {
    await _f.writeAsString(jsonEncode({
      'templates': templates,
      'logs': logs,
      'acts': acts,
      'exercises': exercises,
      'cfg': cfg,
      'synced': synced.toList(),
    }));
    notifyListeners();
  }
}

// ---------------- cloud sync (same Supabase project as the tracker website) ----------------
class Cloud {
  static String? _access;
  static DateTime _exp = DateTime(2000);

  static bool get on => ((Store.i.cfg['refresh'] ?? '') as String).isNotEmpty;

  static Future<dynamic> _req(String method, String path,
      {Object? body, Map<String, String>? headers, String? bearer}) async {
    final base = (Store.i.cfg['url'] as String).replaceAll(RegExp(r'/+$'), '');
    final c = HttpClient();
    try {
      final r = await c.openUrl(method, Uri.parse('$base$path'));
      r.headers.set('apikey', Store.i.cfg['key'] as String);
      r.headers.contentType = ContentType.json;
      if (bearer != null) r.headers.set('Authorization', 'Bearer $bearer');
      headers?.forEach((k, v) => r.headers.set(k, v));
      if (body != null) r.add(utf8.encode(jsonEncode(body)));
      final resp = await r.close();
      final text = await resp.transform(utf8.decoder).join();
      if (resp.statusCode >= 300) throw 'HTTP ${resp.statusCode}: $text';
      return text.isEmpty ? null : jsonDecode(text);
    } finally {
      c.close();
    }
  }

  static void _store(dynamic res) {
    final r = res as Map<String, dynamic>;
    _access = r['access_token'] as String;
    _exp = DateTime.now().add(Duration(seconds: (r['expires_in'] as num).toInt() - 60));
    Store.i.cfg['refresh'] = r['refresh_token'];
    Store.i.cfg['uid'] = (r['user'] as Map)['id'];
  }

  static Future<void> signIn(String email, String pw) async {
    final r = await _req('POST', '/auth/v1/token?grant_type=password', body: {'email': email, 'password': pw});
    _store(r);
  }

  static void signOut() {
    _access = null;
    Store.i.cfg['refresh'] = '';
    Store.i.cfg['uid'] = '';
    Store.i.synced.clear();
  }

  static Future<String> _token() async {
    if (_access != null && DateTime.now().isBefore(_exp)) return _access!;
    final r = await _req('POST', '/auth/v1/token?grant_type=refresh_token', body: {'refresh_token': Store.i.cfg['refresh']});
    _store(r);
    await Store.i.save();
    return _access!;
  }

  static Future<String> sync() async {
    if (!on) return 'Not signed in';
    try {
      final tok = await _token();
      final uid = Store.i.cfg['uid'];
      final rows = <Map<String, dynamic>>[];
      for (final l in Store.i.logs) {
        final k = 'L${l['id']}';
        if (Store.i.synced.contains(k)) continue;
        rows.add({
          'user_id': uid,
          'id': k,
          'kind': 'lift',
          'start_ms': l['start'],
          'summary': {
            'name': l['name'],
            'secs': ((l['end'] as num) - (l['start'] as num)) ~/ 1000,
            'kg': volume(l),
            'n': (l['ex'] as List).length,
          },
          'data': l,
        });
      }
      for (final a in Store.i.acts) {
        final k = 'A${a['id']}';
        if (Store.i.synced.contains(k)) continue;
        rows.add({
          'user_id': uid,
          'id': k,
          'kind': 'act',
          'start_ms': a['start'],
          'summary': {'type': a['type'], 'secs': a['secs'], 'meters': a['meters']},
          'data': a,
        });
      }
      for (var i = 0; i < rows.length; i += 20) {
        final chunk = rows.sublist(i, math.min(i + 20, rows.length));
        await _req('POST', '/rest/v1/train_logs?on_conflict=user_id,id',
            body: chunk, bearer: tok, headers: {'Prefer': 'resolution=merge-duplicates,return=minimal'});
        for (final r in chunk) {
          Store.i.synced.add(r['id'] as String);
        }
      }
      await Store.i.save();
      return rows.isEmpty ? 'Everything is already synced' : 'Synced ${rows.length} item${rows.length == 1 ? '' : 's'}';
    } catch (e) {
      return 'Sync failed: $e';
    }
  }

  static Future<void> remove(String key) async {
    Store.i.synced.remove(key);
    if (!on) return;
    try {
      await _req('DELETE', '/rest/v1/train_logs?id=eq.$key', bearer: await _token());
    } catch (_) {}
  }
}

class SyncPage extends StatefulWidget {
  const SyncPage({super.key});
  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  final urlC = TextEditingController(),
      keyC = TextEditingController(),
      emC = TextEditingController(),
      pwC = TextEditingController();
  String msg = '';
  bool busy = false;

  @override
  void initState() {
    super.initState();
    final c = Store.i.cfg;
    urlC.text = (c['url'] ?? '') as String;
    keyC.text = (c['key'] ?? '') as String;
    emC.text = (c['email'] ?? '') as String;
  }

  Future<void> _run(Future<String> Function() f) async {
    setState(() {
      busy = true;
      msg = '';
    });
    String r;
    try {
      r = await f();
    } catch (e) {
      r = '$e';
    }
    if (mounted) {
      setState(() {
        busy = false;
        msg = r;
      });
    }
  }

  Future<String> _signIn() async {
    Store.i.cfg['url'] = urlC.text.trim();
    Store.i.cfg['key'] = keyC.text.trim();
    Store.i.cfg['email'] = emC.text.trim();
    await Cloud.signIn(emC.text.trim(), pwC.text);
    await Store.i.save();
    final r = await Cloud.sync();
    return 'Signed in. $r';
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Sync to tracker')),
        body: ListView(padding: const EdgeInsets.all(16), children: [
          const Text(
              'Use the same Supabase project and login as your tracker website. Your lifts and activities then show up in its Train section.'),
          const SizedBox(height: 12),
          TextField(controller: urlC, decoration: const InputDecoration(labelText: 'Supabase project URL')),
          TextField(controller: keyC, decoration: const InputDecoration(labelText: 'Publishable (anon) key')),
          TextField(
              controller: emC,
              keyboardType: TextInputType.emailAddress,
              decoration: const InputDecoration(labelText: 'Email')),
          TextField(controller: pwC, obscureText: true, decoration: const InputDecoration(labelText: 'Password')),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: busy ? null : () => _run(_signIn),
            child: Text(Cloud.on ? 'Sign in again and sync' : 'Sign in and sync'),
          ),
          if (Cloud.on) ...[
            const SizedBox(height: 8),
            OutlinedButton(onPressed: busy ? null : () => _run(Cloud.sync), child: const Text('Sync now')),
            TextButton(
              onPressed: busy
                  ? null
                  : () async {
                      Cloud.signOut();
                      await Store.i.save();
                      if (mounted) setState(() => msg = 'Signed out');
                    },
              child: const Text('Sign out'),
            ),
          ],
          const SizedBox(height: 12),
          if (busy) const LinearProgressIndicator(),
          Text(msg),
        ]),
      );
}

// ---------------- GPS tracker (keeps running with the screen locked) ----------------
enum TState { idle, running, paused }

class Tracker extends ChangeNotifier {
  static final Tracker i = Tracker._();
  Tracker._();

  TState state = TState.idle;
  String type = 'Run';
  final List<List<double>> pts = [];
  double meters = 0;
  int _acc = 0;
  DateTime? _since, startedAt;
  StreamSubscription<Position>? _sub;
  Timer? _ui;
  Position? _last;
  String? error;

  int get secs => _acc + (_since == null ? 0 : DateTime.now().difference(_since!).inSeconds);

  Future<bool> start(String t) async {
    error = null;
    if (!await Geolocator.isLocationServiceEnabled()) {
      error = 'Turn on location services first.';
      notifyListeners();
      return false;
    }
    var p = await Geolocator.checkPermission();
    if (p == LocationPermission.denied) p = await Geolocator.requestPermission();
    if (p == LocationPermission.denied || p == LocationPermission.deniedForever) {
      error = 'Location permission is needed. Allow it in Settings > Apps > Train > Permissions.';
      notifyListeners();
      return false;
    }
    type = t;
    pts.clear();
    meters = 0;
    _acc = 0;
    _last = null;
    startedAt = DateTime.now();
    _since = startedAt;
    state = TState.running;
    final LocationSettings settings = Platform.isAndroid
        ? AndroidSettings(
            accuracy: LocationAccuracy.best,
            distanceFilter: 5,
            intervalDuration: const Duration(seconds: 2),
            foregroundNotificationConfig: const ForegroundNotificationConfig(
              notificationTitle: 'Recording activity',
              notificationText: 'Train is tracking your route',
              enableWakeLock: true,
              setOngoing: true,
            ),
          )
        : const LocationSettings(accuracy: LocationAccuracy.best, distanceFilter: 5);
    _sub = Geolocator.getPositionStream(locationSettings: settings).listen(_onPos, onError: (e) {
      error = 'GPS problem: $e';
      notifyListeners();
    });
    _ui = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
    notifyListeners();
    return true;
  }

  void _onPos(Position p) {
    if (state != TState.running) return;
    if (p.accuracy > 25) return;
    if (_last != null) {
      final d = Geolocator.distanceBetween(_last!.latitude, _last!.longitude, p.latitude, p.longitude);
      if (d > 300) return; // ignore GPS jumps
      meters += d;
    }
    _last = p;
    pts.add([p.latitude, p.longitude, DateTime.now().millisecondsSinceEpoch.toDouble()]);
    notifyListeners();
  }

  void pause() {
    if (state != TState.running) return;
    _acc = secs;
    _since = null;
    state = TState.paused;
    _sub?.pause();
    notifyListeners();
  }

  void resume() {
    if (state != TState.paused) return;
    _since = DateTime.now();
    _last = null;
    state = TState.running;
    _sub?.resume();
    notifyListeners();
  }

  Future<bool> finish() async {
    final total = secs, m = meters;
    await _sub?.cancel();
    _ui?.cancel();
    _sub = null;
    _ui = null;
    final startMs = startedAt!.millisecondsSinceEpoch;
    final all = List<List<double>>.from(pts);
    state = TState.idle;
    _since = null;
    _acc = 0;
    pts.clear();
    meters = 0;
    notifyListeners();
    if (m < 20) return false;
    final step = math.max(1, (all.length / 1500).ceil());
    final route = <List<double>>[];
    for (var i = 0; i < all.length; i += step) {
      route.add([all[i][0], all[i][1]]);
    }
    Store.i.acts.add({'id': startMs, 'type': type, 'start': startMs, 'secs': total, 'meters': m, 'pts': route});
    await Store.i.save();
    Cloud.sync();
    return true;
  }
}

// ---------------- route drawing ----------------
class RoutePainter extends CustomPainter {
  final List<dynamic> pts;
  final Color color;
  final double stroke;
  RoutePainter(this.pts, this.color, {this.stroke = 3});

  @override
  void paint(Canvas c, Size s) {
    if (pts.length < 2) return;
    double minLa = 90, maxLa = -90, minLo = 180, maxLo = -180;
    for (final p in pts) {
      final la = (p[0] as num).toDouble(), lo = (p[1] as num).toDouble();
      minLa = math.min(minLa, la);
      maxLa = math.max(maxLa, la);
      minLo = math.min(minLo, lo);
      maxLo = math.max(maxLo, lo);
    }
    final k = math.cos((minLa + maxLa) / 2 * math.pi / 180);
    final w = (maxLo - minLo) * k, h = maxLa - minLa;
    final sc = math.min((s.width - 16) / (w <= 0 ? 1e-9 : w), (s.height - 16) / (h <= 0 ? 1e-9 : h));
    if (!sc.isFinite || sc <= 0) return;
    final ox = (s.width - w * sc) / 2, oy = (s.height - h * sc) / 2;
    final path = Path();
    Offset? first, lastPt;
    for (var i = 0; i < pts.length; i++) {
      final x = ox + ((pts[i][1] as num).toDouble() - minLo) * k * sc;
      final y = oy + (maxLa - (pts[i][0] as num).toDouble()) * sc;
      if (i == 0) {
        path.moveTo(x, y);
        first = Offset(x, y);
      } else {
        path.lineTo(x, y);
      }
      lastPt = Offset(x, y);
    }
    c.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeJoin = StrokeJoin.round
          ..strokeCap = StrokeCap.round);
    if (first != null) c.drawCircle(first, stroke + 1, Paint()..color = Colors.green);
    if (lastPt != null) c.drawCircle(lastPt, stroke + 1, Paint()..color = Colors.red);
  }

  @override
  bool shouldRepaint(covariant RoutePainter old) => true;
}

// ---------------- exercise picker ----------------
Future<String?> pickExercise(BuildContext context) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) {
      String q = '';
      return StatefulBuilder(builder: (ctx, setS) {
        final list = Store.i.exercises.where((e) => e.toLowerCase().contains(q.toLowerCase())).toList()..sort();
        final canAdd = q.trim().isNotEmpty && !Store.i.exercises.any((e) => e.toLowerCase() == q.trim().toLowerCase());
        return SizedBox(
          height: MediaQuery.of(ctx).size.height * 0.8,
          child: Padding(
            padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.all(12),
                child: TextField(
                  autofocus: true,
                  decoration: const InputDecoration(hintText: 'Search or type a new exercise', prefixIcon: Icon(Icons.search)),
                  onChanged: (v) => setS(() => q = v),
                ),
              ),
              if (canAdd)
                ListTile(
                  leading: const Icon(Icons.add),
                  title: Text('Create "${q.trim()}"'),
                  onTap: () async {
                    final name = q.trim();
                    Store.i.exercises.add(name);
                    await Store.i.save();
                    if (ctx.mounted) Navigator.pop(ctx, name);
                  },
                ),
              Expanded(child: ListView(children: [for (final e in list) ListTile(title: Text(e), onTap: () => Navigator.pop(ctx, e))])),
            ]),
          ),
        );
      });
    },
  );
}

// ---------------- app ----------------
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Store.i.load();
  Cloud.sync();
  runApp(const App());
}

class App extends StatelessWidget {
  const App({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Train',
        debugShowCheckedModeBanner: false,
        themeMode: ThemeMode.system,
        theme: ThemeData(colorSchemeSeed: const Color(0xFF00B37A), useMaterial3: true),
        darkTheme: ThemeData(colorSchemeSeed: const Color(0xFF19E3A0), brightness: Brightness.dark, useMaterial3: true),
        home: const Home(),
      );
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int i = 0;
  @override
  Widget build(BuildContext context) => Scaffold(
        body: IndexedStack(index: i, children: const [LiftPage(), RecordPage(), FeedPage()]),
        bottomNavigationBar: NavigationBar(
          selectedIndex: i,
          onDestinationSelected: (v) => setState(() => i = v),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.fitness_center), label: 'Lift'),
            NavigationDestination(icon: Icon(Icons.directions_run), label: 'Record'),
            NavigationDestination(icon: Icon(Icons.timeline), label: 'Activity'),
          ],
        ),
      );
}

// ---------------- LIFT tab ----------------
class LiftPage extends StatelessWidget {
  const LiftPage({super.key});

  void _start(BuildContext c, [Map<String, dynamic>? t]) =>
      Navigator.push(c, MaterialPageRoute(builder: (_) => WorkoutPage(template: t)));

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Lift'), actions: [
          IconButton(
            icon: const Icon(Icons.cloud_outlined),
            tooltip: 'Sync to tracker',
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SyncPage())),
          ),
        ]),
        body: ListenableBuilder(
          listenable: Store.i,
          builder: (context, _) {
            final s = Store.i;
            return ListView(padding: const EdgeInsets.all(12), children: [
              Row(children: [
                Expanded(
                    child: FilledButton.icon(
                        onPressed: () => _start(context),
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('Start empty workout'))),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TemplatePage())),
                    icon: const Icon(Icons.add),
                    label: const Text('Template')),
              ]),
              const SizedBox(height: 16),
              Text('Templates', style: Theme.of(context).textTheme.titleMedium),
              if (s.templates.isEmpty)
                const Padding(
                    padding: EdgeInsets.all(12),
                    child: Text('No templates yet. Create one, or finish a workout and save it as a template.')),
              for (final t in s.templates)
                Card(
                  child: ListTile(
                    title: Text(t['name'] as String),
                    subtitle: Text((t['ex'] as List).map((e) => '${e['name']} x${e['sets']}').join(' · '),
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    onTap: () => _start(context, t),
                    trailing: PopupMenuButton<String>(
                      onSelected: (v) async {
                        if (v == 'edit') {
                          Navigator.push(context, MaterialPageRoute(builder: (_) => TemplatePage(t: t)));
                        } else if (await confirmDlg(context, 'Delete this template?')) {
                          s.templates.remove(t);
                          s.save();
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(value: 'edit', child: Text('Edit')),
                        PopupMenuItem(value: 'del', child: Text('Delete')),
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Text('History', style: Theme.of(context).textTheme.titleMedium),
              if (s.logs.isEmpty) const Padding(padding: EdgeInsets.all(12), child: Text('No workouts yet.')),
              for (final l in s.logs.reversed.take(40))
                Card(
                  child: ListTile(
                    title: Text(l['name'] as String),
                    subtitle: Text(
                        '${dateStr(l['start'] as int)} · ${(l['ex'] as List).length} exercises · ${volume(l)} kg'),
                    trailing: IconButton(
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () async {
                        if (await confirmDlg(context, 'Delete this workout?')) {
                          s.logs.remove(l);
                          Cloud.remove('L${l['id']}');
                          s.save();
                        }
                      },
                    ),
                  ),
                ),
            ]);
          },
        ),
      );
}

// ---------------- template editor ----------------
class TemplatePage extends StatefulWidget {
  final Map<String, dynamic>? t;
  const TemplatePage({super.key, this.t});
  @override
  State<TemplatePage> createState() => _TemplatePageState();
}

class _TemplatePageState extends State<TemplatePage> {
  final nameC = TextEditingController();
  final List<Map<String, dynamic>> items = [];

  @override
  void initState() {
    super.initState();
    if (widget.t != null) {
      nameC.text = widget.t!['name'] as String;
      for (final e in (widget.t!['ex'] as List)) {
        items.add({'name': e['name'], 'sets': (e['sets'] as num).toInt()});
      }
    }
  }

  Future<void> _save() async {
    if (nameC.text.trim().isEmpty || items.isEmpty) return;
    final data = {'name': nameC.text.trim(), 'ex': items};
    if (widget.t != null) {
      widget.t!['name'] = data['name'];
      widget.t!['ex'] = data['ex'];
    } else {
      Store.i.templates.add({'id': DateTime.now().millisecondsSinceEpoch, ...data});
    }
    await Store.i.save();
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(
          title: Text(widget.t == null ? 'New template' : 'Edit template'),
          actions: [TextButton(onPressed: _save, child: const Text('Save'))],
        ),
        body: ListView(padding: const EdgeInsets.all(12), children: [
          TextField(controller: nameC, decoration: const InputDecoration(labelText: 'Template name (e.g. Push day)')),
          const SizedBox(height: 12),
          for (var i = 0; i < items.length; i++)
            Card(
              child: ListTile(
                title: Text(items[i]['name'] as String),
                subtitle: Row(children: [
                  IconButton(
                      icon: const Icon(Icons.remove_circle_outline),
                      onPressed: () => setState(() {
                            if ((items[i]['sets'] as int) > 1) items[i]['sets'] = (items[i]['sets'] as int) - 1;
                          })),
                  Text('${items[i]['sets']} sets'),
                  IconButton(
                      icon: const Icon(Icons.add_circle_outline),
                      onPressed: () => setState(() => items[i]['sets'] = (items[i]['sets'] as int) + 1)),
                ]),
                trailing: IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => items.removeAt(i))),
              ),
            ),
          OutlinedButton.icon(
            icon: const Icon(Icons.add),
            label: const Text('Add exercise'),
            onPressed: () async {
              final n = await pickExercise(context);
              if (n != null) setState(() => items.add({'name': n, 'sets': 3}));
            },
          ),
        ]),
      );
}

// ---------------- live workout ----------------
class _Set {
  final w = TextEditingController(), r = TextEditingController();
  bool done = false;
  String prev = '';
}

class _Ex {
  final String name;
  final List<_Set> sets = [];
  _Ex(this.name);
}

class WorkoutPage extends StatefulWidget {
  final Map<String, dynamic>? template;
  const WorkoutPage({super.key, this.template});
  @override
  State<WorkoutPage> createState() => _WorkoutPageState();
}

class _WorkoutPageState extends State<WorkoutPage> {
  final List<_Ex> ex = [];
  final DateTime start = DateTime.now();
  late String name;
  Timer? _t;
  int rest = 0;

  @override
  void initState() {
    super.initState();
    name = (widget.template?['name'] ?? 'Workout') as String;
    for (final e in ((widget.template?['ex'] ?? []) as List)) {
      final x = _Ex(e['name'] as String);
      for (var i = 0; i < (e['sets'] as num).toInt(); i++) {
        x.sets.add(_Set());
      }
      _fillPrev(x);
      ex.add(x);
    }
    _t = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => rest = rest > 0 ? rest - 1 : 0);
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    for (final e in ex) {
      for (final s in e.sets) {
        s.w.dispose();
        s.r.dispose();
      }
    }
    super.dispose();
  }

  void _fillPrev(_Ex x) {
    for (final l in Store.i.logs.reversed) {
      for (final e in (l['ex'] as List)) {
        if (e['name'] == x.name) {
          final ps = e['sets'] as List;
          for (var i = 0; i < x.sets.length && i < ps.length; i++) {
            x.sets[i].prev = '${numStr(ps[i]['w'])}x${ps[i]['r']}';
          }
          return;
        }
      }
    }
  }

  bool _isPr(String name, List<Map<String, dynamic>> sets) {
    double best = 0;
    for (final l in Store.i.logs) {
      for (final e in (l['ex'] as List)) {
        if (e['name'] == name) {
          for (final s in (e['sets'] as List)) {
            best = math.max(best, e1rm(s['w'] as num, s['r'] as num));
          }
        }
      }
    }
    if (best == 0) return false;
    return sets.any((s) => e1rm(s['w'] as num, s['r'] as num) > best);
  }

  Map<String, dynamic>? _collect({bool onlyDone = true}) {
    final exs = <Map<String, dynamic>>[];
    for (final e in ex) {
      final sets = <Map<String, dynamic>>[];
      for (final s in e.sets) {
        final w = double.tryParse(s.w.text.trim()) ?? 0;
        final r = int.tryParse(s.r.text.trim()) ?? 0;
        if ((s.done || !onlyDone) && r > 0) sets.add({'w': w, 'r': r});
      }
      if (sets.isNotEmpty) exs.add({'name': e.name, 'sets': sets});
    }
    return exs.isEmpty ? null : {'ex': exs};
  }

  void _snack(String m) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));

  Future<void> _finish() async {
    final c = _collect();
    if (c == null) {
      _snack('Tick at least one completed set');
      return;
    }
    int prs = 0;
    for (final e in (c['ex'] as List)) {
      if (_isPr(e['name'] as String, List<Map<String, dynamic>>.from(e['sets'] as List))) prs++;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    Store.i.logs.add({'id': now, 'name': name, 'start': start.millisecondsSinceEpoch, 'end': now, 'ex': c['ex']});
    await Store.i.save();
    Cloud.sync();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(prs > 0 ? 'Workout saved. $prs new PR${prs > 1 ? 's' : ''}!' : 'Workout saved')));
    Navigator.pop(context);
  }

  Future<void> _saveTemplate() async {
    if (ex.isEmpty) return;
    final c = TextEditingController(text: name == 'Workout' ? '' : name);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Save as template'),
        content: TextField(controller: c, decoration: const InputDecoration(labelText: 'Template name')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok == true && c.text.trim().isNotEmpty) {
      Store.i.templates.add({
        'id': DateTime.now().millisecondsSinceEpoch,
        'name': c.text.trim(),
        'ex': [for (final e in ex) {'name': e.name, 'sets': e.sets.isEmpty ? 3 : e.sets.length}],
      });
      await Store.i.save();
      _snack('Template saved');
    }
  }

  Widget _field(TextEditingController c, String hint) => TextField(
        controller: c,
        keyboardType: const TextInputType.numberWithOptions(decimal: true),
        textAlign: TextAlign.center,
        decoration: InputDecoration(isDense: true, hintText: hint, border: const OutlineInputBorder()),
      );

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primaryContainer;
    return Scaffold(
      appBar: AppBar(
        title: Text('$name · ${dur(DateTime.now().difference(start).inSeconds)}'),
        actions: [
          TextButton(onPressed: _finish, child: const Text('Finish')),
          PopupMenuButton<String>(
            onSelected: (v) async {
              if (v == 'tpl') {
                _saveTemplate();
              } else if (await confirmDlg(context, 'Discard this workout?')) {
                if (mounted) Navigator.pop(context);
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'tpl', child: Text('Save as template')),
              PopupMenuItem(value: 'x', child: Text('Discard workout')),
            ],
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(12), children: [
        if (rest > 0)
          Card(
            child: ListTile(
              leading: const Icon(Icons.timer),
              title: Text('Rest ${dur(rest)}'),
              trailing: TextButton(onPressed: () => setState(() => rest = 0), child: const Text('Skip')),
            ),
          ),
        for (final e in ex)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Expanded(child: Text(e.name, style: Theme.of(context).textTheme.titleMedium)),
                  IconButton(icon: const Icon(Icons.close), onPressed: () => setState(() => ex.remove(e))),
                ]),
                const Row(children: [
                  SizedBox(width: 28, child: Text('SET')),
                  Expanded(flex: 2, child: Text('PREVIOUS')),
                  Expanded(flex: 2, child: Center(child: Text('KG'))),
                  SizedBox(width: 6),
                  Expanded(flex: 2, child: Center(child: Text('REPS'))),
                  SizedBox(width: 48),
                ]),
                for (var i = 0; i < e.sets.length; i++)
                  Container(
                    color: e.sets[i].done ? primary : null,
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: Row(children: [
                      SizedBox(width: 28, child: Text('${i + 1}')),
                      Expanded(flex: 2, child: Text(e.sets[i].prev.isEmpty ? '-' : e.sets[i].prev)),
                      Expanded(flex: 2, child: _field(e.sets[i].w, 'kg')),
                      const SizedBox(width: 6),
                      Expanded(flex: 2, child: _field(e.sets[i].r, 'reps')),
                      Checkbox(
                        value: e.sets[i].done,
                        onChanged: (v) => setState(() {
                          e.sets[i].done = v ?? false;
                          if (e.sets[i].done) rest = 90;
                        }),
                      ),
                    ]),
                  ),
                TextButton.icon(
                  icon: const Icon(Icons.add),
                  label: const Text('Add set'),
                  onPressed: () => setState(() {
                    e.sets.add(_Set());
                    _fillPrev(e);
                  }),
                ),
              ]),
            ),
          ),
        OutlinedButton.icon(
          icon: const Icon(Icons.add),
          label: const Text('Add exercise'),
          onPressed: () async {
            final n = await pickExercise(context);
            if (n != null) {
              final x = _Ex(n);
              x.sets.add(_Set());
              _fillPrev(x);
              setState(() => ex.add(x));
            }
          },
        ),
        const SizedBox(height: 40),
      ]),
    );
  }
}

// ---------------- RECORD tab ----------------
class RecordPage extends StatefulWidget {
  const RecordPage({super.key});
  @override
  State<RecordPage> createState() => _RecordPageState();
}

class _RecordPageState extends State<RecordPage> {
  String type = 'Run';

  Future<void> _finish() async {
    final saved = await Tracker.i.finish();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(saved ? 'Activity saved' : 'Too short to save (no distance recorded)')));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Record')),
        body: ListenableBuilder(
          listenable: Tracker.i,
          builder: (context, _) {
            final t = Tracker.i;
            if (t.state == TState.idle) {
              return ListView(padding: const EdgeInsets.all(16), children: [
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'Run', label: Text('Run'), icon: Icon(Icons.directions_run)),
                    ButtonSegment(value: 'Ride', label: Text('Ride'), icon: Icon(Icons.directions_bike)),
                    ButtonSegment(value: 'Walk', label: Text('Walk'), icon: Icon(Icons.directions_walk)),
                  ],
                  selected: {type},
                  onSelectionChanged: (s) => setState(() => type = s.first),
                ),
                const SizedBox(height: 40),
                SizedBox(
                  height: 72,
                  child: FilledButton(
                    onPressed: () => t.start(type),
                    child: Text('Start $type', style: const TextStyle(fontSize: 22)),
                  ),
                ),
                if (t.error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: Text(t.error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
                  ),
                const Padding(
                  padding: EdgeInsets.only(top: 24),
                  child: Text(
                      'Recording keeps going with the screen locked. When asked, allow location access and notifications.'),
                ),
              ]);
            }
            final paused = t.state == TState.paused;
            return Column(children: [
              const SizedBox(height: 24),
              Text(dur(t.secs), style: const TextStyle(fontSize: 64, fontWeight: FontWeight.bold)),
              Text(paused ? 'Paused' : t.type),
              const SizedBox(height: 16),
              Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                stat('Distance', '${kmStr(t.meters)} km'),
                stat('Avg pace', paceStr(t.secs, t.meters)),
              ]),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: CustomPaint(
                      painter: RoutePainter(t.pts, Theme.of(context).colorScheme.primary), size: Size.infinite),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Row(children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: paused ? t.resume : t.pause,
                      child: Text(paused ? 'Resume' : 'Pause'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: FilledButton(onPressed: _finish, child: const Text('Finish'))),
                ]),
              ),
            ]);
          },
        ),
      );
}

// ---------------- ACTIVITY tab ----------------
class FeedPage extends StatelessWidget {
  const FeedPage({super.key});

  Future<void> _manual(BuildContext context) async {
    String type = 'Run';
    final km = TextEditingController(), mins = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('Add activity'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            DropdownButton<String>(
              value: type,
              isExpanded: true,
              items: const [
                DropdownMenuItem(value: 'Run', child: Text('Run')),
                DropdownMenuItem(value: 'Ride', child: Text('Ride')),
                DropdownMenuItem(value: 'Walk', child: Text('Walk')),
              ],
              onChanged: (v) => setS(() => type = v ?? 'Run'),
            ),
            TextField(
                controller: km,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: const InputDecoration(labelText: 'Distance (km)')),
            TextField(
                controller: mins,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(labelText: 'Time (minutes)')),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
          ],
        ),
      ),
    );
    final d = double.tryParse(km.text) ?? 0, m = int.tryParse(mins.text) ?? 0;
    if (ok == true && d > 0 && m > 0) {
      final now = DateTime.now().millisecondsSinceEpoch;
      Store.i.acts.add({'id': now, 'type': type, 'start': now - m * 60000, 'secs': m * 60, 'meters': d * 1000, 'pts': []});
      await Store.i.save();
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('Activity')),
        floatingActionButton: FloatingActionButton.extended(
          onPressed: () => _manual(context),
          icon: const Icon(Icons.add),
          label: const Text('Add manually'),
        ),
        body: ListenableBuilder(
          listenable: Store.i,
          builder: (context, _) {
            final s = Store.i;
            final wk = DateTime.now().millisecondsSinceEpoch - 7 * 86400000;
            double wm = 0, longest = 0, bestPace = 0;
            int ws = 0, wn = 0;
            for (final a in s.acts) {
              final m = (a['meters'] as num).toDouble();
              if ((a['start'] as num) >= wk) {
                wm += m;
                ws += (a['secs'] as num).toInt();
                wn++;
              }
              if (m > longest) longest = m;
              if (m >= 1000) {
                final p = (a['secs'] as num) / m;
                if (bestPace == 0 || p < bestPace) bestPace = p;
              }
            }
            final lifts = s.logs.where((l) => (l['start'] as num) >= wk).length;
            return ListView(padding: const EdgeInsets.fromLTRB(12, 12, 12, 90), children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('Last 7 days', style: Theme.of(context).textTheme.titleMedium),
                    const SizedBox(height: 12),
                    Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                      stat('Distance', '${kmStr(wm)} km'),
                      stat('Time', dur(ws)),
                      stat('Activities', '$wn'),
                      stat('Lifts', '$lifts'),
                    ]),
                  ]),
                ),
              ),
              if (s.acts.isNotEmpty)
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('Records', style: Theme.of(context).textTheme.titleMedium),
                      const SizedBox(height: 8),
                      Text('Longest: ${kmStr(longest)} km'),
                      if (bestPace > 0) Text('Fastest average pace: ${paceStr((bestPace * 1000).round(), 1000)}'),
                    ]),
                  ),
                ),
              if (s.acts.isEmpty)
                const Padding(padding: EdgeInsets.all(24), child: Text('No activities yet. Go to Record to start one.')),
              for (final a in s.acts.reversed)
                Card(
                  child: InkWell(
                    onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => ActivityPage(a: a))),
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: Row(children: [
                        SizedBox(
                          width: 90,
                          height: 64,
                          child: (a['pts'] as List).length < 2
                              ? const Icon(Icons.directions_run)
                              : CustomPaint(
                                  painter: RoutePainter(a['pts'] as List, Theme.of(context).colorScheme.primary, stroke: 2)),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('${a['type']} · ${dateStr(a['start'] as int)}',
                                style: const TextStyle(fontWeight: FontWeight.bold)),
                            Text(
                                '${kmStr((a['meters'] as num).toDouble())} km · ${dur((a['secs'] as num).toInt())} · ${paceStr((a['secs'] as num).toInt(), (a['meters'] as num).toDouble())}'),
                          ]),
                        ),
                      ]),
                    ),
                  ),
                ),
            ]);
          },
        ),
      );
}

class ActivityPage extends StatelessWidget {
  final Map<String, dynamic> a;
  const ActivityPage({super.key, required this.a});

  @override
  Widget build(BuildContext context) {
    final m = (a['meters'] as num).toDouble(), secs = (a['secs'] as num).toInt();
    final pts = a['pts'] as List;
    return Scaffold(
      appBar: AppBar(
        title: Text('${a['type']}'),
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline),
            onPressed: () async {
              if (await confirmDlg(context, 'Delete this activity?')) {
                Store.i.acts.remove(a);
                Cloud.remove('A${a['id']}');
                await Store.i.save();
                if (context.mounted) Navigator.pop(context);
              }
            },
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text(dateStr(a['start'] as int)),
        const SizedBox(height: 12),
        Card(
          child: SizedBox(
            height: 300,
            child: pts.length < 2
                ? const Center(child: Text('No route recorded'))
                : Padding(
                    padding: const EdgeInsets.all(8),
                    child: CustomPaint(painter: RoutePainter(pts, Theme.of(context).colorScheme.primary, stroke: 4)),
                  ),
          ),
        ),
        const SizedBox(height: 16),
        Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
          stat('Distance', '${kmStr(m)} km'),
          stat('Time', dur(secs)),
          stat('Pace', paceStr(secs, m)),
        ]),
      ]),
    );
  }
}
