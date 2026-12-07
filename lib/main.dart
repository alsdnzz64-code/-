import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_service/audio_service.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:speech_to_text/speech_to_text.dart' as stt;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:file_picker/file_picker.dart';

late AmbientAudioHandler audioHandler;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  audioHandler = await AudioService.init(
    builder: () => AmbientAudioHandler(),
    config: const AudioServiceConfig(
      androidNotificationChannelId: 'com.study.study_diary.audio',
      androidNotificationChannelName: '공부 타이머 및 백색소음',
      androidNotificationOngoing: true,
    ),
  );
  runApp(const StudyDiaryApp());
}

class TodoItem {
  final int id;
  final String date;
  final String title;
  bool isDone;
  int totalSeconds;

  TodoItem({
    required this.id,
    required this.date,
    required this.title,
    this.isDone = false,
    this.totalSeconds = 0,
  });

  factory TodoItem.fromRow(Map row) => TodoItem(
        id: row['id'] as int,
        date: row['date'] as String,
        title: row['title'] as String,
        isDone: (row['is_done'] ?? 0) == 1,
        totalSeconds: (row['total_seconds'] as int?) ?? 0,
      );
}

class DiaryEntry {
  final String date;
  final String weather;
  final String keywords;
  final String rawSpeech;
  final String diary;

  DiaryEntry({
    required this.date,
    required this.weather,
    required this.keywords,
    required this.rawSpeech,
    required this.diary,
  });

  factory DiaryEntry.fromRow(Map row) => DiaryEntry(
        date: (row['date'] ?? '').toString(),
        weather: (row['weather'] ?? '☀️ 맑음').toString(),
        keywords: (row['keywords'] ?? '').toString(),
        rawSpeech: (row['raw_speech'] ?? '').toString(),
        diary: (row['diary'] ?? '').toString(),
      );
}

class DiaryResult {
  final String keywords;
  final String diary;
  DiaryResult(this.keywords, this.diary);
}

class AmbientAudioHandler extends BaseAudioHandler {
  final AudioPlayer _rainPlayer = AudioPlayer();
  final AudioPlayer _firePlayer = AudioPlayer();
  final AudioPlayer _keepAlivePlayer = AudioPlayer();

  bool isRainOn = false;
  bool isFireOn = false;
  double rainVolume = 0.6;
  double fireVolume = 0.6;
  String? activeStudyTitle;
  String activeStudyTime = '';
  bool _initialized = false;
  bool _keepAliveReady = false;

  Future<String> _createKeepAliveWavFile() async {
    final dbDir = await getDatabasesPath();
    final file = File(p.join(dbDir, 'keep_alive_dither.wav'));
    if (file.existsSync() && file.lengthSync() > 100) {
      return file.path;
    }
    const sampleRate = 22050;
    const numSamples = sampleRate;
    const dataSize = numSamples * 2;
    final byteData = ByteData(44 + dataSize);

    // RIFF header
    byteData.setUint8(0, 0x52);
    byteData.setUint8(1, 0x49);
    byteData.setUint8(2, 0x46);
    byteData.setUint8(3, 0x46);
    byteData.setUint32(4, 36 + dataSize, Endian.little);
    byteData.setUint8(8, 0x57);
    byteData.setUint8(9, 0x41);
    byteData.setUint8(10, 0x56);
    byteData.setUint8(11, 0x45);

    // fmt subchunk
    byteData.setUint8(12, 0x66);
    byteData.setUint8(13, 0x6D);
    byteData.setUint8(14, 0x74);
    byteData.setUint8(15, 0x20);
    byteData.setUint32(16, 16, Endian.little);
    byteData.setUint16(20, 1, Endian.little);
    byteData.setUint16(22, 1, Endian.little);
    byteData.setUint32(24, sampleRate, Endian.little);
    byteData.setUint32(28, sampleRate * 2, Endian.little);
    byteData.setUint16(32, 2, Endian.little);
    byteData.setUint16(34, 16, Endian.little);

    // data subchunk
    byteData.setUint8(36, 0x64);
    byteData.setUint8(37, 0x61);
    byteData.setUint8(38, 0x74);
    byteData.setUint8(39, 0x61);
    byteData.setUint32(40, dataSize, Endian.little);

    for (int i = 0; i < numSamples; i++) {
      byteData.setInt16(44 + i * 2, i.isEven ? 1 : -1, Endian.little);
    }
    await file.writeAsBytes(byteData.buffer.asUint8List(), flush: true);
    return file.path;
  }

  Future<void> _ensureInit() async {
    if (_initialized) return;
    final prefs = await SharedPreferences.getInstance();
    final customRain = prefs.getString('custom_rain_path');
    final customFire = prefs.getString('custom_fire_path');

    try {
      if (customRain != null && File(customRain).existsSync()) {
        await _rainPlayer.setFilePath(customRain);
      } else {
        await _rainPlayer.setAsset('assets/audio/rain.wav');
      }
      await _rainPlayer.setLoopMode(LoopMode.one);
      await _rainPlayer.setVolume(rainVolume);
    } catch (_) {}

    try {
      if (customFire != null && File(customFire).existsSync()) {
        await _firePlayer.setFilePath(customFire);
      } else {
        await _firePlayer.setAsset('assets/audio/fire.wav');
      }
      await _firePlayer.setLoopMode(LoopMode.one);
      await _firePlayer.setVolume(fireVolume);
    } catch (_) {}

    try {
      final wavPath = await _createKeepAliveWavFile();
      await _keepAlivePlayer.setFilePath(wavPath);
      await _keepAlivePlayer.setLoopMode(LoopMode.one);
      await _keepAlivePlayer.setVolume(0.05);
      _keepAliveReady = true;
    } catch (_) {
      _keepAliveReady = false;
    }

    _initialized = true;
  }

  Future<void> _updateKeepAlive() async {
    await _ensureInit();
    if (!_keepAliveReady) return;
    if (isRainOn || isFireOn) {
      if (_keepAlivePlayer.playing) {
        await _keepAlivePlayer.pause();
      }
    } else if (activeStudyTitle != null) {
      if (!_keepAlivePlayer.playing) {
        await _keepAlivePlayer.play();
      }
    } else {
      if (_keepAlivePlayer.playing) {
        await _keepAlivePlayer.pause();
      }
    }
  }

