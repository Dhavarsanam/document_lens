import 'dart:io';
import 'dart:math';
import 'package:image/image.dart' as img;

class ObstructionResult {
  final bool hasObstruction;
  final String reason;

  const ObstructionResult({required this.hasObstruction, this.reason = ''});
}

/// Detects (a) a finger/thumb/pen/stray object covering part of the
/// document, and (b) anything other than the document visible anywhere
/// else in the frame, in a just-captured photo.
///
/// ❌ Gap this fills: Smart Stabilizer only checked motion-blur (Laplacian
/// sharpness) before accepting a shot. A perfectly sharp, well-lit photo
/// where a thumb is holding down the corner of the page — or where a hand,
/// second object, or cluttered background sits next to the document —
/// sailed straight through — sharp ≠ "only the document is in frame".
///
/// ✅ On-device heuristics (no ML model, cheap enough to run right after
/// every capture), checked against the same document-guide rectangle
/// drawn on screen (see [_DocumentBorderPainter] in the camera screen):
///  1. Skin-tone ratio in the four edge bands *inside* that rectangle —
///     the most common real case is a finger/thumb holding the paper
///     down, which touches one edge of the frame.
///  2. A large, unusually flat (low local contrast) non-white patch
///     inside the rectangle — real paper with printed text is full of
///     small high-contrast edges; any object laid on top of it creates
///     a big smooth blob that breaks that texture.
///  3. Skin-tone ratio in the margin *outside* the rectangle (the strip
///     of frame around the guide box) — catches a hand, second phone, or
///     other body part visible next to the document rather than on it.
///  4. A large contiguous "colourful + edgy" patch in that same outside
///     margin — catches a stray object (pen, book, mug, phone, etc.)
///     sitting in frame beside the document; plain desks/floors are
///     mostly low-saturation and comparatively uniform.
///
/// Any single hit is enough to reject the shot — nothing here is only a
/// "warning"; the caller is expected to always require a retake rather
/// than ever silently accepting a flagged photo.
class ObstructionCheckerService {
  ObstructionCheckerService._();

  static const double _borderBandFraction = 0.12;
  // ✅ FIX: these used to be a flat pixel-ratio over the whole band/margin
  // area. The "skin tone" rule below is a crude RGB heuristic that also
  // fires on plenty of non-skin things — wood desks, tan/beige walls,
  // warm indoor lighting — and the margin strips include the bottom/side
  // of the frame where a person's OWN fingers holding the phone routinely
  // show up even in a perfectly fine shot. That made this check reject
  // completely normal photos very easily (reported as "Document Covered"
  // popping up on scans with nothing covering the document).
  // Now both checks require a single CONTIGUOUS blob of skin-tone cells
  // (like the object-clutter check below already does) rather than a raw
  // ratio — scattered warm-toned pixels from lighting/background no
  // longer add up across the frame, but an actual finger/hand (which is
  // spatially solid) still trips it.
  static const double _skinBlobThreshold = 0.40;
  static const double _blobRatioThreshold = 0.18;

  // Outside-the-document (background/margin) thresholds — deliberately a
  // bit more forgiving than the on-document ones, since the margin can
  // legitimately contain some desk/table texture.
  static const double _marginSkinBlobThreshold = 0.18;
  static const double _marginClutterRatioThreshold = 0.20;
  static const double _clutterChromaThreshold = 40;
  static const double _clutterContrastThreshold = 35;

