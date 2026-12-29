import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:google_mlkit_translation/google_mlkit_translation.dart';

/// Translates OCR-extracted text from one language to another (any pair
/// this app supports, not just "into Tamil").
///
/// This is separate from OCR: OCR reads text in whatever script/language
/// it's written in; this service then converts that text's *meaning*
/// into a different language. Uses Google ML Kit's on-device translation
/// models — each language pair's model (~30MB) downloads once over the
/// internet, then works fully offline afterwards.
class TranslationService {
  TranslationService._();

  /// Maps our app's internal language codes to ML Kit's TranslateLanguage.
  /// Returns null for languages ML Kit's translator doesn't support
  /// (Sanskrit, Nepali) — caller should show a friendly "not supported"
  /// message rather than crash.
  static TranslateLanguage? _toTranslateLanguage(String code) {
    switch (code) {
      case 'english':
        return TranslateLanguage.english;
      case 'hindi':
        return TranslateLanguage.hindi;
      case 'tamil':
        return TranslateLanguage.tamil;
      case 'marathi':
        return TranslateLanguage.marathi;
      case 'chinese':
        return TranslateLanguage.chinese;
      case 'japanese':
        return TranslateLanguage.japanese;
      case 'korean':
        return TranslateLanguage.korean;
      case 'french':
        return TranslateLanguage.french;
      case 'german':
        return TranslateLanguage.german;
      case 'spanish':
        return TranslateLanguage.spanish;
      case 'sanskrit':
      case 'nepali':
      default:
        return null; // not in ML Kit's supported language list
    }
  }

  /// Whether [code] (one of our app's internal language codes) has an
  /// ML Kit translation model at all — as either a source or a target.
  /// Sanskrit and Nepali are scannable (OCR) but NOT translatable; the UI
  /// should use this to disable those options up front instead of letting
  /// the person tap them and hit [UnsupportedError].
  static bool isSupported(String code) => _toTranslateLanguage(code) != null;

  /// General-purpose translate: [text] from [sourceLanguageCode] into
  /// [targetLanguageCode] — both our app's internal language codes (e.g.
  /// 'tamil', 'english'). Throws [UnsupportedError] if either side has
  /// no ML Kit translation model. Returns [text] unchanged if source and
  /// target are the same language.
  ///
  /// ✅ FIX: previously sent the ENTIRE extracted text to
  /// `translator.translateText()` in one call. ML Kit's on-device
  /// translation model has a practical per-call length limit — for a
  /// short test sentence that's invisible, but for a real scanned page
  /// (a paragraph or more of OCR text) only the portion up to that limit
  /// actually got translated; the rest silently passed through
  /// unchanged, which is exactly "some words never convert" for longer
  /// documents. Now the text is chunked into safe-sized pieces (by line,
  /// staying under [_maxChunkChars]) and each chunk is translated
  /// separately with the same translator instance, then rejoined — so
  /// every line in the document actually gets translated, not just the
  /// first chunk.
  static const int _maxChunkChars = 500;
  static const Duration _modelDownloadTimeout = Duration(seconds: 60);

  static Future<String> translateText({
    required String text,
    required String sourceLanguageCode,
    required String targetLanguageCode,
    void Function(String message)? onProgress,
  }) async {
    if (sourceLanguageCode == targetLanguageCode) return text;

    final sourceLang = _toTranslateLanguage(sourceLanguageCode);
    if (sourceLang == null) {
      throw UnsupportedError(
        'Translation from "$sourceLanguageCode" is not supported yet.',
      );
    }
    final targetLang = _toTranslateLanguage(targetLanguageCode);
    if (targetLang == null) {
      throw UnsupportedError(
        'Translation into "$targetLanguageCode" is not supported yet.',
      );
    }

    lastTranslationWasOnline = false;

    // 1) On-device ML Kit (private, works offline once the model is there).
    Object firstError;
    try {
      return await _translateOnce(text, sourceLang, targetLang,
          resetModels: false, onProgress: onProgress);
    } catch (e) {
      firstError = e;
      debugPrint('On-device translation failed: $e');
    }

    // 2) A half-written model file ("No existing model file") is fixed by
    // wiping and re-downloading it. A download that never completes
    // (timeout) won't be, so skip straight to the fallback in that case.
    if (firstError is! TimeoutException) {
      try {
        onProgress?.call('Retrying with a fresh language model…');
        return await _translateOnce(text, sourceLang, targetLang,
            resetModels: true, onProgress: onProgress);
      } catch (e) {
        debugPrint('On-device retry failed: $e');
      }
    }

    // 3) ✅ Last resort so translation still works when a model can't be
    // downloaded (Tamil/Hindi kept stalling on some phones): translate
    // online. NOTE this sends the text to Google's translate service, so
    // the UI tells the person when it happened.
    try {
      onProgress?.call('On-device model unavailable — translating online…');
      final result = await _translateOnline(
          text, sourceLanguageCode, targetLanguageCode, onProgress);
      lastTranslationWasOnline = true;
      return result;
    } catch (e) {
      debugPrint('Online translation failed: $e');
    }
    throw firstError;
  }

  /// True when the most recent [translateText] call had to fall back to the
  /// online service (i.e. the text left the device).
  static bool lastTranslationWasOnline = false;

