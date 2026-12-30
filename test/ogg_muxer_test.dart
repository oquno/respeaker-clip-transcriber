import 'dart:typed_data';

import 'package:respeaker_clip_transcriber/src/ogg_muxer.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('raw frames -> Ogg Opus structure', () {
    final raw = BytesBuilder();
    for (var i = 0; i < 100; i++) {
      final pkt = Uint8List(80)..[0] = 0xfc;
      raw.addByte(pkt.length & 0xff);
      raw.addByte(pkt.length >> 8);
      raw.add(pkt);
    }
    final ogg = rawToOgg(raw.toBytes());
    expect(String.fromCharCodes(ogg.sublist(0, 4)), 'OggS');
    expect(String.fromCharCodes(ogg), contains('OpusHead'));
    expect(String.fromCharCodes(ogg), contains('OpusTags'));
  });

  test('parseRawFrames tolerates truncated tail', () {
    final data = Uint8List.fromList([3, 0, 1, 2, 3, 5, 0, 9]);
    expect(parseRawFrames(data).length, 1);
  });
}
