// live_document.dart
//
// Builds the "Session Output" layout of the GetAllSubtitled backend
// (lib/backend/transcript_export.py → build_blocks) on the fly, from the
// messages of a running KIT session:
//
//     Global summary (once, at the top)
//     Heading
//     Speaker
//     Running text, one paragraph per speaker / paragraph break …
//         Summary: …            (chapter summaries where they occur)
//
// Everything is kept per language. KIT sends the structure separately from
// the text: headings / paragraph breaks come from "textstructurer:…_<lang>",
// summaries from "summarizer:…_<lang>", each with a start time. Sorting all
// items of a language by start time puts every heading, break and summary at
// the right place, even though they arrive later than the text they belong to.

/// One piece of a language's document: a text segment or a structure marker.
class LiveItem {
  LiveItem({
    required this.start,
    required this.kind,
    required this.text,
    required this.order,
    this.unstable = false,
    this.speaker,
    this.sender,
    this.messageId,
    this.end,
    this.messageIds = const {},
    this.wordIds = const {},
  });

  /// Source word ids of the segment (asr: word_id, mt: sourceTokens) – lets a
  /// speaker diarization message (refined_sentence_cluster) find its text.
  final Set<int> wordIds;

  /// End time (seconds), if KIT sent one.
  final double? end;

  /// Every message_id this text has had – KIT re-sends corrected text with a
  /// new id, while the spoken audio may still name the old one.
  final Set<int> messageIds;

  /// KIT stream ("mt:1") and its message_id – lets a spoken translation
  /// (tts:1, min/max_message_id) find the text it speaks.
  final String? sender;
  final int? messageId;

  /// Start time in KIT's clock (seconds). Decides the position.
  final double start;

  /// 'text' for transcript/translation segments, otherwise KIT's markup:
  /// 'heading', 'paragraphBreak', 'summary', 'global_summary', 'notes',
  /// 'postedited', 'chapterBreak' …
  final String kind;
  final String text;

  /// Arrival order – keeps items with the same start time in sequence.
  final int order;

  /// Still being recognised; shown greyed, left out of exports.
  final bool unstable;

  /// Speaker id ("Alice", "Anonymous-2"); diarization may change it later.
  String? speaker;
}

// ── Speakers (speaker diarization) ─────────────────────────────────────────
// Same rules as KIT's page (get_spk / updateSpeakerTagsForSection):
//  • the id is the last part of "speakerName" ("<session>:asr:…:Alice");
//    "unk-3" becomes "Anonymous-3", shown as "Unknown";
//  • a "refined_sentence_cluster" message moves a sentence to its final
//    speaker, found by word ids (asr: word_id, translations: sourceTokens);
//  • a speaker label is shown where the speaker changes and at the start of
//    every chapter.

/// Speaker id from KIT's "speakerName", or null.
String? speakerIdFrom(Object? speakerName) {
  if (speakerName is! String || speakerName.trim().isEmpty) return null;
  var spk = speakerName.split(':').last.trim();
  if (spk.isEmpty) return null;
  if (spk.startsWith('unk-')) spk = 'Anonymous-${spk.split('-')[1]}';
  return spk;
}

/// How a speaker id is shown.
String speakerDisplayName(String id) => id.startsWith('Anonymous-') ? 'Unknown' : id;

/// Word ids from a message field (a list, or a string like "[0, 1, 2]").
Set<int> wordIdsFrom(Object? v) {
  if (v is List) {
    return {for (final x in v) if (x is num) x.toInt() else if (int.tryParse('$x') != null) int.parse('$x')};
  }
  if (v is String) {
    return {for (final m in RegExp(r'-?\d+').allMatches(v)) int.parse(m.group(0)!)};
  }
  return const {};
}

/// One received segment inside a paragraph (for highlighting what is
/// being spoken). [text] already carries its leading space.
class DocSpan {
  const DocSpan(this.text,
      {this.key = '', this.sender, this.messageId, this.messageIds = const {}, this.pending = false});
  final String text;

