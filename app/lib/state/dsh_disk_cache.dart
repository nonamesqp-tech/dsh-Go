// Bounded local disk persistence for remote DSH session lists and chat tails.
//
// Storage root: `<ApplicationSupport>/dsh-cache/<sha1(hostKey)>/`
//   - `sessions.json`: full session list returned by `session/list`.
//   - `chats/<sha1(sessionId)>.jsonl`: only the newest tail (<= 256 KiB) of
//     each conversation; older events are discarded on every write. No cap on
//     the number of cached chat files; files for conversations removed from
//     the remote list are pruned automatically when the session set changes.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart' show sha1;
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

class CachedDshChat {
  const CachedDshChat({
    required this.header,
    required this.cursor,
    required this.events,
    this.title,
  });

  final SessionHeader header;
  final int cursor;
  final List<SessionLogEvent> events;
  final String? title;
}

class DshDiskCache {
  DshDiskCache({Future<Directory> Function()? root})
    : _root = root ?? getApplicationSupportDirectory;

  /// Per-conversation disk tail limit (256 KiB).
  static const maxChatBytes = 256 * 1024;

  static const _writeDelay = Duration(milliseconds: 1500);

  final Future<Directory> Function() _root;
  final _pendingChats = <String, _PendingChatWrite>{};
  final _lastChatMeta = <String, _ChatMetaStamp>{};
  final _lastSessionSig = <String, String>{};
  final _lastSessionIds = <String, Set<String>>{};
  Timer? _timer;
  Future<void> _serial = Future.value();

  static String _hash(String value) => sha1.convert(utf8.encode(value)).toString();

  static String _sessionsSignature(List<SessionSummary> sessions) {
    final buf = StringBuffer();
    for (final s in sessions) {
      buf
        ..write(s.sessionId)
        ..write('|')
        ..write(s.updatedAt.millisecondsSinceEpoch)
        ..write('|')
        ..write(s.running ? '1' : '0')
        ..write(s.blank ? '1' : '0')
        ..write(s.agentAvailable ? '1' : '0')
        ..write('|')
        ..write(s.title ?? '')
        ..write('\n');
    }
    return sha1.convert(utf8.encode(buf.toString())).toString();
  }

