import 'dart:io';

import 'package:flutter_ui_automation/src/pixels.dart';
import 'package:image/image.dart' as image;
import 'package:test/test.dart';

const _probe = <String, Object?>{
  'token': 0x00007b,
  'rect': {'x': 4, 'y': 4, 'width': 96, 'height': 48},
  'pixelRatio': 2,
  'native': {
    'viewBounds': {'x': 6, 'y': 8, 'width': 200, 'height': 100},
  },
};

image.Image _capture({int shift = 0, List<int>? one, List<int>? zero}) {
  final pixels = image.Image(width: 240, height: 140);
  image.fill(pixels, color: image.ColorRgb8(11, 15, 25));
  paintProbe(pixels, _probe);
  final from = [probeOne, probeZero], to = [one ?? probeOne, zero ?? probeZero];
  for (final pixel in pixels) {
    for (var k = 0; k < 2; k++) {
      if (pixel.r == from[k][0] &&
          pixel.g == from[k][1] &&
          pixel.b == from[k][2]) {
        pixel
          ..r = (to[k][0] + shift).clamp(0, 255)
          ..g = (to[k][1] + shift).clamp(0, 255)
          ..b = (to[k][2] + shift).clamp(0, 255);
      }
    }
  }
  return pixels;
}

void main() {
  test('8x4 grid decodes the exact token only', () {
    final pixels = _capture();
    expect(markerMatches(pixels, _probe), true);
    expect(markerMatches(pixels, {..._probe, 'token': 0x00007a}), false);
  });

  test('a uniform colour shift is calibrated from the header', () {
    // Beyond the old fixed ±35 tolerance on every channel.
    expect(markerMatches(_capture(shift: -45), _probe), true);
    expect(markerMatches(_capture(shift: 40), _probe), true);
  });

  test('a different palette is not accepted as the probe', () {
    expect(
      markerMatches(_capture(one: [240, 180, 41], zero: [22, 50, 79]), _probe),
      false,
    );
  });

  test('colours too close together are not accepted', () {
    expect(
      markerMatches(
        _capture(one: [200, 170, 190], zero: [150, 175, 200]),
        _probe,
      ),
      false,
    );
  });

  test('a blank or unrelated frame is rejected', () {
    final blank = image.Image(width: 240, height: 140);
    image.fill(blank, color: image.ColorRgb8(11, 15, 25));
    expect(markerMatches(blank, _probe), false);
  });

  test('cells that match neither calibrated colour reject the frame', () {
    final pixels = _capture();
    // Paint one payload cell grey: centre of cell 12 (row 1, column 4).
    final cx = 6 + (4 + 4.5 * 12) * 2, cy = 8 + (4 + 1.5 * 12) * 2;
    for (var y = cy.toInt() - 4; y < cy + 4; y++) {
      for (var x = cx.toInt() - 4; x < cx + 4; x++) {
        pixels.setPixelRgb(x, y, 128, 128, 128);
      }
    }
    expect(markerMatches(pixels, _probe), false);
  });

  test('a 16-bit capture decodes the same token', () {
    final deep = _capture().convert(format: image.Format.uint16);
    expect(markerMatches(deep, _probe), true);
  });

  group('compareCapture', () {
    late Directory directory;
    setUp(() => directory = Directory.systemTemp.createTempSync('compare'));
    tearDown(() => directory.deleteSync(recursive: true));

    // A gradient with enough variance to pass the content check; rows above
    // offsetY stand for a native title bar.
    image.Image scene(int width, int height, {int offsetY = 0}) {
      final pixels = image.Image(width: width, height: height);
      for (final pixel in pixels) {
        final y = pixel.y - offsetY;
        pixel
          ..r = pixel.x * 255 ~/ width
          ..g = y < 0 ? 40 : y * 255 ~/ (height - offsetY)
          ..b = 90;
      }
      return pixels;
    }

    Future<Map<String, Object?>> compare(
      image.Image app,
      image.Image native,
      int? clientY,
    ) {
      final a = File('${directory.path}/app.png')
        ..writeAsBytesSync(image.encodePng(app));
      final n = File('${directory.path}/native.png')
        ..writeAsBytesSync(image.encodePng(native));
      return compareCapture(
        {'path': a.path},
        {
          'path': n.path,
          if (clientY != null) ...{'clientX': 0, 'clientY': clientY},
        },
        android: false,
        state: const {},
      );
    }

    test('without reported bounds the view sits below the title bar', () async {
      final app = scene(320, 200);
      final native = scene(320, 232, offsetY: 32);
      expect((await compare(app, native, null))['passed'], true);
    });

    test('a full-size content view needs no offset', () async {
      final app = scene(320, 200).convert(format: image.Format.uint16);
      expect((await compare(app, scene(320, 200), null))['passed'], true);
    });

    test('a 16-bit app image matches its 8-bit window capture', () async {
      // macOS app screenshots are 16-bit; window captures are 8-bit.
      final app = scene(320, 200).convert(format: image.Format.uint16);
      final native = scene(320, 232, offsetY: 32);
      expect((await compare(app, native, 32))['passed'], true);
    });

    test('different content still fails across bit depths', () async {
      final app = scene(320, 200).convert(format: image.Format.uint16);
      final native = image.flipHorizontal(scene(320, 232, offsetY: 32));
      expect((await compare(app, native, 32))['passed'], false);
    });
  });
}
