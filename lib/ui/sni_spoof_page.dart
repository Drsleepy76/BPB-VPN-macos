import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../models/settings.dart';
import '../state/app_state.dart';
import 'fragments_page.dart' show RangeDraft, RangeList, RangeRow;
import 'prefs.dart' show SectionHeader, validateEndpoint, validateHost;
import 'theme.dart';

/// Edits the selected deployment's SNI Spoof settings (`vless.sniSpoof`), saved as they are
/// typed once valid.
class SniSpoofPage extends StatefulWidget {
  const SniSpoofPage({super.key});

  @override
  State<SniSpoofPage> createState() => _SniSpoofPageState();
}

class _SniSpoofPageState extends State<SniSpoofPage> {
  final _formKey = GlobalKey<FormState>();
  final _fakeSni = TextEditingController();
  final _connect = TextEditingController();
  late String _method;
  late FragmentPackets? _packets;
  late List<RangeDraft> _lengths;
  late List<RangeDraft> _delays;
  late RangeDraft _maxSplit;

  /// Rebuilds the dropdowns, which keep their own value, after a reset.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _load(AppScope.read(context).vless.sniSpoof);
  }

  void _load(SniSpoofSettings s) {
    _method = s.method;
    _fakeSni.text = s.fakeSni;
    _connect.text = s.connect;
    _packets = s.packets;
    _lengths = [for (final r in s.lengths) RangeDraft.of(r)];
    _delays = [for (final r in s.delays) RangeDraft.of(r)];
    _maxSplit = RangeDraft.of(s.maxSplit);
  }

  List<RangeDraft> get _drafts => [..._lengths, ..._delays, _maxSplit];

  @override
  void dispose() {
    _fakeSni.dispose();
    _connect.dispose();
    for (final r in _drafts) {
      r.dispose();
    }
    super.dispose();
  }

  void _reset() {
    final old = _drafts;
    setState(() {
      _load(const SniSpoofSettings());
      _generation++;
    });
    // The fields still hold the old controllers until this frame is built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final r in old) {
        r.dispose();
      }
    });
    AppScope.read(context)
        .write('vless.sniSpoof', const SniSpoofSettings().toJson());
  }

  void _changed(VoidCallback change) {
    setState(change);
    // Rows added by this change are validated once they are built.
    WidgetsBinding.instance.addPostFrameCallback((_) => _save());
  }

  void _save() {
    if (!mounted || !_formKey.currentState!.validate()) return;
    AppScope.read(context).write('vless.sniSpoof', {
      'method': _method,
      'fakeSni': _fakeSni.text.trim(),
      'connect': _connect.text.trim(),
      'packets': _packets?.json ?? 'off',
      'lengths': _lengths.map((r) => r.toJson()).toList(),
      'delays': _delays.map((r) => r.toJson()).toList(),
      'maxSplit': _maxSplit.isEmpty
          ? const Range.single(0).toJson()
          : _maxSplit.toJson(),
    });
  }

  String? _validateSni(String? v) {
    final text = v?.trim() ?? '';
    return text.isEmpty ? 'Required' : validateHost(text);
  }

  String? _validateConnect(String? v) {
    final text = v?.trim() ?? '';
    return text.isEmpty ? 'Required' : validateEndpoint(text);
  }

  Widget _card(List<Widget> children) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 16),
      shape: roundedShape(
        kHeroRadius,
        side: BorderSide(
          color: scheme.outlineVariant.withValues(alpha: 0.75),
          width: 0.75,
        ),
      ),
      elevation: 0,
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final labels = Theme.of(context).textTheme.labelLarge;
    return Scaffold(
      appBar: AppBar(
        title: const Text('SNI Spoofing'),
        actions: [
          IconButton(
            tooltip: 'Reset to defaults',
            icon: const Icon(Symbols.restart_alt_rounded),
            onPressed: _reset,
          ),
        ],
      ),
      body: Form(
        key: _formKey,
        child: ListView(
          key: ValueKey(_generation),
          padding: const EdgeInsets.only(top: 8, bottom: 24),
          children: [
            const SectionHeader('Spoof'),
            _card([
              DropdownButtonFormField<String>(
                borderRadius: BorderRadius.circular(kMenuRadius),
                initialValue: _method,
                decoration: const InputDecoration(labelText: 'Spoof method'),
                items: [
                  for (final m in SniSpoofSettings.methods)
                    DropdownMenuItem(value: m, child: Text(m)),
                ],
                onChanged: (v) => _changed(() => _method = v ?? _method),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _fakeSni,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(labelText: 'Fake SNI'),
                validator: _validateSni,
                onChanged: (_) => _save(),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _connect,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Connect',
                  hintText: '104.17.148.22:443',
                ),
                validator: _validateConnect,
                onChanged: (_) => _save(),
              ),
            ]),
            const SectionHeader('Fragment'),
            _card([
              DropdownButtonFormField<FragmentPackets?>(
                borderRadius: BorderRadius.circular(kMenuRadius),
                initialValue: _packets,
                decoration: const InputDecoration(labelText: 'Fragment method'),
                items: [
                  const DropdownMenuItem(value: null, child: Text('Off')),
                  for (final p in FragmentPackets.values)
                    DropdownMenuItem(value: p, child: Text(p.label)),
                ],
                onChanged: (v) => _changed(() => _packets = v),
              ),
              if (_packets != null) ...[
                RangeList(
                  title: 'Lengths',
                  addLabel: 'Add length',
                  itemLabel: 'Length',
                  ranges: _lengths,
                  minValue: 0,
                  onChanged: () => _changed(() {}),
                ),
                RangeList(
                  title: 'Delays (ms)',
                  addLabel: 'Add delay',
                  itemLabel: 'Delay',
                  ranges: _delays,
                  minValue: 0,
                  onChanged: () => _changed(() {}),
                ),
                const SizedBox(height: kFieldGap),
                Text('Max split', style: labels),
                const SizedBox(height: 8),
                RangeRow(
                  range: _maxSplit,
                  label: 'Max split',
                  minValue: 0,
                  optional: true,
                  onChanged: _save,
                ),
              ],
            ]),
          ],
        ),
      ),
    );
  }
}
