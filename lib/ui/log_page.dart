import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../services/log_chunk.dart';
import '../services/vpn_channel.dart';
import '../state/app_state.dart';
import 'chip_menu.dart';

/// The logs of the current (or last) connection, refreshed live: Xray's (VPN), and Tor's /
/// Psiphon's when they ran, each as its program wrote it. Also the Xray log level.
///
/// The whole log is shown, from its first line. It is read once when the page opens and then
/// only what was appended is read, so a long log costs nothing more per refresh.
class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  static const _levels = {
    'none': 'None',
    'error': 'Error',
    'warning': 'Warning',
    'info': 'Info',
    'debug': 'Debug',
  };

  /// The logs, by the name the service uses.
  static const _logs = {'xray': 'VPN', 'tor': 'Tor', 'psiphon': 'Psiphon'};

  final _scroll = ScrollController();
  final _searchController = TextEditingController();
  Timer? _poll;

  /// Every line of the log on screen, in file order.
  final _lines = <String>[];

  /// The lines that match the search (all of them without one): what the list shows. It is kept
  /// up to date as lines come, so a refresh only looks at the new ones.
  final _visible = <String>[];

  /// Where the next read of the log continues, and what identifies the file it belongs to
  /// ([LogChunk]); the size of the log when it was last read up to its end (-1: never).
  int _offset = 0;
  String _head = '';
  int _knownSize = -1;
  bool _loading = false;

  /// A long log is being read: the page shows "Loading logs…" until it is all in.
  bool _busy = false;

  /// The log was read at least once, so "no log" really means none (not "not read yet").
  bool _loaded = false;

  /// The list is on screen (already at its end when following), not hidden by the loading
  /// message.
  bool _revealed = false;
  String? _loadError;

  /// The log on screen, and the logs with something in them (Xray's always shown).
  String _log = 'xray';
  List<String> _available = const ['xray'];

  /// Scroll to the newest line as lines come. Scrolling up by hand turns it off; the switch
  /// turns it on again.
  bool _follow = true;

  /// Search visibility and query.
  bool _searching = false;
  String _searchQuery = '';

  @override
  void initState() {
    super.initState();
    // The page opens first; the log is read once its opening animation has finished, so a
    // long log does not make the transition stutter.
    WidgetsBinding.instance.addPostFrameCallback((_) => _start());
  }

  Future<void> _start() async {
    if (!mounted) return;
    final animation = ModalRoute.of(context)?.animation;
    if (animation != null && !animation.isCompleted) {
      final done = Completer<void>();
      void listener(AnimationStatus status) {
        if (status == AnimationStatus.completed && !done.isCompleted) {
          done.complete();
        }
      }

      animation.addStatusListener(listener);
      await done.future.timeout(const Duration(seconds: 1), onTimeout: () {});
      animation.removeStatusListener(listener);
    }
    if (!mounted) return;
    unawaited(_load());
    _poll = Timer.periodic(const Duration(seconds: 1), (_) => _load());
  }

  @override
  void dispose() {
    _poll?.cancel();
    _scroll.dispose();
    _searchController.dispose();
    super.dispose();
  }

  bool _matches(String line) =>
      _searchQuery.isEmpty || line.toLowerCase().contains(_searchQuery);

  void _refilter() {
    _visible
      ..clear()
      ..addAll(_lines.where(_matches));
  }

  void _setQuery(String query) {
    setState(() {
      _searchQuery = query;
      _refilter();
    });
  }

  /// Forgets what was read, for another log or an emptied one.
  void _resetView() {
    _lines.clear();
    _visible.clear();
    _offset = 0;
    _head = '';
    _knownSize = -1;
    _loaded = false;
    _revealed = false;
  }

  void _add(String text) {
    for (final line in text.split('\n')) {
      if (line.trim().isEmpty) continue;
      _lines.add(line);
      if (_matches(line)) _visible.add(line);
    }
  }

  void _fail(String log, Object error) {
    if (!mounted || log != _log) return;
    final message = 'Could not load logs: $error';
    if (_loadError != message) setState(() => _loadError = message);
  }

  Future<void> _load() async {
    if (_loading) return;
    _loading = true;
    final log = _log;
    try {
      final Map<String, int> sizes;
      try {
        sizes = await VpnChannel.logSizes();
      } catch (error) {
        _fail(log, error);
        return;
      }
      if (!mounted || log != _log) return;
      final available = _logs.keys
          .where((l) => l == 'xray' || (sizes[l] ?? 0) > 0)
          .toList();
      if (available.join() != _available.join()) {
        setState(() => _available = available);
      }

      // Nothing was appended since the last read: nothing to ask for.
      final size = sizes[log] ?? 0;
      if (size == _knownSize) {
        if (_loadError != null) setState(() => _loadError = null);
        return;
      }

      // Read up to the end: a long log comes in several reads.
      var changed = false;
      if (size - _offset > 65536 && !_busy) {
        // A long log: say so first, and let the page draw it before the reading starts.
        setState(() => _busy = true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (!mounted || log != _log) return;
      }
      while (true) {
        final LogChunk chunk;
        try {
          chunk = await VpnChannel.readLog(
            log: log,
            offset: _offset,
            head: _head,
          );
        } catch (error) {
          _fail(log, error);
          return;
        }
        if (!mounted || log != _log) return;
        if (chunk.reset) {
          _lines.clear();
          _visible.clear();
          changed = true;
        }
        _offset = chunk.offset;
        _head = chunk.head;
        if (chunk.text.isEmpty) break;
        _add(chunk.text);
        changed = true;
        // A long log: let the page draw (the loading message) between the reads.
        if (_busy) {
          await Future<void>.delayed(const Duration(milliseconds: 16));
          if (!mounted || log != _log) return;
        }
      }
      _knownSize = size;
      if (!_loaded) {
        _loaded = true;
        changed = true;
      }
      if (changed || _loadError != null) {
        setState(() => _loadError = null);
        if (changed && _follow && _visible.isNotEmpty) {
          _stickToEnd();
        } else if (!_revealed) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
        }
      }
    } finally {
      _loading = false;
      if (mounted && _busy) setState(() => _busy = false);
      // Another log was chosen while this one was being read.
      if (mounted && log != _log) unawaited(_load());
    }
  }

  /// Scrolls to the newest line once the list has laid out. The rows that are not built yet are
  /// only estimated, so the end is looked up again on the next frames.
  void _stickToEnd([int tries = 3]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!_follow || !_scroll.hasClients) {
        _reveal();
        return;
      }
      final end = _scroll.position.maxScrollExtent;
      if (_scroll.position.pixels != end) _scroll.jumpTo(end);
      if (tries > 1) {
        _stickToEnd(tries - 1);
      } else {
        _reveal();
      }
    });
  }

  /// Shows the list, which was laid out behind the loading message so that it appears already
  /// at its end rather than jumping there.
  void _reveal() {
    if (mounted && !_revealed) setState(() => _revealed = true);
  }

  Future<void> _copy() async {
    final messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(ClipboardData(text: _visible.join('\n')));
    messenger.showSnackBar(const SnackBar(content: Text('Log copied')));
  }

  Future<void> _clear() async {
    try {
      await VpnChannel.clearLog();
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not clear logs: $error')));
      }
      return;
    }
    if (mounted) {
      setState(() {
        _resetView();
        _loaded = true; // emptied: nothing to wait for
        _revealed = true;
        _log = 'xray';
        _available = const ['xray'];
        _searching = false;
        _searchQuery = '';
        _searchController.clear();
      });
    }
  }

  void _show(String log) {
    if (log == _log) return;
    setState(() {
      _log = log;
      _resetView();
      _searching = false;
      _searchQuery = '';
      _searchController.clear();
    });
    _load();
  }

  /// Colour by level as each program writes it: Xray "[Warning]", Tor "[warn]", Psiphon
  /// "noticeType":"Warning"; and the app's own "[App]" lines.
  Color? _colorFor(String line, ColorScheme scheme) {
    if (line.contains('[Error]') ||
        line.contains('[err]') ||
        line.contains('"noticeType":"Error"')) {
      return scheme.error;
    }
    if (line.contains('[Warning]') ||
        line.contains('[warn]') ||
        line.contains('"noticeType":"Warning"') ||
        line.contains('"noticeType":"Alert"')) {
      return scheme.tertiary;
    }
    if (line.contains('[App]')) return scheme.primary;
    if (line.contains('[Debug]')) return scheme.onSurfaceVariant;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final state = AppScope.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final level = state.device.logLevel;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Logs'),
        actions: [
          IconButton(
            tooltip: _searching ? 'Close search' : 'Search',
            onPressed: _lines.isEmpty && !_searching
                ? null
                : () {
                    setState(() {
                      _searching = !_searching;
                      if (!_searching) {
                        _searchQuery = '';
                        _searchController.clear();
                        _refilter();
                      }
                    });
                  },
            icon: Icon(
              _searching ? Symbols.search_off_rounded : Symbols.search_rounded,
            ),
          ),
          IconButton(
            tooltip: 'Copy',
            onPressed: _lines.isEmpty ? null : _copy,
            icon: const Icon(Symbols.content_copy_rounded),
          ),
          IconButton(
            tooltip: 'Clear',
            onPressed: _lines.isEmpty && _loadError == null ? null : _clear,
            icon: const Icon(Symbols.delete_rounded),
          ),
        ],
      ),
      body: Column(
        children: [
          ListTile(
            leading: const Icon(Symbols.tune_rounded),
            title: const Text('Log level'),
            subtitle: Text('Reconnect after changes.'),
            trailing: ChipMenu(
              values: _levels.keys.toList(),
              selected: level,
              label: (v) => _levels[v] ?? v,
              onSelected: (v) => state.write('device.logLevel', v),
            ),
          ),
          SwitchListTile(
            secondary: const Icon(Symbols.vertical_align_bottom_rounded),
            title: const Text('Follow new logs'),
            value: _follow,
            onChanged: (value) {
              setState(() => _follow = value);
              if (value) _stickToEnd();
            },
          ),
          if (_available.length > 1)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: SegmentedButton<String>(
                segments: [
                  for (final l in _available)
                    ButtonSegment(value: l, label: Text(_logs[l]!)),
                ],
                selected: {_log},
                showSelectedIcon: false,
                onSelectionChanged: (s) => _show(s.first),
              ),
            ),
          if (_searching)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: TextField(
                controller: _searchController,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: 'Search logs',
                  prefixIcon: const Icon(Symbols.search_rounded, size: 22),
                  suffixIcon: _searchQuery.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Symbols.clear_rounded),
                          onPressed: () {
                            _searchController.clear();
                            _setQuery('');
                          },
                        )
                      : null,
                  isDense: true,
                ),
                onChanged: (v) => _setQuery(v.trim().toLowerCase()),
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: _busy || (!_loaded && _loadError == null)
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 16),
                        Text(
                          'Loading logs…',
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  )
                : _loadError != null
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(_loadError!, textAlign: TextAlign.center),
                    ),
                  )
                : _lines.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        _log != 'xray'
                            ? 'Nothing logged yet.'
                            : level == 'none'
                            ? 'Logging is off. Choose a log level, then connect.'
                            : 'No log yet. Connect to see what Xray reports.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                : _visible.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Text(
                        'No matching log lines found.',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                : Stack(
                    children: [
                      NotificationListener<UserScrollNotification>(
                        onNotification: (notification) {
                          // Scrolled up by hand, toward the first line: stop following, so the
                          // list stays where it is. The switch turns it on again.
                          if (_follow &&
                              notification.direction ==
                                  ScrollDirection.forward) {
                            setState(() => _follow = false);
                          }
                          return false;
                        },
                        child: ListView.separated(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
                          itemCount: _visible.length,
                          separatorBuilder: (context, index) => Divider(
                            height: 20,
                            thickness: 1,
                            color: scheme.outlineVariant.withValues(alpha: 0.9),
                          ),
                          itemBuilder: (context, i) {
                            final line = _visible[i];
                            return Text(
                              line,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 12,
                                height: 1.35,
                                color: _colorFor(line, scheme),
                              ),
                            );
                          },
                        ),
                      ),
                      // Until the list is laid out at its end, it is covered by the loading
                      // message, so it never shows its first lines and then jumps.
                      if (!_revealed)
                        Positioned.fill(
                          child: ColoredBox(
                            color: scheme.surface,
                            child: Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  const CircularProgressIndicator(),
                                  const SizedBox(height: 16),
                                  Text(
                                    'Loading logs…',
                                    style: theme.textTheme.bodyMedium?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