  Future<void> setTimerStatus(String? title, String timeStr) async {
    activeStudyTitle = title;
    activeStudyTime = timeStr;
    await _updateKeepAlive();
    _syncNotification();
  }

  Future<void> setCustomRain(String filePath) async {
    await _ensureInit();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('custom_rain_path', filePath);
    final wasPlaying = isRainOn;
    await _rainPlayer.stop();
    await _rainPlayer.setFilePath(filePath);
    await _rainPlayer.setLoopMode(LoopMode.one);
    await _rainPlayer.setVolume(rainVolume);
    if (wasPlaying) {
      await _rainPlayer.play();
    }
  }

  Future<void> setCustomFire(String filePath) async {
    await _ensureInit();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('custom_fire_path', filePath);
    final wasPlaying = isFireOn;
    await _firePlayer.stop();
    await _firePlayer.setFilePath(filePath);
    await _firePlayer.setLoopMode(LoopMode.one);
    await _firePlayer.setVolume(fireVolume);
    if (wasPlaying) {
      await _firePlayer.play();
    }
  }

  Future<void> toggleRain(bool enable) async {
    await _ensureInit();
    isRainOn = enable;
    if (enable) {
      await _rainPlayer.play();
    } else {
      await _rainPlayer.pause();
    }
    await _updateKeepAlive();
    _syncNotification();
  }

  Future<void> toggleFire(bool enable) async {
    await _ensureInit();
    isFireOn = enable;
    if (enable) {
      await _firePlayer.play();
    } else {
      await _firePlayer.pause();
    }
    await _updateKeepAlive();
    _syncNotification();
  }

  Future<void> setRainVolume(double v) async {
    rainVolume = v;
    await _rainPlayer.setVolume(v);
  }

  Future<void> setFireVolume(double v) async {
    fireVolume = v;
    await _firePlayer.setVolume(v);
  }

  void _syncNotification() {
    final anyActive = isRainOn || isFireOn || activeStudyTitle != null;
    final activeLabels = <String>[];
    if (activeStudyTitle != null) {
      activeLabels.add('⏱️ $activeStudyTitle ($activeStudyTime)');
    }
    if (isRainOn) activeLabels.add('빗소리');
    if (isFireOn) activeLabels.add('장작 소리');

    mediaItem.add(MediaItem(
      id: 'study_ambient',
      album: '공부 기록',
      title: activeLabels.isEmpty ? '공부 기록 대기 중' : activeLabels.join(' · '),
      artist: '화면을 꺼도 공부시간과 소리가 유지됩니다',
    ));

    playbackState.add(playbackState.value.copyWith(
      controls: (isRainOn || isFireOn)
          ? [MediaControl.pause, MediaControl.stop]
          : [MediaControl.play, MediaControl.stop],
      processingState: AudioProcessingState.ready,
      playing: anyActive,
    ));
  }

  @override
  Future<void> play() async {
    await _ensureInit();
    if (!isRainOn && !isFireOn) isRainOn = true;
    if (isRainOn) await _rainPlayer.play();
    if (isFireOn) await _firePlayer.play();
    await _updateKeepAlive();
    _syncNotification();
  }

  @override
  Future<void> pause() async {
    await _rainPlayer.pause();
    await _firePlayer.pause();
    isRainOn = false;
    isFireOn = false;
    await _updateKeepAlive();
    _syncNotification();
  }

  @override
  Future<void> stop() async {
    await _rainPlayer.stop();
    await _firePlayer.stop();
    if (_keepAliveReady) {
      await _keepAlivePlayer.stop();
    }
    isRainOn = false;
    isFireOn = false;
    playbackState.add(playbackState.value.copyWith(
      processingState: AudioProcessingState.idle,
      playing: false,
    ));
  }
}

class StudyDiaryDB {
  static Database? _db;