  /// The item's key in the document (stable across rebuilds).
  final String key;
  final Set<int> messageIds;
  final String? sender;
  final int? messageId;
  final bool pending;
}

/// One block of the rendered document.
class DocBlock {
  const DocBlock(this.kind, this.text, {this.pending = '', this.spans = const []});

  /// Paragraphs only: the segments it is made of, in order.
  final List<DocSpan> spans;

  /// 'heading', 'speaker', 'para', 'summary', 'notes' or 'postedited'.
  final String kind;

  /// Final text.
  final String text;

  /// Unstable text at the end of a paragraph (live view only).
  final String pending;
}

class DocContent {
  const DocContent(this.globalSummaries, this.blocks);
  final List<String> globalSummaries;
  final List<DocBlock> blocks;
  bool get isEmpty => globalSummaries.isEmpty && blocks.isEmpty;
}

class LiveDocument {
  final Map<String, Map<String, LiveItem>> _items = {};
  int _order = 0;

  /// Goes up with every change (lets callers cache what they computed).
  int revision = 0;
  double? _firstStart;
  double? _lastEnd;

  /// When the first message of this session arrived (for the export date).
  DateTime? firstSeen;

  /// Languages that have content, in order of appearance.
  List<String> get languages => _items.keys.toList();

  bool hasLanguage(String language) => _items.containsKey(language);

  void clear() {
    _items.clear();
    _speakerFixes.clear();
    _music.clear();
    _shown.clear();
    _shownRank.clear();
    _spokenStream.clear();
    revision++;
    _order = 0;
    _firstStart = null;
    _lastEnd = null;
    firstSeen = null;
  }

  /// Adds or replaces (same [key]) one item of [language].
  void upsert(
    String language,
    String key, {
    required double start,
    required String kind,
    required String text,
    bool unstable = false,
    String? speaker,
    double? end,
    String? sender,
    int? messageId,
    Set<int> wordIds = const {},
  }) {
    final lane = _items.putIfAbsent(language, () => {});
    final previous = lane[key];
    final ids = <int>{...?previous?.messageIds, if (messageId != null) messageId};
    lane[key] = LiveItem(
      start: start,
      end: end,
      kind: kind,
      text: text,
      unstable: unstable,
      speaker: _assignedSpeaker(sender, wordIds) ?? speaker,
      wordIds: wordIds,
      sender: sender,
      messageId: messageId,
      messageIds: ids,
      order: previous?.order ?? _order++,
    );
    revision++;
    firstSeen ??= DateTime.now();
    // Duration of the talk, from the text segments' (absolute) times only.
    if (kind == 'text' && start > 1e6) {
      final e = (end != null && end > start) ? end : start;
      if (_firstStart == null || start < _firstStart!) _firstStart = start;
      if (_lastEnd == null || e > _lastEnd!) _lastEnd = e;
    }
  }

  // Speaker diarization results, kept so text that arrives (or is replaced)
  // later still gets its final speaker.
  final List<({String sender, Set<int> wordIds, String speaker})> _speakerFixes = [];

  /// Same stream for a speaker fix. All ASR streams (asr:0, asr:speaker…)
  /// count as one: they share the word ids, like the one window on KIT's page.
  static bool _sameStream(String? a, String b) =>
      a == b || (a != null && a.startsWith('asr') && b.startsWith('asr'));

  String? _assignedSpeaker(String? sender, Set<int> wordIds) {
    if (sender == null || wordIds.isEmpty) return null;
    for (final f in _speakerFixes.reversed) {
      if (_sameStream(sender, f.sender) && f.wordIds.any(wordIds.contains)) return f.speaker;
    }
    return null;
  }

  /// A refined_sentence_cluster message of [sender]: the segments of that
  /// stream containing any of [wordIds] belong to [speaker].
  void assignSpeaker(String sender, Set<int> wordIds, String speaker) {
    if (wordIds.isEmpty) return;
    _speakerFixes.add((sender: sender, wordIds: wordIds, speaker: speaker));
    var changed = false;
    for (final lane in _items.values) {
      for (final it in lane.values) {
        if (it.kind == 'text' &&
            _sameStream(it.sender, sender) &&
            it.speaker != speaker &&
            it.wordIds.any(wordIds.contains)) {
          it.speaker = speaker;
          changed = true;
        }
      }
    }
    if (changed) revision++;
  }

