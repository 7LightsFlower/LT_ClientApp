// audio_state.dart
//
// The speaker's audio state, shown like KIT's session page (session.html,
// "AUDIO STATE BANNER") – same rules, same timings, same words:
//
//   "No audio yet m:ss"  until the first START_AUDIO (time since session start)
//   "Muted m:ss"         while the mic is muted (time since muting)
//   "Music m:ss"         while music plays and nobody speaks (time since the
//                        music started), and for 10 s after a
//                        music_segment_end – the detector sometimes ends a
//                        segment and restarts it a few seconds later, which
//                        continues the same Music timer. The ♪ the ASR sends
//                        as text for music is not shown.
//                        When the music period is over (hold expired, speech,
//                        mute or END) a fixed "Music m:ss" marker with the
//                        final duration stays in the text where the music
//                        was (only for music of 10 s or more).
//   "Silence m:ss"       once nobody has spoken for 3 s, counted from the last
//                        speech/music_segment_end / START_AUDIO
//   nothing              while someone speaks, and after the session ended
//
// Built from the ASR stream (asr:…): controll START / START_AUDIO / PAUSE /
// END and signal speech_/music_segment_start/_end. Joining in the middle of
// a state works because the ASR history (get_previous_messages) holds all of
// these; replayed with the server arrival times (time_arrive_mediator) it
// gives the state and when it began.

enum AudioBannerKind { noAudio, muted, silence, music }

class AudioBanner {
  const AudioBanner(this.kind, this.since);
  final AudioBannerKind kind;

  /// When the state began (local clock).
  final DateTime since;
}

/// A music period that is over: stays in the text as "Music m:ss".
class MusicMarker {
  const MusicMarker(this.audioTime, this.duration);

  /// Audio time (seconds, like the transcript's start/end) where the music
  /// ended – from the ♪ texts; null if none came.
  final double? audioTime;
  final Duration duration;
}

/// True for text that is only music symbols ("♪", "♪ ♪").
bool isMusicOnlyText(String text) {
  final plain = text.replaceAll(RegExp(r'<[^>]*>'), '');
  return RegExp('[♪♫]').hasMatch(plain) && plain.replaceAll(RegExp('[♪♫]'), '').trim().isEmpty;
}

/// Text without music symbols (they are shown as the Music banner instead).
String withoutMusicSymbols(String text) => text.replaceAll(RegExp('[♪♫]'), '');

class AudioState {
  AudioState({this.onMusicMarker});

  static const silenceShowAfter = Duration(seconds: 3);
  static const musicHoldAfterEnd = Duration(seconds: 10);

  /// Music periods shorter than this leave no marker (often false detections).
  static const musicMarkerMin = Duration(seconds: 10);

  /// Called when a music period of [musicMarkerMin] or more is over.
  final void Function(MusicMarker marker)? onMusicMarker;

  // Per ASR sender: an ASR behind speaker diarization re-sends the signals of
  // the ASR in front of it, and the two streams are not ordered.
  final Map<String, bool> _inSpeech = {}; // speech or music segment
  final Map<String, bool> _inMusic = {}; // subset: music segment
  final Map<String, bool> _muted = {};
  bool _started = false;
  bool _ended = false;
  DateTime? _silenceSince;
  DateTime? _sessionStarted;
  DateTime? _mutedSince;
  DateTime? _musicSince;
  DateTime? _musicEnded;
  double? _musicAudioEnd;
  final DateTime _created = DateTime.now();

  /// Server time (seconds) of the newest message applied: older history must
  /// not roll the state back.
  double _lastServerTime = 0;

  static bool _any(Map<String, bool> m) => m.values.any((v) => v);

  void reset() {
    _inSpeech.clear();
    _inMusic.clear();
    _muted.clear();
    _started = _ended = false;
    _silenceSince = _sessionStarted = _mutedSince = _musicSince = _musicEnded = null;
    _musicAudioEnd = null;
    _lastServerTime = 0;
  }

  bool _musicHeld(DateTime now) =>
      _musicEnded != null && _musicSince != null && now.difference(_musicEnded!) < musicHoldAfterEnd;

  void _finalizeMusic(DateTime end) {
    final since = _musicSince;
    if (since != null) {
      final d = end.difference(since);
      if (d >= musicMarkerMin) onMusicMarker?.call(MusicMarker(_musicAudioEnd, d));
    }
    _musicSince = _musicEnded = null;
    _musicAudioEnd = null;
  }

