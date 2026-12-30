import 'dart:convert';

List<int> tarWithFile({
  String name = 'notes.db',
  List<int> contents = const [1, 2, 3],
  int type = 48,
}) => _tarArchive([_tarEntry(name: name, contents: contents, type: type)]);

List<int> tarWithLongName({
  required String name,
  List<int> contents = const [1, 2, 3],
}) => _tarArchive([
  _tarEntry(
    name: '././@LongLink',
    contents: [...utf8.encode(name), 0],
    type: 76,
  ),
  _tarEntry(name: 'short-name', contents: contents),
]);

List<int> _tarArchive(List<List<int>> entries) => [
  ...entries.expand((entry) => entry),
  ...List<int>.filled(1024, 0),
];

List<int> _tarEntry({
  required String name,
  required List<int> contents,
  int type = 48,
}) {
  final header = List<int>.filled(512, 0);
  _writeField(header, 0, 100, utf8.encode(name));
  _writeText(header, 100, 8, '0000644\u0000');
  _writeText(header, 108, 8, '0000000\u0000');
  _writeText(header, 116, 8, '0000000\u0000');
  _writeText(
    header,
    124,
    12,
    '${contents.length.toRadixString(8).padLeft(11, '0')}\u0000',
  );
  _writeText(header, 136, 12, '00000000000\u0000');
  for (var index = 148; index < 156; index++) {
    header[index] = 32;
  }
  header[156] = type;
  _writeText(header, 257, 6, 'ustar\u0000');
  _writeText(header, 263, 2, '00');
  final checksum = header.fold<int>(0, (sum, byte) => sum + byte);
  _writeText(
    header,
    148,
    8,
    '${checksum.toRadixString(8).padLeft(6, '0')}\u0000 ',
  );

  final result = <int>[...header, ...contents];
  result.addAll(List<int>.filled((512 - contents.length % 512) % 512, 0));
  return result;
}

void _writeText(List<int> target, int start, int width, String value) =>
    _writeField(target, start, width, ascii.encode(value));

void _writeField(List<int> target, int start, int width, List<int> value) {
  if (value.length > width) throw ArgumentError.value(value, 'value');
  target.setRange(start, start + value.length, value);
}
