import 'dart:math' as math;

const Set<int> _kBoundaryCodeUnits = <int>{
  0x20,
  0x2D,
  0x5F,
  0x2F,
  0x2E,
  0x5C,
  0x3A,
  0x28,
  0x29,
  0x5B,
  0x5D,
  0x7B,
  0x7D,
  0x2C,
  0x3B,
  0x40,
  0x23,
  0x24,
  0x25,
  0x5E,
  0x26,
  0x2A,
  0x2B,
  0x3D,
  0x27,
  0x22,
  0x3C,
  0x3E,
  0x7E,
  0x60,
  0x7C,
  0x21,
  0x3F,
  0x060C,
  0x061B,
  0x061F,
  0x06D4,
  0x066A,
  0x00AB,
  0x00BB,
  0x201C,
  0x201D,
  0x2018,
  0x2019,
  0x2014,
  0x2013,
  0x2026,
  0x00B7,
};

const Map<int, String> _kScriptFoldMap = <int, String>{
  0x0111: 'd',
  0x0110: 'd',
  0x00D0: 'd',
  0x00F0: 'd',
  0x0622: '\u0627',
  0x0623: '\u0627',
  0x0625: '\u0627',
  0x0671: '\u0627',
  0x0672: '\u0627',
  0x0673: '\u0627',
  0x0629: '\u0647',
  0x0649: '\u064A',
  0x0624: '\u0648',
  0x0626: '\u064A',
  0x0621: '',
  0x0675: '\u0627',
  0x0676: '\u0648',
  0x0677: '\u0648',
  0x0678: '\u064A',
  0x0640: '',
  0x06A9: '\u0643',
  0x06AA: '\u0643',
  0x06AF: '\u0643',
  0x067E: '\u0628',
  0x0686: '\u062C',
  0x0698: '\u0632',
  0x06CC: '\u064A',
  0x06D2: '\u064A',
  0x06D3: '\u064A',
  0x06D5: '\u0647',
  0x06C0: '\u0647',
  0x06C1: '\u0647',
  0x06BE: '\u0647',
  0x0660: '0',
  0x0661: '1',
  0x0662: '2',
  0x0663: '3',
  0x0664: '4',
  0x0665: '5',
  0x0666: '6',
  0x0667: '7',
  0x0668: '8',
  0x0669: '9',
  0x06F0: '0',
  0x06F1: '1',
  0x06F2: '2',
  0x06F3: '3',
  0x06F4: '4',
  0x06F5: '5',
  0x06F6: '6',
  0x06F7: '7',
  0x06F8: '8',
  0x06F9: '9',
  0x00E0: 'a',
  0x00E1: 'a',
  0x00E2: 'a',
  0x00E3: 'a',
  0x00E4: 'a',
  0x00E5: 'a',
  0x0103: 'a',
  0x1EA1: 'a',
  0x1EA3: 'a',
  0x1EA5: 'a',
  0x1EA7: 'a',
  0x1EA9: 'a',
  0x1EAB: 'a',
  0x1EAD: 'a',
  0x1EAF: 'a',
  0x1EB1: 'a',
  0x1EB3: 'a',
  0x1EB5: 'a',
  0x1EB7: 'a',
  0x00E7: 'c',
  0x0107: 'c',
  0x010D: 'c',
  0x00E8: 'e',
  0x00E9: 'e',
  0x00EA: 'e',
  0x00EB: 'e',
  0x1EB9: 'e',
  0x1EBB: 'e',
  0x1EBD: 'e',
  0x1EBF: 'e',
  0x1EC1: 'e',
  0x1EC3: 'e',
  0x1EC5: 'e',
  0x1EC7: 'e',
  0x00EC: 'i',
  0x00ED: 'i',
  0x00EE: 'i',
  0x00EF: 'i',
  0x0129: 'i',
  0x1EC9: 'i',
  0x1ECB: 'i',
  0x00F1: 'n',
  0x00F2: 'o',
  0x00F3: 'o',
  0x00F4: 'o',
  0x00F5: 'o',
  0x00F6: 'o',
  0x00F8: 'o',
  0x01A1: 'o',
  0x1ECD: 'o',
  0x1ECF: 'o',
  0x1ED1: 'o',
  0x1ED3: 'o',
  0x1ED5: 'o',
  0x1ED7: 'o',
  0x1ED9: 'o',
  0x1EDB: 'o',
  0x1EDD: 'o',
  0x1EDF: 'o',
  0x1EE1: 'o',
  0x1EE3: 'o',
  0x00F9: 'u',
  0x00FA: 'u',
  0x00FB: 'u',
  0x00FC: 'u',
  0x0169: 'u',
  0x01B0: 'u',
  0x1EE5: 'u',
  0x1EE7: 'u',
  0x1EE9: 'u',
  0x1EEB: 'u',
  0x1EED: 'u',
  0x1EEF: 'u',
  0x1EF1: 'u',
  0x00FD: 'y',
  0x00FF: 'y',
  0x1EF3: 'y',
  0x1EF5: 'y',
  0x1EF7: 'y',
  0x1EF9: 'y',
  0xFB00: 'ff',
  0xFB01: 'fi',
  0xFB02: 'fl',
  0xFB03: 'ffi',
  0xFB04: 'ffl',
};

bool _isCombiningMarkMn(int cp) =>
    (cp >= 0x0300 && cp <= 0x036F) ||
    (cp >= 0x0610 && cp <= 0x061A) ||
    (cp >= 0x064B && cp <= 0x065F) ||
    cp == 0x0670 ||
    (cp >= 0x06D6 && cp <= 0x06DC) ||
    (cp >= 0x06DF && cp <= 0x06E4) ||
    cp == 0x06E7 ||
    cp == 0x06E8 ||
    (cp >= 0x06EA && cp <= 0x06ED) ||
    (cp >= 0x1AB0 && cp <= 0x1AFF) ||
    (cp >= 0x1DC0 && cp <= 0x1DFF) ||
    (cp >= 0x20D0 && cp <= 0x20FF) ||
    (cp >= 0xFE20 && cp <= 0xFE2F);

