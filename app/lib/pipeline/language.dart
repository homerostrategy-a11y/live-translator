/// English or Mandarin per sentence: the recognizer's label plus the script, with words weighed
/// one Han character against one Latin word (ported from Live Translator 1's ownership rule in
/// `language_guard.dart`). Sentences in a script outside the pair are re-heard with the Mandarin
/// pin by the session.
library;

enum Lang { en, zh }

extension LangInfo on Lang {
  String get code => name;
  Lang get other => this == Lang.en ? Lang.zh : Lang.en;

  /// English is Speaker 1, Mandarin is Speaker 2.
  int get speaker => this == Lang.en ? 1 : 2;
  String get label => this == Lang.en ? 'English' : '中文';
}

Lang? langFromCode(String? code) => switch (code) {
      'en' => Lang.en,
      'zh' => Lang.zh,
      _ => null,
    };

enum Verdict {
  /// The sentence is English or Mandarin.
  decided,

  /// Script or label outside the pair: re-hear the audio with the Mandarin pin.
  offPair,

  /// No speech in the text (a sound tag, punctuation): nothing happens.
  empty,
}

class LanguageDecision {
  const LanguageDecision(this.verdict, {this.lang, required this.reason});

  final Verdict verdict;
  final Lang? lang;
  final String reason;
}

/// A recognizer label as `en`, `zh`, another short code (`th`, `ko`), or null when unknown.
String? normalizeLabel(String? raw) {
  final clean = raw?.trim().toLowerCase() ?? '';
  if (clean.isEmpty || clean == 'auto' || clean == 'unknown' || clean == 'und') return null;
  final primary = clean.split(RegExp(r'[-_]')).first;
  return switch (primary) {
    'en' || 'eng' || 'english' => 'en',
    'ko' || 'kor' || 'korean' => 'ko',
    'zh' || 'zho' || 'chi' || 'cmn' || 'yue' || 'chinese' || 'mandarin' => 'zh',
    _ => primary,
  };
}

/// A Han character, of every CJK ideograph block: Extension A, the main block, the compatibility ideographs, and planes
/// 2 and 3 (Extensions B to H and the compatibility supplement). One word of Mandarin, 2 characters of a voice's bill.
bool isHan(int r) => (r >= 0x3400 && r <= 0x4DBF) || (r >= 0x4E00 && r <= 0x9FFF) || (r >= 0xF900 && r <= 0xFAFF) ||
    (r >= 0x20000 && r <= 0x323AF);

