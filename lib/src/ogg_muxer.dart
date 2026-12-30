import 'dart:typed_data';

/// Mux raw length-prefixed Opus frames (reSpeaker Clip on-device format:
/// [uint16 LE length][packet], 16 kHz mono, 20 ms frames) into Ogg Opus.

final List<int> _crcTable = _buildCrcTable();

List<int> _buildCrcTable() {
  final table = List<int>.filled(256, 0);
  for (var i = 0; i < 256; i++) {
    var r = i << 24;
    for (var j = 0; j < 8; j++) {
      r = (r & 0x80000000) != 0
          ? ((r << 1) ^ 0x04c11db7) & 0xffffffff
          : (r << 1) & 0xffffffff;
    }
    table[i] = r;
  }
  return table;
}

int oggCrc32(List<int> data) {
  var crc = 0;
  for (final b in data) {
    crc = ((crc << 8) & 0xffffffff) ^ _crcTable[((crc >> 24) ^ b) & 0xff];
  }
  return crc;
}

List<Uint8List> parseRawFrames(Uint8List data) {
  final frames = <Uint8List>[];
  var pos = 0;
  while (pos + 2 <= data.length) {
    final length = data[pos] | (data[pos + 1] << 8);
    pos += 2;
    if (length == 0 || pos + length > data.length) break;
    frames.add(Uint8List.sublistView(data, pos, pos + length));
    pos += length;
  }
  return frames;
}

Uint8List _page({
  required int serial,
  required int seq,
  required int granule,
  required List<Uint8List> packets,
  bool bos = false,
  bool eos = false,
}) {
  final segments = <int>[];
  final body = BytesBuilder();
  for (final pkt in packets) {
    body.add(pkt);
    var remaining = pkt.length;
    while (remaining >= 255) {
      segments.add(255);
      remaining -= 255;
    }
    segments.add(remaining);
  }
  final header = ByteData(27 + segments.length);
  header.buffer.asUint8List().setRange(0, 4, 'OggS'.codeUnits);
  header.setUint8(4, 0); // version
  header.setUint8(5, (bos ? 0x02 : 0) | (eos ? 0x04 : 0));
  header.setUint64(6, granule, Endian.little);
  header.setUint32(14, serial, Endian.little);
  header.setUint32(18, seq, Endian.little);
  header.setUint32(22, 0, Endian.little); // CRC placeholder
  header.setUint8(26, segments.length);
  header.buffer.asUint8List().setRange(27, 27 + segments.length, segments);
  final page = Uint8List.fromList([...header.buffer.asUint8List(), ...body.toBytes()]);
  final crc = oggCrc32(page);
  ByteData.sublistView(page).setUint32(22, crc, Endian.little);
  return page;
}

Uint8List muxOggOpus(
  List<Uint8List> frames, {
  int channels = 1,
  int inputSampleRate = 16000,
  int frameSamples48k = 960, // 20 ms at 48 kHz
  int serial = 0x434c4950, // "CLIP"
  String vendor = 'respeaker-clip-transcriber',
}) {
  final opusHead = BytesBuilder()
    ..add('OpusHead'.codeUnits)
    ..addByte(1) // version
    ..addByte(channels)
    ..add((ByteData(2)..setUint16(0, 312, Endian.little)).buffer.asUint8List())
    ..add((ByteData(4)..setUint32(0, inputSampleRate, Endian.little))
        .buffer
        .asUint8List())
    ..add((ByteData(2)..setInt16(0, 0, Endian.little)).buffer.asUint8List())
    ..addByte(0); // channel mapping family
  final vendorBytes = vendor.codeUnits;
  final opusTags = BytesBuilder()
    ..add('OpusTags'.codeUnits)
    ..add((ByteData(4)..setUint32(0, vendorBytes.length, Endian.little))
        .buffer
        .asUint8List())
    ..add(vendorBytes)
    ..add((ByteData(4)..setUint32(0, 0, Endian.little)).buffer.asUint8List());

  final out = BytesBuilder()
    ..add(_page(serial: serial, seq: 0, granule: 0, packets: [opusHead.toBytes()], bos: true))
    ..add(_page(serial: serial, seq: 1, granule: 0, packets: [opusTags.toBytes()]));

  var seq = 2;
  var granule = 0;
  var batch = <Uint8List>[];
  var batchSamples = 0;
  for (var i = 0; i < frames.length; i++) {
    batch.add(frames[i]);
    batchSamples += frameSamples48k;
    final last = i == frames.length - 1;
    if (batch.length >= 50 || last) {
      granule += batchSamples;
      out.add(_page(serial: serial, seq: seq++, granule: granule, packets: batch, eos: last));
      batch = [];
      batchSamples = 0;
    }
  }
  if (frames.isEmpty) {
    out.add(_page(serial: serial, seq: seq, granule: 0, packets: const [], eos: true));
  }
  return out.toBytes();
}

Uint8List rawToOgg(Uint8List data) => muxOggOpus(parseRawFrames(data));