  /// Removes one item (KIT's "action": "remove", or a finished unstable tail).
  void remove(String language, String key) {
    if (_items[language]?.remove(key) != null) revision++;
  }

  // ── Which stream's text is shown per language ──
  //
  // The server can map more than one stream to the same language; showing all
  // of them would print every sentence twice. All are kept, one is shown:
  // the stream the spoken audio reads (so highlighting finds its text),
  // otherwise the best-ranked stream that arrived first.

  final Map<String, String> _shown = {};
  final Map<String, int> _shownRank = {};
  final Map<String, String> _spokenStream = {};

  /// The stream whose text [build] shows for [language].
  String? shownSender(String language) => _shown[language];

  /// A text stream for [language] sent something.
  void offerSender(String language, String sender, int rank) {
    final spoken = _spokenStream[language];
    if (spoken != null && _shown[language] == spoken) return;
    if (sender == spoken) {
      _show(language, sender, 1 << 20);
      return;
    }
    final current = _shown[language];
    if (current == null || (current != sender && rank > (_shownRank[language] ?? 0))) {
      _show(language, sender, rank);
    }
  }

  /// The spoken audio of [language] reads [sender]'s text: show that one.
  void preferSender(String language, String sender) {
    if (_spokenStream[language] == sender) return;
    _spokenStream[language] = sender;
    final has = _items[language]?.values.any((it) => it.kind == 'text' && it.sender == sender) ?? false;
    if (has) _show(language, sender, 1 << 20);
  }

  void _show(String language, String sender, int rank) {
    if (_shown[language] != sender) {
      _shown[language] = sender;
      revision++;
    }
    _shownRank[language] = rank;
  }

  // ── Music markers ("Music 1:23" where a music period was) ──
  final List<LiveItem> _music = [];

  /// Adds a finished music period at audio time [start] to every language.
  void addMusicMarker(double start, String duration) {
    _music.add(LiveItem(start: start, kind: 'music', text: duration, order: _order++));
    revision++;
  }

  /// End of the newest text segment (audio time), or null.
  double? get lastTextEnd {
    double? last;
    for (final lane in _items.values) {
      for (final it in lane.values) {
        if (it.kind != 'text') continue;
        final e = (it.end != null && it.end! > it.start) ? it.end! : it.start;
        if (last == null || e > last) last = e;
      }
    }
    return last;
  }

  /// Length of the talk so far, or null if unknown.
  Duration? get duration {
    if (_firstStart == null || _lastEnd == null) return null;
    final seconds = _lastEnd! - _firstStart!;
    if (seconds <= 0) return null;
    return Duration(milliseconds: (seconds * 1000).round());
  }

