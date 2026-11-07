import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:inject_x/inject_x.dart';
import 'package:just_audio/just_audio.dart';
import 'package:random_mu/client/audio_player_handler.dart';
import 'package:random_mu/client/subsonic_models.dart';
import 'package:random_mu/l10n/l10n.dart';
import 'package:random_mu/main.dart';
import 'package:random_mu/services/preference_service.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// Shows the lyrics of a track, highlighting the current line and following the
/// playback when the server returns synced lyrics.
///
/// When the page is opened on the track that is currently playing (the usual
/// case from the player) it also follows the queue: when the next track starts,
/// its lyrics are loaded. Opening the lyrics of a specific track from a list
/// keeps that track's lyrics on screen instead.
class LyricsPage extends ConsumerStatefulWidget {
  const LyricsPage({
    super.key,
    required this.songId,
    this.artist,
    this.title,
  });

  final String songId;
  final String? artist;
  final String? title;

  @override
  ConsumerState<LyricsPage> createState() => _LyricsPageState();
}

class _LyricsPageState extends ConsumerState<LyricsPage> {
  final ScrollController _scrollController = ScrollController();

  late final PreferenceService _preferences;
  late String _songId = widget.songId;
  late String? _artist = widget.artist;
  late String? _title = widget.title;

  List<LyricLine> _lines = const [];
  List<GlobalKey> _lineKeys = const [];
  bool _synced = false;
  bool _loading = true;
  String? _error;
  int _activeLine = -1;

  /// True when the page shows the track that is loaded in the player, so it can
  /// keep up with the queue instead of staying on the opening track.
  bool _followPlayback = false;

  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<SequenceState?>? _sequenceSubscription;

  /// Ignore lyrics responses that arrive after a newer request.
  int _requestId = 0;

  bool _keepScreenOn = false;
  bool _keepScreenOnChangedByUser = false;

  @override
  void initState() {
    super.initState();
    _preferences = inject<PreferenceService>();

    final audioPlayer = ref.read(playerServiceProvider).audioPlayer;
    _followPlayback = _playingMediaItem(audioPlayer)?.id == _songId;

    // The position stream drives the highlighted line; it only matters when the
    // page follows the playing track (timings belong to that track).
    _positionSubscription = audioPlayer.positionStream.listen(_onPosition);
    _sequenceSubscription =
        audioPlayer.sequenceStateStream.listen(_onSequenceState);

    _restoreKeepScreenOn();
    _load();
  }

  @override
  void dispose() {
    _positionSubscription?.cancel();
    _sequenceSubscription?.cancel();
    _scrollController.dispose();
    // The wake lock is scoped to this screen: leaving it releases the screen.
    unawaited(_applyWakelock(false));
    super.dispose();
  }

  MediaItem? _playingMediaItem(AudioPlayer audioPlayer) {
    final source = audioPlayer.sequenceState.currentSource;
    // A restored session may not have a sequence yet: the handler still holds
    // the metadata of the last track.
    return (source?.tag as MediaItem?) ??
        AudioPlayerHandler.instance?.mediaItem.value;
  }

  /// Loads the lyrics of the current track, discarding stale responses.
  Future<void> _load() async {
    final request = ++_requestId;
    final songId = _songId;
    final artist = _artist;
    final title = _title;

    _LyricsResult? result;
    String? error;
    try {
      result = await _fetch(songId, artist, title);
    } catch (e) {
      error = '$e';
    }
    if (!mounted || request != _requestId) return;

    final lines = result?.lines ?? const <LyricLine>[];
    setState(() {
      _loading = false;
      _error = error;
      _lines = lines;
      _synced = result?.isSynced ?? false;
      _lineKeys = List.generate(lines.length, (_) => GlobalKey());
      _activeLine = -1;
    });
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _syncActiveLine();
  }

  Future<_LyricsResult> _fetch(
    String songId,
    String? artist,
    String? title,
  ) async {
    final client = ref.read(playerServiceProvider).client;

    // Prefer OpenSubsonic structured lyrics: they may carry the line timings.
    final structured = await client.getLyricsBySongId(songId);
    for (final candidate in structured) {
      if (candidate.hasTimings) return _LyricsResult.structured(candidate);
    }
    if (structured.isNotEmpty) {
      return _LyricsResult.structured(structured.first);
    }

    // Fallback for servers without getLyricsBySongId: plain lyrics by tags.
    final plain = await client.getLyrics(artist: artist, title: title);
    return _LyricsResult.plain(plain);
  }