  static const Map<String, String> _onlineCodes = {
    'english': 'en',
    'hindi': 'hi',
    'tamil': 'ta',
    'marathi': 'mr',
    'chinese': 'zh-CN',
    'japanese': 'ja',
    'korean': 'ko',
    'french': 'fr',
    'german': 'de',
    'spanish': 'es',
  };

  static Future<String> _translateOnline(
    String text,
    String sourceLanguageCode,
    String targetLanguageCode,
    void Function(String message)? onProgress,
  ) async {
    final sl = _onlineCodes[sourceLanguageCode];
    final tl = _onlineCodes[targetLanguageCode];
    if (sl == null || tl == null) {
      throw UnsupportedError('No online translation for this language.');
    }
    final uri = Uri.https('translate.googleapis.com', '/translate_a/single',
        {'client': 'gtx', 'sl': sl, 'tl': tl, 'dt': 't'});

    final chunks = _splitIntoChunks(text);
    final out = <String>[];
    for (var i = 0; i < chunks.length; i++) {
      final chunk = chunks[i];
      if (chunk.trim().isEmpty) {
        out.add(chunk);
        continue;
      }
      onProgress?.call('Translating online ${i + 1}/${chunks.length}…');
      final response = await http
          .post(uri, body: {'q': chunk}).timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) {
        throw StateError('Online translate returned ${response.statusCode}');
      }
      final data = jsonDecode(utf8.decode(response.bodyBytes)) as List;
      final segments = data[0] as List;
      out.add(segments.map((s) => (s as List)[0] ?? '').join());
    }
    return out.join('\n');
  }

  static Future<void> _ensureModel(
    OnDeviceTranslatorModelManager manager,
    TranslateLanguage lang, {
    required bool reset,
    void Function(String message)? onProgress,
  }) async {
    final tag = _modelTag(lang);
    // English ships with ML Kit; never wipe it.
    if (reset && lang != TranslateLanguage.english) {
      try {
        await manager.deleteModel(tag);
      } catch (_) {}
    }
    if (await manager.isModelDownloaded(tag)) return;
    onProgress?.call('Downloading $tag language model (one time, ~30MB)…');
    // isWifiRequired defaults to true, which never finishes on mobile
    // data — allow any network, and cap the wait so it can't spin forever.
    final ok = await manager
        .downloadModel(tag, isWifiRequired: false)
        .timeout(_modelDownloadTimeout);
    if (!ok) {
      throw StateError('Could not download the $tag translation model.');
    }
  }

  static Future<String> _translateOnce(
    String text,
    TranslateLanguage sourceLang,
    TranslateLanguage targetLang, {
    required bool resetModels,
    void Function(String message)? onProgress,
  }) async {
    final modelManager = OnDeviceTranslatorModelManager();
    for (final lang in [sourceLang, targetLang]) {
      await _ensureModel(modelManager, lang,
          reset: resetModels, onProgress: onProgress);
    }

    final translator = OnDeviceTranslator(
      sourceLanguage: sourceLang,
      targetLanguage: targetLang,
    );
    try {
      final chunks = _splitIntoChunks(text);
      final translatedChunks = <String>[];
      final sw = Stopwatch()..start();
      for (var i = 0; i < chunks.length; i++) {
        final chunk = chunks[i];
        // Blank/whitespace-only chunks would just come back empty (or
        // sometimes error) from the translator — keep them as-is to
        // preserve the document's original spacing.
        if (chunk.trim().isEmpty) {
          translatedChunks.add(chunk);
          continue;
        }
        onProgress?.call('Translating ${i + 1}/${chunks.length}…');
        translatedChunks.add(await translator.translateText(chunk));
      }
      debugPrint('Translated ${chunks.length} chunks in '
          '${sw.elapsedMilliseconds}ms');
      return translatedChunks.join('\n');
    } catch (e) {
      debugPrint('Translation failed: $e');
      rethrow;
    } finally {
      await translator.close();
    }
  }

  /// Splits [text] into line-preserving chunks no longer than
  /// [_maxChunkChars] each, so every chunk stays safely inside the
  /// on-device translator's practical per-call length limit. Lines are
  /// never split mid-line — only grouped — so words are never cut in
  /// half across a chunk boundary.
  static List<String> _splitIntoChunks(String text) {
    final lines = text.split('\n');
    final chunks = <String>[];
    final buffer = StringBuffer();

    for (final line in lines) {
      final wouldBeLength =
          buffer.length + (buffer.isEmpty ? 0 : 1) + line.length;
      if (buffer.isNotEmpty && wouldBeLength > _maxChunkChars) {
        chunks.add(buffer.toString());
        buffer.clear();
      }
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write(line);
    }
    if (buffer.isNotEmpty) chunks.add(buffer.toString());

    return chunks.isEmpty ? [text] : chunks;
  }

  /// Kept for anything still calling the old Tamil-only API — just a
  /// thin wrapper over [translateText] with the target fixed to Tamil.
  static Future<String> translateToTamil({
    required String text,
    required String sourceLanguageCode,
  }) =>
      translateText(
        text: text,
        sourceLanguageCode: sourceLanguageCode,
        targetLanguageCode: 'tamil',
      );

  static String _modelTag(TranslateLanguage lang) => lang.bcpCode;
}