  static Future<Database> get db async {
    if (_db != null) return _db!;
    final path = p.join(await getDatabasesPath(), 'study_diary.db');
    _db = await openDatabase(
      path,
      version: 1,
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE todos (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            date TEXT NOT NULL,
            title TEXT NOT NULL,
            is_done INTEGER DEFAULT 0,
            total_seconds INTEGER DEFAULT 0
          )
        ''');
        await db.execute('''
          CREATE TABLE diaries (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            date TEXT UNIQUE NOT NULL,
            weather TEXT,
            keywords TEXT,
            raw_speech TEXT,
            diary TEXT
          )
        ''');
      },
    );
    return _db!;
  }

  static Future<dynamic> getTodosByDate(String date) async {
    final database = await db;
    final rows = await database.query('todos', where: 'date = ?', whereArgs: [date], orderBy: 'id ASC');
    return rows.map((r) => TodoItem.fromRow(r)).toList();
  }

  static Future<int> addTodo(String date, String title) async {
    final database = await db;
    return database.insert('todos', {'date': date, 'title': title, 'is_done': 0, 'total_seconds': 0});
  }

  static Future<void> updateTodoDone(int id, bool done) async {
    final database = await db;
    await database.update('todos', {'is_done': done ? 1 : 0}, where: 'id = ?', whereArgs: [id]);
  }

  static Future<void> updateTodoSeconds(int id, int seconds) async {
    final database = await db;
    await database.update('todos', {'total_seconds': seconds}, where: 'id = ?', whereArgs: [id]);
  }

  static Future<void> deleteTodo(int id) async {
    final database = await db;
    await database.delete('todos', where: 'id = ?', whereArgs: [id]);
  }

  static Future<dynamic> getMonthlyStudyTotals(int year, int month) async {
    final database = await db;
    final prefix = '$year.${month.toString().padLeft(2, '0')}.';
    final rows = await database.rawQuery(
      'SELECT date, SUM(total_seconds) as total FROM todos WHERE date LIKE ? GROUP BY date',
      ['$prefix%'],
    );
    final result = {};
    for (final r in rows) {
      result[r['date'] as String] = (r['total'] as int?) ?? 0;
    }
    return result;
  }

  static Future<dynamic> getMonthlyDiaries(int year, int month) async {
    final database = await db;
    final prefix = '$year.${month.toString().padLeft(2, '0')}.';
    final rows = await database.query('diaries', where: 'date LIKE ?', whereArgs: ['$prefix%']);
    final result = {};
    for (final r in rows) {
      final entry = DiaryEntry.fromRow(r);
      result[entry.date] = entry;
    }
    return result;
  }

  static Future<DiaryEntry?> getDiaryByDate(String date) async {
    final database = await db;
    final rows = await database.query('diaries', where: 'date = ?', whereArgs: [date]);
    return rows.isEmpty ? null : DiaryEntry.fromRow(rows.first);
  }

  static Future<void> saveDiary({
    required String date,
    required String weather,
    required String keywords,
    required String rawSpeech,
    required String diary,
  }) async {
    final database = await db;
    await database.insert(
      'diaries',
      {
        'date': date,
        'weather': weather,
        'keywords': keywords,
        'raw_speech': rawSpeech,
        'diary': diary,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  static Future<void> deleteDiary(String date) async {
    final database = await db;
    await database.delete('diaries', where: 'date = ?', whereArgs: [date]);
  }

  static Future<dynamic> exportAllData(String apiKey) async {
    final database = await db;
    final todos = await database.query('todos', orderBy: 'date ASC, id ASC');
    final diaries = await database.query('diaries', orderBy: 'date ASC');
    return {
      'version': 1,
      'exported_at': DateTime.now().toIso8601String(),
      'api_key': apiKey,
      'todos': todos,
      'diaries': diaries,
    };
  }

  static Future<dynamic> importAllData(Map data) async {
    final database = await db;
    int todoCount = 0;
    int diaryCount = 0;

    final todosList = data['todos'];
    if (todosList is List) {
      for (final item in todosList) {
        if (item is! Map) continue;
        final date = (item['date'] ?? '').toString().trim();
        final title = (item['title'] ?? '').toString().trim();
        if (date.isEmpty || title.isEmpty) continue;
        final isDone = (item['is_done'] ?? 0) == 1 ? 1 : 0;
        final totalSec = int.tryParse((item['total_seconds'] ?? 0).toString()) ?? 0;

        final existing = await database.query(
          'todos',
          where: 'date = ? AND title = ?',
          whereArgs: [date, title],
        );
        if (existing.isEmpty) {
          await database.insert('todos', {
            'date': date,
            'title': title,
            'is_done': isDone,
            'total_seconds': totalSec,
          });
        } else {
          final oldId = existing.first['id'] as int;
          final oldSec = (existing.first['total_seconds'] as int?) ?? 0;
          final oldDone = (existing.first['is_done'] as int?) ?? 0;
          await database.update(
            'todos',
            {
              'is_done': (oldDone == 1 || isDone == 1) ? 1 : 0,
              'total_seconds': totalSec > oldSec ? totalSec : oldSec,
            },
            where: 'id = ?',
            whereArgs: [oldId],
          );
        }
        todoCount++;
      }
    }

    final diariesList = data['diaries'];
    if (diariesList is List) {
      for (final item in diariesList) {
        if (item is! Map) continue;
        final date = (item['date'] ?? '').toString().trim();
        if (date.isEmpty) continue;
        await database.insert(
          'diaries',
          {
            'date': date,
            'weather': (item['weather'] ?? '☀️ 맑음').toString(),
            'keywords': (item['keywords'] ?? '').toString(),
            'raw_speech': (item['raw_speech'] ?? '').toString(),
            'diary': (item['diary'] ?? '').toString(),
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        diaryCount++;
      }
    }

    return {'todos': todoCount, 'diaries': diaryCount};
  }
}

class GeminiDiaryService {
  static const List<String> _models = [
    'gemini-2.5-flash',
    'gemini-2.5-flash-lite',
    'gemini-2.0-flash',
  ];

  static Future<DiaryResult> generateDiary({
    required String apiKey,
    required String rawSpeech,
    required String dateStr,
    required String weatherStr,
    required String studySummary,
  }) async {
    final prompt = '''
너는 사용자가 마이크로 편하게 말한 구어체 내용을 바탕으로, 깔끔하고 자연스러운 한국어 일기를 써주는 전문 편집자야.

[편집 규칙]
1. 말할 때 섞인 추임새("어...", "음...", "아", "그니까", "하하", "에휴" 등), 말더듬, 반복, 자기수정은 모두 매끄럽게 제거해.
2. 사용자가 실제로 겪은 사실과 감정, 그리고 아래 제공된 오늘의 공부 기록만 바탕으로 작성하고 없는 내용을 지어내지 마.
3. 오글거리거나 과장된 미사여구는 빼고, 담백하고 자연스러운 일기체("~했다.", "~였다.", "~것 같다.")로 통일해.
4. 존댓말("~했어요", "~거든요", "~네요")은 모두 자연스러운 일기체 반말 평서형으로 바꿔.
5. 아래 JSON 형식으로만 정확히 응답해:
{
  "keywords": "오늘의 핵심 키워드 2~3개 (쉼표로 구분)",
  "events": "오늘 있었던 주요 사건과 공부 흐름을 자연스러운 문단으로 정리 (3~5문장)",
  "emotions": "오늘 느꼈던 감정, 생각, 다짐을 자연스러운 문단으로 정리 (2~4문장)"
}

[오늘의 공부 기록]
$studySummary

[사용자 발화 원문]
$rawSpeech
''';

    String? lastError;
    for (final model in _models) {
      final url = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$apiKey',
      );
      try {
        final res = await http.post(
          url,
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'contents': [
              {
                'parts': [
                  {'text': prompt}
                ]
              }
            ],
            'generationConfig': {
              'responseMimeType': 'application/json',
              'temperature': 0.4,
            }
          }),
        );

        if (res.statusCode == 200) {
          final body = jsonDecode(res.body);
          String text = body['candidates'][0]['content']['parts'][0]['text'] ?? '';
          text = text.replaceAll(RegExp(r'^```(?:json)?\s*|\s*```$', multiLine: true), '').trim();
          final parsed = jsonDecode(text);
          final keywords = (parsed['keywords'] ?? '일상').toString().trim();
          final events = (parsed['events'] ?? '').toString().trim();
          final emotions = (parsed['emotions'] ?? '').toString().trim();

          final buffer = StringBuffer()
            ..writeln('날짜: $dateStr   |   날씨: $weatherStr')
            ..writeln('키워드: $keywords')
            ..writeln('──────────────────────────────')
            ..writeln()
            ..writeln('[오늘 있었던 일]')
            ..writeln(events);

          if (emotions.isNotEmpty) {
            buffer
              ..writeln()
              ..writeln('[느꼈던 감정과 생각]')
              ..writeln(emotions);
          }

          return DiaryResult(keywords, buffer.toString());
        } else {
          lastError = 'HTTP ${res.statusCode}: ${res.body}';
        }
      } catch (e) {
        lastError = e.toString();
      }
    }
    throw Exception(lastError ?? 'Gemini API 호출 실패');
  }
}

String formatDate(DateTime d) =>
    '${d.year}.${d.month.toString().padLeft(2, '0')}.${d.day.toString().padLeft(2, '0')}';

String formatHms(int totalSeconds) {
  final h = totalSeconds ~/ 3600;
  final m = (totalSeconds % 3600) ~/ 60;
  final s = totalSeconds % 60;
  return '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
}

String formatCalHm(int totalSeconds) {
  if (totalSeconds <= 0) return '';
  final h = totalSeconds ~/ 3600;
  final m = (totalSeconds % 3600) ~/ 60;
  return '$h:${m.toString().padLeft(2, '0')}';
}

class StudyDiaryApp extends StatelessWidget {
  const StudyDiaryApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '공부 기록',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFFF4EFEA),
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF8D6E63),
          surface: const Color(0xFFFFFDF9),
        ),
      ),
      home: const MainShell(),
    );
  }
}

class MainShell extends StatefulWidget {
  const MainShell({super.key});

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> with WidgetsBindingObserver {
  int _tabIndex = 0;
  String _selectedDate = formatDate(DateTime.now());

  List<TodoItem> _todos = [];
  int? _activeTodoId;
  int _baseSeconds = 0;
  DateTime? _sessionStartTime;
  Timer? _uiTimer;
  int _tickCounter = 0;

  bool _rainOn = false;
  bool _fireOn = false;
  double _rainVol = 0.6;
  double _fireVol = 0.6;
  String _rainLabel = '빗소리';
  String _fireLabel = '장작 소리';

  int _calYear = DateTime.now().year;
  int _calMonth = DateTime.now().month;
  Map _monthlyTotals = {};
  Map _monthlyDiaries = {};

  final TextEditingController _rawCtrl = TextEditingController();
  final TextEditingController _diaryCtrl = TextEditingController();
  final TextEditingController _keywordCtrl = TextEditingController();
  String _weather = '☀️ 맑음';
  String _apiKey = '';
  bool _isGenerating = false;
  final stt.SpeechToText _speech = stt.SpeechToText();
  bool _isListening = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initBootstrap();
  }

  Future<void> _initBootstrap() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _apiKey = prefs.getString('gemini_api_key') ?? '';
      _rainLabel = prefs.getString('custom_rain_name') ?? '빗소리';
      _fireLabel = prefs.getString('custom_fire_name') ?? '장작 소리';
    });

    final savedId = prefs.getInt('running_todo_id');
    final savedDate = prefs.getString('running_todo_date');
    final savedBase = prefs.getInt('running_base_sec');
    final savedStartMs = prefs.getInt('running_start_ms');

    if (savedId != null && savedDate != null && savedBase != null && savedStartMs != null) {
      final startDt = DateTime.fromMillisecondsSinceEpoch(savedStartMs);
      final recoveredSec = savedBase + DateTime.now().difference(startDt).inSeconds;
      await StudyDiaryDB.updateTodoSeconds(savedId, recoveredSec);
      await _loadDateData(savedDate, keepRunningState: true);

      TodoItem? matched;
      for (final t in _todos) {
        if (t.id == savedId) {
          matched = t;
          break;
        }
      }
      if (matched != null) {
        setState(() {
          _activeTodoId = savedId;
          _baseSeconds = savedBase;
          _sessionStartTime = startDt;
        });
        await audioHandler.setTimerStatus(matched.title, formatHms(recoveredSec));
        _startTicker();
      } else {
        await _clearRunningPrefs();
      }
    } else {
      await _loadDateData(_selectedDate);
    }
    await _loadCalendarData();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _uiTimer?.cancel();
    _rawCtrl.dispose();
    _diaryCtrl.dispose();
    _keywordCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_activeTodoId != null && _sessionStartTime != null) {
      final elapsed = _baseSeconds + DateTime.now().difference(_sessionStartTime!).inSeconds;
      StudyDiaryDB.updateTodoSeconds(_activeTodoId!, elapsed);
      if (state == AppLifecycleState.resumed && mounted) {
        setState(() {});
      }
    }
  }

  Future<void> _saveRunningPrefs(int id, String date, int baseSec, DateTime startDt) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('running_todo_id', id);
    await prefs.setString('running_todo_date', date);
    await prefs.setInt('running_base_sec', baseSec);
    await prefs.setInt('running_start_ms', startDt.millisecondsSinceEpoch);
  }

  Future<void> _clearRunningPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('running_todo_id');
    await prefs.remove('running_todo_date');
    await prefs.remove('running_base_sec');
    await prefs.remove('running_start_ms');
  }

  void _startTicker() {
    _uiTimer?.cancel();
    _tickCounter = 0;
    _uiTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      _tickCounter++;
      if (_activeTodoId != null && _sessionStartTime != null) {
        final elapsed = _baseSeconds + DateTime.now().difference(_sessionStartTime!).inSeconds;
        if (_tickCounter % 10 == 0) {
          StudyDiaryDB.updateTodoSeconds(_activeTodoId!, elapsed);
        }
        if (_tickCounter % 5 == 0) {
          String? activeTitle;
          for (final t in _todos) {
            if (t.id == _activeTodoId) {
              activeTitle = t.title;
              break;
            }
          }
          if (activeTitle != null) {
            audioHandler.setTimerStatus(activeTitle, formatHms(elapsed));
          }
        }
      }
      setState(() {});
    });
  }

  Future<void> _saveApiKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('gemini_api_key', key.trim());
    setState(() => _apiKey = key.trim());
  }

  Future<void> _exportBackupFile() async {
    await _pauseActiveTimer();
    try {
      final data = await StudyDiaryDB.exportAllData(_apiKey);
      final jsonStr = const JsonEncoder.withIndent('  ').convert(data);
      final dateTag = formatDate(DateTime.now()).replaceAll('.', '');
      final bytes = Uint8List.fromList(utf8.encode(jsonStr));

      final savedPath = await FilePicker.saveFile(
        dialogTitle: '공부 기록 백업 저장',
        fileName: 'study_backup_$dateTag.json',
        bytes: bytes,
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              savedPath != null
                  ? '백업 파일이 저장되었습니다. 새 앱 설치 후 복원하세요.'
                  : '백업 저장이 취소되었습니다.',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('백업 저장 오류: $e')),
        );
      }
    }
  }

  Future<void> _importBackupFile() async {
    await _pauseActiveTimer();
    try {
      final result = await FilePicker.pickFiles(type: FileType.any);
      if (result.isEmpty) return;
      final path = result.first.path;
      if (path == null) return;

      final content = await File(path).readAsString();
      final decoded = jsonDecode(content);
      if (decoded is! Map) {
        throw Exception('올바른 백업 JSON 파일이 아닙니다.');
      }

      await _applyImportedMap(decoded);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('복원 실패: $e')),
        );
      }
    }
  }

  Future<void> _applyImportedMap(Map decoded) async {
    final counts = await StudyDiaryDB.importAllData(decoded);
    final savedKey = (decoded['api_key'] ?? '').toString().trim();
    if (savedKey.isNotEmpty && _apiKey.isEmpty) {
      await _saveApiKey(savedKey);
    }
    await _loadDateData(_selectedDate, keepRunningState: true);
    await _loadCalendarData();

    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('복원 완료! (투두 ${counts['todos']}개, 일기 ${counts['diaries']}개)'),
        ),
      );
    }
  }

  Future<void> _showBackupRestoreDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('데이터 백업 및 복원'),
        content: const Text(
          '앱을 새로 설치하기 전에 [파일로 백업]을 눌러 다운로드 폴더에 저장해 두세요.\n\n'
          '새 버전을 설치한 뒤 [파일에서 복원]을 누르면 이전 투두리스트, 공부시간, 일기가 모두 그대로 이어집니다.',
          style: TextStyle(fontSize: 13, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await _pauseActiveTimer();
              final data = await StudyDiaryDB.exportAllData(_apiKey);
              final jsonStr = jsonEncode(data);
              await Clipboard.setData(ClipboardData(text: jsonStr));
              if (ctx.mounted) Navigator.pop(ctx);
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('백업 데이터가 클립보드에 복사되었습니다.')),
                );
              }
            },
            child: const Text('텍스트 복사'),
          ),
          TextButton(
            onPressed: () async {
              final clip = await Clipboard.getData(Clipboard.kTextPlain);
              final raw = clip?.text?.trim() ?? '';
              if (ctx.mounted) Navigator.pop(ctx);
              if (raw.isEmpty) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('클립보드에 복사된 백업 데이터가 없습니다.')),
                  );
                }
                return;
              }
              try {
                final decoded = jsonDecode(raw);
                if (decoded is Map) {
                  await _applyImportedMap(decoded);
                }
              } catch (e) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('클립보드 복원 실패: $e')),
                  );
                }
              }
            },
            child: const Text('붙여넣기 복원'),
          ),
          OutlinedButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              _exportBackupFile();
            },
            icon: const Icon(Icons.upload_file, size: 18),
            label: const Text('파일로 백업'),
          ),
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              _importBackupFile();
            },
            icon: const Icon(Icons.download, size: 18),
            label: const Text('파일에서 복원'),
          ),
        ],
      ),
    );
  }

  Future<void> _pickAudioFile(bool isRain) async {
    final result = await FilePicker.pickFiles(type: FileType.audio);
    if (result.isEmpty) return;
    final picked = result.first;
    final srcPath = picked.path;
    if (srcPath == null) return;
    final name = picked.name;

    final dbDir = await getDatabasesPath();
    final ext = p.extension(name);
    final ts = DateTime.now().millisecondsSinceEpoch;
    final savedPath = p.join(dbDir, isRain ? 'rain_$ts$ext' : 'fire_$ts$ext');
    await File(srcPath).copy(savedPath);

    final prefs = await SharedPreferences.getInstance();
    if (isRain) {
      await audioHandler.setCustomRain(savedPath);
      await prefs.setString('custom_rain_name', name);
      setState(() => _rainLabel = name);
    } else {
      await audioHandler.setCustomFire(savedPath);
      await prefs.setString('custom_fire_name', name);
      setState(() => _fireLabel = name);
    }
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('음원 변경 완료: $name')),
      );
    }
  }

  Future<void> _loadDateData(String date, {bool keepRunningState = false}) async {
    if (!keepRunningState) {
      await _pauseActiveTimer();
    }
    final todos = await StudyDiaryDB.getTodosByDate(date);
    final diary = await StudyDiaryDB.getDiaryByDate(date);
    const weatherOptions = ['☀️ 맑음', '⛅ 구름조금', '☁️ 흐림', '🌧️ 비', '❄️ 눈', '🌙 밤'];
    final loadedWeather = diary?.weather ?? '☀️ 맑음';

    setState(() {
      _selectedDate = date;
      _todos = List<TodoItem>.from(todos);
      _weather = weatherOptions.contains(loadedWeather) ? loadedWeather : '☀️ 맑음';
      _keywordCtrl.text = diary?.keywords ?? '';
      _rawCtrl.text = diary?.rawSpeech ?? '';
      _diaryCtrl.text = diary?.diary ?? '';
    });
  }

  Future<void> _loadCalendarData() async {
    final totals = await StudyDiaryDB.getMonthlyStudyTotals(_calYear, _calMonth);
    final diaries = await StudyDiaryDB.getMonthlyDiaries(_calYear, _calMonth);
    setState(() {
      _monthlyTotals = totals;
      _monthlyDiaries = diaries;
    });
  }

  int _getTodoCurrentSeconds(TodoItem todo) {
    if (_activeTodoId == todo.id && _sessionStartTime != null) {
      return _baseSeconds + DateTime.now().difference(_sessionStartTime!).inSeconds;
    }
    return todo.totalSeconds;
  }

  int get _todayTotalSeconds {
    int sum = 0;
    for (final t in _todos) {
      sum += _getTodoCurrentSeconds(t);
    }
    return sum;
  }

  Future<void> _toggleTodoTimer(TodoItem todo) async {
    if (_activeTodoId == todo.id) {
      await _pauseActiveTimer();
      return;
    }
    await _pauseActiveTimer();
    final now = DateTime.now();
    await _saveRunningPrefs(todo.id, _selectedDate, todo.totalSeconds, now);
    await audioHandler.setTimerStatus(todo.title, formatHms(todo.totalSeconds));

    setState(() {
      _activeTodoId = todo.id;
      _baseSeconds = todo.totalSeconds;
      _sessionStartTime = now;
    });
    _startTicker();
  }

  Future<void> _pauseActiveTimer() async {
    if (_activeTodoId == null || _sessionStartTime == null) return;
    final elapsed = _baseSeconds + DateTime.now().difference(_sessionStartTime!).inSeconds;
    final id = _activeTodoId!;
    _uiTimer?.cancel();
    _uiTimer = null;

    await StudyDiaryDB.updateTodoSeconds(id, elapsed);
    await _clearRunningPrefs();
    await audioHandler.setTimerStatus(null, '');

    for (final t in _todos) {
      if (t.id == id) t.totalSeconds = elapsed;
    }
    setState(() {
      _activeTodoId = null;
      _sessionStartTime = null;
      _baseSeconds = 0;
    });
    _loadCalendarData();
  }

  Future<void> _showAddTodoDialog() async {
    final ctrl = TextEditingController();
    final title = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('공부 항목 추가'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '예: 행정법 기출 2회독, 영어 단어'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text.trim()), child: const Text('추가')),
        ],
      ),
    );
    if (title != null && title.isNotEmpty) {
      await StudyDiaryDB.addTodo(_selectedDate, title);
      final todos = await StudyDiaryDB.getTodosByDate(_selectedDate);
      setState(() => _todos = List<TodoItem>.from(todos));
    }
  }

  Future<void> _confirmAndDeleteTodo(TodoItem todo, bool isRunning) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('항목 삭제 확인'),
        content: Text(
          "'${todo.title}' 항목을 정말 삭제하시겠습니까?\n"
          '기록된 공부시간(${formatHms(_getTodoCurrentSeconds(todo))})도 함께 삭제됩니다.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF9E4747),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    if (isRunning) await _pauseActiveTimer();
    await StudyDiaryDB.deleteTodo(todo.id);
    final todos = await StudyDiaryDB.getTodosByDate(_selectedDate);
    setState(() => _todos = List<TodoItem>.from(todos));
    await _loadCalendarData();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("'${todo.title}' 항목이 삭제되었습니다.")),
      );
    }
  }

  Future<void> _toggleMic() async {
    if (_isListening) {
      await _speech.stop();
      setState(() => _isListening = false);
      return;
    }
    final available = await _speech.initialize();
    if (!available) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('마이크 권한을 허용해 주세요.')),
        );
      }
      return;
    }
    setState(() => _isListening = true);
    final baseText = _rawCtrl.text.trim();
    await _speech.listen(
      localeId: 'ko_KR',
      onResult: (result) {
        setState(() {
          _rawCtrl.text = baseText.isEmpty
              ? result.recognizedWords
              : '$baseText ${result.recognizedWords}';
        });
      },
    );
  }

  Future<void> _generateAIDiary() async {
    if (_rawCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('먼저 마이크로 말하거나 오늘 있었던 일을 입력해 주세요.')),
      );
      return;
    }
    if (_apiKey.isEmpty) {
      _showApiKeyDialog();
      return;
    }
    setState(() => _isGenerating = true);
    try {
      final studyLines = _todos.isEmpty
          ? '기록된 공부 항목 없음'
          : '총 공부시간: ${formatHms(_todayTotalSeconds)}\n' +
              _todos.map((t) => '- ${t.title}: ${formatHms(_getTodoCurrentSeconds(t))}').join('\n');

      final res = await GeminiDiaryService.generateDiary(
        apiKey: _apiKey,
        rawSpeech: _rawCtrl.text.trim(),
        dateStr: _selectedDate,
        weatherStr: _weather,
        studySummary: studyLines,
      );
      setState(() {
        _keywordCtrl.text = res.keywords;
        _diaryCtrl.text = res.diary;
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('AI 일기 생성 실패: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isGenerating = false);
    }
  }

  Future<void> _saveDiary() async {
    if (_diaryCtrl.text.trim().isEmpty && _rawCtrl.text.trim().isEmpty) return;
    await StudyDiaryDB.saveDiary(
      date: _selectedDate,
      weather: _weather,
      keywords: _keywordCtrl.text.trim().isEmpty ? '일상' : _keywordCtrl.text.trim(),
      rawSpeech: _rawCtrl.text.trim(),
      diary: _diaryCtrl.text.trim().isEmpty ? _rawCtrl.text.trim() : _diaryCtrl.text.trim(),
    );
    await _loadCalendarData();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$_selectedDate 일기가 저장되었습니다.')),
      );
    }
  }

  Future<void> _confirmAndDeleteDiary() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('일기 삭제 확인'),
        content: Text('$_selectedDate 날짜의 일기를 정말 삭제하시겠습니까?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('취소'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF9E4747),
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('삭제'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await StudyDiaryDB.deleteDiary(_selectedDate);
    setState(() {
      _keywordCtrl.clear();
      _rawCtrl.clear();
      _diaryCtrl.clear();
    });
    await _loadCalendarData();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$_selectedDate 일기가 삭제되었습니다.')),
      );
    }
  }

  Future<void> _showApiKeyDialog() async {
    final ctrl = TextEditingController(text: _apiKey);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Gemini API 키 설정'),
        content: TextField(
          controller: ctrl,
          obscureText: true,
          decoration: const InputDecoration(hintText: 'Google AI Studio API 키 입력'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('취소')),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctrl.text), child: const Text('저장')),
        ],
      ),
    );
    if (res != null) await _saveApiKey(res);
  }

  Widget _buildStudyTab() {
    TodoItem? activeTodo;
    for (final t in _todos) {
      if (t.id == _activeTodoId) {
        activeTodo = t;
        break;
      }
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Card(
          elevation: 0,
          color: const Color(0xFF3C2F2F),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 20),
            child: Column(
              children: [
                Text(
                  '$_selectedDate · 오늘 총 공부시간',
                  style: const TextStyle(color: Color(0xFFD7CCC8), fontSize: 13),
                ),
                const SizedBox(height: 6),
                Text(
                  formatHms(_todayTotalSeconds),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 44,
                    fontWeight: FontWeight.bold,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  activeTodo == null
                      ? '아래 투두리스트에서 ▶ 버튼을 눌러 시작하세요'
                      : '🔥 측정 중: ${activeTodo.title} (${formatHms(_getTodoCurrentSeconds(activeTodo))})',
                  style: const TextStyle(color: Color(0xFFFFCC80), fontSize: 13),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),

        Card(
          elevation: 0,
          color: const Color(0xFFFFFDF9),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
            side: const BorderSide(color: Color(0xFFE2D9CE)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text('🎧 백색소음 믹서', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
                    Text('폴더 아이콘으로 음원 교체 가능', style: TextStyle(fontSize: 11, color: Color(0xFF8C7A6B))),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    IconButton.filledTonal(
                      icon: Icon(_rainOn ? Icons.pause : Icons.water_drop),
                      onPressed: () async {
                        setState(() => _rainOn = !_rainOn);
                        await audioHandler.toggleRain(_rainOn);
                      },
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 72,
                      child: Text(_rainLabel, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                    ),
                    Expanded(
                      child: Slider(
                        value: _rainVol,
                        onChanged: (v) {
                          setState(() => _rainVol = v);
                          audioHandler.setRainVolume(v);
                        },
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.folder_open, size: 20),
                      tooltip: '빗소리 음원 변경',
                      onPressed: () => _pickAudioFile(true),
                    ),
                  ],
                ),
                Row(
                  children: [
                    IconButton.filledTonal(
                      icon: Icon(_fireOn ? Icons.pause : Icons.local_fire_department),
                      onPressed: () async {
                        setState(() => _fireOn = !_fireOn);
                        await audioHandler.toggleFire(_fireOn);
                      },
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 72,
                      child: Text(_fireLabel, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                    ),
                    Expanded(
                      child: Slider(
                        value: _fireVol,
                        onChanged: (v) {
                          setState(() => _fireVol = v);
                          audioHandler.setFireVolume(v);
                        },
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.folder_open, size: 20),
                      tooltip: '장작 소리 음원 변경',
                      onPressed: () => _pickAudioFile(false),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),

        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Text('📝 투두리스트 & 항목별 시간', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            FilledButton.tonalIcon(
              onPressed: _showAddTodoDialog,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('항목 추가'),
            ),
          ],
        ),
        const SizedBox(height: 8),

        if (_todos.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(
              child: Text('오늘 공부할 항목을 추가해 보세요.', style: TextStyle(color: Color(0xFF8C7A6B))),
            ),
          )
        else
          ..._todos.map((todo) {
            final isRunning = _activeTodoId == todo.id;
            final sec = _getTodoCurrentSeconds(todo);

            return Card(
              elevation: 0,
              color: isRunning ? const Color(0xFFFCE7D2) : const Color(0xFFFFFDF9),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
                side: BorderSide(color: isRunning ? const Color(0xFF8D6E63) : const Color(0xFFE2D9CE)),
              ),
              child: ListTile(
                leading: Checkbox(
                  value: todo.isDone,
                  onChanged: (v) async {
                    final checked = v ?? false;
                    await StudyDiaryDB.updateTodoDone(todo.id, checked);
                    setState(() => todo.isDone = checked);
                  },
                ),
                title: Text(
                  todo.title,
                  style: TextStyle(
                    decoration: todo.isDone ? TextDecoration.lineThrough : null,
                    fontWeight: isRunning ? FontWeight.bold : FontWeight.normal,
                  ),
                ),
                subtitle: Text(
                  formatHms(sec),
                  style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()]),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: Icon(isRunning ? Icons.pause_circle_filled : Icons.play_circle_fill, size: 32),
                      color: const Color(0xFF8D6E63),
                      onPressed: () => _toggleTodoTimer(todo),
                    ),
                    IconButton(
                      icon: const Icon(Icons.delete_outline, size: 20),
                      color: const Color(0xFF9E4747),
                      onPressed: () => _confirmAndDeleteTodo(todo, isRunning),
                    ),
                  ],
                ),
              ),
            );
          }),
      ],
    );
  }

  Widget _buildCalendarTab() {
    final firstDay = DateTime(_calYear, _calMonth, 1);
    final daysInMonth = DateTime(_calYear, _calMonth + 1, 0).day;
    final startOffset = firstDay.weekday % 7;
    final totalCells = ((startOffset + daysInMonth + 6) ~/ 7) * 7;

    return Padding(
      padding: const EdgeInsets.all(14),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              IconButton(
                icon: const Icon(Icons.chevron_left),
                onPressed: () {
                  setState(() {
                    if (_calMonth == 1) {
                      _calMonth = 12;
                      _calYear--;
                    } else {
                      _calMonth--;
                    }
                  });
                  _loadCalendarData();
                },
              ),
              Text('$_calYear년 $_calMonth월', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              IconButton(
                icon: const Icon(Icons.chevron_right),
                onPressed: () {
                  setState(() {
                    if (_calMonth == 12) {
                      _calMonth = 1;
                      _calYear++;
                    } else {
                      _calMonth++;
                    }
                  });
                  _loadCalendarData();
                },
              ),
            ],
          ),
          Row(
            children: ['일', '월', '화', '수', '목', '금', '토']
                .map((d) => Expanded(
                      child: Center(
                        child: Text(d, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                      ),
                    ))
                .toList(),
          ),
          const SizedBox(height: 6),
          Expanded(
            child: GridView.builder(
              itemCount: totalCells,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 7,
                childAspectRatio: 0.78,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
              ),
              itemBuilder: (ctx, idx) {
                final day = idx - startOffset + 1;
                if (day < 1 || day > daysInMonth) return const SizedBox.shrink();

                final dateKey = '$_calYear.${_calMonth.toString().padLeft(2, '0')}.${day.toString().padLeft(2, '0')}';
                final int sec = (_monthlyTotals[dateKey] as int?) ?? 0;
                final DiaryEntry? diary = _monthlyDiaries[dateKey] as DiaryEntry?;
                final isSelected = dateKey == _selectedDate;

                Color bg = const Color(0xFFFFFDF9);
                if (sec >= 14400) {
                  bg = const Color(0xFFD7B899);
                } else if (sec >= 7200) {
                  bg = const Color(0xFFEBD9C5);
                } else if (sec > 0) {
                  bg = const Color(0xFFF5ECE1);
                }

                return GestureDetector(
                  onTap: () async {
                    await _loadDateData(dateKey);
                    setState(() => _tabIndex = 0);
                  },
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: isSelected ? const Color(0xFF5D4037) : const Color(0xFFE2D9CE),
                        width: isSelected ? 2 : 1,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('$day', style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold)),
                        if (sec > 0)
                          Text(
                            formatCalHm(sec),
                            style: const TextStyle(
                              fontSize: 10,
                              color: Color(0xFF5D4037),
                              fontWeight: FontWeight.bold,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        if (diary != null)
                          Text(
                            diary.keywords.isEmpty ? '일기' : diary.keywords,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 9, color: Color(0xFF8C7A6B)),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
          const Text('날짜를 누르면 해당 날짜의 투두·공부시간·일기로 이동합니다.', style: TextStyle(fontSize: 12, color: Color(0xFF8C7A6B))),
        ],
      ),
    );
  }

  Widget _buildDiaryTab() {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('📖 $_selectedDate 일기', style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold)),
            OutlinedButton.icon(
              onPressed: _showApiKeyDialog,
              icon: Icon(_apiKey.isEmpty ? Icons.key_off : Icons.auto_awesome, size: 16),
              label: Text(_apiKey.isEmpty ? 'API 키 설정' : 'AI 연결됨'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            DropdownButton<String>(
              value: _weather,
              items: const ['☀️ 맑음', '⛅ 구름조금', '☁️ 흐림', '🌧️ 비', '❄️ 눈', '🌙 밤']
                  .map((w) => DropdownMenuItem<String>(value: w, child: Text(w)))
                  .toList(),
              onChanged: (v) => setState(() => _weather = v ?? '☀️ 맑음'),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: _keywordCtrl,
                decoration: const InputDecoration(
                  labelText: '핵심 키워드',
                  isDense: true,
                  border: OutlineInputBorder(),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton.tonalIcon(
                onPressed: _toggleMic,
                icon: Icon(_isListening ? Icons.stop : Icons.mic),
                label: Text(_isListening ? '녹음 중지' : '말해서 입력하기'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: _isGenerating ? null : _generateAIDiary,
                icon: const Icon(Icons.auto_awesome),
                label: Text(_isGenerating ? '생성 중...' : 'AI 일기 생성'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        TextField(
          controller: _rawCtrl,
          maxLines: 4,
          decoration: const InputDecoration(
            labelText: '오늘 있었던 일 (음성 입력 / 메모)',
            border: OutlineInputBorder(),
            fillColor: Color(0xFFFFFDF9),
            filled: true,
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _diaryCtrl,
          maxLines: 10,
          decoration: const InputDecoration(
            labelText: '완성된 일기 (직접 수정 가능)',
            border: OutlineInputBorder(),
            fillColor: Color(0xFFFFFDF9),
            filled: true,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: _saveDiary,
                icon: const Icon(Icons.save),
                label: const Text('일기 저장하기'),
              ),
            ),
            const SizedBox(width: 8),
            OutlinedButton.icon(
              onPressed: _confirmAndDeleteDiary,
              icon: const Icon(Icons.delete_outline, color: Color(0xFF9E4747)),
              label: const Text('삭제', style: TextStyle(color: Color(0xFF9E4747))),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('공부 기록', style: TextStyle(fontWeight: FontWeight.bold)),
        backgroundColor: const Color(0xFFF4EFEA),
        actions: [
          TextButton.icon(
            onPressed: _showBackupRestoreDialog,
            icon: const Icon(Icons.sync_alt, size: 18),
            label: const Text('백업/복원'),
          ),
          TextButton(
            onPressed: () => _loadDateData(formatDate(DateTime.now())),
            child: const Text('오늘'),
          ),
        ],
      ),
      body: IndexedStack(
        index: _tabIndex,
        children: [
          _buildStudyTab(),
          _buildCalendarTab(),
          _buildDiaryTab(),
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tabIndex,
        onDestinationSelected: (i) {
          setState(() => _tabIndex = i);
          if (i == 1) _loadCalendarData();
        },
        destinations: const [
          NavigationDestination(icon: Icon(Icons.timer), label: '공부 타이머'),
          NavigationDestination(icon: Icon(Icons.calendar_month), label: '캘린더'),
          NavigationDestination(icon: Icon(Icons.menu_book), label: 'AI 일기장'),
        ],
      ),
    );
  }
}