  /// Applies one message (live or from history). Returns true if it was an
  /// audio-state message (controls, signals, or music-only ASR text).
  bool apply(Map<String, dynamic> m, {bool fromHistory = false}) {
    final sender = m['sender'];
    if (sender is! String || !sender.startsWith('asr')) return false;

    final seq = m['seq'];
    if (m['unstable'] == false && seq is String && isMusicOnlyText(seq)) {
      final end = double.tryParse('${m['end']}');
      if (end != null && (_musicAudioEnd == null || end > _musicAudioEnd!)) _musicAudioEnd = end;
      return true;
    }

    final signal = m['signal'];
    final control = m['controll'];
    final isSegmentStart = signal == 'speech_segment_start' || signal == 'music_segment_start';
    final isSignal = isSegmentStart || signal == 'speech_segment_end' || signal == 'music_segment_end';
    if (!isSignal && control != 'START' && control != 'PAUSE' && control != 'START_AUDIO' && control != 'END') {
      return false;
    }

    final t = m['time_arrive_mediator'];
    final serverTime = t is num ? t.toDouble() : null;
    var now = DateTime.now();
    if (fromHistory) {
      if (serverTime == null || serverTime < _lastServerTime) return true;
      final at = DateTime.fromMillisecondsSinceEpoch((serverTime * 1000).round());
      if (at.isBefore(now)) now = at;
    }
    if (serverTime != null && serverTime > _lastServerTime) _lastServerTime = serverTime;

    final wasMuted = _any(_muted);
    final hadMusic = _any(_inMusic);
    if (control == 'START') {
      _sessionStarted = now;
    } else if (control == 'END') {
      _inSpeech.clear();
      _muted.clear();
      _inMusic.clear();
      _ended = true;
      _silenceSince = null;
    } else if (control == 'PAUSE') {
      // Muting means audio was flowing before, even if we missed its start.
      _started = true;
      _ended = false;
      _muted[sender] = true;
      _inSpeech[sender] = false;
      _inMusic[sender] = false;
      _silenceSince = null; // the silence after unmuting counts afresh
    } else {
      // START_AUDIO or a VAD signal: audio from this sender flows.
      _started = true;
      _ended = false;
      _muted[sender] = false;
      _inMusic[sender] = signal == 'music_segment_start';
      if (isSegmentStart) {
        _inSpeech[sender] = true;
        _silenceSince = null;
      } else {
        _inSpeech[sender] = false;
        if (_any(_inSpeech)) {
          _silenceSince = null;
        } else if (isSignal || _silenceSince == null) {
          // a segment end starts a new silence; START_AUDIO only when none
          // is running (the second START_AUDIO via diarization keeps it)
          _silenceSince = now;
        }
      }
    }
    final isMuted = _any(_muted);
    if (isMuted && !wasMuted) _mutedSince = now; // a 2nd PAUSE keeps the start
    if (!isMuted) _mutedSince = null;

    final hasMusic = _any(_inMusic);
    final speechStarted = signal == 'speech_segment_start';
    if (control == 'END' || control == 'PAUSE' || speechStarted) {
      // speech or muting ends the music right away, without a hold
      if (!hasMusic && _musicSince != null) _finalizeMusic(_musicEnded ?? now);
    } else if (hasMusic && !hadMusic) {
      // Music restarting within the hold continues the running timer.
      if (!_musicHeld(now)) {
        if (_musicEnded != null) _finalizeMusic(_musicEnded!); // previous period is over
        _musicSince = now;
      }
      _musicEnded = null;
    } else if (!hasMusic && hadMusic) {
      _musicEnded = now; // keep _musicSince for a possible restart
    }
    tick(now);
    return true;
  }

  /// Call every second: ends a music period whose hold ran out.
  void tick([DateTime? at]) {
    final now = at ?? DateTime.now();
    if (_musicEnded != null && !_any(_inMusic) && !_musicHeld(now)) _finalizeMusic(_musicEnded!);
  }