  static Future<ObstructionResult> checkObstruction(File imageFile) async {
    try {
      final bytes = await imageFile.readAsBytes();
      final decoded = img.decodeImage(bytes);
      if (decoded == null) {
        return const ObstructionResult(hasObstruction: false);
      }

      // Small copy is plenty for this heuristic and keeps it fast.
      final small = img.copyResize(decoded, width: 300);

      // Same guide rectangle the capture overlay shows the user.
      final left = (small.width * 0.06).round();
      final top = (small.height * 0.15).round();
      final right = (small.width * 0.94).round();
      final bottom = (small.height * 0.75).round();
      final docW = right - left;
      final docH = bottom - top;
      if (docW <= 4 || docH <= 4) {
        return const ObstructionResult(hasObstruction: false);
      }

      final bandW =
      (docW * _borderBandFraction).round().clamp(2, docW ~/ 2);
      final bandH =
      (docH * _borderBandFraction).round().clamp(2, docH ~/ 2);

      // ✅ FIX: the contiguous-blob requirement alone still let a blob of
      // warm/skin-toned pixels ANYWHERE inside the edge band (a beige page
      // edge, a shadow, printed color) count as "a finger covering this
      // edge" — even one that never actually touches the document's
      // boundary with that edge. A real finger/thumb reaches in from
      // outside the frame, so it must be physically connected to that
      // boundary line. Require the blob to touch it (touchRow/touchCol =
      // the band's outer-most grid line, i.e. nearest the margin outside
      // the document).
      final topBand = _skinBlobRatio(small, left, top, docW, bandH,
          touchRow: 0);
      final bottomBand = _skinBlobRatio(
          small, left, bottom - bandH, docW, bandH,
          touchRow: _skinBlobCells - 1);
      final leftBand = _skinBlobRatio(small, left, top, bandW, docH,
          touchCol: 0);
      final rightBand = _skinBlobRatio(small, right - bandW, top, bandW, docH,
          touchCol: _skinBlobCells - 1);

      final maxEdgeSkin =
      [topBand, bottomBand, leftBand, rightBand].reduce(max);
      if (maxEdgeSkin > _skinBlobThreshold) {
        final side = maxEdgeSkin == topBand
            ? 'top'
            : maxEdgeSkin == bottomBand
            ? 'bottom'
            : maxEdgeSkin == leftBand
            ? 'left'
            : 'right';
        return ObstructionResult(
          hasObstruction: true,
          reason:
          'Looks like a finger is covering the $side edge of the document.',
        );
      }

      final blobRatio = _flatBlobRatio(small, left, top, docW, docH);
      if (blobRatio > _blobRatioThreshold) {
        return const ObstructionResult(
          hasObstruction: true,
          reason: 'Something appears to be covering part of the document.',
        );
      }

      // ── Checks 3 & 4: is only the document in frame, or is there a
      // hand/other object visible in the margin around the guide box? ──
      final marginSkin =
      _marginSkinBlobRatio(small, left, top, right, bottom);
      if (marginSkin > _marginSkinBlobThreshold) {
        return const ObstructionResult(
          hasObstruction: true,
          reason:
          'A hand or object is visible next to the document — keep only '
              'the document in frame.',
        );
      }

      final marginClutter =
      _marginClutterRatio(small, left, top, right, bottom);
      if (marginClutter > _marginClutterRatioThreshold) {
        return const ObstructionResult(
          hasObstruction: true,
          reason:
          'Something else is visible in the frame — keep only the '
              'document in frame.',
        );
      }

      return const ObstructionResult(hasObstruction: false);
    } catch (e) {
      // Heuristic failing should never block a capture the user wants.
      return const ObstructionResult(hasObstruction: false);
    }
  }

  /// The four strips of the frame that fall *outside* the document guide
  /// rectangle but still inside the photo — i.e. everything the camera
  /// captured that isn't the document itself.
  static List<List<int>> _marginRegions(
      img.Image image, int left, int top, int right, int bottom) {
    final w = image.width;
    final h = image.height;
    return [
      // top strip: full width, above the doc box
      [0, 0, w, top],
      // bottom strip: full width, below the doc box
      [0, bottom, w, h - bottom],
      // left strip: beside the doc box, between top and bottom
      [0, top, left, bottom - top],
      // right strip: beside the doc box, between top and bottom
      [right, top, w - right, bottom - top],
    ];
  }

  /// Largest contiguous skin-tone blob (as a fraction of that strip's
  /// area) across all margin strips — the biggest single one wins, same
  /// pattern as [_marginClutterRatio] below. A real hand forms one solid
  /// region; scattered warm-toned background pixels don't.
  static double _marginSkinBlobRatio(
      img.Image image, int left, int top, int right, int bottom) {
    const cells = 10;
    double largestFraction = 0;
    for (final r in _marginRegions(image, left, top, right, bottom)) {
      final rx = r[0], ry = r[1], rw = r[2], rh = r[3];
      if (rw < cells || rh < cells) continue;
      final cellW = max(1, rw ~/ cells);
      final cellH = max(1, rh ~/ cells);
      final fraction = _largestContiguousFraction(cells, (gx, gy) {
        final cx = rx + gx * cellW;
        final cy = ry + gy * cellH;
        return _skinRatio(image, cx, cy, cellW, cellH) > 0.5;
      });
      if (fraction > largestFraction) largestFraction = fraction;
    }
    return largestFraction;
  }