  /// Switches to the lyrics of the track the player moved to.
  void _onSequenceState(SequenceState? state) {
    if (!_followPlayback) return;
    final source = state?.currentSource;
    final item = (source?.tag as MediaItem?) ??
        AudioPlayerHandler.instance?.mediaItem.value;
    if (item == null || item.id == _songId) return;

    setState(() {
      _songId = item.id;
      _artist = item.artist;
      _title = item.title;
      _loading = true;
      _error = null;
      _lines = const [];
      _lineKeys = const [];
      _synced = false;
      _activeLine = -1;
    });
    if (_scrollController.hasClients) _scrollController.jumpTo(0);
    _load();
  }

  void _onPosition(Duration position) {
    if (!_followPlayback || !_synced || _lines.isEmpty) return;
    final index = _indexFor(position.inMilliseconds);
    if (index == _activeLine) return;
    setState(() => _activeLine = index);
    _scrollToActive(index);
  }

  /// Highlights the line matching the current playback position.
  void _syncActiveLine() {
    if (!_followPlayback || !_synced || _lines.isEmpty) return;
    final position =
        ref.read(playerServiceProvider).audioPlayer.position.inMilliseconds;
    final index = _indexFor(position);
    if (index == _activeLine) return;
    setState(() => _activeLine = index);
    _scrollToActive(index);
  }

  /// Index of the last timed line that already started, -1 before the first.
  int _indexFor(int positionMs) {
    var index = -1;
    for (var i = 0; i < _lines.length; i++) {
      final start = _lines[i].start;
      if (start != null && start <= positionMs) index = i;
    }
    return index;
  }

  void _scrollToActive(int index) {
    if (index < 0 || index >= _lineKeys.length) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final lineContext = _lineKeys[index].currentContext;
      if (lineContext == null) return;
      Scrollable.ensureVisible(
        lineContext,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
        alignment: 0.35,
      );
    });
  }

  Future<void> _restoreKeepScreenOn() async {
    final saved = await _preferences.retrieveLyricsKeepScreenOn();
    if (!mounted) return;
    if (_keepScreenOnChangedByUser) return;
    setState(() => _keepScreenOn = saved);
    if (saved) await _applyWakelock(true);
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    _keepScreenOnChangedByUser = true;
    setState(() => _keepScreenOn = enabled);
    await _applyWakelock(enabled);
    await _preferences.storeLyricsKeepScreenOn(enabled);
  }

  /// Best effort: the platform may not support a wake lock (or the page may be
  /// disposed while enabling it).
  Future<void> _applyWakelock(bool enabled) async {
    try {
      if (enabled) {
        if (mounted) await WakelockPlus.enable();
      } else {
        await WakelockPlus.disable();
      }
    } catch (e) {
      debugPrint('Cannot change the screen wake lock: $e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.l10n.lyrics),
            if (_title != null)
              Text(
                _title!,
                style: Theme.of(context).textTheme.bodySmall,
                overflow: TextOverflow.ellipsis,
              ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: context.l10n.keepScreenOn,
            isSelected: _keepScreenOn,
            icon: const Icon(Icons.lightbulb_outline),
            selectedIcon: const Icon(Icons.lightbulb),
            onPressed: () => _setKeepScreenOn(!_keepScreenOn),
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _error;
    if (error != null) {
      return _Message(text: context.l10n.lyricsError(error));
    }
    if (_lines.isEmpty) {
      return _Message(text: context.l10n.lyricsEmpty);
    }

    final theme = Theme.of(context);
    return ListView.builder(
      controller: _scrollController,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      itemCount: _lines.length,
      itemBuilder: (context, index) {
        final isActive = _synced && index == _activeLine;
        final text = _lines[index].value;
        return Padding(
          key: _lineKeys[index],
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(
            text.isEmpty ? ' ' : text,
            style: theme.textTheme.titleMedium?.copyWith(
              color: isActive
                  ? theme.colorScheme.primary
                  : theme.colorScheme.onSurface.withValues(alpha: 0.75),
              fontWeight: isActive ? FontWeight.w700 : FontWeight.w400,
            ),
          ),
        );
      },
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.lyrics_outlined, size: 56, color: Colors.grey),
            const SizedBox(height: 16),
            Text(text, textAlign: TextAlign.center),
          ],
        ),
      ),
    );
  }
}

class _LyricsResult {
  final List<LyricLine> lines;
  final bool isSynced;

  const _LyricsResult._(this.lines, this.isSynced);

  factory _LyricsResult.structured(StructuredLyrics lyrics) {
    return _LyricsResult._(
      lyrics.lines.where((line) => line.value.trim().isNotEmpty).toList(),
      lyrics.hasTimings,
    );
  }

  factory _LyricsResult.plain(Lyrics? lyrics) {
    if (lyrics == null) return const _LyricsResult._([], false);
    return _LyricsResult._(
      [
        for (final line in lyrics.value.split('\n'))
          LyricLine(value: line.trimRight()),
      ],
      false,
    );
  }
}