  /// What to show right now, or null for nothing.
  AudioBanner? get banner {
    final now = DateTime.now();
    if (_ended) return null;
    if (!_started) return AudioBanner(AudioBannerKind.noAudio, _sessionStarted ?? _created);
    if (_any(_muted)) return AudioBanner(AudioBannerKind.muted, _mutedSince ?? now);
    if (_any(_inMusic) || _musicHeld(now)) {
      // Someone speaking (another sender in a speech segment) hides it.
      final speaking = _inSpeech.entries.any((e) => e.value && _inMusic[e.key] != true);
      if (speaking) return null;
      return AudioBanner(AudioBannerKind.music, _musicSince ?? now);
    }
    final s = _silenceSince;
    if (s == null || now.difference(s) < silenceShowAfter) return null;
    return AudioBanner(AudioBannerKind.silence, s);
  }
}

/// "m:ss" or "h:mm:ss", like KIT's banner.
String formatBannerTime(Duration d) {
  final sec = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = sec ~/ 3600, m = (sec % 3600) ~/ 60, s = sec % 60;
  final ss = s.toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$ss' : '$m:$ss';
}

/// The banner's word in the window's language (KIT's own words).
String bannerLabel(AudioBannerKind kind, String? language) {
  final words = _wordsFor(language);
  return switch (kind) {
    AudioBannerKind.silence => words[0],
    AudioBannerKind.muted => words[1],
    AudioBannerKind.noAudio => words[2],
    AudioBannerKind.music => words.length > 3 ? words[3] : 'Music',
  };
}

List<String> _wordsFor(String? language) {
  if (language == null) return _bannerWords['English']!;
  final exact = _bannerWords[language];
  if (exact != null) return exact;
  // "German Summary", "Chinese (China)", "English/German" → first word
  final first = language.split(RegExp(r'[\s(/]')).first;
  return _bannerWords[first] ?? _bannerWords['English']!;
}