  /// The document of one language, in the Session Output layout.
  DocContent build(String language) {
    final lane = _items[language];
    if (lane == null || lane.isEmpty) return const DocContent([], []);

    final keyOf = <LiveItem, String>{for (final e in lane.entries) e.value: e.key};
    final shown = _shown[language];
    final items = lane.values
        .where((it) => it.kind != 'text' || shown == null || it.sender == null || it.sender == shown)
        .toList()
      ..addAll(_music)
      ..sort((a, b) {
        // Like KIT's page: text still being recognised is always the tail.
        if (a.unstable != b.unstable) return a.unstable ? 1 : -1;
        final c = a.start.compareTo(b.start);
        return c != 0 ? c : a.order.compareTo(b.order);
      });

    final globalSummaries = <String>[];
    final blocks = <DocBlock>[];
    final stable = <String>[];
    final pending = <String>[];
    final stableItems = <LiveItem>[];
    final pendingItems = <LiveItem>[];
    final lastBox = <String, String>{};
    var speaker = '';

    void flush() {
      if (stable.isEmpty && pending.isEmpty) return;
      // Spans with the same spacing as joinRunningText.
      final spans = <DocSpan>[];
      String last = '';
      void addSpans(List<String> texts, List<LiveItem> from, bool isPending) {
        for (var i = 0; i < texts.length; i++) {
          final t = texts[i].trim();
          if (t.isEmpty) continue;
          final space = last.isNotEmpty && !(_noSpace.hasMatch(last) && _noSpace.hasMatch(t[0]));
          spans.add(DocSpan(space ? ' $t' : t,
              key: keyOf[from[i]] ?? '',
              sender: from[i].sender,
              messageId: from[i].messageId,
              messageIds: from[i].messageIds,
              pending: isPending));
          last = t[t.length - 1];
        }
      }
      addSpans(stable, stableItems, false);
      addSpans(pending, pendingItems, true);
      blocks.add(DocBlock('para', joinRunningText(stable),
          pending: joinRunningText(pending), spans: spans));
      stable.clear();
      pending.clear();
      stableItems.clear();
      pendingItems.clear();
    }

    for (final item in items) {
      final raw = item.text;
      final text = cleanMarkupText(raw);
      final kind = item.kind;

      if (kind == 'paragraphBreak' ||
          (kind == 'text' && raw.toLowerCase().contains('<br') && text.isEmpty)) {
        flush();
        continue;
      }
      if (text.isEmpty) continue;

      if (kind == 'global_summary') {
        if (!globalSummaries.contains(text)) globalSummaries.add(text);
        continue;
      }
      if (kind == 'summary' || kind == 'notes' || kind == 'postedited') {
        flush();
        if (lastBox[kind] != text) {
          // KIT repeats them
          blocks.add(DocBlock(kind, text));
          lastBox[kind] = text;
        }
        continue;
      }
      if (kind == 'heading') {
        flush();
        blocks.add(DocBlock('heading', text));
        speaker = ''; // every chapter starts with its speaker's label
        continue;
      }
      if (kind == 'music') {
        // Its own line, like KIT's page: the text after it starts anew.
        flush();
        blocks.add(DocBlock('music', text));
        continue;
      }
      if (kind != 'text') {
        // chapterBreak and other markers without text to show
        flush();
        if (kind == 'chapterBreak') speaker = '';
        continue;
      }

      final name = item.speaker ?? '';
      if (name.isNotEmpty && name != speaker) {
        flush();
        speaker = name;
        blocks.add(DocBlock('speaker', speakerDisplayName(name)));
      }
      // Unstable text only at the very end of a paragraph; a stable segment
      // after it means it was replaced – drop what was pending.
      if (item.unstable) {
        pending.add(text);
        pendingItems.add(item);
      } else {
        if (pending.isNotEmpty) {
          pending.clear();
          pendingItems.clear();
        }
        stable.add(text);
        stableItems.add(item);
      }
    }
    flush();
    // The global summary of the newest version only (KIT updates it).
    final gs = globalSummaries.isEmpty ? <String>[] : [globalSummaries.last];
    return DocContent(gs, blocks);
  }
}

// ── text helpers (same rules as transcript_export.py) ──────────────────────

final RegExp _noSpace = RegExp('[　-鿿豈-﫿＀-￯฀-๿]');

/// Running text: a space between segments, none inside CJK / Thai.
String joinRunningText(List<String> parts) {
  final out = StringBuffer();
  String last = '';
  for (var p in parts) {
    p = p.trim();
    if (p.isEmpty) continue;
    if (out.isNotEmpty && !(_noSpace.hasMatch(last) && _noSpace.hasMatch(p[0]))) {
      out.write(' ');
    }
    out.write(p);
    last = p[p.length - 1];
  }
  return out.toString();
}

/// Removes KIT's HTML (<br />, <b> …) from a segment.
String cleanMarkupText(String text) {
  final noBr = text.replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ');
  return noBr.replaceAll(RegExp(r'<[^>]+>'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
}