  /// Fraction of the largest contiguous "colourful + edgy" patch across
  /// all margin strips — a stand-in for "a foreign object is sitting in
  /// frame next to the document" (plain desk/floor background tends to
  /// be low-saturation and comparatively flat by comparison).
  static double _marginClutterRatio(
      img.Image image, int left, int top, int right, int bottom) {
    const cells = 10;
    double largestFraction = 0;

    for (final r in _marginRegions(image, left, top, right, bottom)) {
      final rx = r[0], ry = r[1], rw = r[2], rh = r[3];
      if (rw < cells || rh < cells) continue;

      final cellW = max(1, rw ~/ cells);
      final cellH = max(1, rh ~/ cells);
      final fraction = _largestContiguousFraction(cells, (gx, gy) {
        final cx = rx + gx * cellW;
        final cy = ry + gy * cellH;
        final stats = _cellStats(image, cx, cy, cellW, cellH);
        return stats.contrastRange > _clutterContrastThreshold &&
            stats.chromaMean > _clutterChromaThreshold;
      });
      if (fraction > largestFraction) largestFraction = fraction;
    }

    return largestFraction;
  }

  /// Largest contiguous skin-tone blob within a single rectangle (as a
  /// fraction of its area) — used for the on-document edge bands, where
  /// a real finger/thumb forms one solid patch rather than scattered
  /// warm-toned pixels.
  static const int _skinBlobCells = 8;

  static double _skinBlobRatio(img.Image image, int x, int y, int w, int h,
      {int? touchRow, int? touchCol}) {
    const cells = _skinBlobCells;
    if (w < cells || h < cells) {
      // Too small to grid meaningfully — fall back to a plain ratio.
      return _skinRatio(image, x, y, w, h);
    }
    final cellW = max(1, w ~/ cells);
    final cellH = max(1, h ~/ cells);
    return _largestContiguousFraction(
      cells,
      (gx, gy) {
        final cx = x + gx * cellW;
        final cy = y + gy * cellH;
        return _skinRatio(image, cx, cy, cellW, cellH) > 0.5;
      },
      touchRow: touchRow,
      touchCol: touchCol,
    );
  }

  /// Grids an [cells]x[cells] region, marks each cell "foreign" via
  /// [isForeign], and returns the size of the single largest contiguous
  /// (4-connected) foreign region as a fraction of the whole grid. Shared
  /// by the skin-tone and clutter detectors so a real hand/object (a
  /// spatially solid blob) trips them, while pixel-level noise from
  /// lighting or background texture (scattered, not contiguous) does not.
  /// [touchRow]/[touchCol], when given, restrict counting to a region that
  /// includes at least one cell on that grid row/column — used to require
  /// a blob be physically connected to a specific boundary (e.g. only a
  /// blob touching the edge nearest the margin outside the document can
  /// plausibly be a finger reaching in from off-frame, not just some
  /// unrelated warm-toned patch elsewhere inside the band).
  static double _largestContiguousFraction(
      int cells, bool Function(int cellX, int cellY) isForeign,
      {int? touchRow, int? touchCol}) {
    final foreign =
        List.generate(cells, (gy) => List.generate(cells, (gx) => isForeign(gx, gy)));
    final visited = List.generate(cells, (_) => List.filled(cells, false));
    int largest = 0;
    for (int gy = 0; gy < cells; gy++) {
      for (int gx = 0; gx < cells; gx++) {
        if (foreign[gy][gx] && !visited[gy][gx]) {
          final region = _floodFillRegion(foreign, visited, gx, gy, cells);
          if (touchRow != null && !region.any((c) => c[1] == touchRow)) {
            continue;
          }
          if (touchCol != null && !region.any((c) => c[0] == touchCol)) {
            continue;
          }
          if (region.length > largest) largest = region.length;
        }
      }
    }
    return largest / (cells * cells);
  }

