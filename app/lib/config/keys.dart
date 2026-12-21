import 'dart:convert';
import 'dart:io';

import '../store/files.dart';

enum KeySource { own, liveTranslator1, none }

const _rights = 'voice_rights_confirmed_self';
String _text(Object? value, [String fallback = '']) =>
    value is String && value.trim().isNotEmpty ? value.trim() : fallback;

/// The v1 provider and voice profile. Settings displays presence only for the API keys.
class Keys {
  const Keys({this.apiKey = '', this.region = 'cn-beijing', this.workspaceId = '', this.stockVoice = 'Tina',
      this.selfVoiceId = '', this.voiceRightsConfirmedSelf = false, this.geminiApiKey = '', this.openrouterApiKey = '',
      this.source = KeySource.none, this.path});

  factory Keys._from(Map<String, Object?> json, {KeySource source = KeySource.none, String? path}) {
    final key = _text(json['dashscope_api_key']);
    return Keys(apiKey: key.startsWith('sk-sp-') ? '' : key, region: _text(json['dashscope_region'], 'cn-beijing'),
        workspaceId: _text(json['dashscope_workspace_id']), stockVoice: _text(json['dashscope_stock_voice'], 'Tina'),
        selfVoiceId: _text(json['dashscope_self_voice_id']),
        voiceRightsConfirmedSelf: json[_rights] == true,
        geminiApiKey: _text(json['gemini_api_key']), openrouterApiKey: _text(json['openrouter_api_key']),
        source: source, path: path);
  }

  final String apiKey;
  final String region;
  final String workspaceId;
  final String stockVoice, selfVoiceId, geminiApiKey, openrouterApiKey;
  final bool voiceRightsConfirmedSelf;
  final KeySource source;

  /// The file the key came from.
  final String? path;

  bool get hasKey => apiKey.isNotEmpty;
  bool get hasGeminiKey => geminiApiKey.trim().isNotEmpty;
  bool get hasOpenRouterKey => openrouterApiKey.trim().isNotEmpty;
  bool get hasAnyKey => hasKey || hasGeminiKey || hasOpenRouterKey;
  List<String> get secretValues =>
      [apiKey, workspaceId, geminiApiKey, openrouterApiKey].where((value) => value.isNotEmpty).toList();
}

class KeyStore {
  KeyStore(this.ownFile, {this.v1File, this.dropFile, FileOps? ops}) : _ops = ops ?? FileOps();

  final File ownFile;
  final File? v1File;

  /// Where a keys file is put over USB for the first set-up ([importDropped]).
  final File? dropFile;
  final FileOps _ops;

  /// Why the own file could not be read (it is then left untouched), or that a file's key was refused.
  String? lastError;
  static const String tokenPlanRefused =
      'Alibaba Token Plan keys (sk-sp-...) are not allowed in apps; use a Model Studio key.';