  Future<Directory?> _hostDir(String hostKey) async {
    try {
      final base = await _root();
      final dir = Directory('${base.path}/dsh-cache/${_hash(hostKey)}');
      await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  Future<Directory?> _chatsDir(String hostKey) async {
    final host = await _hostDir(hostKey);
    if (host == null) return null;
    try {
      final dir = Directory('${host.path}/chats');
      await dir.create(recursive: true);
      return dir;
    } catch (_) {
      return null;
    }
  }

  // ---- Session list (full inventory) ----

  Future<List<SessionSummary>> readSessions(String hostKey) async {
    try {
      final dir = await _hostDir(hostKey);
      if (dir == null) return const [];
      final path = '${dir.path}/sessions.json';
      if (!await File(path).exists()) return const [];
      final rawList = await Isolate.run(() => _readSessionsPayload(path, hostKey));
      if (rawList == null) return const [];
      final list = [
        for (final item in rawList) SessionSummary.fromJson(item),
      ].where((s) => s.sessionId.isNotEmpty).toList(growable: false);
      if (list.isNotEmpty) {
        _lastSessionSig[hostKey] = _sessionsSignature(list);
        _lastSessionIds[hostKey] = {for (final s in list) s.sessionId};
      }
      return list;
    } catch (_) {
      return const [];
    }
  }

  void writeSessions(String hostKey, List<SessionSummary> sessions) {
    final sig = _sessionsSignature(sessions);
    final keepIds = {for (final s in sessions) s.sessionId};
    final prevIds = _lastSessionIds[hostKey];
    final idsChanged = prevIds == null || !setEquals(prevIds, keepIds);
    final sigChanged = _lastSessionSig[hostKey] != sig;
    if (!sigChanged && !idsChanged) return;
    _lastSessionSig[hostKey] = sig;
    _lastSessionIds[hostKey] = keepIds;

    final encodedSessions = [
      for (final s in sessions)
        s.raw.isNotEmpty
            ? s.raw
            : <String, Object?>{
                'sessionId': s.sessionId,
                'updatedAt': s.updatedAt.millisecondsSinceEpoch,
                'running': s.running,
                'blank': s.blank,
                'agentAvailable': s.agentAvailable,
                if (s.cwd != null) 'cwd': s.cwd,
                if (s.parentSessionId != null) 'parentSessionId': s.parentSessionId,
                if (s.origin != null) 'origin': s.origin,
                if (s.title != null) 'projections': {'title': s.title, 'kind': s.projectionsKind ?? 'cached'},
              },
    ];
    final payload = <String, Object?>{
      'v': 1,
      'hostKey': hostKey,
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
      'sessions': encodedSessions,
    };
    _serial = _serial.then((_) async {
      try {
        final dir = await _hostDir(hostKey);
        if (dir == null) return;
        if (sigChanged) {
          final filePath = '${dir.path}/sessions.json';
          await Isolate.run(() => _writeJsonAtomic(filePath, payload));
        }
        if (idsChanged) {
          await _pruneRemovedChats(hostKey, keepIds);
        }
      } catch (_) {}
    });
  }

  Future<void> _pruneRemovedChats(String hostKey, Set<String> keepIds) async {
    final dir = await _chatsDir(hostKey);
    if (dir == null) return;
    final keepFiles = {for (final id in keepIds) '${_hash(id)}.jsonl'};
    try {
      await for (final entry in dir.list()) {
        if (entry is! File || !entry.path.endsWith('.jsonl')) continue;
        final name = entry.uri.pathSegments.isEmpty ? '' : entry.uri.pathSegments.last;
        if (!keepFiles.contains(name)) {
          try {
            await entry.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  // ---- Per-conversation tail (<= 256 KiB, unlimited conversations) ----

  Future<CachedDshChat?> readChat(String hostKey, String sessionId) async {
    try {
      final dir = await _chatsDir(hostKey);
      if (dir == null) return null;
      final path = '${dir.path}/${_hash(sessionId)}.jsonl';
      if (!await File(path).exists()) return null;
      final parsed = await Isolate.run(() => _readChatPayload(path, hostKey, sessionId));
      if (parsed == null) return null;
      final meta = parsed.meta;
      final headerJson = meta['header'];
      final header = headerJson is Map
          ? SessionHeader.fromJson(headerJson.cast<String, Object?>())
          : SessionHeader(
              id: sessionId,
              version: 4,
              createdAt: DateTime.fromMillisecondsSinceEpoch(0),
              isSeeded: false,
            );
      final events = <SessionLogEvent>[
        for (final item in parsed.events) SessionLogEvent.fromJson(item),
      ];
      if (events.isEmpty) return null;
      final cursor = (meta['cursor'] as int?) ?? events.last.seq;
      final title = meta['title'] as String?;
      _lastChatMeta['$hostKey\n$sessionId'] = _ChatMetaStamp(cursor: cursor, title: title);
      return CachedDshChat(
        header: header,
        cursor: cursor,
        events: events,
        title: title,
      );
    } catch (_) {
      return null;
    }
  }

  void scheduleChatWrite(
    String hostKey,
    String sessionId, {
    required SessionHeader? header,
    required int cursor,
    Iterable<SessionLogEvent>? events,
    Iterable<SessionLogEvent>? Function()? eventsSource,
    String? title,
  }) {
    final key = '$hostKey\n$sessionId';
    final stamp = _ChatMetaStamp(cursor: cursor, title: title);
    if (!_pendingChats.containsKey(key) && _lastChatMeta[key] == stamp) return;
    _pendingChats[key] = _PendingChatWrite(
      hostKey: hostKey,
      sessionId: sessionId,
      header: header,
      cursor: cursor,
      events: events?.toList(growable: false),
      eventsSource: eventsSource,
      title: title,
    );
    _timer ??= Timer(_writeDelay, () => unawaited(flushChats()));
  }

  Future<void> flushChats() {
    _timer?.cancel();
    _timer = null;
    if (_pendingChats.isEmpty) return _serial;
    final batch = _pendingChats.values.toList(growable: false);
    _pendingChats.clear();
    // Snapshot lazy event iterables once per debounce window, before queueing IO.
    final jobs = <_ChatWriteJob>[];
    for (final item in batch) {
      final key = '${item.hostKey}\n${item.sessionId}';
      final stamp = _ChatMetaStamp(cursor: item.cursor, title: item.title);
      if (_lastChatMeta[key] == stamp) continue;
      final Iterable<SessionLogEvent>? source = item.events ?? item.eventsSource?.call();
      if (source == null) continue;
      final rawEvents = <Map<String, Object?>>[
        for (final e in source)
          <String, Object?>{
            'seq': e.seq,
            'time': e.time.millisecondsSinceEpoch,
            'type': e.type,
            'data': e.data,
          },
      ];
      final meta = <String, Object?>{
        'v': 1,
        'hostKey': item.hostKey,
        'id': item.sessionId,
        'cursor': item.cursor,
        if (item.title != null) 'title': item.title,
        if (item.header != null)
          'header': <String, Object?>{
            'id': item.header!.id,
            'version': item.header!.version,
            'createdAt': item.header!.createdAt.millisecondsSinceEpoch,
            'isSeeded': item.header!.isSeeded,
            if (item.header!.cwd != null) 'cwd': item.header!.cwd,
            if (item.header!.parentSession != null) 'parentSession': item.header!.parentSession,
            if (item.header!.origin != null) 'origin': item.header!.origin,
            if (item.header!.agentPreset != null) 'agentPreset': item.header!.agentPreset,
          },
      };
      jobs.add(
        _ChatWriteJob(
          key: key,
          hostKey: item.hostKey,
          sessionId: item.sessionId,
          stamp: stamp,
          meta: meta,
          rawEvents: rawEvents,
        ),
      );
    }
    if (jobs.isEmpty) return _serial;
    return _serial = _serial.then((_) async {
      for (final job in jobs) {
        try {
          final dir = await _chatsDir(job.hostKey);
          if (dir == null) continue;
          final filePath = '${dir.path}/${_hash(job.sessionId)}.jsonl';
          final meta = job.meta;
          final rawEvents = job.rawEvents;
          await Isolate.run(() => _writeChatTailFile(filePath, meta, rawEvents, maxChatBytes));
          _lastChatMeta[job.key] = job.stamp;
        } catch (_) {}
      }
    });
  }

  void dropChat(String hostKey, String sessionId) {
    final key = '$hostKey\n$sessionId';
    _pendingChats.remove(key);
    _lastChatMeta.remove(key);
    _serial = _serial.then((_) async {
      try {
        final dir = await _chatsDir(hostKey);
        if (dir == null) return;
        final file = File('${dir.path}/${_hash(sessionId)}.jsonl');
        if (await file.exists()) await file.delete();
      } catch (_) {}
    });
  }
}

List<Map<String, Object?>>? _readSessionsPayload(String path, String hostKey) {
  final decoded = jsonDecode(File(path).readAsStringSync());
  if (decoded is! Map || decoded['hostKey'] != hostKey) return null;
  final rawList = decoded['sessions'];
  if (rawList is! List) return null;
  return [
    for (final item in rawList)
      if (item is Map) Map<String, Object?>.from(item),
  ];
}

Future<void> _writeJsonAtomic(String filePath, Object payload) async {
  final part = File('$filePath.part');
  await part.writeAsString(jsonEncode(payload));
  await part.rename(filePath);
}

({Map<String, Object?> meta, List<Map<String, Object?>> events})? _readChatPayload(
  String path,
  String hostKey,
  String sessionId,
) {
  final lines = const LineSplitter().convert(File(path).readAsStringSync());
  if (lines.isEmpty) return null;
  final meta = jsonDecode(lines.first);
  if (meta is! Map || meta['id'] != sessionId || meta['hostKey'] != hostKey) return null;
  final events = <Map<String, Object?>>[];
  for (final line in lines.skip(1)) {
    if (line.isEmpty) continue;
    final decoded = jsonDecode(line);
    if (decoded is Map) events.add(Map<String, Object?>.from(decoded));
  }
  return (meta: Map<String, Object?>.from(meta), events: events);
}

Future<void> _writeChatTailFile(
  String filePath,
  Map<String, Object?> meta,
  List<Map<String, Object?>> events,
  int maxBytes,
) async {
  final reversed = <String>[];
  final types = <String>[];
  var bytes = 0;
  for (var i = events.length - 1; i >= 0; i--) {
    final e = events[i];
    String line;
    try {
      line = jsonEncode(e);
    } catch (_) {
      continue;
    }
    final lineBytes = utf8.encode(line).length + 1;
    if (bytes + lineBytes > maxBytes && reversed.isNotEmpty) break;
    bytes += lineBytes;
    reversed.add(line);
    types.add(e['type'] as String? ?? '');
  }
  var kept = reversed.reversed.toList(growable: false);
  if (kept.length < events.length) {
    final keptTypes = types.reversed.toList(growable: false);
    final turnStart = keptTypes.indexOf('turn/start');
    if (turnStart > 0 && turnStart < kept.length - 1) {
      kept = kept.sublist(turnStart);
    }
  }
  final metaLine = jsonEncode(meta);
  final content = kept.isEmpty ? '$metaLine\n' : '$metaLine\n${kept.join('\n')}\n';
  final part = File('$filePath.part');
  await part.writeAsString(content);
  await part.rename(filePath);
}

class _ChatMetaStamp {
  const _ChatMetaStamp({required this.cursor, required this.title});
  final int cursor;
  final String? title;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is _ChatMetaStamp && other.cursor == cursor && other.title == title);

  @override
  int get hashCode => Object.hash(cursor, title);
}

class _PendingChatWrite {
  const _PendingChatWrite({
    required this.hostKey,
    required this.sessionId,
    required this.header,
    required this.cursor,
    required this.events,
    required this.eventsSource,
    required this.title,
  });

  final String hostKey;
  final String sessionId;
  final SessionHeader? header;
  final int cursor;
  final List<SessionLogEvent>? events;
  final Iterable<SessionLogEvent>? Function()? eventsSource;
  final String? title;
}

class _ChatWriteJob {
  const _ChatWriteJob({
    required this.key,
    required this.hostKey,
    required this.sessionId,
    required this.stamp,
    required this.meta,
    required this.rawEvents,
  });

  final String key;
  final String hostKey;
  final String sessionId;
  final _ChatMetaStamp stamp;
  final Map<String, Object?> meta;
  final List<Map<String, Object?>> rawEvents;
}

final dshDiskCacheProvider = Provider<DshDiskCache>((ref) => DshDiskCache());
