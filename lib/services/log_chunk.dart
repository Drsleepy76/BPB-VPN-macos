/// What a read of a log file after [offset] bytes returned: the whole lines that came after
/// what the caller had, and where to continue.
class LogChunk {
  const LogChunk({
    required this.text,
    required this.offset,
    required this.head,
    required this.reset,
  });

  /// Whole lines, each ending with a line break; empty when there is nothing new.
  final String text;

  /// Bytes of the file consumed so far: pass it to the next read.
  final int offset;

  /// The start of the file (hex of its first line, up to 64 bytes), once there is a whole line:
  /// pass it to the next read, which uses it to notice that the file was emptied and rewritten
  /// (a new connection) even when it has already grown past [offset].
  final String head;

  /// The file is not the one the caller was reading (emptied or replaced): [text] starts from
  /// its beginning and what the caller has shown so far is out of date.
  final bool reset;

  static const empty = LogChunk(text: '', offset: 0, head: '', reset: false);

  factory LogChunk.fromMap(Map<Object?, Object?> map) => LogChunk(
    text: map['text'] as String? ?? '',
    offset: (map['offset'] as num?)?.toInt() ?? 0,
    head: map['head'] as String? ?? '',
    reset: map['reset'] as bool? ?? false,
  );
}