const Set<String> _koreanShortReplies = {'네', '응', '예', '아', '어', '야', '뭐', '왜', '좀'};
const Set<String> _countWords = {'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'and'};
final mandarinOpener = RegExp(r'(?:觉得|认为|感觉|希望|知道|听说|因为|所以|如果|虽然|但是|不过|其实|然后|而且)[\s,，]*$');
bool isCountWord(String word) => _countWords.contains(word.toLowerCase());
bool isHangul(int r) => (r >= 0xAC00 && r <= 0xD7AF) || (r >= 0x1100 && r <= 0x11FF);

bool _shortKorean(String clean) =>
    _koreanShortReplies.contains(clean.replaceAll(RegExp(r'[.?!,。？！，…\s]'), ''));

bool isKoreanHint(String text, {String? label}) {
  final clean = stripNonSpeech(text);
  return normalizeLabel(label) == 'ko' || clean.runes.where(isHangul).take(2).length == 2 ||
      (!clean.runes.any(isHan) && !_latinWord.hasMatch(clean) && _shortKorean(clean));
}

/// Decides the language of one final sentence. [fallback] is used for a tie or for digits only,
/// normally the language of the sentence before.
LanguageDecision decideLanguage(String text, {String? label, Lang? fallback}) {
  final cleaned = stripNonSpeech(text);
  var han = 0, kana = 0, hangul = 0, offPair = 0, digits = 0;
  var latinWords = 0, accentedWords = 0, englishWords = 0, nonCountLatin = 0;
  for (final r in cleaned.runes) {
    if (isHan(r)) {
      han++;
    } else if ((r >= 0x3040 && r <= 0x30FF) || (r >= 0xFF65 && r <= 0xFF9F)) {
      kana++;
    } else if (isHangul(r)) {
      hangul++;
    } else if (r >= 0x30 && r <= 0x39) {
      digits++;
    } else if (_isOffPairChar(r)) {
      offPair++;
    }
  }
  for (final m in _latinWord.allMatches(cleaned)) {
    final word = m.group(0)!.toLowerCase().replaceAll('’', "'");
    latinWords++;
    if (!isCountWord(word)) nonCountLatin++;
    if (_accented.hasMatch(word)) accentedWords++;
    if (_englishWords.contains(word)) englishWords++;
  }
  if (han + latinWords + digits + kana + hangul + offPair == 0) {
    return const LanguageDecision(Verdict.empty, reason: 'no speech');
  }
  if (hangul == 1 && han == 0 && latinWords == 0 && _shortKorean(cleaned)) {
    return const LanguageDecision(Verdict.offPair, reason: 'Korean script');
  }
  if (offPair >= 1 || kana >= 2 || hangul >= 2) {
    return const LanguageDecision(Verdict.offPair, reason: 'script outside the pair');
  }
  // Mandarin written down in accented letters ("nihän päällin?"): no English word at all.
  if (han == 0 && accentedWords >= 2 && englishWords == 0) {
    return const LanguageDecision(Verdict.offPair, reason: 'accented words, no English');
  }
  final norm = normalizeLabel(label);
  if (norm != null && norm != 'en' && norm != 'zh') {
    if (han == 0 && englishWords >= 2) {
      return LanguageDecision(Verdict.decided, lang: Lang.en, reason: 'English words over label $norm');
    }
    return LanguageDecision(Verdict.offPair, reason: 'label $norm');
  }
  // A Mandarin opener owns its English complement even when the complement has more words.
  if (han > 0 && latinWords > 0) {
    final lead = cleaned.substring(0, _latinWord.firstMatch(cleaned)!.start);
    if (mandarinOpener.hasMatch(lead)) return const LanguageDecision(Verdict.decided, lang: Lang.zh, reason: 'script');
    // Ignore a beat count alone or embedded with dance vocabulary between Mandarin words.
    if (nonCountLatin == 0 || (latinWords > nonCountLatin && lead.runes.any(isHan) &&
        cleaned.substring(_latinWord.allMatches(cleaned).last.end).runes.any(isHan))) {
      latinWords = nonCountLatin;
    }
  }
  if (han > latinWords) return const LanguageDecision(Verdict.decided, lang: Lang.zh, reason: 'script');
  if (latinWords > han) return const LanguageDecision(Verdict.decided, lang: Lang.en, reason: 'script');
  final byLabel = langFromCode(norm);
  if (byLabel != null) return LanguageDecision(Verdict.decided, lang: byLabel, reason: 'label');
  return LanguageDecision(Verdict.decided, lang: fallback ?? Lang.en, reason: 'fallback');
}

final RegExp _bracketTag = RegExp(r'\[[^\]]{0,40}\]|[(（][^)）]{0,20}[)）]|\*[^*]{0,30}\*|[♪♫♬][^♪♫♬]*[♪♫♬]*');

/// The text without sound tags (`[laughter]`, `(music)`, `*cough*`, `♪...♪`).
String stripNonSpeech(String raw) => raw.replaceAll(_bracketTag, ' ').trim();

final RegExp _latinWord = RegExp(r"[A-Za-zÀ-ÖØ-öø-ÿ]+(?:['’][A-Za-z]+)*");
final RegExp _accented = RegExp(r'[À-ÖØ-öø-ÿ]');

/// Everyday English words that are not also everyday words of another Latin-script language.
const Set<String> _englishWords = {
  'the', 'and', 'you', 'that', 'this', 'with', 'for', 'have', 'has', 'had', 'not', 'can', 'will',
  'what', 'how', 'are', 'was', 'were', 'but', 'from', 'they', 'she', 'him', 'her', 'his', 'their',
  'our', 'your', 'there', 'here', 'where', 'when', 'who', 'why', 'which', 'would', 'could',
  'should', 'please', 'thanks', 'thank', 'hello', 'yes', 'okay', 'meet', 'see', 'call', 'tell',
  'ask', 'want', 'need', 'like', 'know', 'think', 'get', 'got', 'give', 'take', 'make', 'let',
  'come', 'came', 'went', 'going', 'about', 'after', 'before', 'then', 'now', 'today',
  'tomorrow', 'yesterday', 'one', 'two', 'three', 'some', 'any', 'all', 'more', 'very', 'just',
  'also', 'too', 'out', 'off', 'over', 'into', 'than', 'them', 'these', 'those', 'been', 'did',
  'does', 'said', 'say', 'name', 'time', 'good', 'new', 'old', 'big', 'much', 'many', 'day',
  'price', 'order', 'near', 'next', 'street', 'room', 'city', 'still', 'again',
  'at', 'of', 'to', 'it', 'we', 'my', 'by', 'or', 'if', 'up', 'us', 'am', 'an', 'as',
  "it's", "i'm", "don't", "that's", "what's", "let's", "i'll", "we'll", "you're", "can't",
};

/// Greek, Cyrillic, Armenian, Hebrew, Arabic, Indic, Thai, Lao, Tibetan, Myanmar, Georgian,
/// Ethiopic, Khmer and Mongolian letters; and Polish, Czech, Turkish, Romanian and Vietnamese
/// letters, never written in English.
bool _isOffPairChar(int r) =>
    (r >= 0x0370 && r <= 0x03FF) ||
    (r >= 0x0400 && r <= 0x04FF) ||
    (r >= 0x0530 && r <= 0x06FF) ||
    (r >= 0x0700 && r <= 0x085F) ||
    (r >= 0x0900 && r <= 0x0FFF) ||
    (r >= 0x1000 && r <= 0x137F) ||
    (r >= 0x1780 && r <= 0x18AF) ||
    const {0x0104, 0x0105, 0x0106, 0x0107, 0x0118, 0x0119, 0x0141, 0x0142, 0x0143, 0x0144}.contains(r) ||
    (r >= 0x010C && r <= 0x011B) ||
    (r >= 0x011E && r <= 0x011F) ||
    (r >= 0x0130 && r <= 0x0131) ||
    (r >= 0x0158 && r <= 0x0165) ||
    (r >= 0x016E && r <= 0x017E) ||
    (r >= 0x1EA0 && r <= 0x1EF9);

/// English-to-Mandarin glossary for a request in either direction. The first English alias is canonical.
Map<String, String> directionalGlossary(Map<String, String> glossary, Lang source, {int limit = 200}) {
  final phrases = <String, String>{};
  for (final e in glossary.entries) {
    final en = e.key.trim(), zh = e.value.trim();
    if (en.isEmpty || zh.isEmpty) continue;
    if (source == Lang.en) {
      phrases[en] = zh;
    } else {
      phrases.putIfAbsent(zh, () => en);
      if (phrases.length < limit && RegExp(r'^[A-Z][A-Z0-9]{1,5}$').hasMatch(en)) {
        phrases.putIfAbsent(en, () => en);
      }
    }
    if (phrases.length >= limit) break;
  }
  return phrases;
}
