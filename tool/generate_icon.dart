// Rasterises the brand mark into the PNGs the platforms need.
//
// Run with:
//
//     flutter test tool/generate_icon.dart
//     dart run flutter_launcher_icons
//     dart run flutter_native_splash:create
//
// It is run through `flutter test` rather than `dart run` because rasterising
// needs a real engine behind `dart:ui` — `Picture.toImage` does nothing under a
// plain Dart VM. The test harness is the cheapest way to get one on the command
// line; nothing here is a test and nothing here asserts.
//
// Everything it draws comes from `BrandMarkPainter` in lib/, so the launcher
// icon and the mark rendered live inside the app are the same drawing and
// cannot drift. Re-run it after any change to that painter.

// ignore_for_file: avoid_print

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:offline_location/ui/design/brand_mark.dart';
import 'package:offline_location/ui/design/palette.dart';

/// Where the generated art lands. Committed, because a build should not
/// require this script to have been run.
const String _outDir = 'assets/branding';

/// What gets written, and why each one exists.
const List<_IconSpec> _specs = [
  // The master. flutter_launcher_icons downsamples every Android and iOS size
  // from this one.
  _IconSpec('icon.png', 1024, background: true, padding: 0.16),

  // Android adaptive icons are composited from a separate foreground and
  // background, and the foreground is masked to an unpredictable shape — a
  // circle on one launcher, a squircle on the next. Only the middle ~66% is
  // guaranteed visible, hence the much larger padding.
  _IconSpec('icon_foreground.png', 1024, background: false, padding: 0.30),

  // The splash mark. No background of its own: the splash colour is set in the
  // flutter_native_splash config so it can differ between light and dark.
  _IconSpec('splash.png', 640, background: false, padding: 0.14),
];

class _IconSpec {
  final String name;
  final int size;
  final bool background;

  /// Inset as a fraction of the canvas, keeping the mark off the edges.
  final double padding;

  const _IconSpec(this.name, this.size,
      {required this.background, required this.padding});
}

void main() {
  test('generate branding art', () async {
    final dir = Directory(_outDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);

    for (final spec in _specs) {
      final bytes = await _render(spec);
      final file = File('$_outDir/${spec.name}');
      file.writeAsBytesSync(bytes);
      print('wrote ${file.path} (${spec.size}px, ${bytes.length} bytes)');
    }
  });
}

Future<List<int>> _render(_IconSpec spec) async {
  final recorder = ui.PictureRecorder();
  final size = spec.size.toDouble();
  final canvas = Canvas(recorder, Rect.fromLTWH(0, 0, size, size));

  if (spec.background) {
    // Drawn here rather than by the painter so the rounded platform mask has a
    // full-bleed field to cut from; a gradient inset by the padding would show
    // its own corners through the mask.
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size, size),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: BrandMarkPainter.backgroundColors,
        ).createShader(Rect.fromLTWH(0, 0, size, size)),
    );
  }

  final inset = size * spec.padding;
  final markSize = size - inset * 2;
  canvas.save();
  canvas.translate(inset, inset);
  const BrandMarkPainter(primary: kBrandSeed, accent: kBrandSignal)
      .paint(canvas, Size(markSize, markSize));
  canvas.restore();

  final image =
      await recorder.endRecording().toImage(spec.size, spec.size);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}