final RegExp _reCamel1 = RegExp(r'([a-z0-9])([A-Z])');
final RegExp _reCamel2 = RegExp(r'([A-Z]+)([A-Z][a-z])');
final RegExp _rePunctSplit = RegExp(r'[^\p{L}\p{N}\p{M}]+|_', unicode: true);
final RegExp _reAlnum = RegExp(r'[\p{L}\p{N}\p{M}]', unicode: true);

const String _kArAl = '\u0627\u0644';
const String _kArWal = '\u0648\u0627\u0644';
const String _kArWaw = '\u0648';

const Set<String> _kPathBoilerplate = <String>{
  'crates',
  'src',
  'apps',
  'lib',
  'app',
  'packages',
  'pkg',
  'rs',
  'dart',
  'py',
  'ts',
  'js',
  'json',
  'toml',
  'md',
  'yaml',
  'yml',
};

bool isFuzzyBoundaryChar(String ch) {
  if (ch.isEmpty) return true;
  final cu = ch.codeUnitAt(0);
  if (_kBoundaryCodeUnits.contains(cu)) return true;
  if ((cu >= 0x30 && cu <= 0x39) ||
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A)) {
    return false;
  }
  return !_reAlnum.hasMatch(ch);
}

/// Dual-pass Unicode normalization (lowercase -> combining Mn stripping + VI/AR/Latin folds).
String normalizeFuzzyText(String s) {
  if (s.isEmpty) return '';
  final low = s.toLowerCase();
  final buf = StringBuffer();
  for (final cp in low.runes) {
    if (_isCombiningMarkMn(cp)) continue;
    final mapped = _kScriptFoldMap[cp];
    if (mapped != null) {
      buf.write(mapped);
    } else {
      buf.writeCharCode(cp);
    }
  }
  return buf.toString();
}

/// Case-preserving structural subtokenization BEFORE lowercasing.
List<String> extractFuzzySubtokens(String text) {
  if (text.isEmpty) return const <String>[];
  var s = text.replaceAllMapped(_reCamel1, (m) => '${m[1]} ${m[2]}');
  s = s.replaceAllMapped(_reCamel2, (m) => '${m[1]} ${m[2]}');
  s = s.replaceAll(_rePunctSplit, ' ');
  return [
    for (final w in s.split(' '))
      if (w.isNotEmpty) w,
  ];
}

String makeFuzzyCompact(String s) =>
    s.isEmpty ? '' : s.replaceAll(_rePunctSplit, '').toLowerCase();

/// Strips Arabic definite/conjunction/preposition prefixes.
List<String> getArabicStems(String s) {
  if (s.length < 4) return const <String>[];
  final stems = <String>[];
  if (s.length >= 5 &&
      (s.startsWith(_kArWal) ||
          s.startsWith('\u0628\u0627\u0644') ||
          s.startsWith('\u0641\u0627\u0644') ||
          s.startsWith('\u0643\u0627\u0644'))) {
    stems.add(s.substring(3));
    stems.add(s.substring(1));
  }
  final p2 = s.substring(0, 2);
  if (p2 == _kArAl || p2 == '\u0644\u0644') stems.add(s.substring(2));
  final p1 = s[0];
  if (p1 == _kArWaw ||
      p1 == '\u0628' ||
      p1 == '\u0641' ||
      p1 == '\u0644' ||
      p1 == '\u0643') {
    final rest = s.substring(1);
    if (!stems.contains(rest)) stems.add(rest);
  }
  return stems;
}

/// Fast O(min(l1, l2)) Damerau-Levenshtein distance <= 1 check.
bool isDamerauLevenshtein1(String s1, String s2) {
  final l1 = s1.length;
  final l2 = s2.length;
  if (l1 == l2) {
    if (s1 == s2) return true;
    var diff1 = -1;
    var diff2 = -1;
    for (var i = 0; i < l1; i++) {
      if (s1.codeUnitAt(i) != s2.codeUnitAt(i)) {
        if (diff1 < 0) {
          diff1 = i;
        } else if (diff2 < 0) {
          diff2 = i;
        } else {
          return false;
        }
      }
    }
    if (diff2 < 0) return diff1 >= 0;
    return diff2 == diff1 + 1 &&
        s1.codeUnitAt(diff1) == s2.codeUnitAt(diff2) &&
        s1.codeUnitAt(diff2) == s2.codeUnitAt(diff1);
  } else if (l1 + 1 == l2) {
    for (var i = 0; i < l1; i++) {
      if (s1.codeUnitAt(i) != s2.codeUnitAt(i)) {
        return s1.substring(i) == s2.substring(i + 1);
      }
    }
    return true;
  } else if (l1 == l2 + 1) {
    for (var i = 0; i < l2; i++) {
      if (s1.codeUnitAt(i) != s2.codeUnitAt(i)) {
        return s1.substring(i + 1) == s2.substring(i);
      }
    }
    return true;
  }
  return false;
}

int? _typoMatchScore(String qTok, String word) {
  final lq = qTok.length;
  final lw = word.length;
  if (lq < 4) return null;
  final firstBonus = (lw > 0 && qTok.codeUnitAt(0) == word.codeUnitAt(0))
      ? 100
      : 0;
  if ((lq - lw).abs() <= 1 && isDamerauLevenshtein1(qTok, word)) {
    return 4500 + firstBonus;
  }
  if (lw > lq) {
    if (isDamerauLevenshtein1(qTok, word.substring(0, lq))) {
      return 3800 + firstBonus - math.min(lw - lq, 60);
    }
    if (lw >= lq + 1 &&
        isDamerauLevenshtein1(qTok, word.substring(0, lq + 1))) {
      return 3800 + firstBonus - math.min(lw - lq, 60);
    }
    if (lq >= 5 && isDamerauLevenshtein1(qTok, word.substring(0, lq - 1))) {
      return 3600 + firstBonus - math.min(lw - lq, 60);
    }
  }
  return null;
}