// [Silence, Muted, No audio yet, Music] – copied from KIT's session page.
const Map<String, List<String>> _bannerWords = {
  'English': ['Silence', 'Muted', 'No audio yet', 'Music'],
  'German': ['Stille', 'Stummgeschaltet', 'Noch kein Audio', 'Musik'],
  'French': ['Silence', 'Micro coupé', "Pas encore d'audio", 'Musique'],
  'Spanish': ['Silencio', 'Silenciado', 'Aún no hay audio', 'Música'],
  'Italian': ['Silenzio', 'Muto', 'Ancora nessun audio', 'Musica'],
  'Portuguese': ['Silêncio', 'Silenciado', 'Ainda sem áudio', 'Música'],
  'Dutch': ['Stilte', 'Gedempt', 'Nog geen audio', 'Muziek'],
  'Polish': ['Cisza', 'Wyciszono', 'Brak dźwięku', 'Muzyka'],
  'Czech': ['Ticho', 'Ztlumeno', 'Zatím bez zvuku', 'Hudba'],
  'Slovak': ['Ticho', 'Stlmené', 'Zatiaľ bez zvuku', 'Hudba'],
  'Slovenian': ['Tišina', 'Utišano', 'Še ni zvoka', 'Glasba'],
  'Croatian': ['Tišina', 'Utišano', 'Još nema zvuka', 'Glazba'],
  'Bosnian': ['Tišina', 'Utišano', 'Još nema zvuka', 'Muzika'],
  'Serbian': ['Тишина', 'Утишано', 'Још нема звука', 'Музика'],
  'Ukrainian': ['Тиша', 'Мікрофон вимкнено', 'Ще немає звуку', 'Музика'],
  'Russian': ['Тишина', 'Микрофон выключен', 'Звука пока нет', 'Музыка'],
  'Belarusian': ['Цішыня', 'Мікрафон выключаны', 'Гуку пакуль няма', 'Музыка'],
  'Bulgarian': ['Тишина', 'Заглушен', 'Все още няма звук', 'Музика'],
  'Macedonian': ['Тишина', 'Исклучен звук', 'Сè уште нема звук', 'Музика'],
  'Romanian': ['Liniște', 'Microfon dezactivat', 'Încă nu există sunet', 'Muzică'],
  'Hungarian': ['Csend', 'Némítva', 'Még nincs hang', 'Zene'],
  'Greek': ['Σιωπή', 'Σε σίγαση', 'Δεν υπάρχει ακόμη ήχος', 'Μουσική'],
  'Turkish': ['Sessizlik', 'Sessize alındı', 'Henüz ses yok', 'Müzik'],
  'Swedish': ['Tystnad', 'Ljud av', 'Inget ljud än', 'Musik'],
  'Norwegian': ['Stillhet', 'Dempet', 'Ingen lyd ennå', 'Musikk'],
  'Norwegian Bokmål': ['Stillhet', 'Dempet', 'Ingen lyd ennå', 'Musikk'],
  'Danish': ['Stilhed', 'Slået fra', 'Ingen lyd endnu', 'Musik'],
  'Finnish': ['Hiljaisuus', 'Mykistetty', 'Ei vielä ääntä', 'Musiikki'],
  'Estonian': ['Vaikus', 'Vaigistatud', 'Heli veel pole', 'Muusika'],
  'Latvian': ['Klusums', 'Skaņa izslēgta', 'Vēl nav skaņas', 'Mūzika'],
  'Lithuanian': ['Tyla', 'Nutildyta', 'Garso dar nėra', 'Muzika'],
  'Icelandic': ['Þögn', 'Slökkt á hljóði', 'Ekkert hljóð enn', 'Tónlist'],
  'Irish': ['Ciúnas', 'Balbhaithe', 'Gan fuaim fós', 'Ceol'],
  'Welsh': ['Distawrwydd', "Wedi'i dawelu", 'Dim sain eto', 'Cerddoriaeth'],
  'Catalan': ['Silenci', 'Silenciat', "Encara no hi ha àudio", 'Música'],
  'Basque': ['Isiltasuna', 'Mututua', 'Oraindik ez dago audiorik', 'Musika'],
  'Galician': ['Silencio', 'Silenciado', 'Aínda non hai audio', 'Música'],
  'Albanian': ['Heshtje', 'I heshtur', 'Ende pa audio', 'Muzikë'],
  'Maltese': ['Skiet', 'Mutat', 'L-ebda awdjo għadu', 'Mużika'],
  'Arabic': ['صمت', 'مكتوم', 'لا يوجد صوت بعد', 'موسيقى'],
  'Hebrew': ['שקט', 'מושתק', 'אין עדיין שמע', 'מוזיקה'],
  'Persian': ['سکوت', 'بی‌صدا', 'هنوز صدایی نیست', 'موسیقی'],
  'Urdu': ['خاموشی', 'خاموش کردہ', 'ابھی آڈیو نہیں', 'موسیقی'],
  'Hindi': ['मौन', 'म्यूट', 'अभी तक कोई ऑडियो नहीं', 'संगीत'],
  'Bengali': ['নীরবতা', 'মিউট', 'এখনও কোনো অডিও নেই', 'সংগীত'],
  'Tamil': ['அமைதி', 'முடக்கப்பட்டது', 'இன்னும் ஒலி இல்லை', 'இசை'],
  'Telugu': ['నిశ్శబ్దం', 'మ్యూట్ చేయబడింది', 'ఇంకా ఆడియో లేదు', 'సంగీతం'],
  'Chinese': ['静默', '已静音', '尚无音频', '音乐'],
  'Japanese': ['無音', 'ミュート中', 'まだ音声がありません', '音楽'],
  'Korean': ['무음', '음소거됨', '아직 오디오 없음', '음악'],
  'Vietnamese': ['Im lặng', 'Đã tắt tiếng', 'Chưa có âm thanh', 'Âm nhạc'],
  'Thai': ['เงียบ', 'ปิดเสียงอยู่', 'ยังไม่มีเสียง', 'ดนตรี'],
  'Indonesian': ['Hening', 'Dibisukan', 'Belum ada audio', 'Musik'],
  'Malay': ['Senyap', 'Dibisukan', 'Belum ada audio', 'Muzik'],
  'Filipino': ['Katahimikan', 'Naka-mute', 'Wala pang audio', 'Musika'],
  'Georgian': ['სიჩუმე', 'დადუმებულია', 'ჯერ აუდიო არ არის', 'მუსიკა'],
  'Armenian': ['Լռություն', 'Ձայնն անջատված է', 'Դեռ ձայն չկա', 'Երաժշտություն'],
  'Azerbaijani': ['Sükut', 'Səssiz', 'Hələ səs yoxdur', 'Musiqi'],
  'Kazakh': ['Тыныштық', 'Дыбыс өшірілген', 'Әзірге дыбыс жоқ', 'Музыка'],
  'Swahili': ['Kimya', 'Imenyamazishwa', 'Bado hakuna sauti', 'Muziki'],
};