  Map<String, Object?>? _read(File file) {
    try {
      if (!file.existsSync()) return null;
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is Map<String, Object?>) return raw;
    } catch (_) {}
    // The parse error is not kept: its text could quote the key.
    if (file.path == ownFile.path) lastError = 'The app\'s keys file is not a JSON object; it was left as it is.';
    return null;
  }

  /// The app's own key first, then Live Translator 1's (read only). A note of the last import ([importDropped])
  /// is said beside whatever else [lastError] holds.
  Keys load() {
    final keys = _load();
    if (_dropNote != null) lastError = lastError == null ? _dropNote : '$lastError $_dropNote';
    return keys;
  }

  Keys _load() {
    lastError = null;
    var ownJson = const <String, Object?>{};
    for (final (file, source) in [(ownFile, KeySource.own), if (v1File != null) (v1File!, KeySource.liveTranslator1)]) {
      final raw = _read(file);
      if (raw == null) {
        // An unreadable local profile may hold clears or revoked voice rights.
        if (source == KeySource.own && lastError != null) break;
        continue;
      }
      final json = source == KeySource.own ? raw : _filterV1(ownJson, raw);
      if (_text(json['dashscope_api_key']).startsWith('sk-sp-')) lastError = tokenPlanRefused;
      final keys = Keys._from(json, source: source, path: file.path);
      if (keys.hasAnyKey) return keys;
      if (source == KeySource.own) ownJson = json;
    }
    return Keys._from(ownJson);
  }

  // Clearing Alibaba locally still allows its read-only v1 key. Other clears suppress only that provider.
  static const _suppressibleV1Keys = {'gemini_api_key', 'openrouter_api_key'};
  static const _textFields = {'dashscope_api_key', 'dashscope_region', 'dashscope_workspace_id',
      'dashscope_stock_voice', 'dashscope_self_voice_id', ..._suppressibleV1Keys};

  Map<String, Object?> _filterV1(Map<String, Object?> own, Map<String, Object?> v1) {
    final filtered = Map.of(v1);
    filtered.removeWhere((field, _) => _suppressibleV1Keys.contains(field) && own[field] == '');
    if (own[_rights] == false) filtered[_rights] = false;
    return filtered;
  }

  /// One allowlist for replacing an imported profile or adopting the effective v1 fallback into our own file.
  Map<String, Object?> _replaceProfile(Map<String, Object?> existing, Map<String, Object?> profile) => {
    for (final e in existing.entries)
      if (!_textFields.contains(e.key) && e.key != _rights) e.key: e.value,
    'dashscope_region': 'cn-beijing',
    for (final field in _textFields)
      if (_text(profile[field]).isNotEmpty) field: _text(profile[field]),
    if (profile.containsKey(_rights)) _rights: profile[_rights] == true,
  };

  /// What [load] says in Settings after an import that left something to say. Fixed texts: an error's own could
  /// quote the key.
  static const String dropNotDeleted =
      'A keys file put in over USB could not be deleted from the app\'s external folder. Delete it there by hand.';
  static const String dropNotTaken = 'A keys file put in over USB was not taken and was deleted: it could not be read, '
      'held no usable provider profile, or the app\'s own keys file could not be written.';
  String? _dropNote;

  /// Replace all eight known fields together. Always remove the external copy, including on a refusal or write error.
  bool importDropped() {
    final drop = dropFile;
    if (drop == null) return false;
    _dropNote = null;
    try {
      if (!drop.existsSync()) return false;
    } catch (_) {
      return false; // A look that fails is no file: nothing was read, so there is nothing to say.
    }
    var taken = false, duplicate = false;
    const marker = 'imported_drop_sig';
    Map<String, Object?>? committed;
    try {
      final text = drop.readAsStringSync();
      final dropped = jsonDecode(text);
      if (dropped is Map<String, Object?> && !_text(dropped['dashscope_api_key']).startsWith('sk-sp-') &&
          Keys._from(dropped).hasAnyKey) {
        final existing = _existing(), signature = _fingerprint(text);
        duplicate = existing[marker] == signature;
        if (duplicate) {
          committed = existing;
        } else {
          // Commit the receipt with the profile so even a crash before deletion cannot replay the drop.
          final profile = _replaceProfile(existing, dropped)..[marker] = signature;
          _write(profile);
          committed = profile;
          taken = true;
        }
      }
    } catch (_) {
      // The error could quote the drop contents.
    } finally {
      if (!taken && !duplicate) _dropNote = dropNotTaken;
      try {
        drop.deleteSync();
        if (committed != null) {
          try {
            _write(committed..remove(marker));
          } on FileSystemException { /* A leftover receipt is safe. */ }
        }
      } catch (_) {
        _dropNote = dropNotDeleted;
      }
    }
    return taken;
  }

  // FNV-1a over the exact UTF-8 content. Only an equality check, never used for authentication.
  String _fingerprint(String text) {
    var hash = 0xcbf29ce484222325;
    final bytes = utf8.encode(text);
    for (final byte in bytes) {
      hash = (hash ^ byte) * 0x100000001b3;
    }
    return '${bytes.length}:${hash.toRadixString(16)}';
  }

  Map<String, Object?> _existing() {
    try {
      if (!ownFile.existsSync()) return {};
    } catch (_) {
      throw const FileSystemException('The keys file could not be read.');
    }
    return _read(ownFile) ?? (throw FormatException(lastError ?? 'The keys file is damaged.'));
  }

  void _write(Map<String, Object?> profile) {
    try {
      _ops.writeTextAtomic(ownFile, '${const JsonEncoder.withIndent('  ').convert(profile)}\n');
    } catch (_) {
      throw const FileSystemException('The keys file could not be written.');
    }
    if (_dropNote == dropNotTaken) _dropNote = null;
  }

  String _validatedKey(String value) {
    final key = value.trim();
    if (key.startsWith('sk-sp-')) throw const FormatException(tokenPlanRefused);
    return key;
  }

  void _replaceAlibaba(Map<String, Object?> profile, String key) {
    if (_text(profile['dashscope_api_key']) != key) profile.remove('dashscope_workspace_id');
    profile['dashscope_api_key'] = key;
  }

  /// Saves [apiKey] into the app's own file, keeping its other fields; a changed key drops the workspace id.
  void save(String apiKey) {
    final key = _validatedKey(apiKey);
    final profile = _existing();
    _replaceAlibaba(profile, key);
    profile['dashscope_region'] ??= 'cn-beijing';
    _write(profile);
  }

  /// Blank secret fields keep saved keys unless explicitly cleared. A supplied workspace is explicit.
  void saveProfile({String apiKey = '', bool clearAlibaba = false, String? region, String? stockVoice,
      String? selfVoiceId, String? workspaceId, String geminiApiKey = '', String openrouterApiKey = '',
      bool clearGemini = false, bool clearOpenRouter = false, bool? voiceRightsConfirmedSelf}) {
    final key = _validatedKey(apiKey);
    var profile = _existing();
    if (v1File != null && !Keys._from(profile).hasAnyKey) {
      final filtered = _filterV1(profile, _read(v1File!) ?? const {});
      if (Keys._from(filtered).hasAnyKey) {
        profile = {
          ..._replaceProfile(profile, filtered),
          for (final field in _suppressibleV1Keys)
            if (profile[field] == '') field: '',
          if (profile[_rights] == false) _rights: false,
        };
      }
    }
    if (clearAlibaba || key.isNotEmpty) {
      _replaceAlibaba(profile, clearAlibaba ? '' : key);
    } else if (_text(profile['dashscope_api_key']).startsWith('sk-sp-')) {
      _replaceAlibaba(profile, '');
    }
    profile.addAll({
      if (region != null) 'dashscope_region': _text(region, 'cn-beijing'),
      if (stockVoice != null) 'dashscope_stock_voice': _text(stockVoice, 'Tina'),
      if (selfVoiceId != null) 'dashscope_self_voice_id': selfVoiceId.trim(),
      if (workspaceId != null) 'dashscope_workspace_id': workspaceId.trim(),
      if (clearGemini || geminiApiKey.trim().isNotEmpty) 'gemini_api_key': clearGemini ? '' : geminiApiKey.trim(),
      if (clearOpenRouter || openrouterApiKey.trim().isNotEmpty)
        'openrouter_api_key': clearOpenRouter ? '' : openrouterApiKey.trim(),
      _rights: ?voiceRightsConfirmedSelf,
    });
    _write(profile);
  }
}