int? _findBestPartitionScore(String q, List<String> subtokens) {
  final n = subtokens.length;
  final lq = q.length;
  if (lq < 2 || n < 2) return null;
  var dp = <int, (int, int, int, int)>{0: (0, 0, -1, 0)};
  for (var subIdx = 0; subIdx < n; subIdx++) {
    final w = subtokens[subIdx];
    final lw = w.length;
    final nextDp = Map<int, (int, int, int, int)>.of(dp);
    for (final entry in dp.entries) {
      final p = entry.key >> 12;
      final firstIdx = (entry.key & 0xFFF) - 1;
      final (exactW, count, lastIdx, consec) = entry.value;
      final maxTake = math.min(lw, lq - p);
      for (var takeLen = maxTake; takeLen >= 1; takeLen--) {
        if (w.startsWith(q.substring(p, p + takeLen))) {
          final newP = p + takeLen;
          final isExact = takeLen == lw ? 1 : 0;
          final newFirst = firstIdx < 0 ? subIdx : firstIdx;
          final newConsec = (lastIdx >= 0 && subIdx == lastIdx + 1)
              ? consec + 1
              : (lastIdx < 0 ? 1 : consec);
          final cand = (exactW + isExact, count + 1, subIdx, newConsec);
          final key = (newP << 12) | (newFirst + 1);
          final curr = nextDp[key];
          if (curr == null) {
            nextDp[key] = cand;
          } else {
            final currSpan = curr.$3 - newFirst;
            final candSpan = subIdx - newFirst;
            final better = cand.$1 != curr.$1
                ? cand.$1 > curr.$1
                : cand.$4 != curr.$4
                ? cand.$4 > curr.$4
                : (-candSpan) != (-currSpan)
                ? (-candSpan) > (-currSpan)
                : cand.$2 > curr.$2;
            if (better) nextDp[key] = cand;
          }
        }
      }
    }
    dp = nextDp;
  }

  int? bestScore;
  for (final entry in dp.entries) {
    final p = entry.key >> 12;
    final firstIdx = (entry.key & 0xFFF) - 1;
    final (exactWords, count, lastIdx, _) = entry.value;
    if (p == lq && count >= 2) {
      final span = lastIdx - firstIdx + 1;
      var score = 7500;
      if (firstIdx == 0) score += 200;
      if (span == count) score += 250;
      if (count == n) score += 200;
      score += exactWords * 150;
      score += lq == count ? 100 : (math.min(lq / count, 5.0) * 60).toInt();
      var matchedSubLen = 0;
      for (var i = firstIdx; i <= lastIdx; i++) {
        matchedSubLen += subtokens[i].length;
      }
      if (matchedSubLen > 0) {
        score += (math.min(1.0, lq / matchedSubLen) * 150).toInt();
      }
      score -= math.min((n - count) * 20, 100);
      if (bestScore == null || score > bestScore) bestScore = score;
    }
  }
  return bestScore;
}

int? _fuzzySubseqScore(String token, String candidate) {
  final tokLen = token.length;
  final candLen = candidate.length;
  if (candLen < tokLen) return null;
  var score = 1000;
  var ci = 0;
  var prevMatch = -2;
  var consecutiveRun = 0;
  var firstMatchIdx = -1;
  for (var ti = 0; ti < tokLen; ti++) {
    final found = candidate.indexOf(token[ti], ci);
    if (found < 0) return null;
    if (firstMatchIdx < 0) firstMatchIdx = found;
    if (found == 0 || isFuzzyBoundaryChar(candidate[found - 1])) score += 15;
    if (found == prevMatch + 1) {
      consecutiveRun++;
      score += 10 + consecutiveRun * 2;
    } else {
      consecutiveRun = 0;
    }
    ci = found + 1;
    prevMatch = found;
  }
  score -= math.min(firstMatchIdx * 2, 50);
  score -= math.min(candLen - tokLen, 100);
  return score;
}