  static double _skinRatio(img.Image image, int x, int y, int w, int h) {
    final x0 = x.clamp(0, image.width - 1);
    final y0 = y.clamp(0, image.height - 1);
    final x1 = (x + w).clamp(x0 + 1, image.width);
    final y1 = (y + h).clamp(y0 + 1, image.height);

    int skin = 0;
    int total = 0;
    for (int py = y0; py < y1; py++) {
      for (int px = x0; px < x1; px++) {
        final p = image.getPixel(px, py);
        if (_isSkinTone(p.r.toInt(), p.g.toInt(), p.b.toInt())) skin++;
        total++;
      }
    }
    if (total == 0) return 0;
    return skin / total;
  }

  /// Simple RGB skin-tone rule (Kovac et al.) — good enough to catch a
  /// finger/hand at close range under normal phone-camera lighting,
  /// without needing a color-space conversion.
  static bool _isSkinTone(int r, int g, int b) {
    final maxC = max(r, max(g, b));
    final minC = min(r, min(g, b));
    return r > 95 &&
        g > 40 &&
        b > 20 &&
        (maxC - minC) > 15 &&
        (r - g).abs() > 15 &&
        r > g &&
        r > b;
  }

  /// Fraction of the doc rectangle taken up by the single largest
  /// contiguous "flat, non-white" patch — a stand-in for "an object is
  /// sitting on top of the page here", since plain paper margins are
  /// flat but bright/white, while printed text areas are non-white but
  /// full of small edges (not flat).
  static double _flatBlobRatio(
      img.Image image, int left, int top, int w, int h) {
    const cells = 12;
    final cellW = max(1, w ~/ cells);
    final cellH = max(1, h ~/ cells);
    return _largestContiguousFraction(cells, (gx, gy) {
      final cx = left + gx * cellW;
      final cy = top + gy * cellH;
      final stats = _cellStats(image, cx, cy, cellW, cellH);
      return stats.contrastRange < 18 && stats.meanLuminance < 180;
    });
  }

  /// Flood-fills the contiguous (4-connected) foreign region containing
  /// (x, y) and returns every [gridX, gridY] cell in it, so callers can
  /// both measure its size and check which grid lines it touches.
  static List<List<int>> _floodFillRegion(List<List<bool>> flat,
      List<List<bool>> visited, int x, int y, int n) {
    final stack = <List<int>>[
      [x, y]
    ];
    final region = <List<int>>[];
    while (stack.isNotEmpty) {
      final cur = stack.removeLast();
      final cx = cur[0], cy = cur[1];
      if (cx < 0 || cy < 0 || cx >= n || cy >= n) continue;
      if (visited[cy][cx] || !flat[cy][cx]) continue;
      visited[cy][cx] = true;
      region.add([cx, cy]);
      stack.add([cx + 1, cy]);
      stack.add([cx - 1, cy]);
      stack.add([cx, cy + 1]);
      stack.add([cx, cy - 1]);
    }
    return region;
  }

  static _CellStats _cellStats(img.Image image, int x, int y, int w, int h) {
    final x1 = min(image.width, x + w);
    final y1 = min(image.height, y + h);
    double minL = 255, maxL = 0, sumL = 0, sumChroma = 0;
    int count = 0;
    for (int py = y; py < y1; py++) {
      for (int px = x; px < x1; px++) {
        if (px < 0 || py < 0 || px >= image.width || py >= image.height) {
          continue;
        }
        final p = image.getPixel(px, py);
        final l = img.getLuminance(p).toDouble();
        if (l < minL) minL = l;
        if (l > maxL) maxL = l;
        sumL += l;
        final r = p.r.toInt(), g = p.g.toInt(), b = p.b.toInt();
        sumChroma += (max(r, max(g, b)) - min(r, min(g, b))).toDouble();
        count++;
      }
    }
    if (count == 0) {
      return const _CellStats(
          contrastRange: 0, meanLuminance: 255, chromaMean: 0);
    }
    return _CellStats(
      contrastRange: maxL - minL,
      meanLuminance: sumL / count,
      chromaMean: sumChroma / count,
    );
  }
}

class _CellStats {
  final double contrastRange;
  final double meanLuminance;
  final double chromaMean;

  const _CellStats({
    required this.contrastRange,
    required this.meanLuminance,
    required this.chromaMean,
  });
}