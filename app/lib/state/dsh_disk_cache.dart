// Bounded local disk persistence for remote DSH session lists and chat tails.
//
// Storage root: `<ApplicationSupport>/dsh-cache/<sha1(hostKey)>/`
//   - `sessions.json`: full session list returned by `session/list`.
//   - `chats/<sha1(sessionId)>.jsonl`: only the newest tail (<= 256 KiB) of
//     each conversation; older events are discarded on every write. No cap on
//     the number of cached chat files; files for conversations removed from
//     the remote list are pruned automatically on full list sync.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha1;
import 'package:dsh_client/dsh_client.dart';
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

  static const _writeDelay = Duration(milliseconds: 600);

  final Future<Directory> Function() _root;
  final _pendingChats = <String, _PendingChatWrite>{};
  Timer? _timer;
  Future<void> _serial = Future.value();

  static String _hash(String value) => sha1.convert(utf8.encode(value)).toString();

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
      final file = File('${dir.path}/sessions.json');
      if (!file.existsSync()) return const [];
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const [];
      if (decoded['hostKey'] != hostKey) return const [];
      final rawList = decoded['sessions'];
      if (rawList is! List) return const [];
      return [
        for (final item in rawList)
          if (item is Map) SessionSummary.fromJson(item.cast<String, Object?>()),
      ].where((s) => s.sessionId.isNotEmpty).toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  void writeSessions(String hostKey, List<SessionSummary> sessions) {
    final payload = <String, Object?>{
      'v': 1,
      'hostKey': hostKey,
      'updatedAt': DateTime.now().toUtc().toIso8601String(),
      'sessions': [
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
      ],
    };
    final keepIds = {for (final s in sessions) s.sessionId};
    _serial = _serial.then((_) async {
      try {
        final dir = await _hostDir(hostKey);
        if (dir == null) return;
        final file = File('${dir.path}/sessions.json');
        final part = File('${file.path}.part');
        await part.writeAsString(jsonEncode(payload), flush: true);
        await part.rename(file.path);
        await _pruneRemovedChats(hostKey, keepIds);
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
      final file = File('${dir.path}/${_hash(sessionId)}.jsonl');
      if (!file.existsSync()) return null;
      final lines = const LineSplitter().convert(await file.readAsString());
      if (lines.isEmpty) return null;
      final meta = jsonDecode(lines.first);
      if (meta is! Map || meta['id'] != sessionId || meta['hostKey'] != hostKey) return null;
      final headerJson = meta['header'];
      final header = headerJson is Map
          ? SessionHeader.fromJson(headerJson.cast<String, Object?>())
          : SessionHeader(
              id: sessionId,
              version: 4,
              createdAt: DateTime.fromMillisecondsSinceEpoch(0),
              isSeeded: false,
            );
      final events = <SessionLogEvent>[];
      for (final line in lines.skip(1)) {
        if (line.isEmpty) continue;
        final decoded = jsonDecode(line);
        if (decoded is Map) {
          events.add(SessionLogEvent.fromJson(decoded.cast<String, Object?>()));
        }
      }
      if (events.isEmpty) return null;
      final cursor = (meta['cursor'] as int?) ?? events.last.seq;
      return CachedDshChat(
        header: header,
        cursor: cursor,
        events: events,
        title: meta['title'] as String?,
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
    required Iterable<SessionLogEvent> events,
    String? title,
  }) {
    final key = '$hostKey\n$sessionId';
    _pendingChats[key] = _PendingChatWrite(
      hostKey: hostKey,
      sessionId: sessionId,
      header: header,
      cursor: cursor,
      events: events.toList(growable: false),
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
    return _serial = _serial.then((_) async {
      for (final item in batch) {
        try {
          final dir = await _chatsDir(item.hostKey);
          if (dir == null) continue;
          final tail = _encodeTail(item.events, maxBytes: maxChatBytes);
          final meta = jsonEncode(<String, Object?>{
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
          });
          final file = File('${dir.path}/${_hash(item.sessionId)}.jsonl');
          final part = File('${file.path}.part');
          final content = tail.isEmpty ? '$meta\n' : '$meta\n${tail.join('\n')}\n';
          await part.writeAsString(content, flush: true);
          await part.rename(file.path);
        } catch (_) {}
      }
    });
  }

  static List<String> _encodeTail(List<SessionLogEvent> events, {required int maxBytes}) {
    final reversed = <String>[];
    final types = <String>[];
    var bytes = 0;
    for (var i = events.length - 1; i >= 0; i--) {
      final e = events[i];
      String line;
      try {
        line = jsonEncode(<String, Object?>{
          'seq': e.seq,
          'time': e.time.millisecondsSinceEpoch,
          'type': e.type,
          'data': e.data,
        });
      } catch (_) {
        continue;
      }
      final lineBytes = utf8.encode(line).length + 1;
      if (bytes + lineBytes > maxBytes && reversed.isNotEmpty) break;
      bytes += lineBytes;
      reversed.add(line);
      types.add(e.type);
    }
    var kept = reversed.reversed.toList(growable: false);
    if (kept.length < events.length) {
      final keptTypes = types.reversed.toList(growable: false);
      final turnStart = keptTypes.indexOf('turn/start');
      if (turnStart > 0 && turnStart < kept.length - 1) {
        kept = kept.sublist(turnStart);
      }
    }
    return kept;
  }

  void dropChat(String hostKey, String sessionId) {
    _pendingChats.remove('$hostKey\n$sessionId');
    _serial = _serial.then((_) async {
      try {
        final dir = await _chatsDir(hostKey);
        if (dir == null) return;
        final file = File('${dir.path}/${_hash(sessionId)}.jsonl');
        if (file.existsSync()) await file.delete();
      } catch (_) {}
    });
  }
}

class _PendingChatWrite {
  const _PendingChatWrite({
    required this.hostKey,
    required this.sessionId,
    required this.header,
    required this.cursor,
    required this.events,
    required this.title,
  });

  final String hostKey;
  final String sessionId;
  final SessionHeader? header;
  final int cursor;
  final List<SessionLogEvent> events;
  final String? title;
}

final dshDiskCacheProvider = Provider<DshDiskCache>((ref) => DshDiskCache());