/// Precomputed item representation (build once per catalog load, never per keystroke).
final class IndexedFuzzyItem<T> {
  IndexedFuzzyItem({
    required this.value,
    required this.idx,
    required List<String> rawFields,
  }) {
    final cleanedRaw = [
      for (final f in rawFields)
        if (f.trim().isNotEmpty) f.trim(),
    ];
    final effectiveRaw = cleanedRaw.isEmpty ? const <String>[''] : cleanedRaw;
    fieldsRaw = [for (final f in effectiveRaw) f.toLowerCase()];
    fieldsNorm = [for (final f in fieldsRaw) normalizeFuzzyText(f)];

    primaryRaw = fieldsRaw.first;
    primaryNorm = fieldsNorm.first;
    primaryCompact = makeFuzzyCompact(primaryNorm);
    primaryArStems = getArabicStems(primaryNorm);

    final prim0 = effectiveRaw.first.replaceAll(r'\', '/');
    final dblColon = prim0.lastIndexOf('::');
    final pathPart = dblColon >= 0 ? prim0.substring(0, dblColon) : prim0;
    final symPart = dblColon >= 0 ? prim0.substring(dblColon + 2) : '';
    final slash = pathPart.lastIndexOf('/');
    final fname = slash >= 0 ? pathPart.substring(slash + 1) : pathPart;
    final dot = fname.lastIndexOf('.');
    final fstem = dot > 0 ? fname.substring(0, dot) : fname;

    final filenameOrig = symPart.isNotEmpty ? symPart : fname;
    final stemOrig = symPart.isNotEmpty ? symPart : fstem;

    filenameRaw = filenameOrig.trim().toLowerCase();
    filenameNorm = normalizeFuzzyText(filenameRaw);
    filenameCompact = makeFuzzyCompact(filenameNorm);

    stemRaw = stemOrig.trim().toLowerCase();
    stemNorm = normalizeFuzzyText(stemRaw);
    stemCompact = makeFuzzyCompact(stemNorm);

    final stemSubs = extractFuzzySubtokens(stemOrig);
    stemSubtokensRaw = [for (final w in stemSubs) w.toLowerCase()];
    stemSubtokensRawSet = stemSubtokensRaw.toSet();
    stemSubtokensNorm = [for (final w in stemSubs) normalizeFuzzyText(w)];
    stemSubtokensNormSet = stemSubtokensNorm.toSet();
    stemInitials = [
      for (final w in stemSubtokensNorm)
        if (w.isNotEmpty) w[0],
    ].join();
    origStemSubtokenCount = stemSubtokensRaw.length;

    fieldsSubtokensRaw = <List<String>>[];
    fieldsSubtokensNorm = <List<String>>[];
    fieldsSubtokensNormSet = <Set<String>>[];
    for (var fi = 0; fi < effectiveRaw.length; fi++) {
      final subsOrig = extractFuzzySubtokens(effectiveRaw[fi]);
      final subsNormBase = [for (final w in subsOrig) normalizeFuzzyText(w)];
      final subsNorm = <String>[...subsNormBase];
      for (final w in subsNormBase) {
        subsNorm.addAll(getArabicStems(w));
      }
      fieldsSubtokensRaw.add([for (final w in subsOrig) w.toLowerCase()]);
      fieldsSubtokensNorm.add(subsNorm);
      fieldsSubtokensNormSet.add(subsNorm.toSet());
    }

    primarySubtokensRaw = fieldsSubtokensRaw.first;
    primarySubtokensRawSet = primarySubtokensRaw.toSet();
    primarySubtokensNorm = fieldsSubtokensNorm.first;
    primarySubtokensNormSet = fieldsSubtokensNormSet.first;
    origPrimarySubtokenCount = primarySubtokensRaw.length;
    primaryInitials = [
      for (final w in primarySubtokensNorm.take(origPrimarySubtokenCount))
        if (w.isNotEmpty) w[0],
    ].join();

    final meaningful = [
      for (final w in primarySubtokensNorm)
        if (!_kPathBoilerplate.contains(w)) w,
    ];
    meaningfulSubtokensNorm = meaningful.length >= 2
        ? meaningful
        : const <String>[];
    meaningfulInitials = meaningful.length >= 2
        ? [
            for (final w in meaningful)
              if (w.isNotEmpty) w[0],
          ].join()
        : '';

    var sRange = (-1, -1);
    final stemLen = stemSubtokensNorm.length;
    if (stemLen > 0 && primarySubtokensNorm.length >= stemLen) {
      for (var i = 0; i <= primarySubtokensNorm.length - stemLen; i++) {
        var eq = true;
        for (var j = 0; j < stemLen; j++) {
          if (primarySubtokensNorm[i + j] != stemSubtokensNorm[j]) {
            eq = false;
            break;
          }
        }
        if (eq) {
          sRange = (i, i + stemLen - 1);
          break;
        }
      }
    }
    stemRangeInPrimary = sRange;
  }

  final T value;
  final int idx;
  late final List<String> fieldsRaw;
  late final List<String> fieldsNorm;
  late final String primaryRaw;
  late final String primaryNorm;
  late final String primaryCompact;
  late final List<String> primaryArStems;
  late final String filenameRaw;
  late final String filenameNorm;
  late final String filenameCompact;
  late final String stemRaw;
  late final String stemNorm;
  late final String stemCompact;
  late final List<String> stemSubtokensRaw;
  late final Set<String> stemSubtokensRawSet;
  late final List<String> stemSubtokensNorm;
  late final Set<String> stemSubtokensNormSet;
  late final String stemInitials;
  late final int origStemSubtokenCount;
  late final List<List<String>> fieldsSubtokensRaw;
  late final List<List<String>> fieldsSubtokensNorm;
  late final List<Set<String>> fieldsSubtokensNormSet;
  late final List<String> primarySubtokensRaw;
  late final Set<String> primarySubtokensRawSet;
  late final List<String> primarySubtokensNorm;
  late final Set<String> primarySubtokensNormSet;
  late final int origPrimarySubtokenCount;
  late final String primaryInitials;
  late final List<String> meaningfulSubtokensNorm;
  late final String meaningfulInitials;
  late final (int, int) stemRangeInPrimary;
}

int? _scoreSingleBands1To3<T>(
  String tRaw,
  String tNorm,
  String tCompact,
  List<String> tArStems,
  IndexedFuzzyItem<T> item,
  bool isShort,
) {
  final lenTNorm = tNorm.length;
  final lenTRaw = tRaw.length;
  final lenTComp = tCompact.length;

  // Band 1: Exact Whole Primary / Filename / Stem / Arabic / Compact
  if (tRaw == item.primaryRaw) return 25000;
  if (tNorm == item.primaryNorm) return 24000;
  if (item.filenameRaw.isNotEmpty && tRaw == item.filenameRaw) return 23500;
  if (item.filenameNorm.isNotEmpty && tNorm == item.filenameNorm) return 23000;
  if (item.stemRaw.isNotEmpty && tRaw == item.stemRaw) return 22500;
  if (item.stemNorm.isNotEmpty && tNorm == item.stemNorm) return 22000;
  for (final arS in item.primaryArStems) {
    if (tNorm == arS) return 22000;
  }
  for (final tarS in tArStems) {
    if (tarS == item.primaryNorm) return 22000;
    for (final arS in item.primaryArStems) {
      if (tarS == arS) return 22000;
    }
  }
  if (lenTComp >= 3 &&
      item.primaryCompact.isNotEmpty &&
      tCompact == item.primaryCompact)
    return 20500;
  if (lenTComp >= 3 &&
      item.filenameCompact.isNotEmpty &&
      tCompact == item.filenameCompact)
    return 20300;
  if (lenTComp >= 3 &&
      item.stemCompact.isNotEmpty &&
      tCompact == item.stemCompact)
    return 20000;

  // Band 2: Exact Prefix
  if (item.primaryRaw.startsWith(tRaw))
    return 19000 - math.min(item.primaryRaw.length - lenTRaw, 50);
  if (item.primaryNorm.startsWith(tNorm))
    return 18500 - math.min(item.primaryNorm.length - lenTNorm, 50);
  if (item.filenameRaw.isNotEmpty && item.filenameRaw.startsWith(tRaw))
    return 18000 - math.min(item.filenameRaw.length - lenTRaw, 50);
  if (item.filenameNorm.isNotEmpty && item.filenameNorm.startsWith(tNorm))
    return 17500 - math.min(item.filenameNorm.length - lenTNorm, 50);
  if (item.stemRaw.isNotEmpty && item.stemRaw.startsWith(tRaw))
    return 17000 - math.min(item.stemRaw.length - lenTRaw, 50);
  if (item.stemNorm.isNotEmpty && item.stemNorm.startsWith(tNorm))
    return 16500 - math.min(item.stemNorm.length - lenTNorm, 50);
  for (final arS in item.primaryArStems) {
    if (arS.startsWith(tNorm))
      return 16500 - math.min(arS.length - lenTNorm, 50);
  }
  for (final tarS in tArStems) {
    if (item.primaryNorm.startsWith(tarS))
      return 16500 - math.min(item.primaryNorm.length - tarS.length, 50);
    for (final arS in item.primaryArStems) {
      if (arS.startsWith(tarS))
        return 16500 - math.min(arS.length - tarS.length, 50);
    }
  }
  if (lenTComp >= 3 &&
      item.primaryCompact.isNotEmpty &&
      item.primaryCompact.startsWith(tCompact))
    return 16200 - math.min(item.primaryCompact.length - lenTComp, 50);
  if (lenTComp >= 3 &&
      item.filenameCompact.isNotEmpty &&
      item.filenameCompact.startsWith(tCompact))
    return 16100 - math.min(item.filenameCompact.length - lenTComp, 50);
  if (lenTComp >= 3 &&
      item.stemCompact.isNotEmpty &&
      item.stemCompact.startsWith(tCompact))
    return 16000 - math.min(item.stemCompact.length - lenTComp, 50);

  // Band 3: Whole-Label / Filename / Stem 1-Edit Typo
  if (lenTNorm >= 4 && !isShort) {
    if (isDamerauLevenshtein1(tNorm, item.primaryNorm)) return 15500;
    for (final arS in item.primaryArStems) {
      if (isDamerauLevenshtein1(tNorm, arS)) return 15300;
    }
    for (final tarS in tArStems) {
      if (isDamerauLevenshtein1(tarS, item.primaryNorm)) return 15300;
    }
    if (item.filenameNorm.isNotEmpty &&
        isDamerauLevenshtein1(tNorm, item.filenameNorm))
      return 15000;
    if (item.stemNorm.isNotEmpty && isDamerauLevenshtein1(tNorm, item.stemNorm))
      return 14700;
    if (lenTComp >= 4 &&
        item.primaryCompact.isNotEmpty &&
        isDamerauLevenshtein1(tCompact, item.primaryCompact))
      return 14500;
    if (lenTComp >= 4 &&
        item.stemCompact.isNotEmpty &&
        isDamerauLevenshtein1(tCompact, item.stemCompact))
      return 14500;
    if (lenTComp >= 4 &&
        item.filenameCompact.isNotEmpty &&
        isDamerauLevenshtein1(tCompact, item.filenameCompact))
      return 14500;
  }
  return null;
}

int? _scoreSingleBands4To8<T>(
  String tRaw,
  String tNorm,
  List<String> tArStems,
  IndexedFuzzyItem<T> item,
  bool isShort,
) {
  final lenTNorm = tNorm.length;
  // Band 4: Subtoken Exact
  if (item.stemSubtokensRawSet.contains(tRaw)) return 14000;
  if (item.stemSubtokensNormSet.contains(tNorm)) return 13700;
  if (item.primarySubtokensRawSet.contains(tRaw)) return 13300;
  if (item.primarySubtokensNormSet.contains(tNorm)) return 13000;
  for (final tarS in tArStems) {
    if (item.primarySubtokensNormSet.contains(tarS)) return 13000;
  }

  // Band 5: Subtoken Prefix
  int? bestSubPref;
  void scanPrefix(List<String> words, int baseScore) {
    for (var i = 0; i < words.length; i++) {
      final w = words[i];
      var matched = w.startsWith(tNorm);
      var effLen = lenTNorm;
      if (!matched) {
        for (final tarS in tArStems) {
          if (w.startsWith(tarS)) {
            matched = true;
            effLen = tarS.length;
            break;
          }
        }
      }
      if (matched) {
        final s =
            baseScore -
            math.min<int>(w.length - effLen, 40) +
            (i == 0 ? 150 : 0);
        if (bestSubPref == null || s > bestSubPref!) bestSubPref = s;
      }
    }
  }

  scanPrefix(item.stemSubtokensNorm, 12500);
  scanPrefix(item.primarySubtokensNorm, 12000);
  if (bestSubPref != null) return bestSubPref;

  // Band 6: Subtoken 1-Edit Typo
  if (lenTNorm >= 4 && !isShort) {
    int? bestSubTyp;
    for (final w in item.stemSubtokensNorm) {
      final st = _typoMatchScore(tNorm, w);
      if (st != null && (bestSubTyp == null || 6400 + st > bestSubTyp)) {
        bestSubTyp = 6400 + st;
      }
    }
    for (final w in item.primarySubtokensNorm) {
      final st = _typoMatchScore(tNorm, w);
      if (st != null && (bestSubTyp == null || 5900 + st > bestSubTyp)) {
        bestSubTyp = 5900 + st;
      }
    }
    if (bestSubTyp != null) return bestSubTyp;
  }

  // Band 7: Initialisms & Band 8: DP Acronym Partition
  if (lenTNorm >= 2) {
    if (item.stemInitials.isNotEmpty && tNorm == item.stemInitials)
      return 10000;
    if (item.meaningfulInitials.isNotEmpty && tNorm == item.meaningfulInitials)
      return 9700;
    if (item.primaryInitials.isNotEmpty && tNorm == item.primaryInitials)
      return 9400;
    if (item.stemInitials.startsWith(tNorm))
      return 9200 - math.min(item.stemInitials.length - lenTNorm, 10) * 40;
    if (item.meaningfulInitials.startsWith(tNorm))
      return 8900 -
          math.min(item.meaningfulInitials.length - lenTNorm, 10) * 40;
    if (item.primaryInitials.startsWith(tNorm))
      return 8700 - math.min(item.primaryInitials.length - lenTNorm, 10) * 40;
    if (item.stemSubtokensNorm.length >= 2) {
      final sPart = _findBestPartitionScore(tNorm, item.stemSubtokensNorm);
      if (sPart != null) return sPart + 300;
    }
    if (item.meaningfulSubtokensNorm.length >= 2) {
      final sPart = _findBestPartitionScore(
        tNorm,
        item.meaningfulSubtokensNorm,
      );
      if (sPart != null) return sPart + 150;
    }
    if (item.primarySubtokensNorm.length >= 2) {
      final sPart = _findBestPartitionScore(tNorm, item.primarySubtokensNorm);
      if (sPart != null) return sPart;
    }
  }
  return null;
}

/// 11-Tier Single-Token Scorer (exact 1:1 port of Candidate 308).
int? scoreSingleFuzzyToken<T>(
  String tRaw,
  String tNorm,
  IndexedFuzzyItem<T> item,
  bool isShort,
) {
  final tCompact = makeFuzzyCompact(tNorm);
  final tArStems = getArabicStems(tNorm);
  final b13 = _scoreSingleBands1To3(
    tRaw,
    tNorm,
    tCompact,
    tArStems,
    item,
    isShort,
  );
  if (b13 != null) return b13;
  final b48 = _scoreSingleBands4To8(tRaw, tNorm, tArStems, item, isShort);
  if (b48 != null) return b48;

  final lenTNorm = tNorm.length;
  final lenTRaw = tRaw.length;
  // Band 9: Contiguous Substring in Primary Field
  final posRaw = item.primaryRaw.indexOf(tRaw);
  if (posRaw >= 0) {
    final isB = posRaw == 0 || isFuzzyBoundaryChar(item.primaryRaw[posRaw - 1]);
    if (!isShort || isB) {
      return 7500 +
          (isB ? 300 : 0) -
          math.min<int>(posRaw * 2, 40) -
          math.min<int>(item.primaryRaw.length - lenTRaw, 40);
    }
  }
  final posNorm = item.primaryNorm.indexOf(tNorm);
  if (posNorm >= 0) {
    final isB =
        posNorm == 0 || isFuzzyBoundaryChar(item.primaryNorm[posNorm - 1]);
    if (!isShort || isB) {
      return 7200 +
          (isB ? 300 : 0) -
          math.min<int>(posNorm * 2, 40) -
          math.min<int>(item.primaryNorm.length - lenTNorm, 40);
    }
  }

  // Band 10: Secondary Fields
  for (var fIdx = 1; fIdx < item.fieldsRaw.length; fIdx++) {
    final fRaw = item.fieldsRaw[fIdx];
    final fNorm = item.fieldsNorm[fIdx];
    if (tRaw == fRaw) return 6200;
    if (tNorm == fNorm) return 6000;
    if (fRaw.startsWith(tRaw))
      return 5600 - math.min(fRaw.length - lenTRaw, 30);
    if (fNorm.startsWith(tNorm))
      return 5400 - math.min(fNorm.length - lenTNorm, 30);
    if (item.fieldsSubtokensNormSet[fIdx].contains(tNorm)) return 5200;
    for (final w in item.fieldsSubtokensNorm[fIdx]) {
      if (w.startsWith(tNorm)) return 4800 - math.min(w.length - lenTNorm, 30);
    }
  }
  if (lenTNorm >= 4 && !isShort) {
    for (var fIdx = 1; fIdx < item.fieldsRaw.length; fIdx++) {
      for (final w in item.fieldsSubtokensNorm[fIdx]) {
        final st = _typoMatchScore(tNorm, w);
        if (st != null) return 4400 + (st - 3800);
      }
    }
  }
  if (!isShort) {
    for (var fIdx = 1; fIdx < item.fieldsRaw.length; fIdx++) {
      final fNorm = item.fieldsNorm[fIdx];
      final pos = fNorm.indexOf(tNorm);
      if (pos >= 0) {
        final isB = pos == 0 || isFuzzyBoundaryChar(fNorm[pos - 1]);
        return 4000 + (isB ? 150 : 0) - math.min(pos * 2, 30);
      }
    }
  }

  // Band 11: Subsequence Fuzzy Fallback
  if (!isShort && lenTNorm >= 3) {
    final sRaw = _fuzzySubseqScore(tRaw, item.primaryRaw);
    if (sRaw != null) return sRaw + 2000;
    final sNorm = _fuzzySubseqScore(tNorm, item.primaryNorm);
    if (sNorm != null) return sNorm + 1800;
    for (var fIdx = 1; fIdx < item.fieldsNorm.length; fIdx++) {
      final sSec = _fuzzySubseqScore(tNorm, item.fieldsNorm[fIdx]);
      if (sSec != null) return sSec + 1000;
    }
  }
  return null;
}

int? _scoreTokenInSecondaryField(
  String tRaw,
  String tNorm,
  String fRaw,
  String fNorm,
  List<String> subtokensNorm,
  Set<String> subtokensNormSet,
) {
  final lenT = tNorm.length;
  final tArStems = getArabicStems(tNorm);
  if (tRaw == fRaw) return 5000;
  if (tNorm == fNorm || tArStems.any((tar) => tar == fNorm)) return 4800;
  if (fRaw.startsWith(tRaw))
    return 4500 - math.min(fRaw.length - tRaw.length, 30);
  if (fNorm.startsWith(tNorm)) return 4300 - math.min(fNorm.length - lenT, 30);
  var maxTarLen = 0;
  for (final tar in tArStems) {
    if (fNorm.startsWith(tar) && tar.length > maxTarLen) maxTarLen = tar.length;
  }
  if (maxTarLen > 0) return 4300 - math.min(fNorm.length - maxTarLen, 30);
  if (subtokensNormSet.contains(tNorm) ||
      tArStems.any(subtokensNormSet.contains))
    return 4000;
  for (final w in subtokensNorm) {
    if (w.startsWith(tNorm)) return 3700 - math.min(w.length - lenT, 30);
    var mLen = 0;
    for (final tar in tArStems) {
      if (w.startsWith(tar) && tar.length > mLen) mLen = tar.length;
    }
    if (mLen > 0) return 3700 - math.min(w.length - mLen, 30);
  }
  final pos = fNorm.indexOf(tNorm);
  if (pos >= 0) {
    final isB = pos == 0 || isFuzzyBoundaryChar(fNorm[pos - 1]);
    return 3300 + (isB ? 150 : 0) - math.min(pos * 2, 30);
  }
  if (lenT >= 4) {
    for (final w in subtokensNorm) {
      final s = _typoMatchScore(tNorm, w);
      if (s != null) return 2800 + (s - 3800);
    }
  }
  if (lenT >= 3) {
    final sSeq = _fuzzySubseqScore(tNorm, fNorm);
    if (sSeq != null) return 1800 + (sSeq - 1000);
  }
  return null;
}

int? _scoreWholeMultiQuery<T>(
  String queryRaw,
  String queryNorm,
  IndexedFuzzyItem<T> item,
) {
  final qCompact = makeFuzzyCompact(queryNorm);
  if (queryRaw == item.primaryRaw) return 30000;
  if (queryNorm == item.primaryNorm) return 29000;
  if (item.filenameNorm.isNotEmpty && queryNorm == item.filenameNorm)
    return 28500;
  if (item.stemNorm.isNotEmpty && queryNorm == item.stemNorm) return 28000;
  if (qCompact.isNotEmpty && qCompact == item.primaryCompact) return 27000;
  if (qCompact.isNotEmpty && qCompact == item.filenameCompact) return 26500;
  if (qCompact.isNotEmpty && qCompact == item.stemCompact) return 26000;
  if (item.primaryRaw.startsWith(queryRaw))
    return 24000 - math.min(item.primaryRaw.length - queryRaw.length, 50);
  if (item.primaryNorm.startsWith(queryNorm))
    return 23500 - math.min(item.primaryNorm.length - queryNorm.length, 50);
  if (item.filenameNorm.isNotEmpty && item.filenameNorm.startsWith(queryNorm))
    return 23000 - math.min(item.filenameNorm.length - queryNorm.length, 50);
  if (item.stemNorm.isNotEmpty && item.stemNorm.startsWith(queryNorm))
    return 22500 - math.min(item.stemNorm.length - queryNorm.length, 50);
  if (qCompact.isNotEmpty && item.primaryCompact.startsWith(qCompact))
    return 22000 - math.min(item.primaryCompact.length - qCompact.length, 50);
  if (qCompact.isNotEmpty && item.filenameCompact.startsWith(qCompact))
    return 21500 - math.min(item.filenameCompact.length - qCompact.length, 50);
  if (qCompact.isNotEmpty && item.stemCompact.startsWith(qCompact))
    return 21000 - math.min(item.stemCompact.length - qCompact.length, 50);
  if (queryNorm.length >= 6 &&
      isDamerauLevenshtein1(queryNorm, item.primaryNorm))
    return 21000;
  if (item.stemNorm.isNotEmpty &&
      queryNorm.length >= 6 &&
      isDamerauLevenshtein1(queryNorm, item.stemNorm))
    return 20500;
  if (item.filenameNorm.isNotEmpty &&
      queryNorm.length >= 6 &&
      isDamerauLevenshtein1(queryNorm, item.filenameNorm))
    return 20000;
  if (qCompact.length >= 6 &&
      item.stemCompact.isNotEmpty &&
      isDamerauLevenshtein1(qCompact, item.stemCompact))
    return 19500;
  if (queryNorm.length >= 6 &&
      item.primaryNorm.length > queryNorm.length &&
      isDamerauLevenshtein1(
        queryNorm,
        item.primaryNorm.substring(0, queryNorm.length),
      )) {
    return 19000 - math.min(item.primaryNorm.length - queryNorm.length, 50);
  }
  if (item.stemNorm.isNotEmpty &&
      queryNorm.length >= 6 &&
      item.stemNorm.length > queryNorm.length &&
      isDamerauLevenshtein1(
        queryNorm,
        item.stemNorm.substring(0, queryNorm.length),
      )) {
    return 18500 - math.min(item.stemNorm.length - queryNorm.length, 50);
  }
  final pos = item.primaryNorm.indexOf(queryNorm);
  if (pos >= 0) {
    final isB = pos == 0 || isFuzzyBoundaryChar(item.primaryNorm[pos - 1]);
    return 18000 +
        (isB ? 500 : 0) -
        math.min<int>(pos * 2, 50) -
        math.min<int>(item.primaryNorm.length - queryNorm.length, 50);
  }
  if (item.stemNorm.isNotEmpty) {
    final posStem = item.stemNorm.indexOf(queryNorm);
    if (posStem >= 0) {
      final isB =
          posStem == 0 || isFuzzyBoundaryChar(item.stemNorm[posStem - 1]);
      return 17500 +
          (isB ? 500 : 0) -
          math.min<int>(posStem * 2, 50) -
          math.min<int>(item.stemNorm.length - queryNorm.length, 50);
    }
  }
  return null;
}

/// Bitmask Beam-Search Multi-Token Cross-Field Scorer (beam width 6, top-4 options/token).
int? scoreMultiFuzzyTokens<T>(
  String queryRaw,
  String queryNorm,
  List<String> tokensRaw,
  List<String> tokensNorm,
  IndexedFuzzyItem<T> item,
) {
  final fullScore = _scoreWholeMultiQuery(queryRaw, queryNorm, item);
  final numTokens = tokensNorm.length;
  final tokenOptions = <List<(int, int, int)>>[];

  for (var ti = 0; ti < numTokens; ti++) {
    final tRaw = tokensRaw[ti];
    final tNorm = tokensNorm[ti];
    final opts = <(int, int, int)>[];
    final tArStems = getArabicStems(tNorm);

    for (var idxW = 0; idxW < item.primarySubtokensNorm.length; idxW++) {
      final w = item.primarySubtokensNorm[idxW];
      int? sCand;
      if (idxW < item.primarySubtokensRaw.length &&
          tRaw == item.primarySubtokensRaw[idxW]) {
        sCand = 8000;
      } else if (tNorm == w || tArStems.any((tar) => tar == w)) {
        sCand = 7700;
      } else if (w.startsWith(tNorm)) {
        sCand = 7000 - math.min(w.length - tNorm.length, 30);
      } else {
        var maxTarLen = 0;
        for (final tar in tArStems) {
          if (w.startsWith(tar) && tar.length > maxTarLen)
            maxTarLen = tar.length;
        }
        if (maxTarLen > 0) {
          sCand = 7000 - math.min(w.length - maxTarLen, 30);
        } else if (tNorm.length >= 4) {
          final sTyp = _typoMatchScore(tNorm, w);
          if (sTyp != null) sCand = 1700 + sTyp;
        }
      }
      if (sCand != null) opts.add((sCand, 0, idxW));
    }

    final pos = item.fieldsNorm[0].indexOf(tNorm);
    if (pos >= 0) {
      final isB = pos == 0 || isFuzzyBoundaryChar(item.fieldsNorm[0][pos - 1]);
      opts.add((5500 + (isB ? 200 : 0) - math.min(pos * 2, 40), 0, -1));
    }
    for (var fIdx = 1; fIdx < item.fieldsRaw.length; fIdx++) {
      final sSec = _scoreTokenInSecondaryField(
        tRaw,
        tNorm,
        item.fieldsRaw[fIdx],
        item.fieldsNorm[fIdx],
        item.fieldsSubtokensNorm[fIdx],
        item.fieldsSubtokensNormSet[fIdx],
      );
      if (sSec != null) opts.add((sSec, fIdx, -1));
    }
    if (opts.isEmpty) return fullScore;
    opts.sort((a, b) => b.$1.compareTo(a.$1));
    tokenOptions.add(opts);
  }

  var states = <(int, int, List<int>, List<int>)>[
    (0, 0, const <int>[], const <int>[]),
  ];
  for (final opts in tokenOptions) {
    final nextStates = <(int, int, List<int>, List<int>)>[];
    final topK = math.min(4, opts.length);
    for (var oi = 0; oi < topK; oi++) {
      final (optScore, fIdx, subIdx) = opts[oi];
      for (final (tot, usedMask, fInds, sInds) in states) {
        if (fIdx == 0 && subIdx >= 0 && subIdx < 60) {
          final bit = 1 << subIdx;
          final penalty = (usedMask & bit) != 0 ? -1200 : 0;
          nextStates.add((
            tot + optScore + penalty,
            usedMask | bit,
            [...fInds, fIdx],
            [...sInds, subIdx],
          ));
        } else {
          nextStates.add((
            tot + optScore,
            usedMask,
            [...fInds, fIdx],
            [...sInds, subIdx],
          ));
        }
      }
    }
    nextStates.sort((a, b) => b.$1.compareTo(a.$1));
    states = nextStates.length > 6 ? nextStates.sublist(0, 6) : nextStates;
  }

  if (states.isEmpty) return null;
  var (total, _, bestFieldIndices, bestSubIndices) = states.first;
  final primaryHits = bestFieldIndices.where((f) => f == 0).length;
  if (primaryHits == numTokens) {
    total += 4500;
  } else if (bestFieldIndices.toSet().length == 1) {
    total += 2500;
  } else {
    total += primaryHits * 900 + 1500;
  }

  if (primaryHits == numTokens && bestSubIndices.every((s) => s >= 0)) {
    var inOrder = true;
    var minS = bestSubIndices.first;
    var maxS = bestSubIndices.first;
    for (var i = 0; i < numTokens; i++) {
      if (i + 1 < numTokens && bestSubIndices[i] >= bestSubIndices[i + 1])
        inOrder = false;
      if (bestSubIndices[i] < minS) minS = bestSubIndices[i];
      if (bestSubIndices[i] > maxS) maxS = bestSubIndices[i];
    }
    final span = maxS - minS;
    if (inOrder) {
      total += 1800;
      if (span == numTokens - 1) {
        total += 1000 + (minS == 0 ? 600 : 0);
      } else {
        total += math.max(0, 600 - (span - numTokens + 1) * 150);
      }
    } else if (span == numTokens - 1) {
      total += 600;
    } else {
      total += math.max(0, 400 - (span - numTokens + 1) * 100);
    }
    final (sMin, sMax) = item.stemRangeInPrimary;
    if (sMin >= 0 && bestSubIndices.every((s) => s >= sMin && s <= sMax)) {
      total += 800;
    }
  }

  if (primaryHits == numTokens) {
    final diffPrimary = (item.origPrimarySubtokenCount - numTokens).abs();
    final diffStem = item.origStemSubtokenCount > 0
        ? (item.origStemSubtokenCount - numTokens).abs()
        : diffPrimary;
    final diff = math.min(diffPrimary, diffStem);
    total += diff == 0 ? 1200 : -math.min(diff * 25, 250);
  }
  return fullScore != null ? math.max(total, fullScore) : total;
}
